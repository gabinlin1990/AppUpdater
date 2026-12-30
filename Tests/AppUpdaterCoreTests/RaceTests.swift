import XCTest
@testable import AppUpdaterCore

/// 多源竞速（移植自 tShot UpdateTests 第 3.7 节）：首个验签通过的 feed 立刻交付，迟到源走回调
final class RaceTests: XCTestCase {
    private let sources: [UpdateCheckSource] = [
        .github(owner: "example", repo: "TestApp"),
        .gitee(owner: "example", repo: "mirror")
    ]

    private func feed(_ version: String, _ url: String) throws -> AppcastFeed {
        try XCTUnwrap(AppcastFeed.parse(feedJSON(version: version, zipURL: url)))
    }

    private final class LateCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [UpdateSourceOutcome] = []
        func add(_ outcome: UpdateSourceOutcome) { lock.lock(); items.append(outcome); lock.unlock() }
        var all: [UpdateSourceOutcome] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testFirstSuccessfulSourceWinsAndLateSourceIsDelivered() async throws {
        let fast = try feed("1.0.50", "https://gitee.com/fast.zip")
        let slow = try feed("1.0.51", "https://github.com/slow.zip")
        let late = LateCollector()
        let start = Date()
        let result = await UpdateSourceRace.firstAvailable(sources: sources, load: { source in
            if source.kind == self.sources[0].kind {
                try? await Task.sleep(nanoseconds: 300_000_000)
                return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: slow, failureError: nil)
            }
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: fast, failureError: nil)
        }, onLateOutcome: { late.add($0) })
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result.feed?.version, "1.0.50", "竞速：返回先到（快）源的结果")
        XCTAssertLessThan(elapsed, 0.25, "竞速：不等慢源（\(elapsed)s 内返回）")

        // 等慢源迟到回调
        let deadline = Date().addingTimeInterval(2)
        while late.all.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(late.all.map { $0.feed?.version }, ["1.0.51"], "竞速：迟到结果原样交回（更高版本可补提示）")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(late.all.count, 1, "竞速：迟到回调只来一次")
    }

    func testAllSourcesFailingPrefersSignatureInvalid() async {
        let late = LateCollector()
        let result = await UpdateSourceRace.firstAvailable(sources: sources, load: { source in
            if source.kind == self.sources[0].kind {
                try? await Task.sleep(nanoseconds: 50_000_000)
                return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: nil)
            }
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: .signatureInvalid)
        }, onLateOutcome: { late.add($0) })
        XCTAssertNil(result.feed, "竞速：全部失败 → 无 feed")
        XCTAssertEqual(result.failureError, .signatureInvalid, "竞速：全部失败错误优先签名失败")
        XCTAssertTrue(late.all.isEmpty, "竞速：整体失败时没有迟到回调")
    }

    func testFirstFailureDoesNotAbortSlowerSuccessfulSource() async throws {
        let fast = try feed("1.0.50", "https://gitee.com/fast.zip")
        let start = Date()
        let result = await UpdateSourceRace.firstAvailable(sources: sources, load: { source in
            if source.kind == self.sources[0].kind {
                return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: .signatureInvalid)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: fast, failureError: nil)
        }, onLateOutcome: { _ in })
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.feed?.version, "1.0.50", "竞速：先失败不判死，慢的成功源仍胜出")
        XCTAssertGreaterThanOrEqual(elapsed, 0.15, "竞速：确实等到慢的成功源（\(elapsed)s）")
    }

    func testLateFailureIsDeliveredAndEmptySourceListFailsImmediately() async throws {
        let fast = try feed("1.0.50", "https://gitee.com/fast.zip")
        let late = LateCollector()
        let result = await UpdateSourceRace.firstAvailable(sources: sources, load: { source in
            if source.kind == self.sources[0].kind {
                return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: fast, failureError: nil)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            return UpdateSourceOutcome(releasesPageURL: source.releasesPageURL, feed: nil, failureError: nil)
        }, onLateOutcome: { late.add($0) })
        XCTAssertEqual(result.feed?.version, "1.0.50", "竞速：首源成功立即返回")
        let deadline = Date().addingTimeInterval(2)
        while late.all.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(late.all.count, 1, "竞速：迟到源失败也回调")
        XCTAssertNil(late.all.first?.feed)
        XCTAssertNil(late.all.first?.failureError, "竞速：迟到失败结果原样交回（无 feed / 无错误类型）")

        let empty = await UpdateSourceRace.firstAvailable(sources: [], load: { _ in
            UpdateSourceOutcome(releasesPageURL: self.sources[0].releasesPageURL, feed: nil, failureError: nil)
        }, onLateOutcome: { _ in })
        XCTAssertNil(empty.feed)
        XCTAssertNil(empty.failureError, "竞速：空源列表 → 无 feed 无错误（调用方兜底 URLError）")
    }
}
