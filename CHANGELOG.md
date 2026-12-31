# Changelog

## 0.2.0 — 2026-12-31

依赖同一作者的 [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0`（`exact`，`Package.resolved` 锁 revision `7cd2c628d794263caf27f20389db78cf9a7b2eb4`）：更新替换前停掉目标 App 的守护 agent + 清旧主进程的 running 标记。

### 新增

- `Package.swift`：唯一外部依赖 `.package(url: "https://github.com/gabinlin1990/AppWatchdog.git", exact: "0.1.0")`，`AppUpdaterCore` 加 `product AppWatchdog`（`AppUpdaterUI` 不直接依赖）。
- `WatchdogReplacementHandling`（协议）：`prepareForReplacement(appAt:runningPID:) -> WatchdogMaintenanceReport?` / `restoreAfterFailedReplacement()`。
- `AppWatchdogReplacementHandler`（默认）：委托 `WatchdogMaintenance.prepareForReplacement(appAt:runningPID:)`（best-effort `launchctl bootout gui/<uid>/<label>` + 只删 owner pid == `runningPID` 或 owner 已死的 `running.json`，`state.json` 不碰）；目标 bundle 没有 `Contents/Library/LaunchAgents/*.watchdog.plist` 时纯 no-op（不跑 launchctl、不碰文件）；`runCommand` / `isProcessAlive` / `applicationSupportDirectory` 可注入。
- `NoopWatchdogReplacementHandler`。
- `AppUpdaterConfiguration`：`preparesWatchdogForReplacement`（默认 `true`）、`restoreWatchdogAfterFailedReplacement`（默认 `nil`；回滚后重新登记守护的宿主回调，如 `watchdog.refreshRegistrationStatus`）。
- `UpdateSession`：`watchdog` 属性 + init 参数 `watchdog:`（默认按配置构造 `AppWatchdogReplacementHandler`）；`install(newApp:replacing:verifySignature:runningPID:)`（默认 `runningPID = getpid()`）在 `installer.install` **之前**调 `prepareForReplacement`，安装抛错时调 `restoreAfterFailedReplacement` 后原样抛出原错误；`rollback(backupURL:to:verifySignature:)` 成功后调 `restoreAfterFailedReplacement`。
- 测试 `WatchdogReplacementTests` 13 项：调用时机（prepare 时目标仍是旧版、目录里还没有暂存目录）、默认 pid、失败 / 回滚失败 / 回滚成功的 restore 调用、开关关掉 no-op、无守护 plist no-op、bundle 内 plist 的 `Label`、只删匹配 / 已死 owner 的 running 标记、bootout 非 0 不阻断安装。总计 82 个 XCTest。

### 文档

- `README.md`：依赖说明、`AppWatchdog` 配合流程、配置表两行、Core API「替换前的守护处理」、测试计数 69 → 82、限制（真机 `launchctl bootout` / 真机替换未验）。

## 0.1.0 — 2026-12-30

首个版本：从 tShot 已验证的自研更新器抽取的可复用 SwiftPM 包（Core + UI，69 个 XCTest，零第三方依赖）。
