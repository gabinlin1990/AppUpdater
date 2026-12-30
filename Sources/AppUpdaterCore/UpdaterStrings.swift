// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 L10n 双语文案，改造成宿主可整体替换的配置结构。
import Foundation

/// 更新器用到的全部用户可见文案。默认简体中文（整体替换 `UpdaterStrings()` 里任意字段即可定制）。
/// 带参数的文案用 `%@` 占位，按顺序传入参数即可（见 `UpdaterStrings.format`）。
public struct UpdaterStrings: Sendable, Equatable {
    // MARK: - Core 错误描述

    public var errorChecksumMismatch: String
    public var errorUnzipFailed: String
    public var errorBundleMismatch: String
    public var errorSignatureInvalid: String
    public var errorSourceConflict: String
    public var errorInsecureURL: String
    public var errorDownloadTooLarge: String
    public var errorResponseTooLarge: String
    public var installErrorBundleIDMismatch: String
    public var installErrorStagingFailed: String
    public var installErrorCannotReplace: String
    /// %@ = 备份路径
    public var installErrorRollbackFailed: String

    // MARK: - 进度阶段

    /// %@ = 已下载（如 12.3 MB）、%@ = 总大小、%@ = 百分比
    public var progressDownloadingWithTotal: String
    /// %@ = 已下载
    public var progressDownloadingReceived: String
    public var progressVerifying: String
    public var progressUnzipping: String
    public var progressInstalling: String

    // MARK: - 检查中 HUD

    public var checkingUpdates: String

    // MARK: - 「发现新版本」面板

    public var notesWindowTitle: String
    /// %@ = 目标版本
    public var notesTitle: String
    /// %@ = 当前版本、%@ = 目标版本
    public var notesSubtitle: String
    /// %@ = 当前版本、%@ = 目标版本、%@ = 版本数
    public var notesSubtitleMulti: String
    public var notesEmpty: String
    public var buttonLater: String
    public var buttonInstall: String
    public var buttonOpenReleases: String
    public var buttonSkipVersion: String
    public var buttonDontRemind: String
    /// %@ = 版本号
    public var skipVersionTooltip: String
    public var dontRemindTooltip: String

    // MARK: - 下载进度面板

    public var progressWindowTitle: String
    /// %@ = 目标版本
    public var progressTitle: String
    public var progressBarLabel: String
    /// %@ = 下载源显示名
    public var downloadSourceLabel: String
    public var buttonCancel: String

    // MARK: - 提示框

    public var upToDateTitle: String
    /// %@ = 当前版本
    public var upToDateMessage: String
    public var buttonOK: String
    public var checkFailedTitle: String
    public var checkFailedMessage: String
    /// %@ = 目标版本
    public var needsSystemTitle: String
    /// %@ = 最低系统版本、%@ = 当前系统版本
    public var needsSystemMessage: String
    public var downloadFailedTitle: String
    /// %@ = 下载源列表（如 GitHub / Gitee）
    public var triedDownloadSources: String

    // MARK: - 自动安装 / 目录授权 / 手动安装退路

    public var authPanelPrompt: String
    /// %@ = App 显示名
    public var authPanelMessage: String
    public var manualInstallTitle: String
    /// %@ = App 显示名（出现两次）
    public var reasonTranslocated: String
    /// %@ = App 显示名
    public var reasonFolderAccess: String
    /// %@ = App 显示名（出现两次）
    public var manualInstallInstructions: String
    public var relaunchRolledBackTitle: String
    public var relaunchRolledBackMessage: String
    public var relaunchFailedTitle: String
    /// %@ = 备份路径、%@ = App 显示名
    public var relaunchFailedMessage: String

    // MARK: - 菜单 / 设置

    public var menuCheckForUpdates: String
    public var settingsAutoCheckLabel: String
    public var settingsCheckNowButton: String
    /// %@ = 版本号、%@ = 构建号
    public var settingsVersionFormat: String
    public var settingsAutoCheckHint: String
    public var settingsStatusChecking: String
    public var settingsStatusUpToDate: String
    public var settingsStatusFailed: String

    /// 默认文案：简体中文（与 tShot 的默认中文文案保持一致）
    public init() {
        errorChecksumMismatch = "更新包校验失败（SHA-256 不匹配），已取消。"
        errorUnzipFailed = "无法解压更新包。"
        errorBundleMismatch = "更新包里的 App 与当前应用不匹配。"
        errorSignatureInvalid = "更新信息签名校验失败，已取消。"
        errorSourceConflict = "多个更新源对同一版本给出的信息不一致，已取消。"
        errorInsecureURL = "更新包下载地址不是 HTTPS，已拒绝。"
        errorDownloadTooLarge = "更新包超过允许的最大体积，已取消下载。"
        errorResponseTooLarge = "更新信息超过允许的最大体积，已取消。"
        installErrorBundleIDMismatch = "更新包和当前版本不是同一个 App，已取消安装。"
        installErrorStagingFailed = "准备更新文件失败（磁盘空间不足？）。"
        installErrorCannotReplace = "无法替换当前 App（可能没有该目录的写入权限）。"
        installErrorRollbackFailed = "无法替换当前 App，且自动恢复旧版本失败。旧版本备份保留在：%@"

        progressDownloadingWithTotal = "已下载 %@ / %@（%@）"
        progressDownloadingReceived = "已下载 %@"
        progressVerifying = "正在校验更新包…"
        progressUnzipping = "正在解压更新包…"
        progressInstalling = "正在安装，完成后会自动重启…"

        checkingUpdates = "正在检查更新…"

        notesWindowTitle = "发现新版本"
        notesTitle = "发现新版本 %@"
        notesSubtitle = "当前版本 %@ → %@"
        notesSubtitleMulti = "当前版本 %@ → %@（含 %@ 个版本的更新说明）"
        notesEmpty = "本次更新没有附带说明。"
        buttonLater = "稍后"
        buttonInstall = "下载并安装"
        buttonOpenReleases = "打开发布页"
        buttonSkipVersion = "跳过此版本"
        buttonDontRemind = "不再提醒"
        skipVersionTooltip = "不再自动提示 %@ 这个版本；出了更新的版本仍会提醒"
        dontRemindTooltip = "关闭自动更新提醒；手动「检查更新…」仍可用，可在 设置 → 更新 重新开启"

        progressWindowTitle = "下载更新"
        progressTitle = "正在下载更新 %@"
        progressBarLabel = "下载进度"
        downloadSourceLabel = "下载源：%@"
        buttonCancel = "取消"

        upToDateTitle = "已是最新版本"
        upToDateMessage = "当前版本 %@"
        buttonOK = "好"
        checkFailedTitle = "检查更新失败"
        checkFailedMessage = "可能是网络问题，可以打开发布页手动查看最新版本。"
        needsSystemTitle = "发现新版本 %@"
        needsSystemMessage = "这个版本需要 macOS %@，当前系统是 %@。"
        downloadFailedTitle = "下载更新失败"
        triedDownloadSources = "已尝试下载源：%@"

        authPanelPrompt = "授权更新"
        authPanelMessage = "选择 %@ 所在的文件夹，授权它自动安装新版本（只需授权一次）"
        manualInstallTitle = "新版本已下载"
        reasonTranslocated = "当前运行的 %@ 在系统的只读临时位置（App Translocation，常见于从下载目录直接双击打开）。请把 Finder 里的 %@ 拖到「应用程序」文件夹，然后从「应用程序」里打开，之后就能一键更新了。"
        reasonFolderAccess = "需要授权访问 %@ 所在文件夹才能自动安装（选「应用程序」文件夹即可，之后更新就不用再授权了）。"
        manualInstallInstructions = "请把 Finder 里的 %@ 拖到「应用程序」文件夹覆盖旧版（系统会询问一次是否替换），然后重新打开 %@。"
        relaunchRolledBackTitle = "新版本未能启动，已恢复旧版本"
        relaunchRolledBackMessage = "macOS 可能拦下了新版本的第一次启动。\n\n已自动恢复到当前版本，你可以稍后再次检查更新。"
        relaunchFailedTitle = "新版本未能启动"
        relaunchFailedMessage = "新版本没有启动起来，自动恢复旧版本也失败了。\n\n旧版本备份保留在：\n%@\n\n请把备份里的 %@ 拖回「应用程序」文件夹，或重新下载安装。"

        menuCheckForUpdates = "检查更新…"
        settingsAutoCheckLabel = "自动检查更新"
        settingsCheckNowButton = "检查更新…"
        settingsVersionFormat = "版本 %@（%@）"
        settingsAutoCheckHint = "每 24 小时最多自动检查一次；关闭后仍可手动检查。"
        settingsStatusChecking = "正在检查更新…"
        settingsStatusUpToDate = "已是最新版本"
        settingsStatusFailed = "检查更新失败"
    }

    /// 英文文案（与 tShot 的英文表一致）
    public static let english: UpdaterStrings = {
        var s = UpdaterStrings()
        s.errorChecksumMismatch = "The update package failed verification (SHA-256 mismatch)."
        s.errorUnzipFailed = "Could not unzip the update package."
        s.errorBundleMismatch = "The app inside the update does not match this application."
        s.errorSignatureInvalid = "The update feed failed signature verification."
        s.errorSourceConflict = "The update sources disagree about the same version."
        s.errorInsecureURL = "The update download URL is not HTTPS; the update was rejected."
        s.errorDownloadTooLarge = "The update package exceeds the maximum allowed size; the download was cancelled."
        s.errorResponseTooLarge = "The update metadata exceeds the maximum allowed size; the update was cancelled."
        s.installErrorBundleIDMismatch = "The update package is a different app; installation was cancelled."
        s.installErrorStagingFailed = "Couldn't stage the update files (out of disk space?)."
        s.installErrorCannotReplace = "Couldn't replace the current app (no write permission for its folder?)."
        s.installErrorRollbackFailed = "Couldn't replace the current app, and restoring the previous version failed. Your previous version is backed up at: %@"

        s.progressDownloadingWithTotal = "Downloaded %@ of %@ (%@)"
        s.progressDownloadingReceived = "Downloaded %@"
        s.progressVerifying = "Verifying the update package…"
        s.progressUnzipping = "Unzipping the update package…"
        s.progressInstalling = "Installing — the app will relaunch when it's done…"

        s.checkingUpdates = "Checking for Updates…"

        s.notesWindowTitle = "Update Available"
        s.notesTitle = "Update Available: %@"
        s.notesSubtitle = "Current version %@ → %@"
        s.notesSubtitleMulti = "Current version %@ → %@ (notes for %@ versions)"
        s.notesEmpty = "No update notes were provided."
        s.buttonLater = "Later"
        s.buttonInstall = "Download & Install"
        s.buttonOpenReleases = "Open Releases Page"
        s.buttonSkipVersion = "Skip This Version"
        s.buttonDontRemind = "Don't Remind Again"
        s.skipVersionTooltip = "Stop prompting for %@ automatically; newer versions will still be announced"
        s.dontRemindTooltip = "Turn off automatic update reminders; manual Check for Updates still works and can be re-enabled in Settings → Updates"

        s.progressWindowTitle = "Download Update"
        s.progressTitle = "Downloading Update %@"
        s.progressBarLabel = "Download progress"
        s.downloadSourceLabel = "Download source: %@"
        s.buttonCancel = "Cancel"

        s.upToDateTitle = "You're Up to Date"
        s.upToDateMessage = "Current version %@"
        s.buttonOK = "OK"
        s.checkFailedTitle = "Update Check Failed"
        s.checkFailedMessage = "This may be a network issue. You can open the releases page to check manually."
        s.needsSystemTitle = "Update Available: %@"
        s.needsSystemMessage = "This version requires macOS %@; you are on %@."
        s.downloadFailedTitle = "Update Download Failed"
        s.triedDownloadSources = "Tried download sources: %@"

        s.authPanelPrompt = "Allow Update"
        s.authPanelMessage = "Choose the folder that contains %@ to let it install updates automatically (only asked once)"
        s.manualInstallTitle = "New Version Downloaded"
        s.reasonTranslocated = "The running %@ is at a read-only App Translocation location (usually because it was opened straight from Downloads). Drag %@ from Finder into the Applications folder and open it from there — updates will install in one click afterwards."
        s.reasonFolderAccess = "Access to the folder containing %@ is needed to install automatically (choose the Applications folder; you'll only be asked once)."
        s.manualInstallInstructions = "Drag the new %@ from Finder into the Applications folder to replace the old version (macOS will ask once), then reopen %@."
        s.relaunchRolledBackTitle = "Update Couldn't Launch — Previous Version Restored"
        s.relaunchRolledBackMessage = "macOS may have blocked the first launch of the new version.\n\nThe previous version has been restored automatically. You can check for updates again later."
        s.relaunchFailedTitle = "Update Couldn't Launch"
        s.relaunchFailedMessage = "The new version failed to start, and automatic rollback also failed.\n\nYour previous version is backed up at:\n%@\n\nMove %@ from that backup back into Applications, or download the update again."

        s.menuCheckForUpdates = "Check for Updates…"
        s.settingsAutoCheckLabel = "Automatically check for updates"
        s.settingsCheckNowButton = "Check for Updates…"
        s.settingsVersionFormat = "Version %@ (%@)"
        s.settingsAutoCheckHint = "Checks at most once every 24 hours; manual checks still work when turned off."
        s.settingsStatusChecking = "Checking for Updates…"
        s.settingsStatusUpToDate = "You're up to date"
        s.settingsStatusFailed = "Update check failed"
        return s
    }()

    /// 按顺序替换 `%@` 占位符（不受 locale / 格式符转义影响；缺参数保留占位符）。
    public func format(_ template: String, _ args: [String] = []) -> String {
        Self.format(template, args)
    }

    public static func format(_ template: String, _ args: [String] = []) -> String {
        guard !args.isEmpty, template.contains("%@") else { return template }
        var result = ""
        var rest = template[...]
        var index = 0
        while let range = rest.range(of: "%@") {
            result += rest[..<range.lowerBound]
            if index < args.count {
                result += args[index]
                index += 1
            } else {
                result += "%@"
            }
            rest = rest[range.upperBound...]
        }
        result += rest
        return result
    }
}
