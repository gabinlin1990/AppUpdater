# AppUpdater

macOS 应用自研更新器，抽自 [tShot](https://github.com/gabinlin1990/tShot) 已在真机多版本验证过的更新实现，独立成一个可复用的 SwiftPM 包（Apache-2.0）。唯一外部依赖是同一作者的 [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog)（固定 `0.1.0`，同样无第三方依赖）：更新替换前 best-effort 停掉目标 App 的守护 agent（`launchctl bootout`）+ 清旧主进程的 running 标记（没有守护的 App 是纯 no-op）；其余只用系统框架：`Foundation` / `CryptoKit` / `Security` / `AppKit`。

- **AppUpdaterCore**：纯逻辑（不 import AppKit / SwiftUI）——appcast 解析与 Ed25519 验签、GitHub + Gitee 多源竞速、多镜像并发下载 + SHA-256 校验、zip 清单安全检查、ditto 解压与代码签名校验、原位替换安装 / 备份 / 回滚、提醒偏好持久化、下载进度聚合。
- **AppUpdaterUI**：AppKit 层——「发现新版本」面板、下载进度面板、「正在检查更新…」HUD、更新说明 markdown-lite 排版、`UpdaterController` 全流程总控（下载/安装/重启/回滚/弹窗）、设置页模型与视图。

版本要求：macOS 14+，Swift 6 工具链（Swift 5 语言模式）。

---

## 快速接入

`Package.swift`：

```swift
dependencies: [
    // 开发期用本地路径；正式用 git URL + tag/分支
    .package(path: "../AppUpdater"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "AppUpdaterCore", package: "AppUpdater"),
        .product(name: "AppUpdaterUI", package: "AppUpdater"),
    ]),
]
```

宿主只需要提供一个 `AppUpdaterConfiguration`（应用名、更新源、Ed25519 公钥），剩下的交给 `UpdateSession`（无界面 async 入口）或 `UpdaterController`（带 AppKit 弹窗的全流程总控）：

```swift
import AppUpdaterCore
import AppUpdaterUI

let configuration = AppUpdaterConfiguration(
    appName: "MyApp",
    bundleIdentifier: "io.github.example.MyApp",
    // 主源 GitHub（/releases/latest/download/appcast.json）+ 可选 Gitee 镜像（latest Release API）
    sources: [
        .github(owner: "example", repo: "MyApp"),
        .gitee(owner: "example", repo: "MyApp"),
    ],
    // Ed25519 公钥（base64 原始 32 字节）。对应私钥只留在发版机器上，不进仓库。
    publicKeyBase64: "<base64 32-byte Ed25519 public key>",
    // 可选：显式指定期望 Team；nil = 自动读当前运行 App 的签名 Team
    // expectedTeamIdentifier: "ABCDE12345",
    // 仅本地调试构建：当前 App 无 Team 时允许 ad-hoc 新包（发布版必须 false）
    // allowAdHocInstall: true,
    // 仅本地调试：允许 http 下载地址 / 覆盖 appcast 到回环地址（发布版必须 false / nil）
    // allowInsecureHTTP: true,
    // debugAppcastOverrideURL: URL(string: "http://127.0.0.1:8000/appcast.json"),
)
let updater = UpdaterController(configuration: configuration)

// 1) 启动后 1.5s 调用：24h 内只自动检查一次；清理旧备份 / 残留暂存目录；确认已跑起来的新版本备份
DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { updater.autoCheckIfDue() }
// 2) 菜单「检查更新…」：updater.checkForUpdates() / updater.makeCheckForUpdatesMenuItem()
```

不使用内置 UI（比如自己画 SwiftUI 面板）时，直接依赖 `AppUpdaterCore` 并用 `UpdateSession`：

```swift
let session = UpdateSession(configuration: configuration)
let result = try await session.fetchFeed()                    // 多源竞速 + 验签（迟到源走 onLateOutcome）
if SemVer.isNewer(current: session.currentVersion, latest: result.feed.version) {
    let newApp = try await session.downloadAndPrepare(feed: result.feed)  // 下载 → SHA-256 → 解压 → bundle id → 代码签名 → 清 quarantine
    let installed = try session.install(newApp: newApp)       // 原位替换，旧版进备份（失败自动回滚）
    // 重启新版本并确认新进程起来后：session.confirmBackup(installed.backupURL)
    // 新版本没起来：session.rollback(backupURL: installed.backupURL, to: installed.appURL)
}
```

应用如果接了进程守护（[AppWatchdog](https://github.com/gabinlin1990/AppWatchdog)，bundle 里带 `Contents/Library/LaunchAgents/<bundleID>.watchdog.plist`），`session.install` / `rollback` 会自动在替换前 `launchctl bootout` 旧守护并清掉旧主进程的 `running.json`；回滚后想让旧版继续运行期间也有守护，加一行回调即可：

```swift
// WatchdogController 是宿主（旧版进程）的 AppWatchdog 控制器；不设置则回滚后旧版继续运行期间无守护，下次正常启动重新登记
configuration.restoreWatchdogAfterFailedReplacement = { [weak watchdog] in watchdog?.refreshRegistrationStatus() }
```

---

## AppUpdaterConfiguration 配置项

| 字段 | 默认 | 说明 |
|---|---|---|
| `appName` | 必填 | 应用显示名；派生默认 `signingTag` / `defaultsKeyPrefix` / `userAgent` / 备份与暂存前缀 |
| `bundleIdentifier` | `Bundle.main.bundleIdentifier` | 校验解压出的新包、生成代码签名 requirement |
| `runningAppURL` | `Bundle.main.bundleURL` | 当前运行的 .app；安装目标是它的原位（或 AppTranslocation 时回退 applicationsFolder 同名 App） |
| `sources` | 必填 | `[UpdateCheckSource]`：`.github(owner:repo:)` / `.gitee(owner:repo:apiBase:)` / `.appcast(URL)` / `.giteeLatestRelease(apiURL:)` |
| `publicKeyBase64` / `publicKey: Data` | 必填 | Ed25519 公钥；只存公钥，私钥不进仓库 |
| `signingTag` | `<appName>-appcast-v1` | 签名原文第一行（域分隔）；不同应用/不同密钥用不同 tag |
| `defaultsKeyPrefix` | `<appName>.update` | UserDefaults 键前缀：`.lastCheckedAt` / `.installFolderBookmark` / `.preferences.v1` |
| `defaults` | `.standard` | 偏好 / 检查时间 / 书签写入的 UserDefaults（测试可注入独立 suite） |
| `currentVersion` | 读 `CFBundleShortVersionString` | 当前版本获取方式 |
| `systemVersion` | `ProcessInfo.operatingSystemVersion` | 系统版本（minOS 兼容判断） |
| `expectedTeamIdentifier` | `nil` | 期望新包具备的 Team；nil = 启动时读取当前运行 App 的签名 Team 并缓存 |
| `allowAdHocInstall` | `false` | 当前 App 无 Team 时是否允许 ad-hoc 新包（**仅调试构建可 true**） |
| `allowInsecureHTTP` | `false` | 是否允许 http 下载地址（**仅本地 stub 调试可 true**） |
| `policy` | `UpdatePolicy()` | 上限与超时：下载 300 MiB、元数据 4 MiB、清单 1 MiB、条目 2000、解压 200 MiB / 2000 文件、备份清理 60s、自动检查 24h 等 |
| `temporaryDirectory` | `FileManager.default.temporaryDirectory` | 解压目录 / 下载 zip / 备份目录 |
| `applicationsFolder` | `/Applications` | AppTranslocation 时替换同名 App 的目标目录 |
| `userAgent` | `<appName>-Updater` | HTTP User-Agent |
| `strings` | `UpdaterStrings()`（简体中文） | 全部用户可见文案；`UpdaterStrings.english` 为英文；可逐字段覆盖 |
| `logHandler` | `nil` = `os.Logger` | `(UpdaterLogLevel, String) -> Void` 日志回调 |
| `debugAppcastOverrideURL` | `nil` | 回环地址调试覆盖（不验签、只查它）。**只在宿主 DEBUG 分支里设置** |
| `debugReleasesPageOverrideURL` | `nil` | 回环地址发布页覆盖 |
| `preparesWatchdogForReplacement` | `true` | 替换目标 App 前是否停用它的进程守护（AppWatchdog 的 `WatchdogMaintenance.prepareForReplacement`）：best-effort `launchctl bootout` + 清旧主进程 running 标记。目标 bundle 里没有 `Contents/Library/LaunchAgents/*.watchdog.plist` 时是纯 no-op（不跑 launchctl、不碰文件），没接守护的 App 不受影响 |
| `restoreWatchdogAfterFailedReplacement` | `nil` | 安装 / 替换失败（含自动回滚成功、旧版继续运行）后重新登记守护的回调，一般传宿主 `watchdog.refreshRegistrationStatus`；nil = 不处理（旧版继续运行期间没有守护，下次正常启动重新登记） |

---

## AppUpdaterCore 公共 API 一览

**版本 / 模型**

- `SemVer`：版本解析与比较（支持 `v` 前缀、`1.2` 补 0、忽略 `-`/`+` 后缀；非法 → nil）；`SemVer.isNewer(current:latest:)`。
- `AppcastFeed`：`version / minOS / zipURL / sha256 / notes / history / zipMirrors / signature`；
  - `AppcastFeed.parse(_ data: Data) -> AppcastFeed?`（必需字段 / URL / 64 位 hex 严格校验，可选字段容错）
  - `signingPayload(signingTag:) -> Data`（与发版脚本逐字节一致，见下）
  - `notesSince(currentVersion:)`（跨版本更新说明，新→旧）
  - `isCompatible(withSystemVersion:)`（minOS）
  - `downloadURLs`（主地址 + 去重镜像）
- `AppcastVerifier`：`verify(_ feed:)` / `verify(feed:publicKeyBase64:signingTag:)`（CryptoKit `Curve25519.Signing`）。
- `UpdateSourceKind` / `UpdateCheckSource`（`.github(owner:repo:)`、`.gitee(owner:repo:)`、`.appcast(URL)`、`.giteeLatestRelease(apiURL:)`）。
- `GiteeReleaseLookup`：从 Gitee latest Release JSON 取 `appcast.json` 资产地址（只接受 https + 白名单主机 `gitee.com`，拒绝 userinfo）。
- `UpdateFeedSelection` / `UpdateLateSourceDecision`：多源合并（最高版本；同版本安全字段 `sha256`/`minOS` 必须一致，否则整次拒绝）、迟到源决策（upgrade / merge / conflict / ignore）。
- `UpdateSourceRace`：首源即出竞速（首个验签通过的 feed 立刻返回，迟到源走 `onLateOutcome`，全失败优先 `signatureInvalid`）。
- `UpdateDownloadPolicy` / `UpdateArchivePolicy` / `UpdatePolicy`：URL 白名单、体积 / 条目 / 解压上限。
- `UpdateCodeSignaturePolicy`：Team requirement 生成与 token 校验（防 requirement 注入）。
- `UpdateProgress`：`UpdateDownloadProgress`、`UpdateDownloadProgressAggregator`、`UpdateProgressPhase`、`UpdateProgressText`、`UpdateProgressReporter`（0.1s 节流、阶段推进、下载源切换回调）。
- `UpdatePreferences` / `UpdatePreferencesStore` / `UpdateReminderPolicy` / `VersionedSnapshotStore`（版本化 JSON 快照；损坏 / 未知版本 / 尾部垃圾 → 回退默认）。
- 错误：`AppUpdaterError`（checksumMismatch / unzipFailed / bundleMismatch / signatureInvalid / sourceConflict / insecureURL / downloadTooLarge / responseTooLarge）、`UpdateInstallError`（bundleIDMismatch / stagingFailed / cannotReplace / rollbackFailed(backupURL:)）；`localizedDescription(using: UpdaterStrings)` 支持自定义文案。

**安装 / 失败恢复**

- `UpdatePaths(appName:)`：`<appName>-update-backup-`、`.<appName>-update-staging-`、`.<appName>-backup-pending`、`<appName>-update-`、`<appName>-update-download-`（`appName = "tShot"` 时与 tShot 原命名逐字一致）。
- `UpdateInstaller(paths:)`：
  - `install(newApp:replacing:backupDirectory:verify:fileManager:)`：同目录隐藏暂存 → 验签 → 旧 App 挪进备份（写待确认标记）→ 再验签 → 原子换位；任一步失败回滚旧 App，回滚不成抛 `rollbackFailed(backupURL:)` 并保留备份。
  - `rollback(backupURL:to:verify:)`、`confirmBackup(_:)`、`isBackupPendingConfirmation(_:)`、`confirmPendingBackups(in:runningVersion:)`
  - `cleanupStaleBackups(in:olderThan:now:stagingParent:)`（待确认备份不删；顺带清过期解压目录 / `CFNetworkDownload_*` / 目标同目录残留暂存）
  - 静态：`isSameDirectory`、`isTranslocated`、`relaunchPlan(runningApp:)`（`.direct` / `.delayedOpen`）、`installTarget(runningApp:applicationsFolder:)`、`isRelaunched(ourPID:bundleIdentifier:expectedExecutableURL:running:)`、`otherInstancePIDs`、`stripQuarantine(from:)`（`XATTR_NOFOLLOW`，清不掉如实返回剩余数）、`isSafeArchiveEntry`、`isInside`（`realpath` 防软链逃逸）、`directoryContentStats`。

**网络 / 子进程（可注入）**

- `UpdateHTTPClient`（`fetchData` / `downloadFile`）默认 `URLSessionUpdateHTTPClient`（ephemeral URLSession，`UpdateBoundedDataFetcher` 有响应体上限，`UpdateFileDownload` 有 Content-Length + 累计字节上限，取消 → `CancellationError`）。
- `ArchiveTooling`（`listZipEntries` = `/usr/bin/unzip -Z1`，`extractZip` = `/usr/bin/ditto -x -k`）默认 `SystemArchiveTooling`；`CancelableProcess` 可取消子进程（输出有上限）。
- `CodeSignatureValidating` / `CodeSigningInfo` 默认 `SecurityCodeSignatureValidator`（`SecStaticCodeCreateWithPath` + `SecCodeCopySigningInformation` + `SecStaticCodeCheckValidity`，flags：全架构 + 嵌套代码 + 严格校验）。

**入口**

- `UpdateSession(configuration:network:archive:signatures:fileManager:watchdog:)`：
  - `fetchFeed(using:onLateOutcome:)` / `fetchFeed(kind:requireSignature:)` / `loadSource(_:)` / `decodeFeed(_:requireSignature:)` / `verifySignature(of:)`
  - `downloadAndVerify(_:reporter:)`（多镜像并发；首个 SHA-256 匹配者胜出并取消其余）
  - `unzipAndValidate(_:expectedBundleID:)`（清单安全 → 解压 → 大小 / 文件数上限 → `.app` 位于解压目录内 → bundle id → 代码签名 → 清 quarantine）
  - `downloadAndPrepare(feed:expectedBundleID:reporter:)`
  - `verifyCodeSignature(ofAppAt:expectedBundleID:)`
  - `install(newApp:replacing:verifySignature:runningPID:)`（替换前调 `watchdog.prepareForReplacement`，失败调 `restoreAfterFailedReplacement`）/ `rollback(backupURL:to:verifySignature:)`（成功后调 `restoreAfterFailedReplacement`）/ `confirmBackup(_:)` / `installTarget()`
  - `loadPreferences()` / `savePreferences(_:)` / `recordSkip(version:)` / `recordDisableReminders()` / `setAutoRemindersEnabled(_:)` / `lastCheckedAt()` / `markChecked(at:)` / `isAutoCheckDue(now:)`
  - `performStartupMaintenance(now:stagingParent:)`
  - `static validateZipListing(_:policy:)` / `static sha256Hex(ofFile:)` / `static loopbackURL(_:)`

**替换前的守护处理（AppWatchdog，可注入）**

- `WatchdogReplacementHandling`（协议）：`prepareForReplacement(appAt:runningPID:) -> WatchdogMaintenanceReport?` / `restoreAfterFailedReplacement()`。
- `AppWatchdogReplacementHandler`（默认，`import AppWatchdog`）：`isEnabled`（= `preparesWatchdogForReplacement`）+ `restore`（= `restoreWatchdogAfterFailedReplacement`）+ 测试注入点 `runCommand` / `isProcessAlive` / `applicationSupportDirectory`。
  - 目标 App bundle 没有 `Contents/Library/LaunchAgents/*.watchdog.plist` → 返回 nil，**纯 no-op**（不跑 `launchctl`、不碰 Application Support）；
  - 有 → `WatchdogMaintenance.prepareForReplacement(appAt:runningPID:)`：① best-effort `launchctl bootout gui/<uid>/<label>`（label = bundle 内 plist 的 `Label`，否则 `<bundleID>.watchdog`；失败 / 未登记只记退出码，不抛错）② 只删 owner pid 等于 `runningPID` 或 owner 已死的 `running.json`（`state.json` 不碰）。
- `NoopWatchdogReplacementHandler`：什么都不做。
- 更新流程里的时机：`UpdateSession.install` 在 `installer.install` **之前**调 `prepareForReplacement`（默认 `runningPID = getpid()`，即正在跑的旧版），安装抛错时调 `restoreAfterFailedReplacement` 再原样抛出原错误；`UpdateSession.rollback` 成功后调 `restoreAfterFailedReplacement`（回滚失败不调）。
- 替换成功后由新 App 自己启动时（`WatchdogController.applicationDidFinishLaunching`）按登记指纹重新登记 LaunchAgent，AppUpdater 不写标记、不登记。
- 宿主想让「回滚后旧版继续运行」期间也保住守护：`configuration.restoreWatchdogAfterFailedReplacement = { [weak watchdog] in watchdog?.refreshRegistrationStatus() }`（AppWatchdog 的 `WatchdogController`）；不设的话旧版继续运行期间没有守护，下次正常启动重新登记。
- 沙盒 / 非沙盒、AppTranslocation、备份回滚逻辑不受影响：维护动作只读目标 bundle、`Application Support`、`launchctl`，失败不阻断更新。

## AppUpdaterUI 公共 API 一览

- `UpdaterController`（`@MainActor`）：`autoCheckIfDue()`、`check(force:)` / `checkForUpdates()` / `menuCheckForUpdates()`、`makeCheckForUpdatesMenuItem()`；内部状态 `isChecking / isDownloading / isInstalling`，`onStateChange: (UpdaterState) -> Void`；`releasesPageURL`。负责：HUD、更新说明面板、进度面板（可取消；进入安装阶段忽略取消）、下载/解压、目录授权（`NSOpenPanel` + security-scoped bookmark，键 `<prefix>.installFolderBookmark`）、自动安装、起新版本并轮询 `NSWorkspace.runningApplications` 确认新进程（bundle id + 可执行路径）、失败回滚、AppTranslocation 延迟重启（`/bin/sh -c 'sleep 2; exec /usr/bin/open "$1"'` 后先退出）、退回手动安装（Finder 显示新 App）。
- `UpdaterNotesPanel`：固定 520×430 非模态浮层面板；选择 `install / openReleases / skipVersion / disableReminders / later`。
- `UpdaterProgressPanel`：420×156 进度面板（阶段文案 / 进度条 / 下载源 / 取消）。
- `UpdaterCheckingHUD`：手动检查时 0.15s 延迟出现的非激活小浮窗。
- `UpdaterNotesFormatter`：`attributedMarkdown(_:)` / `attributedNotes(entries:)`（`###` 标题 / `-` 列表 / `**加粗**` / `` `代码` ``）。
- `UpdaterSettingsModel`（`ObservableObject`，SwiftUI 可绑）：`automaticallyChecksForUpdates`（对应「不再提醒」反向开关）、`versionText`、`checkForUpdates()`、`hintText`、`autoCheckLabel`、`checkNowTitle`。
- `UpdaterSettingsView`（AppKit NSView）：复选框 + 提示 + 版本 + 检查按钮。

---

## appcast 协议与签名

`appcast.json`：

```json
{
  "version": "1.2.0",
  "minOS": "14.0",
  "zipURL": "https://github.com/<owner>/<repo>/releases/download/v1.2.0/MyApp-1.2.0.zip",
  "sha256": "<64 位小写 hex>",
  "notes": "最新版简短说明",
  "zipMirrors": ["https://gitee.com/<owner>/<repo>/releases/download/v1.2.0/MyApp-1.2.0.zip"],
  "history": [
    { "version": "1.2.0", "notes": "### 功能\n- ..." },
    { "version": "1.1.0", "notes": "- ..." }
  ],
  "signature": "<Ed25519 base64>"
}
```

签名原文（v1，逐字节）；`scripts/appcast-payload.py` 与 `AppcastFeed.signingPayload(signingTag:)` 生成同一份字节：

```
<signingTag>\n
<len(version)>:<version>\n
<len(minOS 或空串)>:<minOS>\n
<len(zipURL)>:<zipURL>\n
<len(sha256)>:<sha256>\n
<len(notes)>:<notes>\n
<len(zipMirrors)>:<count>\n
（每条 mirror：<len>:<url>\n）
<len(history)>:<count>\n
（每条 history：<len(version)>:<version>\n<len(notes)>:<notes>\n）
```

`len` 是 UTF-8 **字节数**（多字节中文按字节算）。`signature` 字段不参与签名。缺省 `minOS` 按空串参与。

签名工具（`scripts/appcast-sign.swift`，纯 CryptoKit，零依赖）：

```bash
# 生成密钥对（私钥 0600；stdout 打印可嵌进 App 配置的公钥 base64）
swift scripts/appcast-sign.swift generate-key ~/.config/myapp/appcast-signing-key
# 从 appcast.json 生成签名原文并签名
python3 scripts/appcast-payload.py build/release/appcast.json myapp-appcast-v1 /tmp/payload.bin
swift scripts/appcast-sign.swift sign ~/.config/myapp/appcast-signing-key /tmp/payload.bin   # 输出 base64 签名
```

测试向量（`Tests/AppUpdaterCoreTests/SignatureVectorTests.swift`）记录了用 `scripts/appcast-sign.swift` 对固定 appcast 产出的签名与逐字节原文，并按 base64 公钥验签；同一套 `appcast-payload.py` + CryptoKit 也验证过 tShot v1.0.82 的真实 `appcast.json`（20,309 字节签名原文、38 条 history，签名有效）。

> 注意：本机 macOS 的 CryptoKit Ed25519 签名带随机化（同一私钥 + 原文两次签名的 base64 不同），但都能用同一公钥验过；测试因此只断言「脚本签名可通过验签」，不要求两次签名逐字节相同。

---

## 安全模型（抽取自 tShot，全部保留）

- **appcast 验签**：Ed25519 公钥由宿主配置注入（不在库里硬编码）；签名覆盖全部字段；签名域标签 `signingTag` 隔离不同应用。
- **多源一致**：同版本 `sha256` / `minOS` 不一致 → 拒绝合并；迟到源只做提示 / 合并镜像，不替换已采用的安全字段。
- **HTTPS-only 下载**：生产路径拒绝非 https 下载地址；Gitee 资产地址只接受 https + `gitee.com` 白名单（拒绝 userinfo）。
- **体积上限**：下载 300 MiB（Content-Length 或累计字节超限即中止）、元数据 4 MiB、`unzip -Z1` 清单 1 MiB / 2000 条、解压后 200 MiB / 2000 文件。
- **zip 路径安全**：解压前检查清单，拒绝绝对路径 / `..` 上跳；解压后 `.app` 必须 `realpath` 落在解压目录内（防软链逃逸）。
- **代码签名（Security 框架）**：`identifier` 必须等于期望 bundle id；当前 App（或配置）有 Team → requirement `identifier "<bid>" and anchor apple generic and certificate leaf[subject.OU] = "<team>"`；当前 App 无 Team → 默认拒绝（fail-closed），仅 `allowAdHocInstall` 时退化为「签名有效 + identifier 一致」。
- **TOCTOU 双验签**：进入安装后对目标同目录暂存副本再验一次；旧 App 移走后、换位前再验一次。
- **回滚前验备份**：失败回滚 / 重启失败回滚前先验证备份仍是同一 Team 的有效旧版；回滚不成保留备份并给出路径。
- **quarantine**：验签通过后才清 `com.apple.quarantine`（`XATTR_NOFOLLOW`，不跟随软链清到包外）；清不干净如实返回剩余数，由调用方按「系统会弹 Gatekeeper 确认」等待更久。
- **备份生命周期**：待确认备份（`.xxx-backup-pending` 记录目标版本）在新版确认启动 / 新版自己起来按版本自动确认前不会被清理。

---

## 留在宿主 App 的部分（没有进库）

- 发版脚本与私钥：版本号递增、构建、签名、公证、zip、生成 `appcast.json`、GitHub/Gitee Release 上传、Gitee token 读取 —— 见 tShot 的 `scripts/release.sh` / `scripts/make-release.sh`（`appcast-payload.py` 与 `appcast-sign.swift` 已随本包提供）。
- 应用自己的文案翻译表（L10n）、外观体系（Palette / 浮动面板样式）、AccessibilityLabels：库里用精简的 `UpdaterStrings` + AppKit 默认外观。
- 入口接线：`AppDelegate` 启动延迟调 `autoCheckIfDue()`、菜单项、设置窗里的版本行 / 开关（用 `UpdaterSettingsModel` / `UpdaterSettingsView` 或自己排 UI）。
- 调试键的 `#if DEBUG` 开关：宿主决定是否把 `debugAppcastOverrideURL` / `allowInsecureHTTP` / `allowAdHocInstall` 设为非默认值。
- 沙盒 entitlements、签名身份、版本号字段（如 tShot 的 `MARKETING_VERSION` / tRequest 的 `Info.plist`）。
- 单实例收尾（`otherInstancePIDs` 只提供判定，什么时候收掉其它实例由宿主决定）。

### 从 tShot 迁移对照

| tShot 文件 | AppUpdater |
|---|---|
| `Domain/SemVer.swift` | `AppUpdaterCore/SemVer.swift` |
| `Domain/UpdateFeed.swift` | `AppcastFeed.swift`（`AppcastFeed` / `AppcastVerifier` / `UpdateDownloadPolicy` / `AppUpdaterError`） |
| `Domain/UpdateSources.swift` | `UpdateSource.swift`（`UpdateCheckSource` 可配置；`UpdateSourceRace` / `UpdateFeedSelection` / `GiteeReleaseLookup`） |
| `Domain/UpdateInstall.swift` | `UpdateInstall.swift`（`UpdatePaths` / `UpdateInstaller` 实例化 / `UpdateCodeSignaturePolicy` / `UpdateArchivePolicy` / `UpdateInstallError`） |
| `Domain/UpdatePreferencesStore.swift` | `UpdatePreferencesStore.swift`（持久化键由前缀派生） |
| `Domain/UpdateProgress.swift` | `UpdateProgress.swift`（文案走 `UpdaterStrings`） |
| `Domain/VersionedSnapshotStore.swift` | `VersionedSnapshotStore.swift` |
| `Flows/UpdateFileDownload.swift` | `UpdateFileDownload.swift`（`UpdateHTTPClient` 协议 + 默认 `URLSessionUpdateHTTPClient`） |
| `Flows/UpdateController.swift`（网络/解压/安装部分 + `CancelableProcess`） | `UpdateSession.swift` + `CancelableProcess.swift`（Security / Archive 可注入） |
| `Flows/UpdateController.swift`（UI 流程部分） | `AppUpdaterUI/UpdaterController.swift` |
| `Flows/UpdateProgressPanelController.swift` | `AppUpdaterUI/UpdaterProgressPanel.swift` |
| `Flows/UpdateCheckingHUD.swift` | `AppUpdaterUI/UpdaterCheckingHUD.swift`（不再依赖 tShot 的 FloatingPanel / PanelStyle） |
| `UI/UpdateNotesPanel.swift` | `AppUpdaterUI/UpdaterNotesPanel.swift` |
| `Domain/UpdateNotesFormatter.swift` + `L10n` 文案 | `AppUpdaterUI/UpdaterNotesFormatter.swift` + `AppUpdaterCore/UpdaterStrings.swift` |
| `SettingsWindowController` 更新区 | `AppUpdaterUI/UpdaterSettings.swift`（`UpdaterSettingsModel` / `UpdaterSettingsView`） |
| `Tests/Domain/UpdateTests.swift`（419 项断言） | `Tests/AppUpdaterCoreTests/*`（XCTest） |

注：`UpdateFeed.parse` 的规则、`signingPayload` 字段顺序、错误语义、常量数值均与 tShot 保持一致。`UpdateFeed.signature` / 路径前缀等 tShot 字面量改成 `appName` 派生，`appName = "tShot"` 时与原行为逐字一致。

---

## 测试

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

（如果 `xcode-select -p` 指向 CommandLineTools，需要 `DEVELOPER_DIR` 才能跑 XCTest；构建本身两者都可以。）

当前：**82 个 XCTest 全部通过**（69 个既有 + `WatchdogReplacementTests` 13 个），不联网（网络 / 解压 / 代码签名校验都用本地 stub 注入；守护测试用临时 bundle + 临时 Application Support + 假命令 runner，不真跑 `launchctl`）。覆盖：

- SemVer 解析 / 比较 / isNewer；appcast 解析与非法输入；下载 / 元数据 / 解压上限；错误文案（中 / 英 / 自定义）
- 跨版本 `notesSince`；markdown-lite 排版（UI 目标）；`UpdaterStrings` 全字段非空
- Gitee 资产解析与主机白名单；源工厂；镜像过滤去重；多源合并 / 冲突；迟到源决策；多源竞速（首源即出 / 全失败优先 signatureInvalid / 空源）
- Ed25519 验签：随机密钥 + 篡改各字段；**固定测试向量**（`appcast-sign.swift` 产出签名 + 逐字节原文）
- 安装：替换 / 备份待确认 / 确认 / 清理（备份、解压临时目录、`CFNetworkDownload_*`、目标目录暂存）/ 回滚 / 回滚失败保留备份 / verify 注入次数与顺序 / bundle id 不一致 / `isSameDirectory` / `stripQuarantine` / 清单条目安全 / 软链逃逸 / Translocation 目标选择 / 重启识别 / 单实例 PID
- 偏好：往返 / 损坏 / 未知版本 / 尾部垃圾 / 非法跳过版本 / 归一化；提醒策略
- 进度：单源 / 聚合 / 文案 / 阶段 / 上报口节流 / 校验失败退回 / 切源 / 下载失败切源
- `UpdateSession`（注入 stub）：多源竞速 + 验签、Gitee 流程、回环调试覆盖、镜像竞速与校验失败、非 HTTPS 拒绝、取消、流式 SHA-256、清单校验、软链逃逸 / 错 bundle id / 缺 .app、quarantine 清理、Team requirement / ad-hoc 策略、端到端 `downloadAndPrepare → install → rollback`、检查间隔、启动清理
- 守护替换处理（`WatchdogReplacementTests`）：替换前调 `prepare`（调用时目标还是旧版、目录里还没有暂存目录）、默认 `runningPID = getpid()`、安装失败 / 回滚失败也调 `restore` 且保留原错误、回滚成功调 `restore` 一次 / 回滚失败不调、开关关掉全程 no-op、无守护 plist 的 App 不跑 `launchctl` 不碰文件、bundle 内 plist 的 `Label` 决定 bootout 目标、`running.json` 只删「pid == runningPID 或 owner 已死」（`state.json` 不碰）、bootout 非 0 不阻断安装

---

## 限制 & 未验证

- **没有** 在沙盒（App Sandbox + entitlements）里跑过：目录授权 / bookmark / `NSOpenPanel` / 重启等待 等 `UpdaterController` 流程来自 tShot 已验证代码的照搬，但本包内只做了编译与单测，没有起 GUI 实机跑过。
- UI 层没有自动化测试（不起窗口）；`UpdaterNotesFormatter` 的排版有单测。
- 不做增量更新、不做签名/公证/打包、不自动改版本号、不自动推 Release。
- 没有清理 tShot 的 `FloatingPanel` 外观定制；HUD/进度面板用系统默认外观，Dark Mode 跟随系统。
- `ApplyUpdate` 的调试覆盖（`debugAppcastOverrideURL`）在库里**不会**自动受 `#if DEBUG` 保护 —— 由宿主只在调试构建里设置它；发布版不要传。
- 多源竞速里「迟到源补提示」的 UI 状态机（`UpdaterController`）只做了编译验证，没有实机验证。
- 替换前的守护处理（`WatchdogMaintenance.prepareForReplacement` → `launchctl bootout` + 清 `running.json`）只在单测里用**假命令 runner** + 临时 bundle / 临时 Application Support 验证过；真实 `.app` 上的 `launchctl bootout`、真机自更新替换后新 app 重新登记守护，都还没在真机跑过（归 AppWatchdog 的真机验收清单）。
- 依赖 AppWatchdog 固定 `0.1.0`（`Package.resolved` 锁 revision `7cd2c628…`）；升级需改 `Package.swift` 的 `exact` 并重跑 `swift package resolve`。宿主要求系统 `macOS 14+`（AppWatchdog 的 macOS 13 低限不构成限制）。
- 真实网络下载（GitHub / Gitee）未在测试中执行（只用本地 stub）；真实 Gitee API 响应格式按 tShot 的解析器（assets[].browser_download_url）处理。

---

## License

Apache License 2.0（见 `LICENSE`）。核心代码抽自 [tShot](https://github.com/gabinlin1990/tShot)（同样 Apache-2.0），每个迁移文件头部保留了出处说明。`tests` 里的 Ed25519 私钥是随机生成的测试夹具，与任何真实发版密钥无关。
