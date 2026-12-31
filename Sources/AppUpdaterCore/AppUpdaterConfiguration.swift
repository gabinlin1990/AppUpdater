// AppUpdater 通用包：宿主 App 需要提供的全部配置项（由 tShot 的 UpdateController 常量与 UpdateInstall 硬编码抽取而来）。
import Foundation
import os

/// 日志级别（宿主可接到自己的日志系统）
public enum UpdaterLogLevel: String, Sendable {
    case debug
    case info
    case error
}

/// 宿主日志回调：`(级别, 文本)`。不设置时默认走 `os.Logger`（subsystem = bundle id，category = "Update"）。
public typealias UpdaterLogHandler = @Sendable (UpdaterLogLevel, String) -> Void

/// 更新策略常量（默认值与 tShot 已验证的取值一致；宿主可按需覆盖）。
public struct UpdatePolicy: Sendable {
    /// 单个更新包最大 300 MiB
    public var maxDownloadBytes: Int64 = UpdateDownloadPolicy.maxDownloadBytes
    /// 元数据响应体上限 4 MiB
    public var maxMetadataResponseBytes: Int = UpdateDownloadPolicy.maxMetadataResponseBytes
    /// `unzip -Z1` 清单输出上限
    public var maxListingBytes: Int = UpdateArchivePolicy.maxListingBytes
    /// zip 条目数上限
    public var maxEntryCount: Int = UpdateArchivePolicy.maxEntryCount
    /// 解压后总大小上限
    public var maxExtractedBytes: Int64 = UpdateArchivePolicy.maxExtractedBytes
    /// 解压后文件数上限
    public var maxExtractedFileCount: Int = UpdateArchivePolicy.maxExtractedFileCount
    /// 下载请求超时（秒）
    public var downloadRequestTimeout: TimeInterval = 15
    /// 下载资源总超时（秒）
    public var downloadResourceTimeout: TimeInterval = 300
    /// 元数据请求超时（秒）
    public var metadataRequestTimeout: TimeInterval = 5
    /// 元数据资源总超时（秒）
    public var metadataResourceTimeout: TimeInterval = 12
    /// 备份超过多久（秒）且非待确认才清理
    public var backupCleanupAge: TimeInterval = 60
    /// 自动检查间隔（秒）
    public var autoCheckInterval: TimeInterval = 24 * 3600
    /// 进入安装阶段后先让「正在安装」画出来的等待时间（秒）
    public var installTransitionDelay: TimeInterval = 0.25
    /// 重启后等新进程出现的超时（秒）
    public var relaunchTimeout: TimeInterval = 5
    /// 安装后仍带 quarantine 时等用户过 Gatekeeper 的超时（秒）
    public var relaunchQuarantineTimeout: TimeInterval = 120
    /// 重启后轮询新进程的间隔（秒）
    public var relaunchPollInterval: TimeInterval = 0.5

    public init() {}
}

/// 宿主 App 的更新器配置。
///
/// 必填：`appName`、`sources`、`publicKeyBase64`（其余都有默认值）。
/// 默认约定：`signingTag = "<appName>-appcast-v1"`、`defaultsKeyPrefix = "<appName>.update"`、
/// `userAgent = "<appName>-Updater"`、备份/暂存前缀由 `appName` 派生（见 `UpdatePaths`）。
public struct AppUpdaterConfiguration: @unchecked Sendable {
    /// 应用显示名（用于文案、默认前缀、User-Agent）
    public var appName: String
    /// 当前 App 的 bundle id（校验解压出的新包、生成代码签名 requirement）
    public var bundleIdentifier: String
    /// 当前运行的 .app 位置（默认 `Bundle.main.bundleURL`；安装目标原位替换它）
    public var runningAppURL: URL
    /// 当前版本（默认读主 bundle 的 `CFBundleShortVersionString`）
    public var currentVersionProvider: @Sendable () -> String
    /// 当前系统版本（默认 `ProcessInfo.operatingSystemVersion`）
    public var systemVersionProvider: @Sendable () -> String
    /// 更新检查源（GitHub + 可选 Gitee 镜像；第一个验签成功的即采用，其余竞速）
    public var sources: [UpdateCheckSource]
    /// Ed25519 公钥（base64 原始 32 字节）；对应私钥只留在发版机器上
    public var publicKeyBase64: String
    /// appcast 签名域标签（签名原文第一行）；默认 `<appName>-appcast-v1`
    public var signingTag: String
    /// UserDefaults 键前缀：`<prefix>.lastCheckedAt` / `<prefix>.installFolderBookmark` / `<prefix>.preferences.v1`
    public var defaultsKeyPrefix: String
    /// 偏好 / 时间戳 / 书签写入的 UserDefaults
    public var defaults: UserDefaults
    /// 期望新包具备的 Team ID；nil = 读当前运行 App 的签名 Team（读不到即视为无 Team）
    public var expectedTeamIdentifier: String?
    /// 当前 App 没有 Team ID 时是否允许 ad-hoc 新包（仅本地调试构建可设 true；发布版必须 false）
    public var allowAdHocInstall: Bool
    /// 是否允许 http 下载地址（仅本地调试 stub 可设 true；发布版必须 false）
    public var allowInsecureHTTP: Bool
    /// 各类上限 / 超时
    public var policy: UpdatePolicy
    /// 更新临时目录（解压目录、下载 zip、备份都放这里；默认 `FileManager.default.temporaryDirectory`）
    public var temporaryDirectory: URL
    /// App 安装目录（AppTranslocation 时的回退目标；默认 `/Applications`）
    public var applicationsFolder: URL
    /// HTTP User-Agent
    public var userAgent: String
    /// 全部用户可见文案
    public var strings: UpdaterStrings
    /// 日志回调；nil = `os.Logger`
    public var logHandler: UpdaterLogHandler?
    /// 调试用 appcast 覆盖地址（仅回环地址生效；nil = 不覆盖）。发布构建里请保持 nil 或由宿主自行 `#if DEBUG` 控制。
    public var debugAppcastOverrideURL: URL?
    /// 调试用发布页覆盖地址（仅回环地址生效）
    public var debugReleasesPageOverrideURL: URL?
    /// 更新替换前是否停用目标 App 的进程守护（AppWatchdog 的 `WatchdogMaintenance.prepareForReplacement`）：
    /// best-effort `launchctl bootout` 旧守护 + 清旧主进程的 running 标记，避免替换中途被拉起旧版 / 误计异常退出。
    /// 默认 `true`；目标 App bundle 里没有 `Contents/Library/LaunchAgents/*.watchdog.plist` 时是纯 no-op
    /// （不跑 launchctl、不碰文件），所以没接守护的 App 不受影响。
    public var preparesWatchdogForReplacement: Bool
    /// 安装 / 替换失败（含自动回滚旧版成功、旧版本继续运行）后，让宿主重新登记守护的回调；
    /// 一般传宿主 `WatchdogController.refreshRegistrationStatus`（守护 agent 在替换前已被 bootout，不补这一步的话
    /// 旧版继续运行期间没有守护，直到下次正常启动重新登记）。默认 nil = 不处理。
    public var restoreWatchdogAfterFailedReplacement: (@Sendable () -> Void)?

    public init(appName: String,
                bundleIdentifier: String? = nil,
                sources: [UpdateCheckSource],
                publicKeyBase64: String,
                signingTag: String? = nil,
                defaultsKeyPrefix: String? = nil,
                defaults: UserDefaults = .standard,
                runningAppURL: URL? = nil,
                currentVersion: (@Sendable () -> String)? = nil,
                systemVersion: (@Sendable () -> String)? = nil,
                expectedTeamIdentifier: String? = nil,
                allowAdHocInstall: Bool = false,
                allowInsecureHTTP: Bool = false,
                policy: UpdatePolicy = UpdatePolicy(),
                temporaryDirectory: URL? = nil,
                applicationsFolder: URL? = nil,
                userAgent: String? = nil,
                strings: UpdaterStrings = UpdaterStrings(),
                logHandler: UpdaterLogHandler? = nil,
                debugAppcastOverrideURL: URL? = nil,
                debugReleasesPageOverrideURL: URL? = nil,
                preparesWatchdogForReplacement: Bool = true,
                restoreWatchdogAfterFailedReplacement: (@Sendable () -> Void)? = nil) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier ?? Bundle.main.bundleIdentifier ?? ""
        self.runningAppURL = runningAppURL ?? Bundle.main.bundleURL
        self.currentVersionProvider = currentVersion ?? {
            (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
        }
        self.systemVersionProvider = systemVersion ?? {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        self.sources = sources
        self.publicKeyBase64 = publicKeyBase64
        self.signingTag = signingTag ?? "\(appName)-appcast-v1"
        self.defaultsKeyPrefix = defaultsKeyPrefix ?? "\(appName).update"
        self.defaults = defaults
        self.expectedTeamIdentifier = expectedTeamIdentifier
        self.allowAdHocInstall = allowAdHocInstall
        self.allowInsecureHTTP = allowInsecureHTTP
        self.policy = policy
        self.temporaryDirectory = temporaryDirectory ?? FileManager.default.temporaryDirectory
        self.applicationsFolder = applicationsFolder ?? URL(fileURLWithPath: "/Applications", isDirectory: true)
        self.userAgent = userAgent ?? "\(appName)-Updater"
        self.strings = strings
        self.logHandler = logHandler
        self.debugAppcastOverrideURL = debugAppcastOverrideURL
        self.debugReleasesPageOverrideURL = debugReleasesPageOverrideURL
        self.preparesWatchdogForReplacement = preparesWatchdogForReplacement
        self.restoreWatchdogAfterFailedReplacement = restoreWatchdogAfterFailedReplacement
    }

    /// 便捷初始化：公钥直接传原始 32 字节（而不是 base64 字符串）。
    public init(appName: String,
                bundleIdentifier: String? = nil,
                sources: [UpdateCheckSource],
                publicKey: Data,
                signingTag: String? = nil,
                defaultsKeyPrefix: String? = nil,
                defaults: UserDefaults = .standard,
                runningAppURL: URL? = nil,
                currentVersion: (@Sendable () -> String)? = nil,
                systemVersion: (@Sendable () -> String)? = nil,
                expectedTeamIdentifier: String? = nil,
                allowAdHocInstall: Bool = false,
                allowInsecureHTTP: Bool = false,
                policy: UpdatePolicy = UpdatePolicy(),
                temporaryDirectory: URL? = nil,
                applicationsFolder: URL? = nil,
                userAgent: String? = nil,
                strings: UpdaterStrings = UpdaterStrings(),
                logHandler: UpdaterLogHandler? = nil,
                debugAppcastOverrideURL: URL? = nil,
                debugReleasesPageOverrideURL: URL? = nil,
                preparesWatchdogForReplacement: Bool = true,
                restoreWatchdogAfterFailedReplacement: (@Sendable () -> Void)? = nil) {
        self.init(appName: appName, bundleIdentifier: bundleIdentifier, sources: sources,
                  publicKeyBase64: publicKey.base64EncodedString(), signingTag: signingTag,
                  defaultsKeyPrefix: defaultsKeyPrefix, defaults: defaults, runningAppURL: runningAppURL,
                  currentVersion: currentVersion, systemVersion: systemVersion,
                  expectedTeamIdentifier: expectedTeamIdentifier, allowAdHocInstall: allowAdHocInstall,
                  allowInsecureHTTP: allowInsecureHTTP, policy: policy, temporaryDirectory: temporaryDirectory,
                  applicationsFolder: applicationsFolder, userAgent: userAgent, strings: strings,
                  logHandler: logHandler, debugAppcastOverrideURL: debugAppcastOverrideURL,
                  debugReleasesPageOverrideURL: debugReleasesPageOverrideURL,
                  preparesWatchdogForReplacement: preparesWatchdogForReplacement,
                  restoreWatchdogAfterFailedReplacement: restoreWatchdogAfterFailedReplacement)
    }

    // MARK: - 派生键

    /// 上次自动检查时间（UserDefaults Date）
    public var lastCheckedAtKey: String { "\(defaultsKeyPrefix).lastCheckedAt" }
    /// 安装目录授权书签（UserDefaults Data，security-scoped bookmark）
    public var installFolderBookmarkKey: String { "\(defaultsKeyPrefix).installFolderBookmark" }
    /// 更新提醒偏好快照键
    public var preferencesKey: String { UpdatePreferencesStore.persistenceKey(prefix: defaultsKeyPrefix) }
    /// 路径前缀约定（由 appName 派生）
    public var paths: UpdatePaths { UpdatePaths(appName: appName) }
    /// 备份目录（默认 = 临时目录）
    public var backupDirectory: URL { temporaryDirectory }
    /// 发布页兜底地址（第一个源；配置为空时 GitHub 首页）
    public var defaultReleasesPageURL: URL {
        sources.first?.releasesPageURL ?? URL(string: "https://github.com")!
    }
}

/// 最小日志门面：有宿主回调走回调，否则走 `os.Logger`。
public struct UpdaterLog: Sendable {
    let handler: UpdaterLogHandler?
    let logger: Logger

    public init(configuration: AppUpdaterConfiguration) {
        self.handler = configuration.logHandler
        self.logger = Logger(subsystem: configuration.bundleIdentifier.isEmpty ? "AppUpdater" : configuration.bundleIdentifier,
                             category: "Update")
    }

    public func log(_ level: UpdaterLogLevel, _ message: @autoclosure () -> String) {
        if let handler {
            handler(level, message())
            return
        }
        let text = message()
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
    }

    public func info(_ message: @autoclosure () -> String) { log(.info, message()) }
    public func error(_ message: @autoclosure () -> String) { log(.error, message()) }
}
