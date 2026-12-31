// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Flows/UpdateController.swift 中
// 与界面无关的检查 / 下载 / 校验 / 解压 / 安装流程，抽取为 AppUpdater 的 async 入口 UpdateSession。
import Foundation
import CryptoKit
import Security

// MARK: - 可注入的工具协议

/// 解压工具（列 zip 条目 + 解压到目录）。默认用系统 `/usr/bin/unzip -Z1` 与 `/usr/bin/ditto -x -k`。
public protocol ArchiveTooling: Sendable {
    /// 返回 `unzip -Z1` 的原始输出（条目一行一个）；输出被截断 / 退出码非 0 → 抛 `AppUpdaterError.unzipFailed`
    func listZipEntries(zipURL: URL, maxOutputBytes: Int) async throws -> Data
    /// 解压 zip 到指定目录；失败 → 抛 `AppUpdaterError.unzipFailed`
    func extractZip(zipURL: URL, to directory: URL) async throws
}

/// 系统自带工具实现（`/usr/bin/unzip`、`/usr/bin/ditto`）。
public struct SystemArchiveTooling: ArchiveTooling {
    public init() {}

    public func listZipEntries(zipURL: URL, maxOutputBytes: Int) async throws -> Data {
        let process = CancelableProcess(executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                                        arguments: ["-Z1", zipURL.path],
                                        capturesStandardOutput: true,
                                        maxOutputBytes: maxOutputBytes)
        let status = try await process.run()
        guard !process.standardOutputTruncated, status == 0 else {
            throw AppUpdaterError.unzipFailed
        }
        return process.standardOutputData
    }

    public func extractZip(zipURL: URL, to directory: URL) async throws {
        let process = CancelableProcess(executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                                        arguments: ["-x", "-k", zipURL.path, directory.path])
        let status = try await process.run()
        guard status == 0 else { throw AppUpdaterError.unzipFailed }
    }
}

/// 代码签名信息（Security 框架读出）
public struct CodeSigningInfo: Equatable, Sendable {
    public let identifier: String?
    public let teamIdentifier: String?

    public init(identifier: String?, teamIdentifier: String?) {
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
    }
}

/// 静态代码签名校验（可注入便于单测）。默认实现见 `SecurityCodeSignatureValidator`。
public protocol CodeSignatureValidating: Sendable {
    /// 读取 bundle 的签名信息；未签名 / 读不到 → nil
    func signingInfo(ofAppAt url: URL) -> CodeSigningInfo?
    /// 静态校验：签名有效 + 嵌套代码 + 全架构 + 严格校验；`requirementText` 非 nil 时还必须满足该 requirement。
    func isSignatureValid(ofAppAt url: URL, requirementText: String?) -> Bool
}

/// 系统 Security 框架实现（`SecStaticCode*`）。
public struct SecurityCodeSignatureValidator: CodeSignatureValidating {
    public init() {}

    /// 静态代码签名校验 flags：全架构 + 嵌套代码 + 严格校验（常量值已对照 SDK SecStaticCode.h）
    private static let staticCodeValidationFlags = SecCSFlags(
        rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)

    public func signingInfo(ofAppAt url: URL) -> CodeSigningInfo? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return CodeSigningInfo(identifier: dict[kSecCodeInfoIdentifier as String] as? String,
                               teamIdentifier: dict[kSecCodeInfoTeamIdentifier as String] as? String)
    }

    public func isSignatureValid(ofAppAt url: URL, requirementText: String?) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        if let requirementText {
            let status = SecRequirementCreateWithString(requirementText as CFString, SecCSFlags(rawValue: 0), &requirement)
            guard status == errSecSuccess, requirement != nil else { return false }
        }
        return SecStaticCodeCheckValidity(code, Self.staticCodeValidationFlags, requirement) == errSecSuccess
    }
}

// MARK: - UpdateSession

/// 更新流程的无界面 async 入口：拉 appcast（多源竞速 + 验签）→ 下载（多镜像并发 + SHA-256）→
/// 解压校验（清单安全 / 体积上限 / bundle id / 代码签名 / 清 quarantine）→ 安装 / 回滚。
///
/// 所有外部依赖（网络、解压、代码签名校验、文件系统、替换前的守护处理）都可注入，便于单测与本地 stub。
public final class UpdateSession: @unchecked Sendable {
    public let configuration: AppUpdaterConfiguration
    public let installer: UpdateInstaller
    public let network: UpdateHTTPClient
    public let archive: ArchiveTooling
    public let signatures: CodeSignatureValidating
    public let fileManager: FileManager
    public let log: UpdaterLog
    /// 替换前停守护 / 失败后恢复（默认按 `configuration` 走 AppWatchdog 的 `WatchdogMaintenance`）
    public let watchdog: WatchdogReplacementHandling

    /// 当前运行 App 的 Team ID：构造时缓存一次。
    /// 安装阶段旧 App 被移到备份后 `runningAppURL` 路径已经不存在，不能再现读（会得到 nil → fail-closed 误拒）。
    private let cachedRunningTeamIdentifier: String?

    public init(configuration: AppUpdaterConfiguration,
                network: UpdateHTTPClient = URLSessionUpdateHTTPClient(),
                archive: ArchiveTooling = SystemArchiveTooling(),
                signatures: CodeSignatureValidating = SecurityCodeSignatureValidator(),
                fileManager: FileManager = .default,
                watchdog: WatchdogReplacementHandling? = nil) {
        self.configuration = configuration
        self.installer = UpdateInstaller(paths: configuration.paths)
        self.network = network
        self.archive = archive
        self.signatures = signatures
        self.fileManager = fileManager
        self.log = UpdaterLog(configuration: configuration)
        self.watchdog = watchdog ?? AppWatchdogReplacementHandler(
            isEnabled: configuration.preparesWatchdogForReplacement,
            restore: configuration.restoreWatchdogAfterFailedReplacement
        )
        if let explicit = configuration.expectedTeamIdentifier, !explicit.isEmpty {
            self.cachedRunningTeamIdentifier = explicit
        } else {
            self.cachedRunningTeamIdentifier = signatures.signingInfo(ofAppAt: configuration.runningAppURL)?.teamIdentifier
        }
    }

    /// 当前运行 App 的 Team ID（可能为 nil：本地 ad-hoc 调试 / 读不到）
    public var runningTeamIdentifier: String? { cachedRunningTeamIdentifier }

    // MARK: - 版本 / 偏好 / 检查间隔

    public var currentVersion: String { configuration.currentVersionProvider() }
    public var systemVersion: String { configuration.systemVersionProvider() }

    public func loadPreferences() -> UpdatePreferences {
        UpdatePreferencesStore.load(defaults: configuration.defaults, key: configuration.preferencesKey)
    }

    public func savePreferences(_ preferences: UpdatePreferences) {
        UpdatePreferencesStore.save(preferences, defaults: configuration.defaults, key: configuration.preferencesKey)
    }

    /// 记录「跳过此版本」（只跳过这一个版本；更高版本照常提醒）
    public func recordSkip(version: String) {
        var updated = loadPreferences()
        updated.skippedVersion = SemVer(version)?.string ?? version
        savePreferences(updated)
    }

    /// 记录「不再提醒」（关掉自动检查；手动仍可用）
    public func recordDisableReminders() {
        var updated = loadPreferences()
        updated.autoRemindersDisabled = true
        savePreferences(updated)
    }

    /// 重新开启自动检查提醒（设置里开关打开）
    public func setAutoRemindersEnabled(_ enabled: Bool) {
        var updated = loadPreferences()
        updated.autoRemindersDisabled = !enabled
        savePreferences(updated)
    }

    public func lastCheckedAt() -> Date? {
        configuration.defaults.object(forKey: configuration.lastCheckedAtKey) as? Date
    }

    public func markChecked(at date: Date = Date()) {
        configuration.defaults.set(date, forKey: configuration.lastCheckedAtKey)
    }

    /// 距上次检查是否已超过自动检查间隔
    public func isAutoCheckDue(now: Date = Date()) -> Bool {
        guard let last = lastCheckedAt() else { return true }
        return now.timeIntervalSince(last) >= configuration.policy.autoCheckInterval
    }

    // MARK: - 更新源

    /// 调试覆盖地址：只认回环地址（本机临时起的假更新源）；非回环 / 非 http(s) → nil
    public static func loopbackURL(_ url: URL?) -> URL? {
        guard let url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" else { return nil }
        return url
    }

    private var verifier: AppcastVerifier {
        AppcastVerifier(publicKeyBase64: configuration.publicKeyBase64, signingTag: configuration.signingTag)
    }

    /// 发版脚本 / 测试向量可对照的 public 验签入口（用配置里的公钥与签名域标签）
    public func verifySignature(of feed: AppcastFeed) -> Bool {
        verifier.verify(feed)
    }

    /// 解析 appcast 并按需验签（失败抛 `AppUpdaterError.signatureInvalid` 或 `URLError.cannotParseResponse`）
    public func decodeFeed(_ data: Data, requireSignature: Bool = true) throws -> AppcastFeed {
        guard let feed = AppcastFeed.parse(data) else {
            throw URLError(.cannotParseResponse)
        }
        if requireSignature {
            guard verifier.verify(feed) else {
                log.error("appcast 签名校验失败（v\(feed.version)）")
                throw AppUpdaterError.signatureInvalid
            }
        }
        return feed
    }

    private func fetchData(_ url: URL) async throws -> Data {
        try await network.fetchData(url: url,
                                    timeout: configuration.policy.metadataRequestTimeout,
                                    resourceTimeout: configuration.policy.metadataResourceTimeout,
                                    maxBytes: configuration.policy.maxMetadataResponseBytes,
                                    userAgent: configuration.userAgent)
    }

    /// 拉取指定种类的单个源并验签
    public func fetchFeed(kind: UpdateCheckSourceKind, requireSignature: Bool = true) async throws -> AppcastFeed {
        switch kind {
        case .appcast(let url):
            let data = try await fetchData(url)
            return try decodeFeed(data, requireSignature: requireSignature)
        case .giteeLatestRelease(let apiURL):
            let releaseData = try await fetchData(apiURL)
            guard let appcastURL = GiteeReleaseLookup.appcastURL(fromLatestReleaseJSON: releaseData) else {
                throw URLError(.cannotParseResponse)
            }
            let data = try await fetchData(appcastURL)
            return try decodeFeed(data, requireSignature: requireSignature)
        }
    }

    /// 加载单个更新源（不抛错；失败带上 `AppUpdaterError`，非更新器错误为 nil）
    public func loadSource(_ source: UpdateCheckSource) async -> UpdateSourceOutcome {
        do {
            let feed = try await fetchFeed(kind: source.kind, requireSignature: true)
            log.info("更新源成功：\(source.releasesPageURL.absoluteString) → v\(feed.version)")
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: feed, failureError: nil)
        } catch let error as AppUpdaterError {
            log.info("更新源失败：\(source.releasesPageURL.absoluteString)（\(error)）")
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: error)
        } catch {
            log.info("更新源失败：\(source.releasesPageURL.absoluteString)（\(error.localizedDescription)）")
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: nil)
        }
    }

    /// 多源竞速拉 appcast：首个验签通过的 feed 立刻返回；迟到源走 `onLateOutcome`。
    /// 若配置了回环调试覆盖地址（`debugAppcastOverrideURL`）则只查它、不验签（本地调试用）。
    public func fetchFeed(using sources: [UpdateCheckSource]? = nil,
                          onLateOutcome: (@Sendable (UpdateSourceOutcome) -> Void)? = nil) async throws -> (feed: AppcastFeed, releasesPageURL: URL) {
        if let override = Self.loopbackURL(configuration.debugAppcastOverrideURL) {
            let feed = try await fetchFeed(kind: .appcast(override), requireSignature: false)
            return (feed, Self.loopbackURL(configuration.debugReleasesPageOverrideURL) ?? configuration.defaultReleasesPageURL)
        }
        let list = sources ?? configuration.sources
        let winner = await UpdateSourceRace.firstAvailable(
            sources: list,
            load: { [self] source in await self.loadSource(source) },
            onLateOutcome: { outcome in onLateOutcome?(outcome) }
        )
        guard let feed = winner.feed else {
            if let error = winner.failureError { throw error }
            throw URLError(.badServerResponse)
        }
        return (feed, winner.releasesPageURL)
    }

    // MARK: - 下载 + 校验

    private enum CandidateOutcome: Sendable {
        /// 下好了：候选地址 + 临时 zip 文件（还没校验）
        case downloaded(url: URL, file: URL)
        case failed
        case tooLarge
        case cancelled
    }

    /// 并发尝试所有下载地址（主地址 + 镜像）：下完一个校验一个，第一个 SHA-256 校验通过的胜出并取消其余；
    /// 返回校验通过的临时 zip 文件 URL（调用方负责删）。
    /// 生产路径只接受 HTTPS 下载地址（宿主显式 `allowInsecureHTTP` 的调试配置除外）。
    /// - `reporter`：聚合各候选的下载进度并推进阶段（校验 / 校验失败退回下载中）
    /// - 被取消（`Task.cancel`）→ 抛 `CancellationError`，已下好的临时文件一并删掉
    public func downloadAndVerify(_ feed: AppcastFeed,
                                  reporter: UpdateProgressReporter? = nil) async throws -> URL {
        let fm = fileManager
        let allowInsecureHTTP = configuration.allowInsecureHTTP
        let allURLs = feed.downloadURLs
        let candidates = allURLs.filter {
            UpdateDownloadPolicy.isAllowedDownloadURL($0, allowInsecureHTTP: allowInsecureHTTP)
        }
        if candidates.count != allURLs.count {
            let rejected = allURLs.filter { !candidates.contains($0) }
                .map(\.absoluteString).joined(separator: ", ")
            log.error("已拒绝非 HTTPS 的更新包下载地址：\(rejected)")
        }
        guard !candidates.isEmpty else { throw AppUpdaterError.insecureURL }

        let outcome = await withTaskGroup(of: CandidateOutcome.self) { group -> (winnerFile: URL?, winnerSource: URL?, checksumMismatch: Bool, tooLarge: Bool) in
            for url in candidates {
                group.addTask { [self] in await self.downloadCandidate(from: url, reporter: reporter) }
            }
            var winnerFile: URL?
            var winnerSource: URL?
            var sawChecksumMismatch = false
            var sawTooLarge = false
            while let item = await group.next() {
                if winnerFile != nil {
                    // 已决出胜者：其余候选下好的文件直接删掉（任务已取消）
                    if case .downloaded(_, let file) = item { try? fm.removeItem(at: file) }
                    continue
                }
                switch item {
                case .downloaded(let url, let file):
                    reporter?.enterVerifying()
                    let digest = await Self.sha256Hex(ofFile: file)
                    if digest == feed.sha256 {
                        winnerFile = file
                        winnerSource = url
                        group.cancelAll()
                    } else {
                        log.error("候选包校验失败：\(UpdateProgressText.sourceName(for: url))（\(url.absoluteString)）期望 \(feed.sha256)，实际 \(digest ?? "nil")")
                        try? fm.removeItem(at: file)
                        sawChecksumMismatch = true
                        // 还有别的候选在下：剔除这个候选，回到下载中继续等
                        reporter?.rejectCandidate(url: url)
                    }
                case .tooLarge:
                    sawTooLarge = true
                case .failed, .cancelled:
                    break
                }
            }
            return (winnerFile, winnerSource, sawChecksumMismatch, sawTooLarge)
        }
        if let winnerFile = outcome.winnerFile {
            if let source = outcome.winnerSource {
                log.info("更新包下载并校验通过：来自 \(UpdateProgressText.sourceName(for: source))（\(source.absoluteString)）")
            } else {
                log.info("更新包下载并校验通过")
            }
            return winnerFile
        }
        try Task.checkCancellation()
        if outcome.checksumMismatch { throw AppUpdaterError.checksumMismatch }
        if outcome.tooLarge { throw AppUpdaterError.downloadTooLarge }
        throw URLError(.badServerResponse)
    }

    /// 下载一个候选地址（不校验，校验由调用方在拿到文件后做）；进度报给 reporter
    private func downloadCandidate(from url: URL,
                                   reporter: UpdateProgressReporter?) async -> CandidateOutcome {
        do {
            let file = try await network.downloadFile(
                url: url,
                timeout: configuration.policy.downloadRequestTimeout,
                resourceTimeout: configuration.policy.downloadResourceTimeout,
                maxBytes: configuration.policy.maxDownloadBytes,
                userAgent: configuration.userAgent,
                tempDirectory: configuration.temporaryDirectory,
                tempPrefix: configuration.paths.downloadTempPrefix
            ) { received, expected in
                reporter?.update(url: url, receivedBytes: received,
                                 totalBytes: expected > 0 ? expected : nil)
            }
            reporter?.complete(url: url)
            return .downloaded(url: url, file: file)
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch let error as AppUpdaterError where error == .downloadTooLarge {
            log.error("候选包超过体积上限：\(UpdateProgressText.sourceName(for: url))（\(url.absoluteString)）")
            reporter?.candidateFailed(url: url)
            return .tooLarge
        } catch {
            log.info("候选下载失败：\(UpdateProgressText.sourceName(for: url))（\(url.absoluteString)）（\(error.localizedDescription)）")
            // 失败的候选从聚合里剔除：进度条和「当前下载源」自动切到还在下的其它源
            reporter?.candidateFailed(url: url)
            return .failed
        }
    }

    /// 算文件的 SHA-256（后台线程流式算，不阻塞主线程）；读不了返回 nil
    public static func sha256Hex(ofFile file: URL) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                guard let chunk = try? handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else { break }
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    // MARK: - 解压 + 校验

    /// 校验 `unzip -Z1` 条目清单：超限 / 非 UTF-8 / 条目数超限 / 出现绝对路径或 `..` 上跳条目 → 抛 `unzipFailed`
    public static func validateZipListing(_ data: Data, policy: UpdatePolicy = UpdatePolicy()) throws -> [String] {
        guard UpdateArchivePolicy.isListingSizeAllowed(data.count, maxBytes: policy.maxListingBytes) else {
            throw AppUpdaterError.unzipFailed
        }
        // 条目名按 UTF-8 解（unzip -Z1 一行一条）；解不出来说明包本身不干净，一并拒掉
        guard let listing = String(data: data, encoding: .utf8) else {
            throw AppUpdaterError.unzipFailed
        }
        let entries = listing.split(separator: "\n").map(String.init)
        guard UpdateArchivePolicy.isEntryCountAllowed(entries.count, maxCount: policy.maxEntryCount) else {
            throw AppUpdaterError.unzipFailed
        }
        if entries.contains(where: { !UpdateInstaller.isSafeArchiveEntry($0) }) {
            throw AppUpdaterError.unzipFailed
        }
        return entries
    }

    /// 解压到临时目录并校验解出来的 App（路径安全 → 体积 / 文件数 → bundle id → 代码签名 / Team ID → 清 quarantine）；
    /// 返回新 App 的 URL（调用方负责删解压目录）。取消（`Task.cancel`）时终止子进程、删掉解压目录并抛 `CancellationError`。
    public func unzipAndValidate(_ zipURL: URL,
                                 expectedBundleID: String? = nil) async throws -> URL {
        let fm = fileManager
        let expected = expectedBundleID ?? configuration.bundleIdentifier
        let directory = configuration.temporaryDirectory
            .appendingPathComponent("\(configuration.paths.updateTempPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        do {
            // 解压前先看条目清单：带 `..` / 绝对路径的 zip 直接拒，别让它往解压目录外写文件
            do {
                let listing = try await archive.listZipEntries(zipURL: zipURL,
                                                                maxOutputBytes: configuration.policy.maxListingBytes)
                try Task.checkCancellation()
                _ = try Self.validateZipListing(listing, policy: configuration.policy)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AppUpdaterError {
                throw error
            } catch {
                throw AppUpdaterError.unzipFailed
            }
            try Task.checkCancellation()

            do {
                try await archive.extractZip(zipURL: zipURL, to: directory)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AppUpdaterError {
                throw error
            } catch {
                throw AppUpdaterError.unzipFailed
            }
            try Task.checkCancellation()

            // 解压后限制目录总大小 / 文件数，防 zip 炸弹写满磁盘
            guard let stats = UpdateInstaller.directoryContentStats(at: directory, fileManager: fm),
                  UpdateArchivePolicy.isExtractedContentAllowed(totalBytes: stats.totalBytes,
                                                                fileCount: stats.fileCount,
                                                                maxBytes: configuration.policy.maxExtractedBytes,
                                                                maxFileCount: configuration.policy.maxExtractedFileCount) else {
                log.error("更新包解压后超过大小或文件数上限，已拒绝")
                throw AppUpdaterError.unzipFailed
            }

            let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            guard let appURL = entries.first(where: { $0.pathExtension == "app" }) else {
                throw AppUpdaterError.bundleMismatch
            }
            // 解压出来的 .app 必须真在解压目录里（先解析符号链接）：zip 里塞一个指向别处的软链，
            // 后面「验签 / 清隔离 / 装进 Applications」就会作用在解压目录之外的路径上
            guard UpdateInstaller.isInside(appURL, directory: directory) else {
                log.error("更新包解出的 App 解析符号链接后跑出了解压目录，已拒绝：\(appURL.path)")
                throw AppUpdaterError.bundleMismatch
            }
            guard let bundle = Bundle(url: appURL), !expected.isEmpty, bundle.bundleIdentifier == expected else {
                throw AppUpdaterError.bundleMismatch
            }
            // bundle id 一样不等于「是同一个开发者发的」：解压后先让系统验签（签名有效 + identifier + Team requirement），
            // 通过才清 quarantine —— 否则「清隔离 + 装进 Applications」等于绕开 Gatekeeper 装任意 App
            try verifyCodeSignature(ofAppAt: appURL, expectedBundleID: expected)
            // 沙盒里 URLSession 下的 zip 带 com.apple.quarantine，解压后 .app 也带着 —— 不清掉的话
            // 替换安装（或拖进「应用程序」）后一启动就被 Gatekeeper 拦成「打不开」
            UpdateInstaller.stripQuarantine(from: appURL, fileManager: fm)
            return appURL
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    /// 校验解压出的新包是**同一个开发者**签的（fail-closed）：
    /// - identifier 必须等于期望 bundle id
    /// - 当前 App 有 Team ID（或配置显式指定）→ 必须满足 `identifier + anchor apple generic + certificate leaf[subject.OU] == Team`
    /// - 当前 App 无 Team → 默认直接拒绝；宿主显式 `allowAdHocInstall`（仅本地调试）才允许 ad-hoc（仍要求签名有效 + identifier 一致）
    ///
    /// appcast 的 Ed25519 签名只保证「这份 appcast 是我发的 + zip 的 SHA-256 对得上」，管不到 zip 里的 .app
    /// 是不是同一个 Team 签的、有没有被换过 —— 只有让系统（Security 框架）验签才知道，
    /// 这也是清 quarantine（放开 Gatekeeper）之前必须先过的一关。
    public func verifyCodeSignature(ofAppAt appURL: URL, expectedBundleID: String? = nil) throws {
        let expected = expectedBundleID ?? configuration.bundleIdentifier
        guard !expected.isEmpty else {
            log.error("签名校验：没有期望的 bundle id，已拒绝")
            throw AppUpdaterError.bundleMismatch
        }
        switch UpdateCodeSignaturePolicy.teamPolicy(currentTeamIdentifier: cachedRunningTeamIdentifier,
                                                    allowAdHocCurrentApp: configuration.allowAdHocInstall) {
        case .rejectMissingTeam:
            log.error("签名校验：当前 App 没有 Team ID（ad-hoc / 本地构建），拒绝安装更新")
            throw AppUpdaterError.bundleMismatch
        case .requireTeam(let expectedTeam):
            guard let requirementText = UpdateCodeSignaturePolicy.requirement(bundleIdentifier: expected,
                                                                              teamIdentifier: expectedTeam) else {
                log.error("签名校验：bundle id / Team ID 非法，无法构造 requirement，已拒绝")
                throw AppUpdaterError.bundleMismatch
            }
            guard isSignatureValid(ofAppAt: appURL, expectedIdentifier: expected,
                                   requirementText: requirementText, expectedTeam: expectedTeam) else {
                throw AppUpdaterError.bundleMismatch
            }
        case .allowAdHoc:
            // 仅本地调试：没有证书可比，仍要求签名有效 + identifier 一致
            guard isSignatureValid(ofAppAt: appURL, expectedIdentifier: expected,
                                   requirementText: nil, expectedTeam: nil) else {
                throw AppUpdaterError.bundleMismatch
            }
        }
    }

    private func isSignatureValid(ofAppAt url: URL, expectedIdentifier: String,
                                  requirementText: String?, expectedTeam: String?) -> Bool {
        guard let info = signatures.signingInfo(ofAppAt: url) else {
            log.error("签名校验：无法读取签名信息 \(url.lastPathComponent)")
            return false
        }
        guard info.identifier == expectedIdentifier else {
            log.error("签名校验：identifier 不一致（更新包 \(info.identifier ?? "无")，期望 \(expectedIdentifier)）")
            return false
        }
        if let expectedTeam {
            guard info.teamIdentifier == expectedTeam else {
                log.error("签名校验：Team ID 不一致（更新包 \(info.teamIdentifier ?? "无")，当前 App \(expectedTeam)），已拒绝安装")
                return false
            }
        }
        guard signatures.isSignatureValid(ofAppAt: url, requirementText: requirementText) else {
            log.error("签名校验：签名无效 \(url.lastPathComponent)")
            return false
        }
        return true
    }

    /// 无 UI 的完整准备流程：下载 → SHA-256 校验 → 条目清单检查 → 解压 → bundle id / 代码签名校验；返回新 App 的 URL。
    /// 取消时抛 `CancellationError` 并清掉临时文件。
    public func downloadAndPrepare(feed: AppcastFeed,
                                   expectedBundleID: String? = nil,
                                   reporter: UpdateProgressReporter? = nil) async throws -> URL {
        let zipURL = try await downloadAndVerify(feed, reporter: reporter)
        defer { try? fileManager.removeItem(at: zipURL) }   // 解压完把临时 zip 删掉
        try Task.checkCancellation()
        reporter?.enterUnzipping()
        let appURL = try await unzipAndValidate(zipURL, expectedBundleID: expectedBundleID)
        if Task.isCancelled {
            try? fileManager.removeItem(at: appURL.deletingLastPathComponent())
            throw CancellationError()
        }
        return appURL
    }

    // MARK: - 安装 / 回滚 / 清理

    /// 自动安装目标位置（普通位置 = 原位；AppTranslocation → 应用程序目录的同名 App；找不到 → nil 退手动安装）
    public func installTarget() -> URL? {
        UpdateInstaller.installTarget(runningApp: configuration.runningAppURL,
                                      applicationsFolder: configuration.applicationsFolder,
                                      fileManager: fileManager)
    }

    /// 替换安装（内部再验两次签名；失败自动回滚）。
    ///
    /// 真正替换前先调 `watchdog.prepareForReplacement(appAt: targetURL, runningPID:)`（best-effort：
    /// `launchctl bootout` 旧守护 + 清旧主进程的 running 标记；目标 App 没守护 / 开关关闭时是 no-op，不报错）。
    /// 替换失败（含内部回滚）后调 `watchdog.restoreAfterFailedReplacement()` 让宿主重新登记守护，不掩盖原错误。
    @discardableResult
    public func install(newApp: URL, replacing target: URL? = nil, verifySignature: Bool = true,
                        runningPID: Int32 = getpid()) throws -> UpdateInstaller.Result {
        guard let targetURL = target ?? installTarget() else {
            throw UpdateInstallError.cannotReplace
        }
        let verify: (URL) throws -> Void = verifySignature
            ? { [self] url in try self.verifyCodeSignature(ofAppAt: url) }
            : { _ in }
        prepareWatchdogForReplacement(at: targetURL, runningPID: runningPID)
        do {
            return try installer.install(newApp: newApp, replacing: targetURL,
                                         backupDirectory: configuration.backupDirectory,
                                         fileManager: fileManager, verify: verify)
        } catch {
            // 目标没被换掉（或已回滚到旧版）：把守护补回来，不掩盖原错误
            watchdog.restoreAfterFailedReplacement()
            throw error
        }
    }

    /// 回滚：把备份里的旧 App 验签后放回原位。回滚成功后让宿主重新登记守护（旧版继续运行期间也有守护）。
    @discardableResult
    public func rollback(backupURL: URL, to target: URL, verifySignature: Bool = true) -> Bool {
        let verify: (URL) throws -> Void = verifySignature
            ? { [self] url in try self.verifyCodeSignature(ofAppAt: url) }
            : { _ in }
        let restored = installer.rollback(backupURL: backupURL, to: target, fileManager: fileManager, verify: verify)
        if restored {
            watchdog.restoreAfterFailedReplacement()
        }
        return restored
    }

    /// 替换前停守护（不抛错；有动作才记日志）
    private func prepareWatchdogForReplacement(at targetURL: URL, runningPID: Int32) {
        guard let report = watchdog.prepareForReplacement(appAt: targetURL, runningPID: runningPID) else { return }
        let bootout = report.bootoutExitCode.map { "\($0)" } ?? "未执行"
        log.info("替换前停用守护：label=\(report.label ?? "无") launchctl bootout 退出码=\(bootout) 清 running 标记=\(report.removedMarkerPaths.count) 保留=\(report.keptMarkerPaths.count)")
    }

    /// 确认备份（新版已成功启动）
    public func confirmBackup(_ backupURL: URL) {
        installer.confirmBackup(backupURL, fileManager: fileManager)
    }

    /// 启动时清理：确认已跑起来的新版本对应的待确认备份；清掉过期的旧备份 / 临时目录 / 下载残留
    public func performStartupMaintenance(now: Date = Date(), stagingParent: URL? = nil) {
        installer.confirmPendingBackups(in: configuration.backupDirectory, runningVersion: currentVersion,
                                        fileManager: fileManager)
        installer.cleanupStaleBackups(in: configuration.backupDirectory,
                                      olderThan: configuration.policy.backupCleanupAge,
                                      now: now, fileManager: fileManager, stagingParent: stagingParent)
    }
}
