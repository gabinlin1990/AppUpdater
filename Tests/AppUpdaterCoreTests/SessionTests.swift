import XCTest
import CryptoKit
@testable import AppUpdaterCore

// MARK: - 可注入的 stub

private struct StubHTTP: UpdateHTTPClient {
    var fetchImpl: @Sendable (URL) async throws -> Data
    var downloadImpl: @Sendable (URL, URL, String, @Sendable (Int64, Int64) -> Void) async throws -> URL

    func fetchData(url: URL, timeout: TimeInterval, resourceTimeout: TimeInterval,
                   maxBytes: Int, userAgent: String) async throws -> Data {
        try await fetchImpl(url)
    }

    func downloadFile(url: URL, timeout: TimeInterval, resourceTimeout: TimeInterval,
                      maxBytes: Int64, userAgent: String, tempDirectory: URL, tempPrefix: String,
                      onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> URL {
        try await downloadImpl(url, tempDirectory, tempPrefix, onProgress)
    }
}

private struct StubArchive: ArchiveTooling {
    var listImpl: @Sendable (URL) async throws -> Data
    var extractImpl: @Sendable (URL, URL) async throws -> Void

    func listZipEntries(zipURL: URL, maxOutputBytes: Int) async throws -> Data {
        try await listImpl(zipURL)
    }

    func extractZip(zipURL: URL, to directory: URL) async throws {
        try await extractImpl(zipURL, directory)
    }
}

private struct StubSignatures: CodeSignatureValidating {
    var infoImpl: @Sendable (URL) -> CodeSigningInfo?
    var validImpl: @Sendable (URL, String?) -> Bool

    func signingInfo(ofAppAt url: URL) -> CodeSigningInfo? { infoImpl(url) }
    func isSignatureValid(ofAppAt url: URL, requirementText: String?) -> Bool { validImpl(url, requirementText) }
}

private final class ValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
}

/// UpdateSession 的依赖注入测试：本地 stub（不联网），覆盖检查 / 下载 / 解压校验 / 安装 / 回滚全流程
final class SessionTests: XCTestCase {
    private let signingKey = Curve25519.Signing.PrivateKey()
    private var publicKeyBase64: String { signingKey.publicKey.rawRepresentation.base64EncodedString() }
    private let signingTag = "TestApp-appcast-v1"
    private let bundleID = "io.test.app"
    private let teamID = "TEAM123456"

    /// 生成签名过的 appcast（sha 默认占位；下载校验测试用真实 sha）
    private func signedFeedData(version: String = "1.2.0", zipURL: String = "https://github.com/example/TestApp/releases/download/v1.2.0/TestApp-1.2.0.zip",
                                sha: String = testSha, notes: String = "修复问题",
                                history: String? = nil, zipMirrors: [String]? = nil) throws -> Data {
        let unsigned = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: version, zipURL: zipURL, sha: sha,
                                                               minOS: "14.0", notes: notes, history: history, zipMirrors: zipMirrors)))
        let signature = try signingKey.signature(for: unsigned.signingPayload(signingTag: signingTag)).base64EncodedString()
        return feedJSON(version: version, zipURL: zipURL, sha: sha, minOS: "14.0", notes: notes,
                        history: history, zipMirrors: zipMirrors, signature: signature)
    }

    private func makeConfig(tag: String,
                            sources: [UpdateCheckSource]? = nil,
                            expectedTeam: String? = "TEAM123456",
                            allowAdHoc: Bool = false) -> AppUpdaterConfiguration {
        let temp = makeTempDir("session-\(tag)")
        let suite = "AppUpdaterTests.session.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(suite, forKey: "suiteNameForCleanup") // 便于调试；真正清理见 addTeardownBlock
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: temp)
        }
        let defaultSources: [UpdateCheckSource] = [
            .github(owner: "example", repo: "TestApp"),
            .gitee(owner: "example", repo: "mirror")
        ]
        return AppUpdaterConfiguration(
            appName: "TestApp",
            bundleIdentifier: bundleID,
            sources: sources ?? defaultSources,
            publicKeyBase64: publicKeyBase64,
            defaults: defaults,
            currentVersion: { "1.0.0" },
            systemVersion: { "14.5" },
            expectedTeamIdentifier: expectedTeam,
            allowAdHocInstall: allowAdHoc,
            temporaryDirectory: temp,
            applicationsFolder: temp.appendingPathComponent("Applications", isDirectory: true)
        )
    }

    private func stubSession(config: AppUpdaterConfiguration,
                             http: StubHTTP,
                             archive: StubArchive = StubArchive(listImpl: { _ in Data("TestApp.app/Contents/Info.plist\n".utf8) },
                                                                extractImpl: { _, _ in }),
                             signatures: StubSignatures) -> UpdateSession {
        UpdateSession(configuration: config, network: http, archive: archive, signatures: signatures)
    }

    private let acceptingSignatures = StubSignatures(
        infoImpl: { _ in CodeSigningInfo(identifier: "io.test.app", teamIdentifier: "TEAM123456") },
        validImpl: { _, _ in true }
    )

    // MARK: - 配置派生

    func testConfigurationDerivedDefaults() {
        let config = makeConfig(tag: "derived")
        XCTAssertEqual(config.signingTag, "TestApp-appcast-v1", "默认签名域标签 = <appName>-appcast-v1")
        XCTAssertEqual(config.defaultsKeyPrefix, "TestApp.update", "默认键前缀")
        XCTAssertEqual(config.lastCheckedAtKey, "TestApp.update.lastCheckedAt")
        XCTAssertEqual(config.installFolderBookmarkKey, "TestApp.update.installFolderBookmark")
        XCTAssertEqual(config.preferencesKey, "TestApp.update.preferences.v1")
        XCTAssertEqual(config.userAgent, "TestApp-Updater")
        XCTAssertEqual(config.paths.backupPrefix, "TestApp-update-backup-")
        XCTAssertEqual(config.backupDirectory, config.temporaryDirectory)
        XCTAssertEqual(config.defaultReleasesPageURL.absoluteString, "https://github.com/example/TestApp/releases/latest")

        // 显式 signingTag / prefixes 可覆盖
        let custom = AppUpdaterConfiguration(appName: "X", bundleIdentifier: "io.x", sources: [], publicKeyBase64: "",
                                             signingTag: "custom-v2", defaultsKeyPrefix: "io.x.upd", userAgent: "X/1")
        XCTAssertEqual(custom.signingTag, "custom-v2")
        XCTAssertEqual(custom.preferencesKey, "io.x.upd.preferences.v1")
        XCTAssertEqual(custom.userAgent, "X/1")

        // 文案默认中文、可切英文
        XCTAssertEqual(custom.strings.upToDateTitle, "已是最新版本")
        XCTAssertEqual(UpdaterStrings.english.upToDateTitle, "You're Up to Date")
    }

    func testLoopbackValidation() {
        XCTAssertNotNil(UpdateSession.loopbackURL(URL(string: "http://127.0.0.1:8000/appcast.json")))
        XCTAssertNotNil(UpdateSession.loopbackURL(URL(string: "http://localhost:8000/appcast.json")))
        XCTAssertNotNil(UpdateSession.loopbackURL(URL(string: "http://[::1]:8000/appcast.json")))
        XCTAssertNil(UpdateSession.loopbackURL(URL(string: "https://example.com/appcast.json")), "非回环 → 拒绝")
        XCTAssertNil(UpdateSession.loopbackURL(URL(string: "ftp://127.0.0.1/appcast.json")), "非 http(s) → 拒绝")
        XCTAssertNil(UpdateSession.loopbackURL(nil))
    }

    // MARK: - 拉 appcast：多源竞速 + 验签

    func testFetchFeedRacePrefersValidSignatureOverFasterInvalidSource() async throws {
        let config = makeConfig(tag: "race")
        let good = try signedFeedData(version: "1.2.0")
        let badSignature = feedJSON(version: "1.3.0", signature: "AAAA")
        let http = StubHTTP(fetchImpl: { url in
            if url.absoluteString.contains("github.com") {
                try? await Task.sleep(nanoseconds: 120_000_000)
                return good
            }
            return badSignature
        }, downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let result = try await session.fetchFeed()
        XCTAssertEqual(result.feed.version, "1.2.0", "验签失败的源被丢弃，慢一点的合法源胜出")
        XCTAssertEqual(result.releasesPageURL.absoluteString, "https://github.com/example/TestApp/releases/latest",
                       "发布页跟随成功源")
    }

    func testFetchFeedAllInvalidSignatureThrowsSignatureInvalid() async {
        let config = makeConfig(tag: "all-bad")
        let http = StubHTTP(fetchImpl: { _ in feedJSON(version: "1.3.0", signature: "AAAA") },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        do {
            _ = try await session.fetchFeed()
            XCTFail("全部源验签失败应抛错")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .signatureInvalid, "错误优先 signatureInvalid")
        } catch {
            XCTFail("抛了别的错：\(error)")
        }
    }

    func testFetchFeedGiteeSourceResolvesAppcastAsset() async throws {
        let giteeSource = UpdateCheckSource.gitee(owner: "example", repo: "mirror")
        let config = makeConfig(tag: "gitee", sources: [giteeSource])
        let signed = try signedFeedData(version: "1.4.0")
        let apiJSON = Data("""
        {"assets":[{"name":"TestApp-1.4.0.zip","browser_download_url":"https://gitee.com/example/mirror/releases/download/v1.4.0/TestApp-1.4.0.zip"},
                    {"name":"appcast.json","browser_download_url":"https://gitee.com/example/mirror/releases/download/v1.4.0/appcast.json"}]}
        """.utf8)
        let requested = ValueBox<[String]>([])
        let http = StubHTTP(fetchImpl: { url in
            requested.set(requested.get + [url.absoluteString])
            if url.absoluteString.contains("/api/v5/repos/") { return apiJSON }
            if url.absoluteString.hasSuffix("/appcast.json") { return signed }
            throw URLError(.badURL)
        }, downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let result = try await session.fetchFeed()
        XCTAssertEqual(result.feed.version, "1.4.0")
        XCTAssertEqual(requested.get.count, 2, "先查 latest Release API，再取 appcast 资产")
        XCTAssertTrue(requested.get.first?.contains("gitee.com/api/v5/repos/example/mirror/releases/latest") ?? false)
        XCTAssertEqual(result.releasesPageURL.absoluteString, "https://gitee.com/example/mirror/releases/latest")
    }

    func testLoopbackDebugOverrideAcceptsUnsignedFeedAndIgnoresNonLoopback() async throws {
        let unsigned = feedJSON(version: "9.9.9")
        let overrideConfig = makeConfig(tag: "loopback")
        var config = overrideConfig
        config.debugAppcastOverrideURL = URL(string: "http://127.0.0.1:9999/appcast.json")
        let requested = ValueBox<[String]>([])
        let http = StubHTTP(fetchImpl: { url in
            requested.set(requested.get + [url.absoluteString])
            return unsigned
        }, downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let result = try await session.fetchFeed()
        XCTAssertEqual(result.feed.version, "9.9.9", "调试覆盖：不验签直接用")
        XCTAssertEqual(requested.get, ["http://127.0.0.1:9999/appcast.json"], "只查覆盖地址，不查生产源")

        // 非回环覆盖地址被忽略：回到正常多源竞速
        var bogus = overrideConfig
        bogus.debugAppcastOverrideURL = URL(string: "https://evil.example/appcast.json")
        let signed = try signedFeedData(version: "1.2.0")
        let http2 = StubHTTP(fetchImpl: { url in
            if url.absoluteString.contains("github.com") { return signed }
            throw URLError(.cannotFindHost)
        }, downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session2 = stubSession(config: bogus, http: http2, signatures: acceptingSignatures)
        let result2 = try await session2.fetchFeed()
        XCTAssertEqual(result2.feed.version, "1.2.0", "非回环覆盖地址无效，仍走生产源")
    }

    // MARK: - 下载 + 校验

    func testDownloadAndVerifyMirrorRacePicksValidPackage() async throws {
        let config = makeConfig(tag: "download")
        let goodBytes = Data("good-package-bytes".utf8)
        let goodSha = SHA256.hash(data: goodBytes).map { String(format: "%02x", $0) }.joined()
        let feed = try XCTUnwrap(AppcastFeed.parse(feedJSON(
            version: "1.2.0",
            zipURL: "https://a.example/TestApp.zip",
            sha: goodSha,
            zipMirrors: ["https://b.example/TestApp.zip"]
        )))
        let written = ValueBox<[URL]>([])
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { url, dir, prefix, onProgress in
            let file = dir.appendingPathComponent("\(prefix)\(UUID().uuidString).zip")
            if url.host == "a.example" {
                try Data("corrupted-package".utf8).write(to: file)
                onProgress(18, 18)
            } else {
                try goodBytes.write(to: file)
                onProgress(18, 18)
            }
            written.set(written.get + [file])
            return file
        })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let reporter = UpdateProgressReporter(onPhase: { _ in })
        let zip = try await session.downloadAndVerify(feed, reporter: reporter)
        XCTAssertEqual(try Data(contentsOf: zip), goodBytes, "第一个 SHA-256 匹配的镜像胜出")
        // 校验失败的候选临时文件已被删
        let badFile = written.get.first { $0 != zip }
        if let badFile {
            XCTAssertFalse(FileManager.default.fileExists(atPath: badFile.path), "校验失败的临时文件被删掉")
        }
        try? FileManager.default.removeItem(at: zip)
    }

    func testDownloadAndVerifyRejectsInsecureAndReportsChecksumMismatch() async throws {
        // 只有 http 地址 + 生产策略 → insecureURL
        let config = makeConfig(tag: "insecure")
        let httpFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(zipURL: "http://a.example/TestApp.zip")))
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        do {
            _ = try await session.downloadAndVerify(httpFeed)
            XCTFail("只有 http 下载地址应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .insecureURL)
        }

        // 所有候选都校验失败 → checksumMismatch
        let mismatchFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.2.0")))
        let http2 = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                             downloadImpl: { _, dir, prefix, _ in
            let file = dir.appendingPathComponent("\(prefix)\(UUID().uuidString).zip")
            try Data("wrong".utf8).write(to: file)
            return file
        })
        let session2 = stubSession(config: config, http: http2, signatures: acceptingSignatures)
        do {
            _ = try await session2.downloadAndVerify(mismatchFeed)
            XCTFail("SHA-256 全不匹配应抛 checksumMismatch")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .checksumMismatch)
        }

        // 下载器报 downloadTooLarge → downloadTooLarge
        let http3 = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                             downloadImpl: { _, _, _, _ in throw AppUpdaterError.downloadTooLarge })
        let session3 = stubSession(config: config, http: http3, signatures: acceptingSignatures)
        do {
            _ = try await session3.downloadAndVerify(mismatchFeed)
            XCTFail("超过体积上限应抛 downloadTooLarge")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .downloadTooLarge)
        }
    }

    func testDownloadAndVerifyCancellation() async throws {
        let config = makeConfig(tag: "cancel")
        let feed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.2.0")))
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw CancellationError()
        })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let task = Task { try await session.downloadAndVerify(feed) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后应抛 CancellationError")
        } catch is CancellationError {
            // ok
        } catch {
            XCTFail("应为 CancellationError，实际 \(error)")
        }
    }

    func testSHA256Hex() async throws {
        let dir = makeTempDir("sha")
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data("stream-me-please".utf8)
        let file = dir.appendingPathComponent("blob.bin")
        try data.write(to: file)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let actual = await UpdateSession.sha256Hex(ofFile: file)
        XCTAssertEqual(actual, expected, "流式 SHA-256 与 CryptoKit 一致")
        let missing = await UpdateSession.sha256Hex(ofFile: dir.appendingPathComponent("missing.bin"))
        XCTAssertNil(missing, "读不了的文件返回 nil")
        // 大文件（> 1 MiB 分块）也一致
        let big = Data((0..<(2 * 1024 * 1024 + 123)).map { UInt8($0 % 251) })
        let bigFile = dir.appendingPathComponent("big.bin")
        try big.write(to: bigFile)
        let bigExpected = SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined()
        let bigActual = await UpdateSession.sha256Hex(ofFile: bigFile)
        XCTAssertEqual(bigActual, bigExpected, "跨分块边界的文件哈希一致")
    }

    // MARK: - 解压 + 校验

    func testValidateZipListing() throws {
        let valid = Data("TestApp.app/\nTestApp.app/Contents/Info.plist\n".utf8)
        XCTAssertEqual(try UpdateSession.validateZipListing(valid), ["TestApp.app/", "TestApp.app/Contents/Info.plist"])
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data("../evil\n".utf8))) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed)
        }
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data("/etc/passwd\n".utf8))) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed)
        }
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data())) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed)
        }
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data([0xFF, 0xFE, 0xFD]))) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed, "非 UTF-8 清单 → 拒绝")
        }
        var smallPolicy = UpdatePolicy()
        smallPolicy.maxEntryCount = 2
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data("a\nb\nc\n".utf8), policy: smallPolicy)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed, "条目数超限 → 拒绝")
        }
        var tinyListing = UpdatePolicy()
        tinyListing.maxListingBytes = 4
        XCTAssertThrowsError(try UpdateSession.validateZipListing(Data("12345\n".utf8), policy: tinyListing)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .unzipFailed, "清单超限 → 拒绝")
        }
    }

    func testUnzipAndValidateRejectsUnsafeListingAndEscapingSymlink() async throws {
        let config = makeConfig(tag: "unzip")
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })

        // 1) 清单带 .. → unzipFailed，且不调用解压
        let extractCalled = ValueBox(false)
        let unsafeArchive = StubArchive(listImpl: { _ in Data("TestApp.app/../../evil\n".utf8) }, extractImpl: { _, _ in
            extractCalled.set(true)
        })
        let session = stubSession(config: config, http: http, archive: unsafeArchive, signatures: acceptingSignatures)
        do {
            _ = try await session.unzipAndValidate(URL(fileURLWithPath: "/tmp/fake.zip"))
            XCTFail("清单不安全应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .unzipFailed)
        }
        XCTAssertFalse(extractCalled.get, "清单检查不过时不解压")

        // 2) 解压出的 .app 是指向目录外的软链 → bundleMismatch
        let outside = makeTempDir("outside")
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let symlinkArchive = StubArchive(listImpl: { _ in Data("TestApp.app\n".utf8) }, extractImpl: { _, dir in
            try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("TestApp.app"),
                                                       withDestinationURL: outside)
        })
        let session2 = stubSession(config: config, http: http, archive: symlinkArchive, signatures: acceptingSignatures)
        do {
            _ = try await session2.unzipAndValidate(URL(fileURLWithPath: "/tmp/fake.zip"))
            XCTFail("软链逃逸应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .bundleMismatch, "解出的 App 跑出解压目录 → bundleMismatch")
        }

        // 3) bundle id 不一致 → bundleMismatch
        let wrongIDArchive = StubArchive(listImpl: { _ in Data("TestApp.app\n".utf8) }, extractImpl: { _, dir in
            makeTestBundle(at: dir.appendingPathComponent("TestApp.app"), bundleID: "io.test.other", marker: "new")
        })
        let session3 = stubSession(config: config, http: http, archive: wrongIDArchive, signatures: acceptingSignatures)
        do {
            _ = try await session3.unzipAndValidate(URL(fileURLWithPath: "/tmp/fake.zip"))
            XCTFail("bundle id 不一致应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .bundleMismatch)
        }

        // 4) 解压结果里没有 .app → bundleMismatch
        let noAppArchive = StubArchive(listImpl: { _ in Data("readme.txt\n".utf8) }, extractImpl: { _, dir in
            try Data("hi".utf8).write(to: dir.appendingPathComponent("readme.txt"))
        })
        let session4 = stubSession(config: config, http: http, archive: noAppArchive, signatures: acceptingSignatures)
        do {
            _ = try await session4.unzipAndValidate(URL(fileURLWithPath: "/tmp/fake.zip"))
            XCTFail("没有 .app 应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .bundleMismatch)
        }
    }

    func testUnzipAndValidateSuccessStripsQuarantine() async throws {
        let config = makeConfig(tag: "unzip-ok")
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let archive = StubArchive(listImpl: { _ in Data("TestApp.app/\nTestApp.app/Contents/Info.plist\n".utf8) },
                                  extractImpl: { _, dir in
            let app = dir.appendingPathComponent("TestApp.app", isDirectory: true)
            makeTestBundle(at: app, bundleID: "io.test.app", marker: "new", version: "1.2.0")
            let q = "0086;00000000;TestApp;"
            let plist = app.appendingPathComponent("Contents/Info.plist").path
            _ = setxattr(plist, "com.apple.quarantine", q, q.utf8.count, 0, 0)
        })
        let session = stubSession(config: config, http: http, archive: archive, signatures: acceptingSignatures)
        let app = try await session.unzipAndValidate(URL(fileURLWithPath: "/tmp/fake.zip"))
        addTeardownBlock { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        XCTAssertEqual(marker(in: app), "new")
        XCTAssertEqual(getxattr(app.appendingPathComponent("Contents/Info.plist").path, "com.apple.quarantine", nil, 0, 0, 0), -1,
                       "解压后 quarantine 被清掉")
        XCTAssertTrue(app.deletingLastPathComponent().lastPathComponent.hasPrefix("TestApp-update-"),
                      "解压目录用配置的临时目录前缀")
        XCTAssertTrue(app.deletingLastPathComponent().resolvingSymlinksInPath().path
                        .hasPrefix(config.temporaryDirectory.resolvingSymlinksInPath().path),
                      "解压目录在配置的临时目录下")
    }

    // MARK: - 代码签名校验策略

    func testVerifyCodeSignatureTeamRequirementAndAdHoc() throws {
        let config = makeConfig(tag: "codesign")
        let app = URL(fileURLWithPath: "/Applications/TestApp.app")
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })

        // 正确 Team + identifier + 签名有效 → 通过
        let okSession = stubSession(config: config, http: http, signatures: acceptingSignatures)
        XCTAssertNoThrow(try okSession.verifyCodeSignature(ofAppAt: app))

        // 传入的 requirement 文本正确（identifier + anchor apple generic + OU=Team）
        let seen = ValueBox<String?>(nil)
        let recording = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: "io.test.app", teamIdentifier: "TEAM123456") },
                                       validImpl: { _, requirement in seen.set(requirement); return true })
        let recordingSession = stubSession(config: config, http: http, signatures: recording)
        try recordingSession.verifyCodeSignature(ofAppAt: app)
        XCTAssertEqual(seen.get, "identifier \"io.test.app\" and anchor apple generic and certificate leaf[subject.OU] = \"TEAM123456\"")

        // Team 不一致 → 拒绝
        let wrongTeam = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: "io.test.app", teamIdentifier: "OTHERTEAM") },
                                       validImpl: { _, _ in true })
        XCTAssertThrowsError(try stubSession(config: config, http: http, signatures: wrongTeam).verifyCodeSignature(ofAppAt: app)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .bundleMismatch)
        }
        // identifier 不一致 → 拒绝
        let wrongID = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: "io.test.other", teamIdentifier: "TEAM123456") },
                                     validImpl: { _, _ in true })
        XCTAssertThrowsError(try stubSession(config: config, http: http, signatures: wrongID).verifyCodeSignature(ofAppAt: app)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .bundleMismatch)
        }
        // 签名无效 → 拒绝
        let invalidSig = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: "io.test.app", teamIdentifier: "TEAM123456") },
                                        validImpl: { _, _ in false })
        XCTAssertThrowsError(try stubSession(config: config, http: http, signatures: invalidSig).verifyCodeSignature(ofAppAt: app)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .bundleMismatch)
        }
        // 读不到签名信息 → 拒绝
        let noInfo = StubSignatures(infoImpl: { _ in nil }, validImpl: { _, _ in true })
        XCTAssertThrowsError(try stubSession(config: config, http: http, signatures: noInfo).verifyCodeSignature(ofAppAt: app)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .bundleMismatch)
        }

        // 当前 App 无 Team：发布策略拒绝；允许 ad-hoc 时仍要求签名有效 + identifier
        let noTeamConfig = makeConfig(tag: "no-team", expectedTeam: nil)
        let noInfoSession = stubSession(config: noTeamConfig, http: http, signatures: noInfo)
        XCTAssertThrowsError(try noInfoSession.verifyCodeSignature(ofAppAt: app)) { error in
            XCTAssertEqual(error as? AppUpdaterError, .bundleMismatch, "无 Team 且不允许 ad-hoc → 拒绝（fail-closed）")
        }
        let adHocSignatures = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: "io.test.app", teamIdentifier: nil) },
                                             validImpl: { _, requirement in requirement == nil })
        var adHocConfig = makeConfig(tag: "ad-hoc", expectedTeam: nil)
        adHocConfig.allowAdHocInstall = true
        XCTAssertNoThrow(try stubSession(config: adHocConfig, http: http, signatures: adHocSignatures).verifyCodeSignature(ofAppAt: app))
        XCTAssertThrowsError(try stubSession(config: noTeamConfig, http: http, signatures: adHocSignatures).verifyCodeSignature(ofAppAt: app),
                             "默认不允许 ad-hoc")

        // 显式 expectedTeamIdentifier 覆盖从运行 App 读到的 Team
        var explicit = makeConfig(tag: "explicit-team", expectedTeam: "EXPLICIT11")
        explicit.expectedTeamIdentifier = "EXPLICIT11"
        let explicitSession = stubSession(config: explicit, http: http, signatures: acceptingSignatures)
        XCTAssertThrowsError(try explicitSession.verifyCodeSignature(ofAppAt: app), "配置的 Team 与实际不一致 → 拒绝")
    }

    // MARK: - 全流程：downloadAndPrepare → install → rollback

    func testDownloadAndPrepareEndToEndThenInstallAndRollback() async throws {
        let config = makeConfig(tag: "e2e")
        let fm = FileManager.default
        let appsDir = makeTempDir("e2e-apps")
        defer { try? fm.removeItem(at: appsDir) }
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: bundleID, marker: "old", version: "1.0.0")
        var cfg = config
        cfg.runningAppURL = oldApp
        cfg.applicationsFolder = appsDir

        let fixtureDir = makeTempDir("e2e-fixture")
        defer { try? fm.removeItem(at: fixtureDir) }
        let fixtureNew = fixtureDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: fixtureNew, bundleID: bundleID, marker: "new", version: "1.2.0")

        let payload = Data("zip-payload-bytes".utf8)
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let feedData = try signedFeedData(version: "1.2.0", sha: sha)
        let feed = try XCTUnwrap(AppcastFeed.parse(feedData))

        let http = StubHTTP(fetchImpl: { _ in feedData }, downloadImpl: { _, dir, prefix, onProgress in
            let file = dir.appendingPathComponent("\(prefix)\(UUID().uuidString).zip")
            try payload.write(to: file)
            onProgress(Int64(payload.count), Int64(payload.count))
            return file
        })
        let archive = StubArchive(listImpl: { _ in Data("TestApp.app/\nTestApp.app/Contents/Info.plist\n".utf8) },
                                  extractImpl: { _, dir in
            try FileManager.default.copyItem(at: fixtureNew, to: dir.appendingPathComponent("TestApp.app"))
        })
        let session = stubSession(config: cfg, http: http, archive: archive, signatures: acceptingSignatures)

        // 1) 完整准备：下载 → SHA-256 → 解压 → bundle id → 签名校验
        let progressLog = ValueBox<[UpdateProgressPhase]>([])
        let reporter = UpdateProgressReporter(onPhase: { phase in progressLog.set(progressLog.get + [phase]) })
        let newApp = try await session.downloadAndPrepare(feed: feed, reporter: reporter)
        XCTAssertEqual(marker(in: newApp), "new", "解压出的新 App")
        XCTAssertEqual(newApp.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path,
                       cfg.temporaryDirectory.resolvingSymlinksInPath().path,
                       "解压目录在配置的临时目录下")
        XCTAssertTrue(progressLog.get.contains(.unzipping), "上报口收到解压阶段")
        let leftoverZips = (try? fm.contentsOfDirectory(atPath: cfg.temporaryDirectory.path))?.filter { $0.hasSuffix(".zip") } ?? []
        XCTAssertTrue(leftoverZips.isEmpty, "临时 zip 解压后已删（实际 \(leftoverZips)）")

        // 2) 安装：原位替换 + 旧版备份（待确认）
        let installResult = try session.install(newApp: newApp)
        XCTAssertEqual(installResult.appURL.standardizedFileURL.path, oldApp.standardizedFileURL.path)
        XCTAssertEqual(marker(in: oldApp), "new", "旧 App 被新版本替换")
        XCTAssertEqual(marker(in: installResult.backupURL.appendingPathComponent("TestApp.app")), "old", "旧版本进备份")
        XCTAssertTrue(session.installer.isBackupPendingConfirmation(installResult.backupURL), "装完待确认")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], ["TestApp.app"], "目标目录无暂存残留")

        // 3) 回滚：把旧版验签后放回原位
        XCTAssertTrue(session.rollback(backupURL: installResult.backupURL, to: oldApp), "回滚成功")
        XCTAssertEqual(marker(in: oldApp), "old", "旧版回到原位")
        XCTAssertFalse(fm.fileExists(atPath: installResult.backupURL.path), "回滚后备份清掉")

        // 4) 预演失败：签名校验不通过的新包不进入安装
        let strict = StubSignatures(infoImpl: { _ in CodeSigningInfo(identifier: self.bundleID, teamIdentifier: "OTHERTEAM") },
                                    validImpl: { _, _ in true })
        let strictSession = stubSession(config: cfg, http: http, archive: archive, signatures: strict)
        do {
            _ = try await strictSession.downloadAndPrepare(feed: feed)
            XCTFail("签名 Team 不一致应拒绝")
        } catch let error as AppUpdaterError {
            XCTAssertEqual(error, .bundleMismatch)
        }
        XCTAssertEqual(marker(in: oldApp), "old", "失败的准备不动已安装的 App")
    }

    // MARK: - 偏好 / 检查间隔 / 启动清理

    func testSessionPreferencesAndAutoCheckInterval() {
        let config = makeConfig(tag: "prefs")
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)

        XCTAssertEqual(session.currentVersion, "1.0.0")
        XCTAssertEqual(session.systemVersion, "14.5")
        XCTAssertEqual(session.runningTeamIdentifier, "TEAM123456", "构造时缓存运行 App 的 Team ID")
        XCTAssertTrue(session.isAutoCheckDue(), "没检查过 → 该查")
        XCTAssertFalse(session.loadPreferences().autoRemindersDisabled)

        session.recordSkip(version: "1.2")
        XCTAssertEqual(session.loadPreferences().skippedVersion, "1.2.0", "跳过版本归一成规范串")
        XCTAssertFalse(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.0", preferences: session.loadPreferences()))
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.1", preferences: session.loadPreferences()))

        session.recordDisableReminders()
        XCTAssertTrue(session.loadPreferences().autoRemindersDisabled)
        session.setAutoRemindersEnabled(true)
        XCTAssertFalse(session.loadPreferences().autoRemindersDisabled)
        session.setAutoRemindersEnabled(false)
        XCTAssertTrue(session.loadPreferences().autoRemindersDisabled)

        let now = Date()
        session.markChecked(at: now)
        XCTAssertFalse(session.isAutoCheckDue(now: now.addingTimeInterval(3600)), "1 小时后还不该自动查")
        XCTAssertTrue(session.isAutoCheckDue(now: now.addingTimeInterval(25 * 3600)), "25 小时后该自动查")
    }

    func testStartupMaintenanceConfirmsAndCleans() throws {
        let config = makeConfig(tag: "maintenance")
        let http = StubHTTP(fetchImpl: { _ in throw URLError(.badServerResponse) },
                            downloadImpl: { _, _, _, _ in throw URLError(.badServerResponse) })
        let session = stubSession(config: config, http: http, signatures: acceptingSignatures)
        let fm = FileManager.default
        let backupRoot = config.backupDirectory
        let paths = config.paths

        // 待确认备份：记录的目标版本 1.0.0 ≤ 当前版本 1.0.0 → 确认（去标记）
        let confirmed = backupRoot.appendingPathComponent(paths.backupPrefix + "confirm", isDirectory: true)
        try fm.createDirectory(at: confirmed, withIntermediateDirectories: true)
        try Data("1.0.0".utf8).write(to: confirmed.appendingPathComponent(paths.backupPendingMarker))
        // 过期的普通备份 / 解压临时目录 → 清理
        let stale = backupRoot.appendingPathComponent(paths.backupPrefix + "stale", isDirectory: true)
        let staleTemp = backupRoot.appendingPathComponent(paths.updateTempPrefix + "temp", isDirectory: true)
        let fresh = backupRoot.appendingPathComponent(paths.backupPrefix + "fresh", isDirectory: true)
        for url in [stale, staleTemp, fresh] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: stale.path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleTemp.path)

        session.performStartupMaintenance()

        XCTAssertFalse(session.installer.isBackupPendingConfirmation(confirmed), "启动后确认已跑起来的新版本对应的备份")
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "过期普通备份被清掉")
        XCTAssertFalse(fm.fileExists(atPath: staleTemp.path), "过期解压临时目录被清掉")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path), "新备份先留着")
    }
}
