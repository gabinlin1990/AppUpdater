import XCTest
@testable import AppUpdaterCore

/// 提醒偏好 / 下载进度聚合 / 进度上报口（移植自 tShot UpdateTests 第 9–12 节）
final class PreferencesProgressTests: XCTestCase {

    // MARK: - 9) 更新提醒偏好

    func testPreferencesStoreRoundTripAndDefaults() {
        let suite = "AppUpdaterTests.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = UpdatePreferencesStore.persistenceKey(prefix: "TestApp.update")
        XCTAssertEqual(key, "TestApp.update.preferences.v1", "键由默认键前缀派生")

        let defaultPrefs = UpdatePreferencesStore.load(defaults: defaults, key: key)
        XCTAssertNil(defaultPrefs.skippedVersion, "没存过：没跳过任何版本")
        XCTAssertFalse(defaultPrefs.autoRemindersDisabled, "没存过：自动提醒开启")
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.0", preferences: defaultPrefs),
                      "默认偏好：自动检查会弹更新面板")

        var saved = UpdatePreferences()
        saved.skippedVersion = "1.2.0"
        UpdatePreferencesStore.save(saved, defaults: defaults, key: key)
        let loadedSkip = UpdatePreferencesStore.load(defaults: defaults, key: key)
        XCTAssertEqual(loadedSkip.skippedVersion, "1.2.0", "存过的跳过版本能读回来")
        XCTAssertFalse(loadedSkip.autoRemindersDisabled, "只跳过版本不影响自动提醒开关")
        XCTAssertFalse(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.0", preferences: loadedSkip),
                       "跳过 1.2.0：不再自动提示 1.2.0")
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.1", preferences: loadedSkip),
                      "跳过 1.2.0：更高的 1.2.1 仍会提醒")
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.3.0", preferences: loadedSkip),
                      "跳过 1.2.0：更高的 1.3.0 仍会提醒")
        XCTAssertFalse(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2", preferences: loadedSkip),
                       "跳过 1.2.0：\"1.2\" 归一成 1.2.0 也算同一个版本")
        XCTAssertFalse(UpdateReminderPolicy.shouldAutoPrompt(version: "v1.2.0", preferences: loadedSkip),
                       "跳过 1.2.0：带 v 前缀的 1.2.0 也算同一个版本")

        var muted = UpdatePreferences()
        muted.autoRemindersDisabled = true
        UpdatePreferencesStore.save(muted, defaults: defaults, key: key)
        let loadedMuted = UpdatePreferencesStore.load(defaults: defaults, key: key)
        XCTAssertTrue(loadedMuted.autoRemindersDisabled, "「不再提醒」能持久化")
        XCTAssertNil(loadedMuted.skippedVersion, "不再提醒不顺手记跳过版本")
        XCTAssertFalse(UpdateReminderPolicy.shouldAutoPrompt(version: "9.9.9", preferences: loadedMuted),
                       "不再提醒：任何新版本都不自动弹")

        UpdatePreferencesStore.clearPersistence(defaults: defaults, key: key)
        XCTAssertEqual(UpdatePreferencesStore.load(defaults: defaults, key: key), UpdatePreferences(),
                       "清除持久化后回到默认偏好")

        defaults.set(Data("not json{{".utf8), forKey: key)
        XCTAssertEqual(UpdatePreferencesStore.load(defaults: defaults, key: key), UpdatePreferences(),
                       "损坏快照回退默认偏好")
    }

    func testPreferencesDecodingEdgeCases() {
        let unknownVersionJSON = Data("{\"version\":99,\"skippedVersion\":\"1.2.0\",\"autoRemindersDisabled\":true}".utf8)
        XCTAssertEqual(UpdatePreferencesStore.preferences(from: unknownVersionJSON), UpdatePreferences(),
                       "未知快照版本回退默认偏好")

        let invalidSkipJSON = Data("{\"version\":1,\"skippedVersion\":\"不是版本号\",\"autoRemindersDisabled\":false}".utf8)
        let invalidSkipPrefs = UpdatePreferencesStore.preferences(from: invalidSkipJSON)
        XCTAssertNil(invalidSkipPrefs.skippedVersion, "快照里的非法跳过版本号当没跳过")
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.0", preferences: invalidSkipPrefs),
                      "非法跳过版本号不挡任何版本")

        let shorthandSkipJSON = Data("{\"version\":1,\"skippedVersion\":\"1.2\",\"autoRemindersDisabled\":false}".utf8)
        XCTAssertEqual(UpdatePreferencesStore.preferences(from: shorthandSkipJSON).skippedVersion, "1.2.0",
                       "快照里的 1.2 归一成 1.2.0")

        let noSkipJSON = Data("{\"version\":1,\"autoRemindersDisabled\":true}".utf8)
        let noSkipPrefs = UpdatePreferencesStore.preferences(from: noSkipJSON)
        XCTAssertNil(noSkipPrefs.skippedVersion)
        XCTAssertTrue(noSkipPrefs.autoRemindersDisabled, "缺 skippedVersion 字段的快照能解析（只认开关）")

        let trailingGarbage = Data("{\"version\":1,\"autoRemindersDisabled\":true}garbage".utf8)
        XCTAssertEqual(UpdatePreferencesStore.preferences(from: trailingGarbage), UpdatePreferences(),
                       "快照尾部有非空白垃圾 → 当损坏回退默认")
        let trailingWhitespace = Data("{\"version\":1,\"autoRemindersDisabled\":true}\n  \n".utf8)
        XCTAssertTrue(UpdatePreferencesStore.preferences(from: trailingWhitespace).autoRemindersDisabled,
                      "快照尾部空白允许")

        var rawBadPrefs = UpdatePreferences()
        rawBadPrefs.skippedVersion = "bad"
        XCTAssertTrue(UpdateReminderPolicy.shouldAutoPrompt(version: "1.2.0", preferences: rawBadPrefs),
                      "策略自己兜底：偏好里的非法跳过版本号不挡任何更新")
    }

    // MARK: - 10) 下载进度：单源进度 / 多源聚合 / 文案 / 阶段

    func testDownloadProgressAndAggregator() {
        let half = UpdateDownloadProgress(receivedBytes: 50, totalBytes: 100)
        XCTAssertEqual(half.fraction ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(half.percent, 50)
        XCTAssertNil(UpdateDownloadProgress(receivedBytes: 50, totalBytes: nil).fraction, "总字节未知 → 不确定进度")
        XCTAssertNil(UpdateDownloadProgress(receivedBytes: 50, totalBytes: 0).totalBytes, "总字节 0 → 当未知")
        XCTAssertNil(UpdateDownloadProgress(receivedBytes: 50, totalBytes: -1).fraction, "总字节 -1 → 当未知")
        XCTAssertEqual(UpdateDownloadProgress(receivedBytes: -10, totalBytes: 100).receivedBytes, 0, "负字节夹到 0")
        XCTAssertEqual(UpdateDownloadProgress(receivedBytes: 150, totalBytes: 100).fraction ?? -1, 1, accuracy: 0.0001)
        XCTAssertEqual(UpdateDownloadProgress(receivedBytes: 150, totalBytes: 100).percent, 100)
        XCTAssertEqual(UpdateDownloadProgress(receivedBytes: 1, totalBytes: 3).percent, 33)
        XCTAssertEqual(UpdateDownloadProgress(receivedBytes: 2, totalBytes: 3).percent, 67)

        var aggregator = UpdateDownloadProgressAggregator()
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(), "空聚合 → 0 / 不确定")
        XCTAssertNil(aggregator.snapshot().fraction)

        let urlA = URL(string: "https://example.com/a.zip")!
        let urlB = URL(string: "https://example.com/b.zip")!
        let urlC = URL(string: "https://example.com/c.zip")!

        aggregator.update(url: urlA, receivedBytes: 25, totalBytes: 100)
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 25, totalBytes: 100), "单源 25/100")
        aggregator.update(url: urlA, receivedBytes: 10, totalBytes: 100)
        XCTAssertEqual(aggregator.snapshot().receivedBytes, 25, "同一候选回退的进度被忽略")

        aggregator.update(url: urlB, receivedBytes: 60, totalBytes: 100)
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 60, totalBytes: 100),
                       "多源取完成比例最高的（B 60% > A 25%）")
        XCTAssertEqual(aggregator.snapshot().percent, 60)
        aggregator.update(url: urlC, receivedBytes: 999_999, totalBytes: nil)
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 60, totalBytes: 100),
                       "有已知总字节的候选时优先显示它（百分比才是准的）")

        aggregator.complete(url: urlB)
        XCTAssertEqual(aggregator.snapshot().fraction ?? -1, 1, accuracy: 0.0001, "complete 后记为 100%")
        XCTAssertEqual(aggregator.snapshot().receivedBytes, 100, "complete 把字节记满")

        aggregator.remove(url: urlB)
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 25, totalBytes: 100), "剔除 B 后退回 A 的 25/100")
        aggregator.remove(url: urlA)
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 999_999, totalBytes: nil),
                       "只剩总字节未知的候选 → 不确定进度，显示已下载字节")
        XCTAssertNil(aggregator.snapshot().fraction)
        aggregator.remove(url: URL(string: "https://example.com/never-seen.zip")!)
        XCTAssertEqual(aggregator.snapshot().receivedBytes, 999_999, "剔除不存在的候选不影响快照")
        aggregator.reset()
        XCTAssertEqual(aggregator.snapshot(), UpdateDownloadProgress(), "reset 后回到初始快照")

        var unknownAggregator = UpdateDownloadProgressAggregator()
        unknownAggregator.update(url: urlA, receivedBytes: 500, totalBytes: nil)
        unknownAggregator.update(url: urlB, receivedBytes: 1200, totalBytes: nil)
        XCTAssertEqual(unknownAggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 1200, totalBytes: nil),
                       "都未知总字节 → 取已下载字节最多的候选")
        unknownAggregator.update(url: urlB, receivedBytes: 1200, totalBytes: 5000)
        XCTAssertEqual(unknownAggregator.snapshot(), UpdateDownloadProgress(receivedBytes: 1200, totalBytes: 5000),
                       "候选取到 Content-Length 后开始显示百分比")
        XCTAssertEqual(unknownAggregator.snapshot().percent, 24)
    }

    func testProgressTextAndPhases() {
        XCTAssertEqual(UpdateProgressText.bytes(0), "0 B")
        XCTAssertEqual(UpdateProgressText.bytes(-5), "0 B", "负数字节夹到 0 B")
        XCTAssertEqual(UpdateProgressText.bytes(999), "999 B")
        XCTAssertEqual(UpdateProgressText.bytes(1_000), "1 KB")
        XCTAssertEqual(UpdateProgressText.bytes(1_234), "1 KB")
        XCTAssertEqual(UpdateProgressText.bytes(1_500_000), "1.5 MB")
        XCTAssertEqual(UpdateProgressText.bytes(45_600_000), "45.6 MB")
        XCTAssertEqual(UpdateProgressText.bytes(1_250_000_000), "1.25 GB")

        let zh = UpdaterStrings()
        let en = UpdaterStrings.english
        XCTAssertEqual(UpdateProgressText.downloading(UpdateDownloadProgress(receivedBytes: 12_300_000, totalBytes: 45_600_000), strings: zh),
                       "已下载 12.3 MB / 45.6 MB（27%）", "下载中文案（有总大小）")
        XCTAssertEqual(UpdateProgressText.downloading(UpdateDownloadProgress(receivedBytes: 12_300_000, totalBytes: nil), strings: zh),
                       "已下载 12.3 MB", "下载中文案（总大小未知）")
        XCTAssertEqual(UpdateProgressText.downloading(UpdateDownloadProgress(), strings: zh), "已下载 0 B", "下载中文案（还没开始）")
        XCTAssertEqual(UpdateProgressText.downloading(UpdateDownloadProgress(receivedBytes: 1_500_000, totalBytes: 3_000_000), strings: en),
                       "Downloaded 1.5 MB of 3.0 MB (50%)", "下载中英文文案")

        let half = UpdateDownloadProgress(receivedBytes: 50, totalBytes: 100)
        let verifyingPhase = UpdateProgressPhase.verifying
        let unzippingPhase = UpdateProgressPhase.unzipping
        let installingPhase = UpdateProgressPhase.installing
        let downloadingPhase = UpdateProgressPhase.downloading(half)
        XCTAssertEqual(downloadingPhase.fraction ?? -1, 0.5, accuracy: 0.0001, "下载阶段比例 0.5")
        XCTAssertTrue(downloadingPhase.allowsCancel, "下载阶段可取消")
        XCTAssertTrue(downloadingPhase.isDownloading)
        XCTAssertNil(verifyingPhase.fraction, "校验阶段进度条走不确定样式")
        XCTAssertTrue(verifyingPhase.allowsCancel, "校验阶段可取消")
        XCTAssertFalse(verifyingPhase.isDownloading)
        XCTAssertEqual(verifyingPhase.statusText, "正在校验更新包…")
        XCTAssertTrue(unzippingPhase.allowsCancel, "解压阶段可取消")
        XCTAssertEqual(unzippingPhase.statusText, "正在解压更新包…")
        XCTAssertFalse(installingPhase.allowsCancel, "安装阶段不可取消")
        XCTAssertFalse(installingPhase.isDownloading)
        XCTAssertTrue(installingPhase.statusText.contains("正在安装"))
        XCTAssertEqual(verifyingPhase.statusText(en), "Verifying the update package…", "校验阶段英文文案")
        XCTAssertEqual(unzippingPhase.statusText(en), "Unzipping the update package…", "解压阶段英文文案")
        XCTAssertTrue(installingPhase.statusText(en).contains("Installing"))
        // 自定义文案：宿主改一个字段就能换掉
        var custom = UpdaterStrings()
        custom.progressVerifying = "Checking package…"
        XCTAssertEqual(verifyingPhase.statusText(custom), "Checking package…")
        // 默认 statusText 是简体中文
        XCTAssertEqual(verifyingPhase.statusText, verifyingPhase.statusText(zh))
    }

    // MARK: - 11) 进度上报口（节流 / 阶段推进 / 校验失败退回）

    private final class FakeClock: @unchecked Sendable { var now: TimeInterval = 1000 }
    private final class PhaseLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [UpdateProgressPhase] = []
        func append(_ phase: UpdateProgressPhase) { lock.lock(); items.append(phase); lock.unlock() }
        var phases: [UpdateProgressPhase] { lock.lock(); defer { lock.unlock() }; return items }
        var last: UpdateProgressPhase? { phases.last }
    }

    func testProgressReporterThrottlingAndPhases() {
        let clock = FakeClock()
        let log = PhaseLog()
        let reporter = UpdateProgressReporter(clock: { clock.now }, onPhase: { log.append($0) })
        XCTAssertEqual(reporter.currentPhase, .downloading(UpdateDownloadProgress()), "上报口初始：下载中 0")
        XCTAssertTrue(log.phases.isEmpty, "上报口初始不回调")

        let urlA = URL(string: "https://example.com/reporter-a.zip")!
        let urlB = URL(string: "https://example.com/reporter-b.zip")!
        reporter.update(url: urlA, receivedBytes: 10, totalBytes: 100)
        XCTAssertEqual(log.phases.count, 1, "第一次进度上报")
        XCTAssertEqual(log.last, .downloading(UpdateDownloadProgress(receivedBytes: 10, totalBytes: 100)))
        XCTAssertEqual(reporter.currentPhase, log.last, "currentPhase 跟着最新阶段")

        clock.now += 0.05
        reporter.update(url: urlA, receivedBytes: 20, totalBytes: 100)
        XCTAssertEqual(log.phases.count, 1, "节流窗口内的进度不回调")
        XCTAssertEqual(reporter.currentPhase, .downloading(UpdateDownloadProgress(receivedBytes: 10, totalBytes: 100)),
                       "节流期间 currentPhase 还是上次上报的值")
        clock.now += 0.06
        reporter.update(url: urlA, receivedBytes: 30, totalBytes: 100)
        XCTAssertEqual(log.phases.count, 2, "节流窗口过后再回调")
        XCTAssertEqual(log.last, .downloading(UpdateDownloadProgress(receivedBytes: 30, totalBytes: 100)),
                       "补上的是最新进度 30/100")

        clock.now += 0.01
        reporter.update(url: urlA, receivedBytes: 100, totalBytes: 100)
        XCTAssertEqual(log.phases.count, 3, "到 100% 立即上报（不等节流）")
        XCTAssertEqual(log.last?.fraction ?? -1, 1, accuracy: 0.0001)

        clock.now += 1
        reporter.update(url: urlA, receivedBytes: 100, totalBytes: 100)
        XCTAssertEqual(log.phases.count, 3, "进度没变不重复回调")

        let clock2 = FakeClock()
        let log2 = PhaseLog()
        let reporter2 = UpdateProgressReporter(clock: { clock2.now }, onPhase: { log2.append($0) })
        reporter2.update(url: urlA, receivedBytes: 400, totalBytes: 1000)
        XCTAssertEqual(log2.phases.count, 1)
        clock2.now += 0.01
        reporter2.complete(url: urlA)
        XCTAssertEqual(log2.last, .downloading(UpdateDownloadProgress(receivedBytes: 1000, totalBytes: 1000)),
                       "complete 立即上报满进度（不受节流限制）")
        reporter2.complete(url: urlB)
        XCTAssertEqual(log2.last, .downloading(UpdateDownloadProgress(receivedBytes: 1000, totalBytes: 1000)),
                       "complete 未知候选不改变进度")

        reporter.enterVerifying()
        XCTAssertEqual(reporter.currentPhase, .verifying, "进入校验阶段")
        XCTAssertEqual(log.last, .verifying, "校验阶段回调")
        let countAfterVerify = log.phases.count
        reporter.update(url: urlA, receivedBytes: 50, totalBytes: 999)
        XCTAssertEqual(log.phases.count, countAfterVerify, "校验阶段忽略下载进度")
        reporter.complete(url: urlB)
        XCTAssertEqual(log.phases.count, countAfterVerify, "校验阶段忽略 complete")
        XCTAssertEqual(reporter.currentPhase, .verifying, "校验阶段不被打回下载中")
        reporter.enterVerifying()
        XCTAssertEqual(log.phases.count, countAfterVerify, "重复进入同一阶段不重复回调")

        reporter.rejectCandidate(url: urlA)
        XCTAssertEqual(reporter.currentPhase, .downloading(UpdateDownloadProgress()), "只剩被剔除的候选时退回初始下载态")
        XCTAssertEqual(log.last, .downloading(UpdateDownloadProgress()), "剔除候选后回调下载态")
        let countAfterReject = log.phases.count
        reporter.rejectCandidate(url: urlA)
        XCTAssertEqual(log.phases.count, countAfterReject, "下载阶段 rejectCandidate 不生效")

        let clock3 = FakeClock()
        let log3 = PhaseLog()
        let reporter3 = UpdateProgressReporter(clock: { clock3.now }, onPhase: { log3.append($0) })
        reporter3.update(url: urlA, receivedBytes: 100, totalBytes: 200)
        reporter3.update(url: urlB, receivedBytes: 50, totalBytes: 200)
        XCTAssertEqual(reporter3.currentPhase, .downloading(UpdateDownloadProgress(receivedBytes: 100, totalBytes: 200)),
                       "两个候选取最靠前的 A（100/200）")
        reporter3.enterVerifying()
        clock3.now += 1
        reporter3.rejectCandidate(url: urlA)
        XCTAssertEqual(reporter3.currentPhase, .downloading(UpdateDownloadProgress(receivedBytes: 50, totalBytes: 200)),
                       "A 校验失败后按剩下的 B（50/200）显示")
        XCTAssertEqual(log3.last, .downloading(UpdateDownloadProgress(receivedBytes: 50, totalBytes: 200)))
        clock3.now += 1
        reporter3.update(url: urlB, receivedBytes: 80, totalBytes: 200)
        XCTAssertEqual(reporter3.currentPhase, .downloading(UpdateDownloadProgress(receivedBytes: 80, totalBytes: 200)),
                       "回到下载中后继续接受进度")

        reporter3.enterUnzipping()
        XCTAssertEqual(reporter3.currentPhase, .unzipping, "进入解压阶段")
        XCTAssertEqual(log3.last, .unzipping)
        reporter3.enterInstalling()
        XCTAssertEqual(reporter3.currentPhase, .installing, "进入安装阶段")
        XCTAssertEqual(log3.last, .installing)
        XCTAssertFalse(log3.last?.allowsCancel ?? true, "安装阶段不再可取消")
        let countInstalling = log3.phases.count
        reporter3.update(url: urlB, receivedBytes: 199, totalBytes: 200)
        reporter3.enterVerifying()
        reporter3.enterUnzipping()
        XCTAssertEqual(log3.phases.count, countInstalling, "安装阶段之后不再响应进度 / 阶段回退")
        XCTAssertEqual(reporter3.currentPhase, .installing, "安装阶段保持不变")
    }

    // MARK: - 12) 当前下载源提示

    private final class SourceLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [URL?] = []
        func append(_ url: URL?) { lock.lock(); items.append(url); lock.unlock() }
        var urls: [URL?] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testSourceNamesAndReporterSourceSwitching() {
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "https://github.com/owner/repo/releases/download/v1.0.1/app.zip")!),
                       "GitHub")
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "https://objects.githubusercontent.com/x.zip")!), "GitHub")
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "https://gitee.com/owner/mirror/releases/download/v1.0.1/app.zip")!),
                       "Gitee")
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "https://mirror.gitee.com/a.zip")!), "Gitee")
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "http://127.0.0.1:8000/app.zip")!), "127.0.0.1",
                       "其它地址用主机名（调试覆盖也能认出是哪个源）")
        XCTAssertEqual(UpdateProgressText.sourceName(for: URL(string: "https://notgithub.com/a.zip")!), "notgithub.com",
                       "只是后缀像的其它域名不算 GitHub")

        let srcGitHub = URL(string: "https://github.com/owner/repo/releases/download/v1.0.1/app.zip")!
        let srcGitee = URL(string: "https://gitee.com/owner/mirror/releases/download/v1.0.1/app.zip")!
        var aggregator = UpdateDownloadProgressAggregator()
        XCTAssertNil(aggregator.activeURL(), "还没有候选时当前源为 nil")
        aggregator.update(url: srcGitHub, receivedBytes: 100, totalBytes: 1000)
        XCTAssertEqual(aggregator.activeURL(), srcGitHub, "只有 GitHub 在报进度 → 当前源 GitHub")
        aggregator.update(url: srcGitee, receivedBytes: 400, totalBytes: 1000)
        XCTAssertEqual(aggregator.activeURL(), srcGitee, "Gitee 完成比例更高 → 当前源切到 Gitee")
        aggregator.remove(url: srcGitee)
        XCTAssertEqual(aggregator.activeURL(), srcGitHub, "Gitee 被剔除 → 当前源回到 GitHub")
        aggregator.reset()
        XCTAssertNil(aggregator.activeURL(), "reset 后当前源为 nil")

        let sClock = FakeClock()
        let sLog = PhaseLog()
        let sSources = SourceLog()
        let sReporter = UpdateProgressReporter(clock: { sClock.now }, onPhase: { sLog.append($0) },
                                               onSourceChange: { sSources.append($0) })
        XCTAssertNil(sReporter.currentSourceURL, "上报口初始没有当前源")
        XCTAssertTrue(sSources.urls.isEmpty)
        sReporter.update(url: srcGitHub, receivedBytes: 10, totalBytes: 1000)
        XCTAssertEqual(sReporter.currentSourceURL, srcGitHub, "首次进度 → 当前源 GitHub")
        XCTAssertEqual(sSources.urls, [srcGitHub], "首次进度发一次源回调")
        sReporter.update(url: srcGitHub, receivedBytes: 20, totalBytes: 1000)
        XCTAssertEqual(sSources.urls.count, 1, "同一源继续报进度不重复发源回调")
        sClock.now += 0.05
        sReporter.update(url: srcGitee, receivedBytes: 200, totalBytes: 1000)
        XCTAssertEqual(sReporter.currentSourceURL, srcGitee, "Gitee 领先 → 当前源切到 Gitee")
        XCTAssertEqual(sSources.urls.count, 2, "切源在节流窗口内也立即发回调")

        let sClock2 = FakeClock()
        let sLog2 = PhaseLog()
        let sSources2 = SourceLog()
        let sReporter2 = UpdateProgressReporter(clock: { sClock2.now }, onPhase: { sLog2.append($0) },
                                                onSourceChange: { sSources2.append($0) })
        sReporter2.update(url: srcGitHub, receivedBytes: 300, totalBytes: 1000)
        sReporter2.update(url: srcGitee, receivedBytes: 100, totalBytes: 1000)
        XCTAssertEqual(sReporter2.currentSourceURL, srcGitHub, "GitHub 领先 → 当前源 GitHub")
        sReporter2.candidateFailed(url: srcGitHub)
        XCTAssertEqual(sReporter2.currentSourceURL, srcGitee, "GitHub 下载失败 → 当前源自动切到 Gitee")
        XCTAssertEqual(sReporter2.currentPhase, .downloading(UpdateDownloadProgress(receivedBytes: 100, totalBytes: 1000)))
        XCTAssertEqual(sSources2.urls, [srcGitHub, srcGitee], "失败切源发源回调")
        XCTAssertEqual(sLog2.last, .downloading(UpdateDownloadProgress(receivedBytes: 100, totalBytes: 1000)))
        sReporter2.candidateFailed(url: srcGitee)
        XCTAssertNil(sReporter2.currentSourceURL, "全部候选失败 → 当前源为 nil")
        XCTAssertEqual(sReporter2.currentPhase, .downloading(UpdateDownloadProgress()), "全部失败后回到初始下载态")
        XCTAssertEqual(sSources2.urls.count, 3, "全部失败再发一次 nil 源回调")
        XCTAssertNil(sSources2.urls.last ?? nil, "最后一个源回调是 nil")

        let sClock3 = FakeClock()
        let sSources3 = SourceLog()
        let sReporter3 = UpdateProgressReporter(clock: { sClock3.now }, onPhase: { _ in },
                                                onSourceChange: { sSources3.append($0) })
        sReporter3.update(url: srcGitHub, receivedBytes: 800, totalBytes: 1000)
        sReporter3.update(url: srcGitee, receivedBytes: 200, totalBytes: 1000)
        sReporter3.enterVerifying()
        sReporter3.rejectCandidate(url: srcGitHub)
        XCTAssertEqual(sReporter3.currentSourceURL, srcGitee, "GitHub 校验失败 → 当前源切回 Gitee")
        sReporter3.enterVerifying()
        let countAfterVerify = sSources3.urls.count
        sReporter3.update(url: srcGitHub, receivedBytes: 900, totalBytes: 1000)
        XCTAssertEqual(sSources3.urls.count, countAfterVerify, "校验阶段忽略迟到的进度（不改源）")

        // 下载源提示文案（中 / 英 / 自定义）
        let zh = UpdaterStrings()
        XCTAssertEqual(zh.format(zh.downloadSourceLabel, ["GitHub"]), "下载源：GitHub")
        XCTAssertEqual(zh.format(zh.triedDownloadSources, ["GitHub / Gitee"]), "已尝试下载源：GitHub / Gitee")
        let en = UpdaterStrings.english
        XCTAssertEqual(en.format(en.downloadSourceLabel, ["Gitee"]), "Download source: Gitee")
        XCTAssertEqual(en.format(en.triedDownloadSources, ["GitHub / Gitee"]), "Tried download sources: GitHub / Gitee")
    }
}
