import XCTest
import CryptoKit
@testable import AppUpdaterCore

/// SemVer / appcast 解析 / 下载策略 / 多源选择 / 验签（移植自 tShot Tests/Domain/UpdateTests.swift）
final class CoreLogicTests: XCTestCase {

    // MARK: - 1) SemVer 解析

    func testSemVerParsing() {
        let v = SemVer("1.2.3")
        XCTAssertEqual(v?.major, 1)
        XCTAssertEqual(v?.minor, 2)
        XCTAssertEqual(v?.patch, 3)
        XCTAssertEqual(v?.string, "1.2.3")
        XCTAssertEqual(SemVer("v1.2.3")?.string, "1.2.3", "前缀 v 忽略")
        XCTAssertEqual(SemVer("V2.0.1")?.string, "2.0.1", "前缀 V 忽略")
        XCTAssertEqual(SemVer("1.2")?.string, "1.2.0", "缺 patch → 补 0")
        XCTAssertEqual(SemVer("3")?.string, "3.0.0", "缺 minor/patch → 补 0")
        XCTAssertEqual(SemVer("  1.2.3  ")?.string, "1.2.3", "前后空白忽略")
        XCTAssertEqual(SemVer("1.2.3-beta.1")?.string, "1.2.3", "预发布后缀忽略")
        XCTAssertEqual(SemVer("1.2.3+build.7")?.string, "1.2.3", "构建后缀忽略")
        XCTAssertEqual(SemVer("0.0.0")?.string, "0.0.0", "0.0.0 合法")

        XCTAssertNil(SemVer(""), "空串 → nil")
        XCTAssertNil(SemVer("1.2.3.4"), "四段 → nil")
        XCTAssertNil(SemVer("1.a.3"), "非数字 → nil")
        XCTAssertNil(SemVer("1..3"), "空段 → nil")
        XCTAssertNil(SemVer("1.2.x"), "字母段 → nil")
        XCTAssertNotNil(SemVer("1.2.3 "), "尾部空白可解析")
        XCTAssertNil(SemVer("-1.0.0"), "负号 → nil")
        XCTAssertNotNil(SemVer("1.2.3-"), "空的预发布段也能解析（只取主版本）")
    }

    // MARK: - 2) SemVer 比较 / isNewer

    func testSemVerComparisonAndIsNewer() {
        XCTAssertGreaterThan(SemVer("1.0.10")!, SemVer("1.0.9")!, "1.0.10 > 1.0.9（不是字符串比较）")
        XCTAssertGreaterThan(SemVer("1.10.0")!, SemVer("1.9.9")!)
        XCTAssertGreaterThan(SemVer("2.0.0")!, SemVer("1.99.99")!)
        XCTAssertFalse(SemVer("1.2.3")! > SemVer("1.2.3")!, "相同版本不大于")
        XCTAssertLessThan(SemVer("1.2.3")!, SemVer("1.2.4")!)
        XCTAssertEqual(SemVer("1.2")!, SemVer("1.2.0"), "1.2 == 1.2.0")

        XCTAssertTrue(SemVer.isNewer(current: "1.0.0", latest: "1.0.1"))
        XCTAssertFalse(SemVer.isNewer(current: "1.0.1", latest: "1.0.1"), "同版本不是新版")
        XCTAssertFalse(SemVer.isNewer(current: "1.1.0", latest: "1.0.9"), "本地更新 → 不提示")
        XCTAssertFalse(SemVer.isNewer(current: "bad", latest: "1.0.1"), "本地版本非法 → false（保守）")
        XCTAssertFalse(SemVer.isNewer(current: "1.0.0", latest: "bad"), "远端版本非法 → false")
        XCTAssertTrue(SemVer.isNewer(current: "0.9.9", latest: "v1.0.0"), "远端带 v 也能比")
    }

    // MARK: - 3) AppcastFeed 解析

    func testFeedParsing() throws {
        let feed = try XCTUnwrap(AppcastFeed.parse(feedJSON()))
        XCTAssertEqual(feed.version, "1.0.1")
        XCTAssertEqual(feed.minOS, "14.0")
        XCTAssertEqual(feed.zipURL.absoluteString, "https://example.com/TestApp-1.0.1.zip")
        XCTAssertEqual(feed.sha256, testSha)
        XCTAssertEqual(feed.notes, "修复问题")

        let minimal = AppcastFeed.parse(feedJSON(minOS: nil, notes: nil))
        XCTAssertNotNil(minimal, "缺 minOS / notes 也能解析")
        XCTAssertNil(minimal?.minOS)
        XCTAssertEqual(minimal?.notes, "", "缺 notes → 空串")

        XCTAssertEqual(AppcastFeed.parse(feedJSON(notes: "  hi  "))?.notes, "hi", "notes 首尾空白 trim")

        let upperSha = String(repeating: "A1", count: 32)
        XCTAssertEqual(AppcastFeed.parse(feedJSON(sha: " \(upperSha) "))?.sha256, testSha, "SHA 大写/空白归一为小写")
    }

    func testFeedParsingRejectsInvalidInput() {
        XCTAssertNil(AppcastFeed.parse(Data("not json".utf8)), "非 JSON → nil")
        XCTAssertNil(AppcastFeed.parse(Data()), "空数据 → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(version: "abc")), "版本号非法 → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(version: "")), "版本号空 → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(zipURL: "ftp://example.com/a.zip")), "非 http(s) → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(zipURL: "file:///tmp/a.zip")), "file:// → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(zipURL: "not a url")), "非法 URL → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(zipURL: "https:///a.zip")), "缺 host → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(sha: "abc")), "SHA 太短 → nil")
        XCTAssertNil(AppcastFeed.parse(feedJSON(sha: String(repeating: "z", count: 64))), "SHA 非 hex → nil")
        let missingSha = Data(#"{"version":"1.0.1","zipURL":"https://example.com/a.zip"}"#.utf8)
        XCTAssertNil(AppcastFeed.parse(missingSha), "缺 sha256 → nil")
        let missingURL = Data(#"{"version":"1.0.1","sha256":"\#(testSha)"}"#.utf8)
        XCTAssertNil(AppcastFeed.parse(missingURL), "缺 zipURL → nil")
        XCTAssertNotNil(AppcastFeed.parse(feedJSON(zipURL: "http://example.com/a.zip")), "http 也允许（本地调试）")
    }

    // MARK: - 下载策略 / 元数据上限

    func testDownloadPolicy() {
        XCTAssertTrue(UpdateDownloadPolicy.isAllowedDownloadURL(URL(string: "https://example.com/a.zip")!, allowInsecureHTTP: false),
                      "生产下载路径允许 https")
        XCTAssertFalse(UpdateDownloadPolicy.isAllowedDownloadURL(URL(string: "http://example.com/a.zip")!, allowInsecureHTTP: false),
                       "生产下载路径拒绝 http")
        XCTAssertTrue(UpdateDownloadPolicy.isAllowedDownloadURL(URL(string: "http://127.0.0.1:8000/a.zip")!, allowInsecureHTTP: true),
                      "调试覆盖允许 http")
        XCTAssertFalse(UpdateDownloadPolicy.isAllowedDownloadURL(URL(string: "ftp://example.com/a.zip")!, allowInsecureHTTP: true),
                       "任何模式都拒绝非 http(s)")

        let downloadCap = UpdateDownloadPolicy.maxDownloadBytes
        XCTAssertFalse(UpdateDownloadPolicy.shouldAbortDownload(totalBytesExpected: downloadCap, totalBytesWritten: downloadCap, maxBytes: downloadCap),
                       "正好等于体积上限不中止")
        XCTAssertTrue(UpdateDownloadPolicy.shouldAbortDownload(totalBytesExpected: downloadCap + 1, totalBytesWritten: 0, maxBytes: downloadCap),
                      "Content-Length 超过上限 → 中止")
        XCTAssertTrue(UpdateDownloadPolicy.shouldAbortDownload(totalBytesExpected: -1, totalBytesWritten: downloadCap + 1, maxBytes: downloadCap),
                      "总长度未知但累计字节超过上限 → 中止")
        XCTAssertFalse(UpdateDownloadPolicy.shouldAbortDownload(totalBytesExpected: -1, totalBytesWritten: 100, maxBytes: downloadCap),
                       "总长度未知且未超限 → 继续下载")
        XCTAssertFalse(UpdateDownloadPolicy.shouldAbortDownload(totalBytesExpected: 0, totalBytesWritten: 0, maxBytes: 0),
                       "上限 <= 0 视为不限制")
        XCTAssertFalse(AppUpdaterError.insecureURL.errorDescription?.isEmpty ?? true, "非 HTTPS 错误有描述")
        XCTAssertFalse(AppUpdaterError.downloadTooLarge.errorDescription?.isEmpty ?? true, "超过体积上限错误有描述")
    }

    func testMetadataResponseLimits() {
        let metaCap = UpdateDownloadPolicy.maxMetadataResponseBytes
        XCTAssertGreaterThanOrEqual(metaCap, 1 * 1024 * 1024)
        XCTAssertLessThanOrEqual(metaCap, 5 * 1024 * 1024)
        XCTAssertTrue(UpdateDownloadPolicy.isMetadataResponseSizeAllowed(expectedContentLength: Int64(metaCap)),
                      "Content-Length 正好等于上限 → 允许")
        XCTAssertFalse(UpdateDownloadPolicy.isMetadataResponseSizeAllowed(expectedContentLength: Int64(metaCap) + 1),
                       "Content-Length 超过上限 → 拒绝")
        XCTAssertTrue(UpdateDownloadPolicy.isMetadataResponseSizeAllowed(expectedContentLength: -1),
                      "Content-Length 未知（-1）→ 先放行，靠累计限制兜底")
        XCTAssertTrue(UpdateDownloadPolicy.wouldExceedMetadataLimit(currentBytes: metaCap, addingBytes: 1),
                      "累计字节超过上限 → 拒绝")
        XCTAssertFalse(UpdateDownloadPolicy.wouldExceedMetadataLimit(currentBytes: metaCap - 1, addingBytes: 1),
                       "累计字节正好等于上限 → 允许")
        XCTAssertTrue(UpdateDownloadPolicy.wouldExceedMetadataLimit(currentBytes: 0, addingBytes: metaCap + 1),
                      "单次响应就超过上限 → 拒绝")
        XCTAssertTrue(UpdateDownloadPolicy.wouldExceedMetadataLimit(currentBytes: 0, addingBytes: -1),
                      "负字节数按异常拒绝（保守）")
        XCTAssertFalse(AppUpdaterError.responseTooLarge.errorDescription?.isEmpty ?? true, "元数据响应过大错误有描述")
    }

    // MARK: - 代码签名策略 / 压缩包上限

    func testCodeSignaturePolicy() {
        XCTAssertEqual(UpdateCodeSignaturePolicy.teamPolicy(currentTeamIdentifier: "47P7D42GZW", allowAdHocCurrentApp: false),
                       .requireTeam("47P7D42GZW"), "有 Team → 要求同 Team requirement")
        XCTAssertEqual(UpdateCodeSignaturePolicy.teamPolicy(currentTeamIdentifier: nil, allowAdHocCurrentApp: false),
                       .rejectMissingTeam, "发布下当前 App 无 Team → 拒绝（fail-closed）")
        XCTAssertEqual(UpdateCodeSignaturePolicy.teamPolicy(currentTeamIdentifier: "  ", allowAdHocCurrentApp: false),
                       .rejectMissingTeam, "空白 Team ID 视同无 Team → 拒绝")
        XCTAssertEqual(UpdateCodeSignaturePolicy.teamPolicy(currentTeamIdentifier: nil, allowAdHocCurrentApp: true),
                       .allowAdHoc, "调试下当前 App 无 Team → 允许 ad-hoc（仍需签名有效）")
        let expectedReq = "identifier \"io.example.demo\" and anchor apple generic and certificate leaf[subject.OU] = \"47P7D42GZW\""
        XCTAssertEqual(UpdateCodeSignaturePolicy.requirement(bundleIdentifier: "io.example.demo", teamIdentifier: "47P7D42GZW"),
                       expectedReq, "requirement 字符串包含 identifier + apple generic + OU=Team")
        XCTAssertNil(UpdateCodeSignaturePolicy.requirement(bundleIdentifier: "", teamIdentifier: "47P7D42GZW"),
                     "空 bundle id → 不构造 requirement")
        XCTAssertNil(UpdateCodeSignaturePolicy.requirement(bundleIdentifier: "io.test.demo", teamIdentifier: ""),
                     "空 Team → 不构造 requirement")
        XCTAssertNil(UpdateCodeSignaturePolicy.requirement(bundleIdentifier: "io.test.demo\" or anchor apple generic",
                                                           teamIdentifier: "47P7D42GZW"),
                     "bundle id 含引号 / 空格（注入）→ 拒绝")
        XCTAssertNil(UpdateCodeSignaturePolicy.requirement(bundleIdentifier: "io.test.demo", teamIdentifier: "47P7\""),
                     "Team ID 含非法字符 → 拒绝")
    }

    func testArchivePolicyAndDirectoryStats() {
        XCTAssertTrue(UpdateArchivePolicy.isListingSizeAllowed(UpdateArchivePolicy.maxListingBytes),
                      "清单字节正好等于上限 → 允许")
        XCTAssertFalse(UpdateArchivePolicy.isListingSizeAllowed(UpdateArchivePolicy.maxListingBytes + 1),
                       "清单字节超过上限 → 拒绝")
        XCTAssertFalse(UpdateArchivePolicy.isListingSizeAllowed(0), "空清单 → 拒绝")
        XCTAssertTrue(UpdateArchivePolicy.isEntryCountAllowed(UpdateArchivePolicy.maxEntryCount),
                      "条目数正好等于上限 → 允许")
        XCTAssertFalse(UpdateArchivePolicy.isEntryCountAllowed(UpdateArchivePolicy.maxEntryCount + 1),
                       "条目数超过上限 → 拒绝")
        XCTAssertFalse(UpdateArchivePolicy.isEntryCountAllowed(0), "0 条目 → 拒绝")
        XCTAssertTrue(UpdateArchivePolicy.isExtractedContentAllowed(totalBytes: UpdateArchivePolicy.maxExtractedBytes,
                                                                    fileCount: UpdateArchivePolicy.maxExtractedFileCount),
                      "解压后大小/文件数正好等于上限 → 允许")
        XCTAssertFalse(UpdateArchivePolicy.isExtractedContentAllowed(totalBytes: UpdateArchivePolicy.maxExtractedBytes + 1, fileCount: 1),
                       "解压后总大小超过上限 → 拒绝")
        XCTAssertFalse(UpdateArchivePolicy.isExtractedContentAllowed(totalBytes: 1, fileCount: UpdateArchivePolicy.maxExtractedFileCount + 1),
                       "解压后文件数超过上限 → 拒绝")
        XCTAssertFalse(UpdateArchivePolicy.isExtractedContentAllowed(totalBytes: -1, fileCount: 0),
                       "负数总大小按异常拒绝")
        XCTAssertGreaterThanOrEqual(UpdateArchivePolicy.maxExtractedBytes, 15 * 1024 * 1024)

        let fm = FileManager.default
        let root = makeTempDir("stats")
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try? fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try? Data(repeating: 1, count: 1000).write(to: root.appendingPathComponent("a.bin"))
        try? Data(repeating: 2, count: 2345).write(to: nested.appendingPathComponent("b.bin"))
        let stats = UpdateInstaller.directoryContentStats(at: root, fileManager: fm)
        XCTAssertEqual(stats?.totalBytes, 3345, "目录统计：累加嵌套文件大小")
        XCTAssertEqual(stats?.fileCount, 2, "目录统计：统计嵌套文件数")
        XCTAssertNil(UpdateInstaller.directoryContentStats(at: root.appendingPathComponent("missing"), fileManager: fm),
                     "目录不存在 / 无法枚举 → nil（fail-closed）")
        try? fm.removeItem(at: root)
    }

    // MARK: - 错误描述

    func testErrorDescriptionsNonEmpty() {
        for error in [AppUpdaterError.checksumMismatch, .unzipFailed, .bundleMismatch, .signatureInvalid,
                      .sourceConflict, .insecureURL, .downloadTooLarge, .responseTooLarge] {
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true, "\(error) 有默认描述")
            XCTAssertEqual(error.errorDescription, error.localizedDescription(using: UpdaterStrings()))
        }
        XCTAssertFalse(UpdateInstallError.bundleIDMismatch.errorDescription?.isEmpty ?? true)
        XCTAssertFalse(UpdateInstallError.stagingFailed.errorDescription?.isEmpty ?? true)
        XCTAssertFalse(UpdateInstallError.cannotReplace.errorDescription?.isEmpty ?? true)
        let rollback = UpdateInstallError.rollbackFailed(backupURL: URL(fileURLWithPath: "/tmp/backup-x"))
        XCTAssertTrue(rollback.localizedDescription(using: UpdaterStrings()).contains("/tmp/backup-x"),
                      "回滚失败描述里含备份路径")

        let english = UpdaterStrings.english
        XCTAssertEqual(AppUpdaterError.checksumMismatch.localizedDescription(using: english),
                       "The update package failed verification (SHA-256 mismatch).")
        XCTAssertTrue(UpdaterStrings.english.format(UpdaterStrings.english.needsSystemMessage, ["15.0", "14.0"]).contains("15.0"))
        XCTAssertEqual(UpdaterStrings.format("a %@ b %@ c", ["X", "Y"]), "a X b Y c")
        XCTAssertEqual(UpdaterStrings.format("a %@ b", []), "a %@ b", "缺参数保留占位符")
        XCTAssertEqual(UpdaterStrings.format("no placeholder", ["X"]), "no placeholder")
    }

    // MARK: - 3.5) 跨版本更新说明

    func testNotesSince() throws {
        let historyJSON = "[{\"version\":\"1.0.21\",\"notes\":\"### 修复\\n- 新东西\"},"
            + "{\"version\":\"1.0.20\",\"notes\":\"- 内存优化\"},"
            + "{\"version\":\"1.0.19\",\"notes\":\"- 预览变清\"},"
            + "{\"version\":\"1.0.18\",\"notes\":\"- OCR 隔离\"},"
            + "{\"version\":\"1.0.17\",\"notes\":\"- 旧版本\"}]"
        let historyFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.21", notes: "简短说明", history: historyJSON)))
        XCTAssertEqual(historyFeed.history.count, 5)

        let cross = historyFeed.notesSince(currentVersion: "1.0.18")
        XCTAssertEqual(cross.map(\.version), ["1.0.21", "1.0.20", "1.0.19"], "跨 3 个版本：按新→旧列出全部")
        XCTAssertEqual(cross.first?.notes.contains("新东西"), true, "目标版本用 history 里的详细说明")
        XCTAssertEqual(historyFeed.notesSince(currentVersion: "1.0.20").map(\.version), ["1.0.21"], "相邻版本只列目标版")
        XCTAssertEqual(historyFeed.notesSince(currentVersion: "0.9.0").map(\.version),
                       ["1.0.21", "1.0.20", "1.0.19", "1.0.18", "1.0.17"], "老版本升级 → 列出全部历史版本")
        XCTAssertEqual(historyFeed.notesSince(currentVersion: "abc").map(\.version), ["1.0.21"], "当前版本解析不了 → 只给目标版")

        let feed = try XCTUnwrap(AppcastFeed.parse(feedJSON()))
        let legacy = feed.notesSince(currentVersion: "1.0.0")
        XCTAssertEqual(legacy.map(\.version), ["1.0.1"], "老 appcast 只能给最新版说明")
        XCTAssertEqual(legacy.first?.notes, "修复问题")

        let partialHistory = "[{\"version\":\"1.0.20\",\"notes\":\"- 中间版本\"}]"
        let partial = AppcastFeed.parse(feedJSON(version: "1.0.21", notes: "摘要", history: partialHistory))
        let partialEntries = partial?.notesSince(currentVersion: "1.0.18") ?? []
        XCTAssertEqual(partialEntries.map(\.version), ["1.0.21", "1.0.20"], "缺目标版 → notes 补最前")
        XCTAssertEqual(partialEntries.first?.notes, "摘要")

        let badHistory = "[{\"version\":\"abc\",\"notes\":\"坏版本\"},{\"version\":\"1.0.20\",\"notes\":\"\"},{\"version\":\"1.0.19\",\"notes\":\"- ok\"}]"
        XCTAssertEqual(AppcastFeed.parse(feedJSON(version: "1.0.20", history: badHistory))?.history.map(\.version), ["1.0.19"],
                       "history 非法/空正文条目被忽略")
    }

    // MARK: - 4) minOS 兼容判断

    func testMinOSCompatibility() throws {
        let feed = try XCTUnwrap(AppcastFeed.parse(feedJSON()))
        XCTAssertTrue(feed.isCompatible(withSystemVersion: "14.5.0"))
        XCTAssertTrue(feed.isCompatible(withSystemVersion: "14.0.0"))
        XCTAssertFalse(feed.isCompatible(withSystemVersion: "13.6.0"))
        XCTAssertTrue(feed.isCompatible(withSystemVersion: "15.0"))
        XCTAssertTrue(feed.isCompatible(withSystemVersion: "bad"), "系统版本解析失败 → 不挡（true）")
        let url = URL(string: "https://example.com/a.zip")!
        XCTAssertTrue(AppcastFeed(version: "1.0.1", minOS: nil, zipURL: url, sha256: testSha, notes: "")
            .isCompatible(withSystemVersion: "12.0"), "没写 minOS → 不限制")
        XCTAssertTrue(AppcastFeed(version: "1.0.1", minOS: "abc", zipURL: url, sha256: testSha, notes: "")
            .isCompatible(withSystemVersion: "12.0"), "minOS 非法 → 不限制")
        XCTAssertTrue(feed.isCompatible(withSystemVersion: "14.0"), "两段版本号也能比")
    }

    // MARK: - 3.6) 多源 / Gitee / 合并 / 签名

    func testGiteeReleaseLookup() {
        let giteeJSON = Data("""
        {
          "id": 1,
          "tag_name": "v1.0.49",
          "assets": [
            {"name": "TestApp-1.0.49.zip", "browser_download_url": "https://gitee.com/example/mirror/releases/download/v1.0.49/TestApp-1.0.49.zip"},
            {"name": "appcast.json", "browser_download_url": "https://gitee.com/example/mirror/releases/download/v1.0.49/appcast.json"}
          ]
        }
        """.utf8)
        XCTAssertEqual(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: giteeJSON)?.absoluteString,
                       "https://gitee.com/example/mirror/releases/download/v1.0.49/appcast.json",
                       "Gitee latest Release 里找到 appcast.json 资产")
        XCTAssertNil(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: Data(#"{"assets":[]}"#.utf8)))
        XCTAssertNil(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: Data(#"{"assets":[{"name":"appcast.json","browser_download_url":"ftp://x/appcast.json"}]}"#.utf8)))
        XCTAssertNil(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: Data("not json".utf8)))

        XCTAssertTrue(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://gitee.com/x/appcast.json")!))
        XCTAssertFalse(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "http://gitee.com/x/appcast.json")!), "http → 拒绝")
        XCTAssertFalse(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://evil.example/appcast.json")!), "非白名单主机 → 拒绝")
        XCTAssertFalse(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://gitee.com.evil.example/appcast.json")!), "伪造前缀后缀 → 拒绝")
        XCTAssertFalse(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://evilgitee.com/appcast.json")!), "后缀伪装 → 拒绝")
        XCTAssertFalse(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://user@gitee.com/x/appcast.json")!), "带 userinfo → 拒绝")
        let httpAssetJSON = Data(#"{"assets":[{"name":"appcast.json","browser_download_url":"http://gitee.com/x/appcast.json"}]}"#.utf8)
        XCTAssertNil(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: httpAssetJSON))
        let evilHostJSON = Data(#"{"assets":[{"name":"appcast.json","browser_download_url":"https://evil.example/appcast.json"}]}"#.utf8)
        XCTAssertNil(GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: evilHostJSON))
        // 白名单可配置（宿主自建 Gitee 域名等）
        XCTAssertTrue(GiteeReleaseLookup.isAllowedAppcastURL(URL(string: "https://mirror.example/x/appcast.json")!,
                                                             allowedHosts: ["mirror.example"]))
    }

    func testSourceFactories() {
        let gh = UpdateCheckSource.github(owner: "example", repo: "TestApp")
        XCTAssertEqual(gh.kind, .appcast(URL(string: "https://github.com/example/TestApp/releases/latest/download/appcast.json")!))
        XCTAssertEqual(gh.releasesPageURL.absoluteString, "https://github.com/example/TestApp/releases/latest")
        XCTAssertEqual(gh.kind == .appcast(URL(string: "https://evil.example/appcast.json")!), false)

        let gitee = UpdateCheckSource.gitee(owner: "example", repo: "mirror")
        XCTAssertEqual(gitee.kind, .giteeLatestRelease(apiURL: URL(string: "https://gitee.com/api/v5/repos/example/mirror/releases/latest")!))
        XCTAssertEqual(gitee.releasesPageURL.absoluteString, "https://gitee.com/example/mirror/releases/latest")
        if case .appcast = gitee.kind { XCTFail("gitee 源不该是直接 appcast") }
        let customAPI = UpdateCheckSource.gitee(owner: "o", repo: "r", apiBase: "https://gitee.example/api/v5")
        XCTAssertEqual(customAPI.kind, .giteeLatestRelease(apiURL: URL(string: "https://gitee.example/api/v5/repos/o/r/releases/latest")!))
    }

    func testMirrorsAndDownloadURLs() throws {
        let mirrorFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(zipMirrors: [
            " https://gitee.com/example/mirror/releases/download/v1.0.1/TestApp-1.0.1.zip ",
            "ftp://bad/x.zip",
            "file:///tmp/x.zip",
            "https://gitee.com/example/mirror/releases/download/v1.0.1/TestApp-1.0.1.zip"
        ])))
        XCTAssertEqual(mirrorFeed.zipMirrors.map(\.absoluteString),
                       ["https://gitee.com/example/mirror/releases/download/v1.0.1/TestApp-1.0.1.zip"],
                       "zipMirrors 过滤非法地址并去重")
        XCTAssertEqual(mirrorFeed.downloadURLs.map(\.absoluteString), [
            "https://example.com/TestApp-1.0.1.zip",
            "https://gitee.com/example/mirror/releases/download/v1.0.1/TestApp-1.0.1.zip"
        ], "下载候选 = 主地址 + 镜像（去重保序）")
    }

    func testFeedSelection() throws {
        let newGitHub = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                 zipMirrors: ["https://gitee.com/x-1.0.50.zip"])))
        let oldGitee = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.49", zipURL: "https://gitee.com/x-1.0.49.zip")))
        XCTAssertEqual(UpdateFeedSelection.select(from: [oldGitee, newGitHub])?.version, "1.0.50", "双源返回不同版本 → 取最高版本")
        XCTAssertEqual(UpdateFeedSelection.select(from: [oldGitee])?.version, "1.0.49", "只有 Gitee 源成功 → 用 Gitee 的")
        XCTAssertNil(UpdateFeedSelection.select(from: []), "没有可用源 → nil")

        let sameVersionGitee = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip")))
        let mergedSame = UpdateFeedSelection.select(from: [newGitHub, sameVersionGitee])
        XCTAssertNotNil(mergedSame, "同版本同 sha256 → 可合并")
        XCTAssertEqual(mergedSame?.downloadURLs.map(\.absoluteString), [
            "https://github.com/x-1.0.50.zip",
            "https://gitee.com/x-1.0.50.zip"
        ], "同版本合并下载地址（去重保序）")

        let conflictFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip",
                                                                    sha: String(repeating: "b2", count: 32))))
        XCTAssertNil(UpdateFeedSelection.select(from: [newGitHub, conflictFeed]), "同版本但 sha256 不一致 → 整次拒绝（nil）")
        let conflictMinOS = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip", minOS: "15.0")))
        XCTAssertNil(UpdateFeedSelection.select(from: [newGitHub, conflictMinOS]), "同版本但 minOS 不一致 → 整次拒绝（nil）")
    }

    func testLateSourceDecisions() throws {
        let lateBase = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip")))
        let lateHigher = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.51", zipURL: "https://gitee.com/x-1.0.51.zip")))
        let lateLower = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.49", zipURL: "https://gitee.com/x-1.0.49.zip")))
        XCTAssertEqual(UpdateFeedSelection.decideLate(adopted: lateBase, late: lateHigher), .upgrade(lateHigher), "迟到源版本更高 → 补提示")
        XCTAssertEqual(UpdateFeedSelection.decideLate(adopted: lateBase, late: lateLower), .ignore, "迟到源版本更低 → 忽略")

        let lateSameNoMirror = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip")))
        XCTAssertEqual(UpdateFeedSelection.decideLate(adopted: lateBase, late: lateSameNoMirror), .ignore, "同版本且没有新下载镜像 → 忽略")
        let lateSameWithMirror = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip")))
        if case .merge(let merged) = UpdateFeedSelection.decideLate(adopted: lateBase, late: lateSameWithMirror) {
            XCTAssertEqual(merged.downloadURLs.map(\.absoluteString),
                           ["https://github.com/x-1.0.50.zip", "https://gitee.com/x-1.0.50.zip"],
                           "同版本迟到源带新镜像 → 合并下载地址")
        } else {
            XCTFail("同版本迟到源带新镜像 → 应合并")
        }
        let lateConflictSha = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip",
                                                                       sha: String(repeating: "b2", count: 32))))
        XCTAssertEqual(UpdateFeedSelection.decideLate(adopted: lateBase, late: lateConflictSha), .conflict, "同版本 sha256 不一致 → 冲突")
        let lateConflictMinOS = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://gitee.com/x-1.0.50.zip", minOS: "15.0")))
        XCTAssertEqual(UpdateFeedSelection.decideLate(adopted: lateBase, late: lateConflictMinOS), .conflict, "同版本 minOS 不一致 → 冲突")
    }

    // MARK: - 签名（随机密钥）

    func testSignatureVerificationAndTampering() throws {
        let historyJSON = "[{\"version\":\"1.0.50\",\"notes\":\"- 历史\"}]"
        let signingKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = signingKey.publicKey.rawRepresentation.base64EncodedString()
        let tag = "TestApp-appcast-v1"
        let verifier = AppcastVerifier(publicKeyBase64: publicKeyBase64, signingTag: tag)

        let unsignedFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                     notes: "修复问题", history: historyJSON,
                                                                     zipMirrors: ["https://gitee.com/x-1.0.50.zip"])))
        let signatureBase64 = try signingKey.signature(for: unsignedFeed.signingPayload(signingTag: tag)).base64EncodedString()

        func signed(_ data: Data) -> AppcastFeed? { AppcastFeed.parse(data) }

        let signedFeed = try XCTUnwrap(signed(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                       notes: "修复问题", history: historyJSON,
                                                       zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertTrue(verifier.verify(signedFeed), "正确 Ed25519 签名验签通过")
        XCTAssertTrue(AppcastVerifier.verify(feed: signedFeed, publicKeyBase64: publicKeyBase64, signingTag: tag))
        let wrongTagVerifier = AppcastVerifier(publicKeyBase64: publicKeyBase64, signingTag: "OtherApp-appcast-v1")
        XCTAssertFalse(wrongTagVerifier.verify(signedFeed), "签名域标签不一致 → 验签失败")
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertFalse(AppcastVerifier.verify(feed: signedFeed, publicKeyBase64: otherKey, signingTag: tag), "换一把公钥验签失败")
        XCTAssertFalse(verifier.verify(unsignedFeed), "缺 signature → 验签失败")

        let tamperedNotes = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                     notes: "被篡改的说明", history: historyJSON,
                                                                     zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertFalse(verifier.verify(tamperedNotes), "篡改 notes → 验签失败")
        let tamperedMirror = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                      notes: "修复问题", history: historyJSON,
                                                                      zipMirrors: ["https://evil.example/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertFalse(verifier.verify(tamperedMirror), "篡改 zipMirrors → 验签失败")
        let tamperedSha = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                   sha: String(repeating: "c3", count: 32), notes: "修复问题", history: historyJSON,
                                                                   zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertFalse(verifier.verify(tamperedSha), "篡改 sha256 → 验签失败")
        let tamperedHistory = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                       notes: "修复问题",
                                                                       history: "[{\"version\":\"1.0.50\",\"notes\":\"篡改历史\"}]",
                                                                       zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertFalse(verifier.verify(tamperedHistory), "篡改 history → 验签失败")
        let tamperedMinOS = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                     minOS: "15.0", notes: "修复问题", history: historyJSON,
                                                                     zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: signatureBase64)))
        XCTAssertFalse(verifier.verify(tamperedMinOS), "篡改 minOS → 验签失败")
        let badSignatureFeed = try XCTUnwrap(AppcastFeed.parse(feedJSON(version: "1.0.50", zipURL: "https://github.com/x-1.0.50.zip",
                                                                       notes: "修复问题", history: historyJSON,
                                                                       zipMirrors: ["https://gitee.com/x-1.0.50.zip"], signature: "not-base64!!")))
        XCTAssertFalse(verifier.verify(badSignatureFeed), "signature 不是合法 base64 → 验签失败")
        XCTAssertFalse(AppcastVerifier.verify(feed: signedFeed, publicKeyBase64: "not-base64", signingTag: tag), "公钥非法 → 验签失败")
        XCTAssertFalse(AppcastVerifier.verify(feed: signedFeed, publicKeyBase64: Data(repeating: 1, count: 31).base64EncodedString(), signingTag: tag),
                       "公钥长度非法 → 验签失败")
        // 空 minOS 与 nil minOS 参与签名时等价（都按空串）
        XCTAssertEqual(AppcastFeed.signingPayload(signingTag: tag, version: "1", minOS: nil, zipURL: URL(string: "https://x/a.zip")!,
                                                  sha256: testSha, notes: "", zipMirrors: [], history: []),
                       AppcastFeed.signingPayload(signingTag: tag, version: "1", minOS: "", zipURL: URL(string: "https://x/a.zip")!,
                                                  sha256: testSha, notes: "", zipMirrors: [], history: []))
    }
}
