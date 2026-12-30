// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Flows/UpdateController.swift，
// 抽取为 AppUpdaterUI：单例与 tShot 常量改为构造时注入的 AppUpdaterConfiguration + UpdateSession；
// 文案走 UpdaterStrings；面板 / HUD / 弹窗全部由本类持有，宿主只需调 autoCheckIfDue / check(force:)。
import AppKit
import AppUpdaterCore

/// 更新器对外的状态（宿主想自己画面板时可监听 `UpdaterController.onStateChange`）
public enum UpdaterState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(version: String)
    case downloading(UpdateProgressPhase)
    case installing
    case failed(message: String)
}

/// 更新器总控（MainActor）：
/// - 自动 / 手动检查（多源竞速 + 验签）；「发现新版本」面板；进度面板（可取消）；下载 / 校验 / 解压；
/// - 自动安装（替换当前 App，沙盒下首次弹一次目录授权并保存 security-scoped bookmark）；
/// - 起新版本并确认新进程真的起来（bundle id + 可执行路径），失败自动回滚旧版本；
/// - 走不通（AppTranslocation / 用户不授权 / 出错）退回手动安装：Finder 显示新 App，用户自己拖。
@MainActor
public final class UpdaterController: NSObject {
    public let configuration: AppUpdaterConfiguration
    public let session: UpdateSession
    public var strings: UpdaterStrings { configuration.strings }

    /// 发布页（检查失败 / 用户想看全部版本时打开；默认取配置里第一个源，可被迟到源切换或调试覆盖）
    public var releasesPageURL: URL
    /// 是否用调试覆盖固定了发布页（固定后不再随可用源切换）
    private var releasesPageOverridden = false

    public private(set) var isChecking = false
    public private(set) var isDownloading = false
    /// 是否已进入安装阶段：进去之后忽略取消请求（面板关窗也会回调取消，不能把安装/回滚打断）
    public private(set) var isInstalling = false

    /// 最近一次采用的 feed（迟到源比较 / 合并下载镜像用）
    private var adoptedFeed: AppcastFeed?
    /// 本轮检查中迟到源带来的更高版本：等当前弹窗结束后再补提示
    private var pendingUpgradeFeed: AppcastFeed?
    /// 最近一次 check 是否为手动（迟到源补提示沿用同一强度）
    private var lastCheckForce = false
    /// 下载 / 校验 / 解压期间显示的进度面板（可取消）
    private var progressPanel: UpdaterProgressPanel?
    /// 下载任务（取消 = 取消整个下载 / 校验 / 解压）
    private var downloadTask: Task<Void, Never>?
    /// 本次下载尝试过的下载源显示名（失败提示里告诉用户查过哪些源）
    private var attemptedDownloadSources: [String] = []

    /// 状态回调（宿主可据此更新自己的 UI / 设置页状态）
    public var onStateChange: ((UpdaterState) -> Void)?

    public init(configuration: AppUpdaterConfiguration, session: UpdateSession? = nil) {
        self.configuration = configuration
        self.session = session ?? UpdateSession(configuration: configuration)
        self.releasesPageURL = configuration.defaultReleasesPageURL
        super.init()
        if let override = UpdateSession.loopbackURL(configuration.debugReleasesPageOverrideURL) {
            self.releasesPageURL = override
            self.releasesPageOverridden = true
        }
    }

    // MARK: - 入口

    /// 启动后延迟调用：距上次检查超过自动检查间隔才自动查（没新版 / 失败都静默）。
    /// 顺手清掉上次更新留下的旧备份与崩溃残留暂存目录；并确认已跑起来的新版本对应的待确认备份。
    public func autoCheckIfDue() {
        let targetParent = session.installTarget()?.deletingLastPathComponent()
        session.performStartupMaintenance(stagingParent: targetParent)
        // 「不再提醒」= 不再自动检查（手动「检查更新…」仍可用，设置里可重新打开）
        if session.loadPreferences().autoRemindersDisabled {
            session.log.info("自动检查更新：已关闭自动提醒，跳过")
            return
        }
        guard session.isAutoCheckDue() else { return }
        check(force: false)
    }

    /// 检查更新；`force = true`（菜单「检查更新…」）时：已是最新 / 失败都会弹提示
    public func check(force: Bool) {
        // 正在下载：把进度面板提到最前，不重复开一轮
        if isDownloading {
            progressPanel?.show()
            return
        }
        // 正在查（可能还停在上一次「发现新版本」面板等用户选择）：手动检查就把面板提到最前，不静默吞掉
        guard !isChecking else {
            if force { UpdaterNotesPanel.bringActiveToFront() }
            return
        }
        isChecking = true
        lastCheckForce = force
        adoptedFeed = nil
        pendingUpgradeFeed = nil
        onStateChange?(.checking)
        // 手动「检查更新…」给个轻提示：延迟 0.15 秒再显示（极快返回时不闪一下）
        let hud: UpdaterCheckingHUD? = force ? UpdaterCheckingHUD(strings: strings) : nil
        hud?.show(after: 0.15)
        Task { @MainActor in
            defer {
                self.isChecking = false
                self.pendingUpgradeFeed = nil
                hud?.close()
            }
            do {
                let feed = try await fetchFeed()
                hud?.close()
                session.markChecked()
                await self.runCheckFlow(firstFeed: feed, force: force)
            } catch {
                hud?.close()
                session.log.info("检查更新失败: \(error.localizedDescription)")
                onStateChange?(.failed(message: error.localizedDescription))
                if force { showCheckFailed(error) }
            }
        }
    }

    /// 手动检查（菜单 / 设置页按钮）
    public func checkForUpdates() {
        check(force: true)
    }

    /// 给菜单项用的 action
    @objc public func menuCheckForUpdates() {
        check(force: true)
    }

    /// 构建一个「检查更新…」菜单项（target = self，action = menuCheckForUpdates）
    public func makeCheckForUpdatesMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: strings.menuCheckForUpdates, action: #selector(menuCheckForUpdates), keyEquivalent: "")
        item.target = self
        return item
    }

    /// 依次处理本轮检查的 feed：首个采用的结果 + 本轮期间迟到源带来的更高版本（补提示）。
    /// 每个 feed 都要重新过「是否更新 / 系统兼容 / 提醒策略」再弹窗。
    @MainActor
    private func runCheckFlow(firstFeed: AppcastFeed, force: Bool) async {
        var feed = firstFeed
        while true {
            await handleVerifiedFeed(feed, force: force)
            guard let next = pendingUpgradeFeed, Self.isHigherVersion(next.version, than: feed.version) else { return }
            pendingUpgradeFeed = nil
            guard !isDownloading else {
                session.log.info("更新源迟到：已开始下载更新，跳过补提示（v\(next.version)）")
                return
            }
            adoptedFeed = next
            feed = next
        }
    }

    /// 一份验签通过的 feed：是否有新版 → 系统是否兼容 → 提醒策略 → 弹窗并按用户选择分流
    @MainActor
    private func handleVerifiedFeed(_ feed: AppcastFeed, force: Bool) async {
        let current = session.currentVersion
        guard SemVer.isNewer(current: current, latest: feed.version) else {
            session.log.info("检查更新：已是最新（当前 \(current)）")
            onStateChange?(.upToDate(currentVersion: current))
            if force { showUpToDate(current: current) }
            return
        }
        guard feed.isCompatible(withSystemVersion: session.systemVersion) else {
            session.log.info("检查更新：\(feed.version) 需要更高系统")
            if force {
                showAlert(
                    title: strings.format(strings.needsSystemTitle, [feed.version]),
                    message: strings.format(strings.needsSystemMessage, [feed.minOS ?? "?", session.systemVersion]),
                    buttons: [strings.buttonOpenReleases, strings.buttonCancel],
                    primaryOpensReleases: true
                )
            }
            return
        }
        // 自动检查遵守「跳过此版本 / 不再提醒」；手动「检查更新…」照常弹面板
        if !force {
            let preferences = session.loadPreferences()
            guard UpdateReminderPolicy.shouldAutoPrompt(version: feed.version, preferences: preferences) else {
                session.log.info("检查更新：\(feed.version) 已被跳过或已关闭自动提醒，不弹窗")
                return
            }
        }
        onStateChange?(.updateAvailable(version: feed.version))
        await promptUpdate(feed, current: current)
    }

    /// 迟到源结果（首源已采用后才回来，主线程处理）：更高版本 → 补提示；同版本 → 合并镜像；冲突 → 只记录
    @MainActor
    private func handleLateSourceOutcome(_ outcome: UpdateSourceOutcome) {
        guard let late = outcome.feed else {
            session.log.info("更新源迟到失败：\(outcome.releasesPageURL.absoluteString)（首源已采用，忽略）")
            return
        }
        guard let adopted = adoptedFeed else { return }
        switch UpdateFeedSelection.decideLate(adopted: adopted, late: late) {
        case .ignore:
            session.log.info("更新源迟到：与已采用结果一致或更低，忽略（v\(late.version)）")
        case .merge(let merged):
            adoptedFeed = merged
            session.log.info("更新源迟到：同版本可合并下载镜像（v\(merged.version)）")
        case .conflict:
            session.log.error("更新源迟到：同版本安全字段不一致（v\(late.version)）；已采用的首源 appcast 验签通过，仍可用")
        case .upgrade(let higher):
            session.log.info("更新源迟到：发现更高版本 v\(higher.version)，准备补提示")
            offerLateUpgrade(higher)
        }
    }

    /// 迟到源带来的更高版本：本轮还在进行就先记下（等当前弹窗结束由 `runCheckFlow` 接着提示），
    /// 已结束（面板关了 / 结果已提示完）就直接补一轮。
    @MainActor
    private func offerLateUpgrade(_ feed: AppcastFeed) {
        guard !isDownloading else {
            session.log.info("更新源迟到：已在下载更新，跳过补提示（v\(feed.version)）")
            return
        }
        if isChecking {
            if let pending = pendingUpgradeFeed, !Self.isHigherVersion(feed.version, than: pending.version) { return }
            pendingUpgradeFeed = feed
            return
        }
        isChecking = true
        adoptedFeed = feed
        let force = lastCheckForce
        Task { @MainActor in
            defer {
                self.isChecking = false
                self.pendingUpgradeFeed = nil
            }
            await self.runCheckFlow(firstFeed: feed, force: force)
        }
    }

    /// `lhs` 的版本号是否严格高于 `rhs`（任一解析失败 → false）
    private static func isHigherVersion(_ lhs: String, than rhs: String) -> Bool {
        guard let l = SemVer(lhs), let r = SemVer(rhs) else { return false }
        return l > r
    }

    // MARK: - 网络（拉 appcast）

    /// 拉取 appcast：会话层负责多源竞速 + 验签（或回环调试覆盖）；迟到结果在本类处理。
    @MainActor
    private func fetchFeed() async throws -> AppcastFeed {
        let hadOverride = UpdateSession.loopbackURL(configuration.debugAppcastOverrideURL) != nil
        let result: (feed: AppcastFeed, releasesPageURL: URL)
        if hadOverride {
            result = try await session.fetchFeed()
        } else {
            result = try await session.fetchFeed(onLateOutcome: { [weak self] outcome in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleLateSourceOutcome(outcome)
                    }
                }
            })
        }
        if !hadOverride, !releasesPageOverridden {
            // 发布页跟随先到的成功源（两源都成功时即先到的那个；仅影响「打开发布页」降级入口）
            releasesPageURL = result.releasesPageURL
        }
        adoptedFeed = result.feed
        return result.feed
    }

    // MARK: - 弹窗与下载

    @MainActor
    private func promptUpdate(_ feed: AppcastFeed, current: String) async {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        // 跨版本：把当前版本之后每个版本的说明都列出来（appcast.json 的 history；老源只有最新 notes）
        let entries = feed.notesSince(currentVersion: current)
        let preferences = session.loadPreferences()
        let choice = await UpdaterNotesPanel.run(version: feed.version, currentVersion: current, entries: entries,
                                                 showsDisableReminders: !preferences.autoRemindersDisabled,
                                                 strings: strings)
        switch choice {
        case .install:
            // 弹窗期间若有同版本迟到源合并了下载镜像，优先用合并后的（多一个下载候选）
            let downloadFeed = adoptedFeed?.version == feed.version ? (adoptedFeed ?? feed) : feed
            startDownload(downloadFeed)
        case .openReleases:
            openReleasesPage()
        case .skipVersion:
            session.recordSkip(version: feed.version)
        case .disableReminders:
            session.recordDisableReminders()
        case .later:
            onStateChange?(.idle)
        }
    }

    @MainActor
    private func showUpToDate(current: String) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = strings.upToDateTitle
        alert.informativeText = strings.format(strings.upToDateMessage, [current])
        alert.addButton(withTitle: strings.buttonOK)
        alert.addButton(withTitle: strings.buttonOpenReleases)
        if alert.runModal() == .alertSecondButtonReturn {
            openReleasesPage()
        }
    }

    @MainActor
    private func showCheckFailed(_ error: Error) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = strings.checkFailedTitle
        alert.informativeText = strings.checkFailedMessage
        alert.addButton(withTitle: strings.buttonOpenReleases)
        alert.addButton(withTitle: strings.buttonCancel)
        if alert.runModal() == .alertFirstButtonReturn {
            openReleasesPage()
        }
    }

    /// 开始下载更新：显示进度面板（阶段文案 + 进度条 + 取消），下载 / 校验 / 解压完自动进入安装
    @MainActor
    private func startDownload(_ feed: AppcastFeed) {
        guard !isDownloading else { return }
        isDownloading = true
        isInstalling = false

        let panel = UpdaterProgressPanel(version: feed.version, strings: strings)
        panel.onCancel = { [weak self] in
            self?.cancelDownload()
        }
        progressPanel = panel
        attemptedDownloadSources = Self.uniqueSourceNames(feed.downloadURLs)
        // 进度回调来自后台下载线程 / 流程线程：统一经主队列有序刷新面板（FIFO，不会乱序）
        let reporter = UpdateProgressReporter(onPhase: { [weak self] phase in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyProgress(phase) }
            }
        }, onSourceChange: { [weak self] source in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyDownloadSource(source) }
            }
        })
        panel.update(reporter.currentPhase)
        panel.show()

        let delay = configuration.policy.installTransitionDelay
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isDownloading = false
                self.downloadTask = nil
                self.isInstalling = false
            }
            do {
                session.log.info("开始下载更新 \(feed.version)")
                let newApp = try await self.session.downloadAndPrepare(feed: feed, reporter: reporter)
                try Task.checkCancellation()
                session.log.info("更新下载并解压完成: \(newApp.lastPathComponent)")
                // 进入安装阶段后忽略取消请求（关窗回调 / 外部 task.cancel 都不能打断安装）
                self.isInstalling = true
                reporter.enterInstalling()
                onStateChange?(.installing)
                // 让「正在安装」先画出来；先把 sleep 做完再验签（验签必须留在 sleep 之后，否则中间存在可换包窗口）
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                do {
                    try Task.checkCancellation()
                } catch {
                    // 安装前被取消：清掉解压出来的新 App 目录，别留在临时目录里
                    try? FileManager.default.removeItem(at: newApp.deletingLastPathComponent())
                    throw error
                }
                // sleep 之后再做最后一次验签；失败清掉临时目录，不进入安装
                do {
                    try self.session.verifyCodeSignature(ofAppAt: newApp)
                } catch {
                    try? FileManager.default.removeItem(at: newApp.deletingLastPathComponent())
                    throw error
                }
                self.closeProgressPanel()
                self.installAndRelaunch(newApp: newApp)
            } catch is CancellationError {
                session.log.info("已取消更新")
                self.finishDownload(cancelled: true)
            } catch let error as URLError where error.code == .cancelled {
                session.log.info("已取消更新")
                self.finishDownload(cancelled: true)
            } catch {
                session.log.info("下载更新失败: \(error.localizedDescription)")
                self.finishDownload(cancelled: false, error: error)
            }
        }
    }

    /// 进度回调（主线程）：刷新面板
    @MainActor
    private func applyProgress(_ phase: UpdateProgressPhase) {
        onStateChange?(.downloading(phase))
        guard progressPanel != nil else { return }
        progressPanel?.update(phase)
    }

    /// 当前下载源变化（主线程）：刷新面板上的「下载源：…」提示并记日志
    @MainActor
    private func applyDownloadSource(_ source: URL?) {
        if let source {
            session.log.info("当前下载源：\(UpdateProgressText.sourceName(for: source))（\(source.absoluteString)）")
        } else {
            session.log.info("当前没有可用的下载源")
        }
        progressPanel?.updateSource(source)
    }

    /// 下载地址 → 去重后的来源显示名（保持原顺序）
    private static func uniqueSourceNames(_ urls: [URL]) -> [String] {
        var names: [String] = []
        for url in urls {
            let name = UpdateProgressText.sourceName(for: url)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// 点「取消」/ Esc / 关窗：取消整个下载 / 校验 / 解压任务；进入安装阶段后忽略取消
    @MainActor
    private func cancelDownload() {
        guard isDownloading, let task = downloadTask, !task.isCancelled else { return }
        guard !isInstalling else {
            session.log.info("正在安装更新，忽略取消请求")
            return
        }
        session.log.info("用户取消更新下载")
        task.cancel()
    }

    /// 下载流程结束（失败 / 取消）：关掉进度面板；不是用户主动取消就弹失败提示
    @MainActor
    private func finishDownload(cancelled: Bool, error: Error? = nil) {
        closeProgressPanel()
        guard !cancelled, let error else {
            if cancelled { onStateChange?(.idle) }
            return
        }
        var message = Self.localizedMessage(for: error, strings: strings)
        if !attemptedDownloadSources.isEmpty {
            message += "\n\n" + strings.format(strings.triedDownloadSources,
                                               [attemptedDownloadSources.joined(separator: " / ")])
        }
        onStateChange?(.failed(message: message))
        showAlert(
            title: strings.downloadFailedTitle,
            message: message,
            buttons: [strings.buttonOpenReleases, strings.buttonCancel],
            primaryOpensReleases: true
        )
    }

    private static func localizedMessage(for error: Error, strings: UpdaterStrings) -> String {
        if let updaterError = error as? AppUpdaterError {
            return updaterError.localizedDescription(using: strings)
        }
        if let installError = error as? UpdateInstallError {
            return installError.localizedDescription(using: strings)
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    @MainActor
    private func closeProgressPanel() {
        progressPanel?.close()
        progressPanel = nil
    }

    // MARK: - 自动安装 + 重启

    /// 下载校验完 → 直接替换当前 App 并重启新版本。
    /// 替换的是配置里的 `runningAppURL`（通常就是 App 自己所在位置，如 /Applications/xxx.app）。
    /// 沙盒下写不了 App 所在目录：先看有没有存过的目录授权，没有就弹一次 NSOpenPanel 请用户选一下该目录。
    @MainActor
    private func installAndRelaunch(newApp: URL) {
        let running = configuration.runningAppURL.standardizedFileURL
        let app = configuration.appName
        guard let target = session.installTarget() else {
            // 被 App Translocation 到了只读随机路径（通常是从下载目录 / 磁盘映像直接双击打开的），
            // 原位替换不了，「应用程序」里也没有可替换的同名 App → 退回手动安装并说清楚
            fallbackToManualInstall(newApp: newApp,
                                    reason: strings.format(strings.reasonTranslocated, [app, app]))
            return
        }
        let parent = target.deletingLastPathComponent()

        guard let access = requestInstallFolderAccess(to: parent) else {
            // 用户没授权（取消）或选的不是当前目录 → 退回手动安装
            fallbackToManualInstall(newApp: newApp,
                                    reason: strings.format(strings.reasonFolderAccess, [app]))
            return
        }

        // 已经拿到目录授权：顺手清掉上次崩溃残留的暂存目录
        session.installer.cleanupStaleBackups(in: configuration.backupDirectory,
                                              olderThan: configuration.policy.backupCleanupAge,
                                              stagingParent: parent)
        do {
            let result = try session.install(newApp: newApp, replacing: target)
            session.log.info("更新已安装: \(result.appURL.path)（旧版备份 \(result.backupURL.lastPathComponent)）")
            // 装完再清一次 quarantine：App 被替换/修改后系统可能重新打隔离属性，
            // 带着它重启会被 Gatekeeper 拦下（还要用户输密码放行，甚至被 App Translocation 走只读路径）
            let quarantineLeft = UpdateInstaller.stripQuarantine(from: result.appURL)
            if quarantineLeft > 0 {
                // 沙盒里 removexattr 会被拒（EPERM），清不掉是常态：如实记下来，下面等系统确认框
                session.log.info("quarantine 未清干净：还有 \(quarantineLeft) 个文件带隔离属性（沙盒里 removexattr 被拒）；新版本首次启动会弹系统确认框")
            } else {
                session.log.info("新版本 quarantine 已清掉")
            }
            // 装完把解压临时目录删掉，别留在容器 tmp 里占地方
            try? FileManager.default.removeItem(at: newApp.deletingLastPathComponent())
            relaunch(at: result.appURL, backupURL: result.backupURL,
                     quarantineRemaining: quarantineLeft, access: access, runningApp: running)
        } catch {
            access.stop()
            session.log.error("自动安装更新失败: \(error.localizedDescription)")
            fallbackToManualInstall(newApp: newApp, reason: Self.localizedMessage(for: error, strings: strings))
            _ = app
        }
    }

    /// 拿到「App 所在目录」的写权限：存过的 bookmark 还能用就直接用；没有就弹一次 NSOpenPanel（沙盒要求用户选目录）。
    /// 返回的访问令牌用完后必须 `stop()`（配对 security-scoped 访问，不能只 start 不 stop）。
    @MainActor
    private func requestInstallFolderAccess(to parent: URL) -> InstallFolderAccess? {
        let defaults = configuration.defaults
        if let data = defaults.data(forKey: configuration.installFolderBookmarkKey),
           let resolved = Self.resolveBookmark(data) {
            // 书签里的目录必须就是当前 App 所在目录（对照下面面板分支的比对），否则换不到原位
            if UpdateInstaller.isSameDirectory(resolved, parent) {
                if resolved.startAccessingSecurityScopedResource() {
                    return InstallFolderAccess(url: resolved, didStart: true)
                }
            } else {
                session.log.error("已存授权目录不对：书签是 \(resolved.path)，应为 \(parent.path)")
            }
        }

        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = parent
        panel.prompt = strings.authPanelPrompt
        panel.message = strings.format(strings.authPanelMessage, [configuration.appName])
        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        // 必须就是当前 App 所在目录（选别处换不到原位）
        guard UpdateInstaller.isSameDirectory(url, parent) else {
            session.log.error("授权目录不对：选的是 \(url.standardizedFileURL.resolvingSymlinksInPath().path)，应为 \(parent.standardizedFileURL.resolvingSymlinksInPath().path)")
            return nil
        }
        if let data = try? url.bookmarkData(options: [.withSecurityScope],
                                            includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(data, forKey: configuration.installFolderBookmarkKey)
        }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        return InstallFolderAccess(url: url, didStart: true)
    }

    private nonisolated static func resolveBookmark(_ data: Data) -> URL? {
        var isStale = false
        return try? URL(resolvingBookmarkData: data, options: [.withSecurityScope],
                        relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    /// 启动新版本，**确认新进程真的起来了**再退出当前进程。
    /// `openApplication` 报错为 nil 不算数：未公证 App 首次启动会被 Gatekeeper 评估 / 拦下，
    /// 所以隔一会儿查一下进程列表（bundle id + 可执行路径）；没起来就用备份回滚旧版本；
    /// 回滚失败则保留备份并在提示 / 日志里给出恢复路径。
    @MainActor
    private func relaunch(at appURL: URL, backupURL: URL, quarantineRemaining: Int = 0,
                          access: InstallFolderAccess, runningApp: URL) {
        // 当前实例若是 AppTranslocation 只读副本：挂载点还被自己占着，
        // 直接 open 带 quarantine 的新版本 → LaunchServices 想卸载旧挂载点 → EBUSY(16) →「无法打开 (-47)」
        if UpdateInstaller.relaunchPlan(runningApp: runningApp) == .delayedOpen {
            scheduleDetachedOpen(at: appURL, backupURL: backupURL, access: access)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let ourPID = ProcessInfo.processInfo.processIdentifier
        let ourBundleID = configuration.bundleIdentifier.isEmpty ? Bundle.main.bundleIdentifier : configuration.bundleIdentifier
        // 新进程可执行路径校验：同 bundle id 的旧进程不算新版本起来了
        let expectedExecutableURL = Bundle(url: appURL)?.executableURL
            ?? appURL.appendingPathComponent("Contents/MacOS/\(Bundle.main.executableURL?.lastPathComponent ?? configuration.appName)")
        let policy = configuration.policy
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.session.log.error("重启新版本失败: \(error.localizedDescription)")
                    self.handleRelaunchFailure(appURL: appURL, backupURL: backupURL)
                    access.stop()
                    return
                }
                // 带 quarantine 时需要等用户过 Gatekeeper（可能去系统设置点「仍要打开」），多给点时间
                let timeout: TimeInterval = quarantineRemaining > 0 ? policy.relaunchQuarantineTimeout : policy.relaunchTimeout
                let deadline = Date().addingTimeInterval(timeout)
                self.waitForNewInstance(ourPID: ourPID, ourBundleID: ourBundleID,
                                        expectedExecutableURL: expectedExecutableURL,
                                        appURL: appURL, backupURL: backupURL,
                                        deadline: deadline, access: access)
            }
        }
    }

    /// 当前实例在 AppTranslocation 里时：用 /bin/sh 起一个「等 2 秒再 open」的子进程，自己先退出。
    /// 沙盒里实测可以起 /bin/sh、子进程能活到父进程退出之后；挂载点随自己退出释放，新版本才打得开。
    @MainActor
    private func scheduleDetachedOpen(at appURL: URL, backupURL: URL, access: InstallFolderAccess) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 路径作为位置参数 "$1" 传入，不拼进 shell 命令串：路径里有 " / $() / 反引号也不会被当成命令执行
        process.arguments = ["-c", "sleep 2; exec /usr/bin/open \"$1\"", "sh", appURL.path]
        do {
            try process.run()
            session.log.info("当前实例在 AppTranslocation：延迟打开新版本，旧实例先退出腾挂载点（旧版备份保留在 \(backupURL.path)，新版确认启动前不会被清理）")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                access.stop()
                exit(0)
            }
        } catch {
            session.log.error("延迟打开新版本失败: \(error.localizedDescription)")
            handleRelaunchFailure(appURL: appURL, backupURL: backupURL)
            access.stop()
        }
    }

    /// 轮询等新实例起来；起来了确认备份并退出自己（单实例保护兜底），超时回滚旧版本。
    @MainActor
    private func waitForNewInstance(ourPID: pid_t, ourBundleID: String?,
                                    expectedExecutableURL: URL?,
                                    appURL: URL, backupURL: URL,
                                    deadline: Date, access: InstallFolderAccess) {
        let running = NSWorkspace.shared.runningApplications.map {
            (pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier,
             executableURL: $0.executableURL)
        }
        if UpdateInstaller.isRelaunched(ourPID: ourPID, bundleIdentifier: ourBundleID,
                                        expectedExecutableURL: expectedExecutableURL,
                                        running: running) {
            session.log.info("新版本已启动，旧进程退出")
            session.confirmBackup(backupURL)
            access.stop()
            NSApp.terminate(nil)
            return
        }
        if Date() >= deadline {
            session.log.error("重启新版本失败：新进程没有起来（可能被 Gatekeeper 拦下），尝试回滚旧版本")
            handleRelaunchFailure(appURL: appURL, backupURL: backupURL)
            access.stop()
            return
        }
        let poll = configuration.policy.relaunchPollInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + poll) { [weak self] in
            MainActor.assumeIsolated {
                self?.waitForNewInstance(ourPID: ourPID, ourBundleID: ourBundleID,
                                         expectedExecutableURL: expectedExecutableURL,
                                         appURL: appURL, backupURL: backupURL,
                                         deadline: deadline, access: access)
            }
        }
    }

    /// 新版本没能启动：优先用安装时的备份回滚旧版本；回滚也失败时保留备份并提示恢复路径
    @MainActor
    private func handleRelaunchFailure(appURL: URL, backupURL: URL) {
        if session.rollback(backupURL: backupURL, to: appURL) {
            session.log.info("新版本未能启动，已自动回滚到旧版本")
            showRelaunchRolledBackAlert()
        } else {
            session.log.error("新版本未能启动，回滚旧版本失败；旧版本备份保留在 \(backupURL.path)")
            showRelaunchFailedAlert(backupURL: backupURL)
        }
    }

    @MainActor
    private func showRelaunchRolledBackAlert() {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = strings.relaunchRolledBackTitle
        alert.informativeText = strings.relaunchRolledBackMessage
        alert.addButton(withTitle: strings.buttonOK)
        alert.runModal()
    }

    @MainActor
    private func showRelaunchFailedAlert(backupURL: URL) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = strings.relaunchFailedTitle
        alert.informativeText = strings.format(strings.relaunchFailedMessage, [backupURL.path, configuration.appName])
        alert.addButton(withTitle: strings.buttonOK)
        alert.runModal()
    }

    /// 自动安装走不通时的退路：Finder 里显示新 App，让用户自己拖（旧的手动流程）
    @MainActor
    private func fallbackToManualInstall(newApp: URL, reason: String) {
        NSWorkspace.shared.activateFileViewerSelecting([newApp])
        onStateChange?(.failed(message: reason))
        showAlert(
            title: strings.manualInstallTitle,
            message: reason + "\n\n" + strings.format(strings.manualInstallInstructions,
                                                      [configuration.appName, configuration.appName]),
            buttons: [strings.buttonOK]
        )
    }

    @MainActor
    private func showAlert(title: String, message: String, buttons: [String], primaryOpensReleases: Bool = false) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for title in buttons { alert.addButton(withTitle: title) }
        if alert.runModal() == .alertFirstButtonReturn, primaryOpensReleases {
            openReleasesPage()
        }
    }

    @MainActor
    private func openReleasesPage() {
        NSWorkspace.shared.open(releasesPageURL)
    }
}

/// 持有一次「App 所在目录」的 security-scoped 访问；用完后必须 stop()（幂等，配对 startAccessing）
@MainActor
final class InstallFolderAccess {
    private let url: URL
    private let didStart: Bool
    private var stopped = false

    init(url: URL, didStart: Bool) {
        self.url = url
        self.didStart = didStart
    }

    func stop() {
        guard didStart, !stopped else { return }
        stopped = true
        url.stopAccessingSecurityScopedResource()
    }
}
