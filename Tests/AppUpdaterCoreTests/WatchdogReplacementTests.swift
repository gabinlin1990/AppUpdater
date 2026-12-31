import XCTest
import AppWatchdog
@testable import AppUpdaterCore

/// 更新替换前后的守护处理（AppWatchdog 的 `WatchdogMaintenance` 集成）：
/// 调用时机（替换前 / 失败后）、无守护时的 no-op、launchctl bootout + 清 running 标记、失败不阻断。
final class WatchdogReplacementTests: XCTestCase {
    private let fm = FileManager.default
    private let bundleID = "io.test.app"

    // MARK: - 测试辅助

    /// 记录调用顺序 / 参数的假 handler
    private final class RecordingWatchdog: WatchdogReplacementHandling, @unchecked Sendable {
        private let lock = NSLock()
        private var _prepared: [(app: URL, pid: Int32)] = []
        private var _restores = 0
        private var _events: [String] = []
        private var _markerWhenPrepared: String?
        private var _listingWhenPrepared: [String] = []
        var onPrepare: (@Sendable (URL, Int32) -> Void)?

        func prepareForReplacement(appAt appURL: URL, runningPID: Int32) -> WatchdogMaintenanceReport? {
            onPrepare?(appURL, runningPID)
            lock.lock()
            _prepared.append((appURL, runningPID))
            _events.append("prepare")
            lock.unlock()
            return WatchdogMaintenanceReport(bundleIdentifier: "io.test.app", label: "io.test.app.watchdog",
                                             appHasWatchdogPlist: true, bootoutExitCode: 0, removedMarkerPaths: [])
        }

        func restoreAfterFailedReplacement() {
            lock.lock()
            _restores += 1
            _events.append("restore")
            lock.unlock()
        }

        var prepared: [(app: URL, pid: Int32)] { lock.lock(); defer { lock.unlock() }; return _prepared }
        var restores: Int { lock.lock(); defer { lock.unlock() }; return _restores }
        var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
    }

    /// 线程安全的记录盒
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [T] = []
        func append(_ value: T) { lock.lock(); values.append(value); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private func makeConfig(tag: String) -> (AppUpdaterConfiguration, UserDefaults, URL) {
        let temp = makeTempDir("watchdog-\(tag)")
        let suite = "AppUpdaterTests.watchdog.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? self.fm.removeItem(at: temp)
        }
        let config = AppUpdaterConfiguration(
            appName: "TestApp",
            bundleIdentifier: bundleID,
            sources: [.github(owner: "example", repo: "TestApp")],
            publicKeyBase64: Data(repeating: 1, count: 32).base64EncodedString(),
            defaults: defaults,
            currentVersion: { "1.0.0" },
            temporaryDirectory: temp.appendingPathComponent("tmp", isDirectory: true),
            applicationsFolder: temp.appendingPathComponent("Applications", isDirectory: true)
        )
        try? fm.createDirectory(at: config.temporaryDirectory, withIntermediateDirectories: true)
        return (config, defaults, temp)
    }

    /// 造一对「旧 App / 新 App」放在同一个目录里（旧的在 apps/TestApp.app）
    private func makeOldAndNew(tag: String) -> (root: URL, appsDir: URL, oldApp: URL, newApp: URL) {
        let root = makeTempDir("watchdog-pair-\(tag)")
        addTeardownBlock { try? self.fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        try? fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: bundleID, marker: "old", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: bundleID, marker: "new", version: "2.0.0")
        return (root, appsDir, oldApp, newApp)
    }

    /// 给 App bundle 加守护 LaunchAgent plist（`Contents/Library/LaunchAgents/<fileName>`，默认 `<bundleID>.watchdog.plist`）
    private func addWatchdogPlist(to app: URL, label: String? = nil, fileName: String? = nil) {
        let dir = app.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let actualLabel = label ?? "\(bundleID).watchdog"
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(actualLabel)</string>
        <key>ProgramArguments</key><array><string>/bin/true</string></array>
        </dict></plist>
        """
        let name = fileName ?? "\(bundleID).watchdog.plist"
        try? plist.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// 在临时 Application Support 下写守护数据：`<support>/<bundleID>/watchdog/{running.json,state.json}`
    @discardableResult
    private func writeWatchdogFiles(support: URL, pid: Int32, state: String = "{\"schemaVersion\":1,\"abnormalExits\":[],\"paused\":false,\"relaunchCount\":2}") -> (running: URL, state: URL) {
        let dir = support.appendingPathComponent(bundleID, isDirectory: true).appendingPathComponent("watchdog", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let running = dir.appendingPathComponent("running.json")
        let stateURL = dir.appendingPathComponent("state.json")
        let marker = "{\"schemaVersion\":1,\"pid\":\(pid),\"startedAt\":0,\"version\":\"1.0.0\"}"
        try? marker.write(to: running, atomically: true, encoding: .utf8)
        try? state.write(to: stateURL, atomically: true, encoding: .utf8)
        return (running, stateURL)
    }

    // MARK: - 配置默认值

    func testConfigurationDefaults() {
        let (config, _, _) = makeConfig(tag: "defaults")
        XCTAssertTrue(config.preparesWatchdogForReplacement, "默认启用替换前停守护")
        XCTAssertNil(config.restoreWatchdogAfterFailedReplacement, "默认不提供恢复回调")
        let session = UpdateSession(configuration: config)
        let handler = session.watchdog as? AppWatchdogReplacementHandler
        XCTAssertNotNil(handler, "默认 handler 走 AppWatchdog 的 WatchdogMaintenance")
        XCTAssertEqual(handler?.isEnabled, true)
        XCTAssertNil(handler?.restore)
    }

    // MARK: - 调用时机（顺序）

    func testPrepareIsCalledBeforeTargetIsReplaced() throws {
        let (config, _, _) = makeConfig(tag: "order")
        let (_, appsDir, oldApp, newApp) = makeOldAndNew(tag: "order")
        let watchdog = RecordingWatchdog()
        let seen = Box<String>()
        let seenListing = Box<[String]>()
        watchdog.onPrepare = { appURL, _ in
            // prepare 被调用时：目标还是旧版，且目标目录里还没有暂存目录
            seen.append(marker(in: appURL))
            seenListing.append((try? FileManager.default.contentsOfDirectory(atPath: appsDir.path)) ?? [])
        }
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(), watchdog: watchdog)

        let result = try session.install(newApp: newApp, replacing: oldApp, verifySignature: false, runningPID: 4321)

        XCTAssertEqual(seen.all, ["old"], "替换前（prepare 时）目标还是旧版")
        XCTAssertEqual(seenListing.all, [["TestApp.app"]], "prepare 时目标目录还没有暂存目录（说明先停守护再动文件）")
        XCTAssertEqual(marker(in: oldApp), "new", "替换完成")
        XCTAssertEqual(marker(in: result.appURL), "new")
        XCTAssertEqual(watchdog.prepared.count, 1)
        XCTAssertEqual(watchdog.prepared.first?.app.standardizedFileURL.path, oldApp.standardizedFileURL.path, "目标是原位 App")
        XCTAssertEqual(watchdog.prepared.first?.pid, 4321, "传入 runningPID 原样传给维护 API")
        XCTAssertEqual(watchdog.restores, 0, "成功替换不调 restore（新版自己重新登记）")
        XCTAssertEqual(watchdog.events, ["prepare"])
    }

    func testDefaultRunningPIDIsCurrentProcess() throws {
        let (config, _, _) = makeConfig(tag: "pid")
        let (_, _, oldApp, newApp) = makeOldAndNew(tag: "pid")
        let watchdog = RecordingWatchdog()
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(), watchdog: watchdog)

        _ = try session.install(newApp: newApp, replacing: oldApp, verifySignature: false)

        XCTAssertEqual(watchdog.prepared.count, 1)
        XCTAssertEqual(watchdog.prepared.first?.pid, getpid(), "默认 runningPID = 当前进程（旧版正在跑）")
    }

    // MARK: - 失败 / 回滚路径

    func testInstallFailureCallsRestoreAndKeepsOriginalError() throws {
        let (config, _, _) = makeConfig(tag: "fail-bundleid")
        let (root, _, oldApp, _) = makeOldAndNew(tag: "fail-bundleid")
        let wrongApp = root.appendingPathComponent("wrong/TestApp.app", isDirectory: true)
        makeTestBundle(at: wrongApp, bundleID: "io.test.other", marker: "wrong", version: "2.0.0")
        let watchdog = RecordingWatchdog()
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(), watchdog: watchdog)

        XCTAssertThrowsError(try session.install(newApp: wrongApp, replacing: oldApp, verifySignature: false, runningPID: 99)) { error in
            XCTAssertEqual(error as? UpdateInstallError, .bundleIDMismatch, "原错误照旧抛出，不被守护恢复掩盖")
        }
        XCTAssertEqual(watchdog.events, ["prepare", "restore"], "先停守护，替换失败后调 restore")
        XCTAssertEqual(marker(in: oldApp), "old", "旧版原样未动")
    }

    func testInstallRollbackFailureCallsRestore() throws {
        let (config, _, _) = makeConfig(tag: "fail-rollback")
        let (_, _, oldApp, newApp) = makeOldAndNew(tag: "fail-rollback")
        let watchdog = RecordingWatchdog()
        let failingFM = FailingMoveFileManager()
        // 新 App 放不回原位（第 6 步失败）且回滚（旧 App 放回原位）也失败 → rollbackFailed
        failingFM.failingDestinationPath = oldApp.standardizedFileURL.path
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(),
                                    fileManager: failingFM, watchdog: watchdog)

        XCTAssertThrowsError(try session.install(newApp: newApp, replacing: oldApp, verifySignature: false, runningPID: 7)) { error in
            guard case UpdateInstallError.rollbackFailed = error else {
                return XCTFail("应抛 rollbackFailed，实际 \(error)")
            }
        }
        XCTAssertEqual(watchdog.events, ["prepare", "restore"], "回滚失败也调 restore（旧版进程还活着，尽量补回守护）")
    }

    func testRollbackSuccessCallsRestoreOnceAndFailureDoesNot() throws {
        let (config, _, _) = makeConfig(tag: "rollback")
        let (root, _, oldApp, newApp) = makeOldAndNew(tag: "rollback")
        let watchdog = RecordingWatchdog()
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(), watchdog: watchdog)

        let installed = try session.install(newApp: newApp, replacing: oldApp, verifySignature: false, runningPID: 11)
        XCTAssertEqual(watchdog.restores, 0)
        XCTAssertEqual(marker(in: oldApp), "new")

        // 回滚成功 → 调 restore
        XCTAssertTrue(session.rollback(backupURL: installed.backupURL, to: oldApp, verifySignature: false))
        XCTAssertEqual(marker(in: oldApp), "old")
        XCTAssertEqual(watchdog.restores, 1, "回滚成功后重新登记守护")

        // 回滚失败（备份不存在）→ 不调 restore
        XCTAssertFalse(session.rollback(backupURL: root.appendingPathComponent("nope", isDirectory: true), to: oldApp,
                                        verifySignature: false))
        XCTAssertEqual(watchdog.restores, 1, "回滚没成功不调 restore")
    }

    // MARK: - 开关 / no-op

    func testDisabledHandlerIsNoop() {
        let restoreCalls = Box<Int>()
        let handler = AppWatchdogReplacementHandler(isEnabled: false, restore: { restoreCalls.append(1) })
        XCTAssertNil(handler.prepareForReplacement(appAt: URL(fileURLWithPath: "/Applications/TestApp.app"), runningPID: 1),
                     "关闭后不准备")
        handler.restoreAfterFailedReplacement()
        XCTAssertTrue(restoreCalls.all.isEmpty, "关闭后不调 restore 回调")

        let noop = NoopWatchdogReplacementHandler()
        XCTAssertNil(noop.prepareForReplacement(appAt: URL(fileURLWithPath: "/Applications/TestApp.app"), runningPID: 1))
        noop.restoreAfterFailedReplacement()
    }

    func testConfigSwitchOffSkipsWatchdogEntirely() throws {
        let (config, _, _) = makeConfig(tag: "switch-off")
        let (_, _, oldApp, newApp) = makeOldAndNew(tag: "switch-off")
        let restoreCalls = Box<Int>()
        var cfg = config
        cfg.preparesWatchdogForReplacement = false
        cfg.restoreWatchdogAfterFailedReplacement = { restoreCalls.append(1) }

        let session = UpdateSession(configuration: cfg)
        XCTAssertEqual((session.watchdog as? AppWatchdogReplacementHandler)?.isEnabled, false)
        _ = try session.install(newApp: newApp, replacing: oldApp, verifySignature: false, runningPID: 2)
        XCTAssertEqual(marker(in: oldApp), "new", "开关关掉不影响更新本身")

        // 失败路径同样不调 restore
        let (_, _, oldApp2, _) = makeOldAndNew(tag: "switch-off-fail")
        let wrongApp = URL(fileURLWithPath: "/tmp/does-not-matter/TestApp.app")
        XCTAssertThrowsError(try session.install(newApp: wrongApp, replacing: oldApp2, verifySignature: false, runningPID: 2))
        XCTAssertTrue(restoreCalls.all.isEmpty, "开关关掉时失败路径也不调 restore")
    }

    func testHandlerNoOpsWhenAppHasNoWatchdogPlist() {
        let support = makeTempDir("watchdog-noplist-support")
        addTeardownBlock { try? self.fm.removeItem(at: support) }
        let app = makeTempDir("watchdog-noplist-app").appendingPathComponent("TestApp.app", isDirectory: true)
        addTeardownBlock { try? self.fm.removeItem(at: app.deletingLastPathComponent()) }
        makeTestBundle(at: app, bundleID: bundleID, marker: "old", version: "1.0.0")

        let commands = Box<WatchdogCommand>()
        let handler = AppWatchdogReplacementHandler(
            runCommand: { commands.append($0); return 0 },
            isProcessAlive: { _ in true },
            applicationSupportDirectory: support
        )
        XCTAssertNil(handler.prepareForReplacement(appAt: app, runningPID: 1), "没有守护 plist → no-op")
        XCTAssertTrue(commands.all.isEmpty, "没有守护 plist 不执行 launchctl")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: support.path)) ?? [], [], "没有守护 plist 不碰 Application Support")
    }

    // MARK: - 真实 AppWatchdog 集成（临时 bundle + 临时 Application Support + 假命令 runner）

    func testHandlerBootsOutAndClearsMarkerForTargetWithWatchdog() {
        let support = makeTempDir("watchdog-support")
        addTeardownBlock { try? self.fm.removeItem(at: support) }
        let app = makeTempDir("watchdog-app").appendingPathComponent("TestApp.app", isDirectory: true)
        addTeardownBlock { try? self.fm.removeItem(at: app.deletingLastPathComponent()) }
        makeTestBundle(at: app, bundleID: bundleID, marker: "old", version: "1.0.0")
        addWatchdogPlist(to: app)
        let (running, stateURL) = writeWatchdogFiles(support: support, pid: 4242)

        let commands = Box<WatchdogCommand>()
        let handler = AppWatchdogReplacementHandler(
            runCommand: { commands.append($0); return 0 },
            isProcessAlive: { _ in true },          // owner 还活着，但 pid == runningPID → 仍要删
            applicationSupportDirectory: support
        )
        let report = handler.prepareForReplacement(appAt: app, runningPID: 4242)

        XCTAssertEqual(report?.bundleIdentifier, bundleID)
        XCTAssertEqual(report?.label, "\(bundleID).watchdog")
        XCTAssertEqual(report?.appHasWatchdogPlist, true)
        XCTAssertEqual(commands.all.count, 1)
        XCTAssertEqual(commands.all.first?.executablePath, "/bin/launchctl")
        XCTAssertEqual(commands.all.first?.arguments, ["bootout", "gui/\(getuid())/\(bundleID).watchdog"])
        XCTAssertEqual(report?.bootoutExitCode, 0)
        XCTAssertEqual(report?.removedMarkerPaths, [running.path], "旧主进程 running.json 已删")
        XCTAssertFalse(fm.fileExists(atPath: running.path))
        XCTAssertTrue(fm.fileExists(atPath: stateURL.path), "state.json 一律不碰")
    }

    func testHandlerUsesLabelFromBundlePlist() {
        let support = makeTempDir("watchdog-customlabel-support")
        addTeardownBlock { try? self.fm.removeItem(at: support) }
        let app = makeTempDir("watchdog-customlabel-app").appendingPathComponent("TestApp.app", isDirectory: true)
        addTeardownBlock { try? self.fm.removeItem(at: app.deletingLastPathComponent()) }
        makeTestBundle(at: app, bundleID: bundleID, marker: "old", version: "1.0.0")
        addWatchdogPlist(to: app, label: "com.example.custom-agent", fileName: "com.example.custom-agent.watchdog.plist")

        let commands = Box<WatchdogCommand>()
        let handler = AppWatchdogReplacementHandler(runCommand: { commands.append($0); return 0 },
                                                    isProcessAlive: { _ in true },
                                                    applicationSupportDirectory: support)
        let report = handler.prepareForReplacement(appAt: app, runningPID: 1)
        XCTAssertEqual(report?.label, "com.example.custom-agent")
        XCTAssertEqual(commands.all.first?.arguments, ["bootout", "gui/\(getuid())/com.example.custom-agent"],
                       "bootout 用 bundle 内 plist 的 Label")
    }

    func testHandlerKeepsMarkerOfAliveOtherPIDAndRemovesDeadOwner() {
        let support = makeTempDir("watchdog-keep-support")
        addTeardownBlock { try? self.fm.removeItem(at: support) }
        let app = makeTempDir("watchdog-keep-app").appendingPathComponent("TestApp.app", isDirectory: true)
        addTeardownBlock { try? self.fm.removeItem(at: app.deletingLastPathComponent()) }
        makeTestBundle(at: app, bundleID: bundleID, marker: "old", version: "1.0.0")
        addWatchdogPlist(to: app)

        // 1) 标记是别的活着的进程的（新版已写了自己的 pid）→ 不删
        let (running, stateURL) = writeWatchdogFiles(support: support, pid: 999)
        let handlerAlive = AppWatchdogReplacementHandler(runCommand: { _ in 0 }, isProcessAlive: { $0 == 999 },
                                                         applicationSupportDirectory: support)
        let keptReport = handlerAlive.prepareForReplacement(appAt: app, runningPID: 4242)
        XCTAssertEqual(keptReport?.keptMarkerPaths, [running.path])
        XCTAssertEqual(keptReport?.removedMarkerPaths, [])
        XCTAssertTrue(fm.fileExists(atPath: running.path), "别的活进程的标记不删")

        // 2) 标记 owner 已死 → 删
        let handlerDead = AppWatchdogReplacementHandler(runCommand: { _ in 0 }, isProcessAlive: { _ in false },
                                                        applicationSupportDirectory: support)
        let deadReport = handlerDead.prepareForReplacement(appAt: app, runningPID: 4242)
        XCTAssertEqual(deadReport?.removedMarkerPaths, [running.path])
        XCTAssertFalse(fm.fileExists(atPath: running.path), "owner 已死的标记删掉")
        XCTAssertTrue(fm.fileExists(atPath: stateURL.path), "state.json 不碰")
    }

    func testSessionInstallWithRealHandlerAndBootoutFailureStillInstalls() throws {
        let (config, _, _) = makeConfig(tag: "real-handler")
        let (_, _, oldApp, newApp) = makeOldAndNew(tag: "real-handler")
        addWatchdogPlist(to: oldApp)
        let support = makeTempDir("watchdog-real-support")
        addTeardownBlock { try? self.fm.removeItem(at: support) }
        let (running, stateURL) = writeWatchdogFiles(support: support, pid: 4242)
        try Data("{\"schemaVersion\":1,\"abnormalExits\":[],\"paused\":false,\"relaunchCount\":2}".utf8)
            .write(to: stateURL, options: .atomic)
        let stateBefore = try Data(contentsOf: stateURL)

        let commands = Box<String>()
        let handler = AppWatchdogReplacementHandler(
            runCommand: { command in
                commands.append(command.commandLine)
                // 目标还在原地（说明是替换前调用的）；launchctl 失败（未登记等）也不该阻断更新
                _ = marker(in: oldApp)
                return 113   // launchctl 找不到服务时的典型非 0
            },
            isProcessAlive: { _ in true },
            applicationSupportDirectory: support
        )
        let session = UpdateSession(configuration: config, signatures: StubAcceptAll(), watchdog: handler)

        let result = try session.install(newApp: newApp, replacing: oldApp, verifySignature: false, runningPID: 4242)

        XCTAssertEqual(commands.all.count, 1, "bootout 执行了一次")
        XCTAssertEqual(commands.all.first, "/bin/launchctl bootout gui/\(getuid())/\(bundleID).watchdog")
        XCTAssertFalse(fm.fileExists(atPath: running.path), "running.json 已清")
        XCTAssertEqual(try Data(contentsOf: stateURL), stateBefore, "state.json 原样不动")
        XCTAssertEqual(marker(in: oldApp), "new", "bootout 失败不阻断替换")
        XCTAssertEqual(result.appURL.standardizedFileURL.path, oldApp.standardizedFileURL.path)
    }

    // MARK: - 复用的签名 stub

    /// 一律通过的签名 stub（集成测试不关心验签细节）
    private struct StubAcceptAll: CodeSignatureValidating {
        func signingInfo(ofAppAt url: URL) -> CodeSigningInfo? {
            CodeSigningInfo(identifier: "io.test.app", teamIdentifier: "TEAM123456")
        }
        func isSignatureValid(ofAppAt url: URL, requirementText: String?) -> Bool { true }
    }
}
