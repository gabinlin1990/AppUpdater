// 更新替换前后的进程守护（AppWatchdog）处理：
// 替换目标 App 之前 best-effort 停掉它的守护 agent（`launchctl bootout`）+ 清掉旧主进程残留的
// `running.json` 标记，避免守护在「旧版已退出 / 新版还没起来」的空档把旧版拉起、或把这次替换误计成
// 一次异常退出；替换 / 回滚失败后给宿主一个重新登记守护的回调。
//
// 这两步都不是必须的：目标 App 没带守护（bundle 内没有 `Contents/Library/LaunchAgents/*.watchdog.plist`）
// 时是**纯 no-op**（不跑 launchctl、不碰文件），不抛错、不影响现有更新流程；kill / launchctl 失败也只记日志。
import Foundation
import AppWatchdog

/// 更新替换的守护处理（可注入，便于单测）。
public protocol WatchdogReplacementHandling: Sendable {
    /// 真正替换目标 App 之前调用。Best-effort：不抛错。返回报告（nil = 没有动作：开关关掉 / 目标没有守护）。
    func prepareForReplacement(appAt appURL: URL, runningPID: Int32) -> WatchdogMaintenanceReport?
    /// 安装 / 替换失败（含自动回滚成功）后调用：让宿主重新登记守护（默认 no-op）。
    func restoreAfterFailedReplacement()
}

/// 默认实现：委托给 AppWatchdog 的 `WatchdogMaintenance`（`import AppWatchdog`）。
///
/// - `isEnabled == false`（宿主配置 `preparesWatchdogForReplacement = false`）→ 全部 no-op。
/// - 目标 App bundle 里没有守护 plist → no-op：不执行 `launchctl`、不读写任何文件。
/// - 有守护 plist → `WatchdogMaintenance.prepareForReplacement(appAt:runningPID:)`：
///   ① best-effort `launchctl bootout gui/<uid>/<label>`（失败 / 未登记只记退出码，不抛错）
///   ② 只删「owner pid 等于 `runningPID` 或 owner 已死」的 `running.json`（`state.json` 不碰）。
/// 替换成功后由新 App 自己启动时（`WatchdogController.applicationDidFinishLaunching`）按指纹重新登记；
/// 这里不写标记、不登记。失败 / 回滚后调 `restore`（宿主传 `watchdog.refreshRegistrationStatus` 之类）。
public struct AppWatchdogReplacementHandler: WatchdogReplacementHandling {
    /// 是否启用替换前处理（宿主配置 `preparesWatchdogForReplacement`）
    public let isEnabled: Bool
    /// 失败 / 回滚后重新登记守护的回调（宿主配置 `restoreWatchdogAfterFailedReplacement`）；nil = 不处理
    public let restore: (@Sendable () -> Void)?
    /// 测试注入：执行一条 `launchctl` 命令并返回退出码（默认真跑 `Process`）
    public let runCommand: @Sendable (WatchdogCommand) -> Int32
    /// 测试注入：判断 pid 是否存活（默认 `kill(pid, 0)`）
    public let isProcessAlive: @Sendable (Int32) -> Bool
    /// 测试注入：`~/Library/Application Support` 的位置（默认 nil = 真实用户目录）
    public let applicationSupportDirectory: URL?

    public init(isEnabled: Bool = true,
                restore: (@Sendable () -> Void)? = nil,
                runCommand: @escaping @Sendable (WatchdogCommand) -> Int32 = { WatchdogCommandRunner.live.run($0) },
                isProcessAlive: @escaping @Sendable (Int32) -> Bool = { WatchdogProcessProbe.isAlive(pid: $0) },
                applicationSupportDirectory: URL? = nil) {
        self.isEnabled = isEnabled
        self.restore = restore
        self.runCommand = runCommand
        self.isProcessAlive = isProcessAlive
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    public func prepareForReplacement(appAt appURL: URL, runningPID: Int32) -> WatchdogMaintenanceReport? {
        guard isEnabled else { return nil }
        // 没有守护 plist 的 App：不做任何事（不跑 launchctl、不碰 Application Support）
        guard WatchdogMaintenance.hasWatchdog(appAt: appURL) else { return nil }
        let runner = WatchdogCommandRunner(run: runCommand)
        return WatchdogMaintenance.prepareForReplacement(
            appAt: appURL,
            runningPID: runningPID,
            commandRunner: runner,
            isProcessAlive: isProcessAlive,
            applicationSupportDirectory: applicationSupportDirectory
        )
    }

    public func restoreAfterFailedReplacement() {
        guard isEnabled else { return }
        restore?()
    }
}

/// 什么都不做的实现（宿主明确关闭守护处理 / 单测占位）。
public struct NoopWatchdogReplacementHandler: WatchdogReplacementHandling {
    public init() {}
    public func prepareForReplacement(appAt appURL: URL, runningPID: Int32) -> WatchdogMaintenanceReport? { nil }
    public func restoreAfterFailedReplacement() {}
}
