import XCTest
@testable import AppUpdaterCore

/// 自动安装（UpdateInstaller）：替换、失败回滚、备份待确认 / 清理、清单路径安全、Translocation、重启识别
final class InstallTests: XCTestCase {
    private let fm = FileManager.default
    private let paths = UpdatePaths(appName: "TestApp")
    private var installer: UpdateInstaller { UpdateInstaller(paths: paths) }

    // MARK: - 路径约定

    func testPathsDerivedFromAppName() {
        XCTAssertEqual(paths.backupPrefix, "TestApp-update-backup-")
        XCTAssertEqual(paths.stagingPrefix, ".TestApp-update-staging-")
        XCTAssertEqual(paths.backupPendingMarker, ".TestApp-backup-pending")
        XCTAssertEqual(paths.updateTempPrefix, "TestApp-update-")
        XCTAssertEqual(paths.downloadTempPrefix, "TestApp-update-download-")
        // 与 tShot 原命名一致（appName = "tShot" 时逐字相同）
        let shot = UpdatePaths(appName: "tShot")
        XCTAssertEqual(shot.backupPrefix, "tShot-update-backup-")
        XCTAssertEqual(shot.stagingPrefix, ".tShot-update-staging-")
        XCTAssertEqual(shot.backupPendingMarker, ".tShot-backup-pending")
        XCTAssertEqual(shot.downloadTempPrefix, "tShot-update-download-")
    }

    // MARK: - 正常安装 / 备份待确认 / 清理

    func testInstallReplacesOldAppAndBackupLifecycle() throws {
        let root = makeTempDir("install")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new", version: "2.0.0")

        let result = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir)
        XCTAssertEqual(result.appURL.standardizedFileURL.path, oldApp.standardizedFileURL.path, "装回原位")
        XCTAssertEqual(marker(in: oldApp), "new", "原位已是新版本")
        XCTAssertEqual(marker(in: result.backupURL.appendingPathComponent("TestApp.app")), "old", "旧版本进了备份")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], ["TestApp.app"], "目标目录只剩 TestApp.app（暂存目录已清）")

        // 备份待确认：新版确认启动前（哪怕超过 60 秒）不清理；确认后才按时间清掉
        let backup = result.backupURL
        XCTAssertTrue(installer.isBackupPendingConfirmation(backup), "自动安装后的备份标记为待确认")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: backup.path)
        installer.cleanupStaleBackups(in: backupDir, olderThan: 60)
        XCTAssertTrue(fm.fileExists(atPath: backup.path), "待确认备份即使超过 60 秒也不被清理")
        installer.confirmBackup(backup)
        XCTAssertFalse(installer.isBackupPendingConfirmation(backup), "新版确认启动后去掉待确认标记")
        // 去掉标记会刷新目录修改时间；模拟确认后已过了 60 秒，再清理
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: backup.path)
        installer.cleanupStaleBackups(in: backupDir, olderThan: 60)
        XCTAssertFalse(fm.fileExists(atPath: backup.path), "确认后的旧备份超过 60 秒才被清掉")
    }

    func testConfirmPendingBackupsByRunningVersion() throws {
        let root = makeTempDir("pending")
        defer { try? fm.removeItem(at: root) }
        let pendingBackup = root.appendingPathComponent(paths.backupPrefix + "delayed", isDirectory: true)
        try fm.createDirectory(at: pendingBackup, withIntermediateDirectories: true)
        try Data("2.0.0".utf8).write(to: pendingBackup.appendingPathComponent(paths.backupPendingMarker))
        installer.confirmPendingBackups(in: root, runningVersion: "1.9.9")
        XCTAssertTrue(installer.isBackupPendingConfirmation(pendingBackup), "旧版本启动不会确认待确认备份")
        installer.confirmPendingBackups(in: root, runningVersion: "2.0.0")
        XCTAssertFalse(installer.isBackupPendingConfirmation(pendingBackup), "新版本启动后自动确认对应待确认备份")
    }

    // MARK: - 失败与回滚

    func testInstallMoveFailureRollsBackOrKeepsBackup() throws {
        let root = makeTempDir("rollback")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old-rb", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new-rb", version: "2.0.0")

        // 新 App 放不回原位且回滚也失败：旧 App 备份必须保留，错误描述 / 日志里给出备份路径
        let failingFM = FailingMoveFileManager()
        failingFM.failingDestinationPath = oldApp.standardizedFileURL.path
        do {
            _ = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir, fileManager: failingFM)
            XCTFail("新 App 放不回原位且回滚失败应抛 rollbackFailed")
        } catch let UpdateInstallError.rollbackFailed(backupURL) {
            let backupApp = backupURL.appendingPathComponent("TestApp.app")
            XCTAssertEqual(marker(in: backupApp), "old-rb", "回滚失败时旧 App 备份仍保留")
            let error = UpdateInstallError.rollbackFailed(backupURL: backupURL)
            XCTAssertTrue(error.localizedDescription(using: UpdaterStrings()).contains(backupURL.path),
                          "回滚失败错误描述里含备份路径")
            XCTAssertTrue(installer.isBackupPendingConfirmation(backupURL), "回滚失败的备份保持待确认（不被自动清理）")
        } catch {
            XCTFail("抛了别的错：\(error)")
        }
    }

    func testManualRollback() throws {
        let root = makeTempDir("manual-rollback")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let target = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: target, bundleID: "io.test.app", marker: "new-current", version: "2.0.0")
        let backup = backupDir.appendingPathComponent(paths.backupPrefix + "manual", isDirectory: true)
        makeTestBundle(at: backup.appendingPathComponent("TestApp.app", isDirectory: true),
                       bundleID: "io.test.app", marker: "old-manual", version: "1.0.0")

        XCTAssertTrue(installer.rollback(backupURL: backup, to: target), "备份存在时回滚成功（先把当前新 App 挪走再放回旧版）")
        XCTAssertEqual(marker(in: target), "old-manual", "回滚后旧 App 回到原位")
        XCTAssertFalse(fm.fileExists(atPath: backup.path), "回滚成功后清掉备份目录")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], ["TestApp.app"], "回滚不残留暂存目录")

        XCTAssertFalse(installer.rollback(backupURL: backupDir.appendingPathComponent("missing"), to: target),
                       "备份缺失 → 回滚返回 false")
        XCTAssertEqual(marker(in: target), "old-manual", "回滚失败不动现有 App")

        // 目标缺失时回滚 = 直接归位
        let backup2 = backupDir.appendingPathComponent(paths.backupPrefix + "manual2", isDirectory: true)
        makeTestBundle(at: backup2.appendingPathComponent("TestApp.app", isDirectory: true),
                       bundleID: "io.test.app", marker: "old-manual2", version: "1.0.0")
        let missingTarget = appsDir.appendingPathComponent("Missing.app", isDirectory: true)
        XCTAssertFalse(installer.rollback(backupURL: backup2, to: missingTarget), "备份里没有同名 App → false")
    }

    // MARK: - verify 注入顺序

    func testVerifyCalledTwiceAroundReplacement() throws {
        let root = makeTempDir("verify-order")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old-v", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new-v", version: "2.0.0")

        var verifyLog: [(path: String, oldExists: Bool, oldMarker: String)] = []
        let result = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir, verify: { url in
            let oldExists = self.fm.fileExists(atPath: oldApp.path)
            verifyLog.append((url.standardizedFileURL.path, oldExists, oldExists ? marker(in: oldApp) : ""))
        })
        XCTAssertEqual(verifyLog.count, 2, "install 注入 verify：暂存后 / 旧 App 移走后各验一次（共 2 次）")
        XCTAssertEqual(verifyLog.count == 2 ? verifyLog[0].path : "", verifyLog.count == 2 ? verifyLog[1].path : "-",
                       "两次验的是同一个目标同目录 staging 路径")
        XCTAssertTrue(verifyLog.first?.path.contains(paths.stagingPrefix) ?? false,
                      "验的是 staging 副本，不是临时目录里的原始解压路径")
        XCTAssertNotEqual(verifyLog.first?.path, newApp.standardizedFileURL.path, "verify 不直接验 tmp 里的原路径")
        XCTAssertEqual(verifyLog.first?.oldExists, true, "第一次验签时旧 App 尚未被移走")
        XCTAssertEqual(verifyLog.first?.oldMarker, "old-v")
        XCTAssertEqual(verifyLog.count > 1 ? verifyLog[1].oldExists : true, false, "第二次验签时旧 App 已移走（替换前最后一道）")
        XCTAssertEqual(marker(in: oldApp), "new-v", "验证通过后新 App 就位")
        XCTAssertEqual(marker(in: result.backupURL.appendingPathComponent("TestApp.app")), "old-v", "旧 App 进备份")
    }

    func testFirstVerifyFailureLeavesOldAppUntouched() throws {
        struct VerifyFail: Error {}
        let root = makeTempDir("verify-fail1")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old-f1", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new-f1", version: "2.0.0")

        var calls = 0
        do {
            _ = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir, verify: { _ in
                calls += 1
                throw VerifyFail()
            })
            XCTFail("第一次验签失败应抛错")
        } catch {
            XCTAssertTrue(error is VerifyFail, "第一次验签失败原样抛错")
            XCTAssertEqual(calls, 1, "第一次验签失败立即中止（不继续动旧 App）")
            XCTAssertEqual(marker(in: oldApp), "old-f1", "第一次验签失败旧 App 原样保留")
            XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], ["TestApp.app"], "第一次验签失败清理 staging")
            XCTAssertEqual((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? [], [], "第一次验签失败不创建备份")
        }
    }

    func testSecondVerifyFailureRestoresOldApp() throws {
        struct VerifyFail2: Error {}
        let root = makeTempDir("verify-fail2")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old-f2", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new-f2", version: "2.0.0")

        var urls: [URL] = []
        do {
            _ = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir, verify: { url in
                urls.append(url)
                if urls.count == 2 { throw VerifyFail2() }
            })
            XCTFail("第二次验签失败应抛错")
        } catch {
            XCTAssertTrue(error is VerifyFail2, "第二次验签失败原样抛错（不是 rollbackFailed）")
            XCTAssertEqual(urls.count, 3, "第二次验签失败后回滚前会再验一次备份（共 3 次）")
            XCTAssertEqual(urls.count == 3 ? urls[0].standardizedFileURL.path : "", urls.count == 3 ? urls[1].standardizedFileURL.path : "-",
                           "前两次验的是同一个 staging 副本")
            XCTAssertTrue(urls.count == 3 && urls[2].path.contains(paths.backupPrefix), "第三次验的是备份里的旧 App")
            XCTAssertEqual(marker(in: oldApp), "old-f2", "回滚后旧 App 回到原位")
            XCTAssertEqual((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? [], [], "回滚成功后清掉备份目录")
            XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], ["TestApp.app"], "回滚成功后不残留 staging")
        }
    }

    func testSecondVerifyAndBackupVerifyFailureKeepsSuspiciousBackup() throws {
        struct VerifyFail3: Error {}
        let root = makeTempDir("verify-fail3")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old-f3", version: "1.0.0")
        let newApp = root.appendingPathComponent("new/TestApp.app", isDirectory: true)
        makeTestBundle(at: newApp, bundleID: "io.test.app", marker: "new-f3", version: "2.0.0")

        var calls = 0
        do {
            _ = try installer.install(newApp: newApp, replacing: oldApp, backupDirectory: backupDir, verify: { _ in
                calls += 1
                if calls >= 2 { throw VerifyFail3() }
            })
            XCTFail("备份验签失败应抛 rollbackFailed")
        } catch let UpdateInstallError.rollbackFailed(backupURL) {
            XCTAssertEqual(calls, 3, "第二次验签 + 回滚前备份验签都跑过（共 3 次）")
            let backupApp = backupURL.appendingPathComponent("TestApp.app")
            XCTAssertEqual(marker(in: backupApp), "old-f3", "备份验签失败时备份原样保留")
            XCTAssertTrue(installer.isBackupPendingConfirmation(backupURL), "回滚失败备份保持待确认")
            XCTAssertFalse(fm.fileExists(atPath: oldApp.path), "备份验签失败不把可疑备份放回原位")
            XCTAssertEqual((try? fm.contentsOfDirectory(atPath: appsDir.path)) ?? [], [], "回滚失败清理 staging")
        } catch {
            XCTFail("抛了别的错：\(error)")
        }
    }

    func testRollbackVerifyInjection() throws {
        struct RollbackVerifyFail: Error {}
        let root = makeTempDir("rollback-verify")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let target = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: target, bundleID: "io.test.app", marker: "new-rbv", version: "2.0.0")
        let backup = backupDir.appendingPathComponent(paths.backupPrefix + "verify", isDirectory: true)
        makeTestBundle(at: backup.appendingPathComponent("TestApp.app", isDirectory: true),
                       bundleID: "io.test.app", marker: "old-rbv", version: "1.0.0")

        var urls: [URL] = []
        var reject = true
        let failed = installer.rollback(backupURL: backup, to: target, verify: { url in
            urls.append(url)
            if reject { throw RollbackVerifyFail() }
        })
        XCTAssertFalse(failed, "rollback 验签失败 → 返回 false")
        XCTAssertEqual(urls.count, 1, "rollback 先验备份再动当前 App")
        XCTAssertTrue(urls.first?.path.contains(paths.backupPrefix) ?? false, "rollback 验的是备份里的旧 App")
        XCTAssertEqual(marker(in: target), "new-rbv", "备份验签失败时当前 App 不被替换")
        XCTAssertTrue(fm.fileExists(atPath: backup.path), "备份验签失败时备份保留")

        reject = false
        let ok = installer.rollback(backupURL: backup, to: target, verify: { url in urls.append(url) })
        XCTAssertTrue(ok, "rollback 验签通过 → 回滚成功")
        XCTAssertEqual(urls.count, 2, "第二次回滚再验一次备份")
        XCTAssertEqual(marker(in: target), "old-rbv", "回滚后旧 App 回到原位")
        XCTAssertFalse(fm.fileExists(atPath: backup.path), "回滚成功后清掉备份")
    }

    // MARK: - bundle id 不一致

    func testBundleIDMismatch() throws {
        let root = makeTempDir("bundle-mismatch")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let oldApp = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: oldApp, bundleID: "io.test.app", marker: "old", version: "1.0.0")
        let wrongApp = root.appendingPathComponent("wrong/TestApp.app", isDirectory: true)
        makeTestBundle(at: wrongApp, bundleID: "io.test.other", marker: "wrong", version: "2.0.0")
        do {
            _ = try installer.install(newApp: wrongApp, replacing: oldApp, backupDirectory: backupDir)
            XCTFail("bundle id 不一致应抛 bundleIDMismatch")
        } catch let error as UpdateInstallError {
            XCTAssertEqual(error, .bundleIDMismatch, "抛 bundleIDMismatch")
            XCTAssertEqual(marker(in: oldApp), "old", "旧 App 未被改动")
        } catch {
            XCTFail("抛了别的错：\(error)")
        }
    }

    // MARK: - 清理

    func testCleanupStaleBackupsAndStagingAndDownloadResidue() throws {
        let root = makeTempDir("cleanup")
        defer { try? fm.removeItem(at: root) }
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let target = appsDir.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: target, bundleID: "io.test.app", marker: "keep", version: "1.0.0")

        let staleBackup = backupDir.appendingPathComponent(paths.backupPrefix + "stale", isDirectory: true)
        let freshBackup = backupDir.appendingPathComponent(paths.backupPrefix + "fresh", isDirectory: true)
        let staleTemp = backupDir.appendingPathComponent(paths.updateTempPrefix + UUID().uuidString, isDirectory: true)
        let staleDownload = backupDir.appendingPathComponent("CFNetworkDownload_abc123.tmp")
        for url in [staleBackup, freshBackup, staleTemp] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: staleDownload)
        for stale in [staleBackup, staleTemp, staleDownload] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: stale.path)
        }
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: freshBackup.path)
        // freshBackup 是「待确认」备份 → 不该删（哪怕够旧）
        try Data("9.9.9".utf8).write(to: freshBackup.appendingPathComponent(paths.backupPendingMarker))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: freshBackup.appendingPathComponent(paths.backupPendingMarker).path)
        let plainFreshBackup = backupDir.appendingPathComponent(paths.backupPrefix + "plain-fresh", isDirectory: true)
        try fm.createDirectory(at: plainFreshBackup, withIntermediateDirectories: true)

        // 目标父目录下崩溃残留的暂存目录：旧的删、新的留、不动目标 App
        let staleStaging = appsDir.appendingPathComponent(paths.stagingPrefix + "stale", isDirectory: true)
        let freshStaging = appsDir.appendingPathComponent(paths.stagingPrefix + "fresh", isDirectory: true)
        try fm.createDirectory(at: staleStaging, withIntermediateDirectories: true)
        try fm.createDirectory(at: freshStaging, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleStaging.path)

        installer.cleanupStaleBackups(in: backupDir, olderThan: 60, stagingParent: appsDir)

        XCTAssertFalse(fm.fileExists(atPath: staleBackup.path), "超过 60 秒的旧备份被清掉")
        XCTAssertTrue(fm.fileExists(atPath: freshBackup.path), "待确认备份不清理（哪怕超过 60 秒）")
        XCTAssertTrue(fm.fileExists(atPath: plainFreshBackup.path), "刚建的普通备份先留着")
        XCTAssertFalse(fm.fileExists(atPath: staleTemp.path), "超过 60 秒的解压临时目录被清掉")
        XCTAssertFalse(fm.fileExists(atPath: staleDownload.path), "超过 60 秒的 CFNetworkDownload_ 残留被清掉")
        XCTAssertFalse(fm.fileExists(atPath: staleStaging.path), "目标父目录下超过 60 秒的暂存目录被清掉")
        XCTAssertTrue(fm.fileExists(atPath: freshStaging.path), "刚建的暂存目录先留着")
        XCTAssertTrue(fm.fileExists(atPath: target.path), "清理暂存目录不误删目标 App")
    }

    // MARK: - 目录同一性 / 隔离属性 / 清单安全

    func testSameDirectoryAndSafeArchiveEntries() throws {
        let root = makeTempDir("same-dir")
        defer { try? fm.removeItem(at: root) }
        let realDir = root.appendingPathComponent("real", isDirectory: true)
        try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
        let linkDir = root.appendingPathComponent("link", isDirectory: true)
        try fm.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        XCTAssertTrue(UpdateInstaller.isSameDirectory(realDir, linkDir), "符号链接指向同一目录算相同")
        XCTAssertFalse(UpdateInstaller.isSameDirectory(realDir, root), "不同目录不相等")

        XCTAssertTrue(UpdateInstaller.isSafeArchiveEntry("TestApp.app/Contents/Info.plist"))
        XCTAssertTrue(UpdateInstaller.isSafeArchiveEntry("a..b/..foo"))
        XCTAssertTrue(UpdateInstaller.isSafeArchiveEntry("TestApp.app/"))
        XCTAssertFalse(UpdateInstaller.isSafeArchiveEntry(""), "空条目 → 不安全")
        XCTAssertFalse(UpdateInstaller.isSafeArchiveEntry("/etc/passwd"), "绝对路径 → 不安全")
        XCTAssertFalse(UpdateInstaller.isSafeArchiveEntry("../evil"), "上跳 → 不安全")
        XCTAssertFalse(UpdateInstaller.isSafeArchiveEntry("TestApp.app/../../evil"), "中间上跳 → 不安全")
        XCTAssertFalse(UpdateInstaller.isSafeArchiveEntry(".."), "纯 .. → 不安全")
    }

    func testIsInsideRejectsSymlinkEscape() throws {
        let root = makeTempDir("inside")
        defer { try? fm.removeItem(at: root) }
        let insideDir = root.appendingPathComponent("extract", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: insideDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let insideFile = insideDir.appendingPathComponent("ok.txt")
        try Data("ok".utf8).write(to: insideFile)
        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideFile)
        let escapeLink = insideDir.appendingPathComponent("Escape.app")
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: outsideDir)
        let danglingLink = insideDir.appendingPathComponent("Dangling.app")
        try fm.createSymbolicLink(at: danglingLink, withDestinationURL: root.appendingPathComponent("does-not-exist"))

        XCTAssertTrue(UpdateInstaller.isInside(insideDir, directory: insideDir), "目录自身算在里面")
        XCTAssertTrue(UpdateInstaller.isInside(insideFile, directory: insideDir))
        XCTAssertFalse(UpdateInstaller.isInside(outsideDir, directory: insideDir), "外部目录不在里面")
        XCTAssertFalse(UpdateInstaller.isInside(escapeLink, directory: insideDir), "指向目录外的软链 → 拒绝")
        XCTAssertFalse(UpdateInstaller.isInside(danglingLink, directory: insideDir), "悬空软链（realpath 失败）→ 拒绝")
    }

    func testStripQuarantine() throws {
        let root = makeTempDir("quarantine")
        defer { try? fm.removeItem(at: root) }
        let bundle = root.appendingPathComponent("TestApp.app", isDirectory: true)
        makeTestBundle(at: bundle, bundleID: "io.test.app", marker: "q")
        let qValue = "0086;00000000;TestApp;"
        let qRoot = bundle.path
        let qInner = bundle.appendingPathComponent("Contents/MacOS/marker.txt").path
        _ = setxattr(qRoot, "com.apple.quarantine", qValue, qValue.utf8.count, 0, 0)
        _ = setxattr(qInner, "com.apple.quarantine", qValue, qValue.utf8.count, 0, 0)
        XCTAssertGreaterThan(getxattr(qRoot, "com.apple.quarantine", nil, 0, 0, 0), 0, "前置：quarantine 已写上（bundle）")
        XCTAssertGreaterThan(getxattr(qInner, "com.apple.quarantine", nil, 0, 0, 0), 0, "前置：quarantine 已写上（内部文件）")
        let left = UpdateInstaller.stripQuarantine(from: bundle)
        XCTAssertEqual(left, 0, "stripQuarantine：清干净时返回 0（没有剩余）")
        XCTAssertEqual(getxattr(qRoot, "com.apple.quarantine", nil, 0, 0, 0), -1, "App 本体 quarantine 已清")
        XCTAssertEqual(getxattr(qInner, "com.apple.quarantine", nil, 0, 0, 0), -1, "内部文件 quarantine 已清")
        XCTAssertEqual(UpdateInstaller.stripQuarantine(from: root.appendingPathComponent("does-not-exist.app")), 0,
                       "stripQuarantine：不存在的路径返回 0")
    }

    // MARK: - App Translocation

    func testInstallTargetAndRelaunchPlan() throws {
        XCTAssertEqual(UpdateInstaller.installTarget(runningApp: URL(fileURLWithPath: "/Applications/TestApp.app"))?.path,
                       "/Applications/TestApp.app", "普通位置 → 原位替换")

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/UUID/d/TestApp.app", isDirectory: true)
        XCTAssertTrue(UpdateInstaller.isTranslocated(translocated), "路径带 /AppTranslocation/ → 识别为移植副本")
        XCTAssertFalse(UpdateInstaller.isTranslocated(URL(fileURLWithPath: "/Applications/TestApp.app")), "普通路径不算移植")
        XCTAssertEqual(UpdateInstaller.relaunchPlan(runningApp: translocated), .delayedOpen,
                       "当前实例在 AppTranslocation → 延迟 open + 先退出（否则 EBUSY/-47）")
        XCTAssertEqual(UpdateInstaller.relaunchPlan(runningApp: URL(fileURLWithPath: "/Applications/TestApp.app")), .direct,
                       "当前实例在 /Applications → 直接打开新版本")

        let root = makeTempDir("transloc")
        defer { try? fm.removeItem(at: root) }
        let fakeApps = root.appendingPathComponent("Applications", isDirectory: true)
        let transRunning = root.appendingPathComponent("AppTranslocation/UUID/d/TestApp.app", isDirectory: true)
        makeTestBundle(at: transRunning, bundleID: "io.test.app", marker: "trans")
        makeTestBundle(at: fakeApps.appendingPathComponent("TestApp.app", isDirectory: true), bundleID: "io.test.app", marker: "apps")
        XCTAssertEqual(UpdateInstaller.installTarget(runningApp: transRunning, applicationsFolder: fakeApps)?.path,
                       fakeApps.appendingPathComponent("TestApp.app").path,
                       "移植副本 + 应用程序有同名同 id App → 改装到 /Applications/TestApp.app")

        let emptyApps = root.appendingPathComponent("EmptyApps", isDirectory: true)
        try fm.createDirectory(at: emptyApps, withIntermediateDirectories: true)
        XCTAssertNil(UpdateInstaller.installTarget(runningApp: transRunning, applicationsFolder: emptyApps),
                     "移植副本 + 应用程序里没有 TestApp.app → nil（退回手动安装）")
        let wrongApps = root.appendingPathComponent("WrongApps", isDirectory: true)
        makeTestBundle(at: wrongApps.appendingPathComponent("TestApp.app", isDirectory: true), bundleID: "io.test.other", marker: "other")
        XCTAssertNil(UpdateInstaller.installTarget(runningApp: transRunning, applicationsFolder: wrongApps),
                     "移植副本 + 应用程序里 App 的 bundle id 不一致 → nil")
    }

    // MARK: - 重启识别 / 单实例

    func testIsRelaunchedAndOtherInstances() {
        let bundle = "io.example.testapp"
        let expectedExe = URL(fileURLWithPath: "/Applications/TestApp.app/Contents/MacOS/TestApp")
        let otherExe = URL(fileURLWithPath: "/Applications/TestApp-old.app/Contents/MacOS/TestApp")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: expectedExe,
                                                    running: [(100, bundle, expectedExe)]), "只有自己这个进程 → 还没重启起来")
        XCTAssertTrue(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: expectedExe,
                                                   running: [(100, bundle, expectedExe), (200, bundle, expectedExe)]),
                      "有另一个同 bundle id 且可执行路径匹配的进程 → 新版本起来了")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: expectedExe,
                                                    running: [(200, bundle, otherExe)]), "可执行路径不对（旧进程）→ 不算")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: expectedExe,
                                                    running: [(200, bundle, nil)]), "拿不到可执行路径 → 不算重启成功")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: nil,
                                                    running: [(200, bundle, expectedExe)]), "预期可执行路径为空 → 不算")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: bundle, expectedExecutableURL: expectedExe,
                                                    running: [(200, "com.apple.finder", expectedExe)]), "只有别的 App 在跑 → 没起来")
        XCTAssertFalse(UpdateInstaller.isRelaunched(ourPID: 100, bundleIdentifier: nil, expectedExecutableURL: expectedExe,
                                                    running: [(200, bundle, expectedExe)]), "自己的 bundle id 为空 → 不算")

        XCTAssertTrue(UpdateInstaller.otherInstancePIDs(ourPID: 100, bundleIdentifier: bundle,
                                                        running: [(100, bundle)]).isEmpty, "只有自己 → 没有要收掉的其它实例")
        XCTAssertEqual(UpdateInstaller.otherInstancePIDs(ourPID: 100, bundleIdentifier: bundle,
                                                         running: [(100, bundle), (200, bundle)]), [200], "同 bundle id 的旧实例 → 要收掉它")
        XCTAssertTrue(UpdateInstaller.otherInstancePIDs(ourPID: 100, bundleIdentifier: bundle,
                                                        running: [(300, "com.apple.finder")]).isEmpty, "别的 App 不算同实例")
        XCTAssertTrue(UpdateInstaller.otherInstancePIDs(ourPID: 100, bundleIdentifier: nil,
                                                        running: [(200, bundle)]).isEmpty, "自己的 bundle id 为空 → 不动别人")
    }
}
