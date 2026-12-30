// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Domain/UpdateSources.swift，
// 抽取为通用 AppUpdater 包：GitHub / Gitee 仓库地址改为按配置生成（不再写死某个 App 的仓库）。
import Foundation

/// 一个更新检查源：直接拉 appcast，或先查 Gitee 最新 Release 再取它的 appcast 资产。
public enum UpdateCheckSourceKind: Equatable, Sendable {
    case appcast(URL)
    case giteeLatestRelease(apiURL: URL)
}

/// 更新检查源（含降级用的发布页地址）。
public struct UpdateCheckSource: Equatable, Sendable {
    public let kind: UpdateCheckSourceKind
    public let releasesPageURL: URL

    public init(kind: UpdateCheckSourceKind, releasesPageURL: URL) {
        self.kind = kind
        self.releasesPageURL = releasesPageURL
    }

    /// GitHub Releases 源：直接读 `releases/latest/download/appcast.json`。
    public static func github(owner: String, repo: String) -> UpdateCheckSource {
        let base = "https://github.com/\(owner)/\(repo)/releases"
        return UpdateCheckSource(
            kind: .appcast(URL(string: "\(base)/latest/download/appcast.json")!),
            releasesPageURL: URL(string: "\(base)/latest")!
        )
    }

    /// Gitee Releases 源：Gitee 没有 `releases/latest/download/...` 直链，
    /// 先查公开仓库的 latest Release API（实测免令牌可用），再从 assets 里找 `appcast.json`。
    public static func gitee(owner: String, repo: String, apiBase: String = "https://gitee.com/api/v5") -> UpdateCheckSource {
        UpdateCheckSource(
            kind: .giteeLatestRelease(apiURL: URL(string: "\(apiBase)/repos/\(owner)/\(repo)/releases/latest")!),
            releasesPageURL: URL(string: "https://gitee.com/\(owner)/\(repo)/releases/latest")!
        )
    }
}

/// 解析 Gitee OpenAPI v5「最新 Release」JSON：从 assets 里找 `appcast.json` 的公开下载地址。
public enum GiteeReleaseLookup {
    /// Gitee 资产地址主机白名单：只接受官方域名，防被篡改的 API 响应把更新检查引到任意主机
    public static let defaultAllowedHosts: Set<String> = ["gitee.com"]

    /// 只接受 https + 白名单主机（且不允许带 userinfo 混淆真正主机）
    public static func isAllowedAppcastURL(_ url: URL, allowedHosts: Set<String> = defaultAllowedHosts) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              allowedHosts.contains(host),
              url.user == nil, url.password == nil else { return false }
        return true
    }

    public static func appcastURL(fromLatestReleaseJSON data: Data,
                                  allowedHosts: Set<String> = defaultAllowedHosts) -> URL? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let assets = root["assets"] as? [[String: Any]] else {
            return nil
        }
        for asset in assets {
            let name = (asset["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard name == "appcast.json" else { continue }
            let raw = (asset["browser_download_url"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let url = URL(string: raw), isAllowedAppcastURL(url, allowedHosts: allowedHosts) else { continue }
            return url
        }
        return nil
    }
}

/// 多源合并（纯逻辑）：输入都是验签通过的 feed。
/// - 选版本号最高的
/// - 同版本时安全字段（sha256 / minOS）必须一致，不一致返回 nil（整次拒绝）
/// - 合并同版本各源给出的下载镜像，去重保序
public enum UpdateFeedSelection {
    public static func select(from feeds: [AppcastFeed]) -> AppcastFeed? {
        let parsed: [(feed: AppcastFeed, version: SemVer)] = feeds.compactMap { feed in
            guard let version = SemVer(feed.version) else { return nil }
            return (feed, version)
        }
        guard let highest = parsed.map({ $0.version }).max() else { return nil }
        let top = parsed.filter { $0.version == highest }.map(\.feed)
        guard let first = top.first else { return nil }
        guard top.allSatisfy({ $0.sha256 == first.sha256 && $0.minOS == first.minOS }) else {
            return nil
        }
        var urls: [URL] = [first.zipURL]
        for feed in top {
            for url in [feed.zipURL] + feed.zipMirrors where !urls.contains(url) {
                urls.append(url)
            }
        }
        var merged = first
        merged.zipMirrors = Array(urls.dropFirst())
        return merged
    }

    /// 迟到源（首源已采用之后才回来的源）怎么处理：
    /// - 更高版本 → 补提示（`upgrade`）
    /// - 同版本且安全字段（sha256 / minOS）一致 → 合并下载镜像（`merge`；没有新镜像则 `ignore`）
    /// - 同版本但安全字段不一致 → 冲突（`conflict`，只记录：已采用的那份本身验签通过，可继续用）
    /// - 更低版本 / 版本号解析不了 → 忽略
    public static func decideLate(adopted: AppcastFeed, late: AppcastFeed) -> UpdateLateSourceDecision {
        guard let adoptedVersion = SemVer(adopted.version), let lateVersion = SemVer(late.version) else {
            return .ignore
        }
        if lateVersion > adoptedVersion {
            return .upgrade(late)
        }
        guard lateVersion == adoptedVersion else { return .ignore }
        guard let merged = select(from: [adopted, late]) else { return .conflict }
        return merged.downloadURLs.count > adopted.downloadURLs.count ? .merge(merged) : .ignore
    }
}

/// 迟到源（首源已采用后才回来）的决策结果，见 `UpdateFeedSelection.decideLate`。
public enum UpdateLateSourceDecision: Equatable, Sendable {
    case ignore
    case merge(AppcastFeed)
    case upgrade(AppcastFeed)
    case conflict
}

/// 一个更新源的加载结果（纯数据）：成功带验签通过的 feed，失败带错误（可为 nil）。
public struct UpdateSourceOutcome: Sendable {
    public let releasesPageURL: URL
    public let feed: AppcastFeed?
    public let failureError: AppUpdaterError?

    public init(releasesPageURL: URL, feed: AppcastFeed?, failureError: AppUpdaterError?) {
        self.releasesPageURL = releasesPageURL
        self.feed = feed
        self.failureError = failureError
    }
}

/// 多源更新检查竞速（纯逻辑，加载器可注入便于单测）：
/// - 所有源并发查，**第一个验签通过的 feed 立刻交付**（不等慢源：慢源卡满自己的超时也不再挡住弹窗）
/// - 其余源继续在后台查，迟到结果逐个经 `onLateOutcome` 交回（含失败），怎么处理由调用方定
/// - 全部失败才整体失败：错误优先 `signatureInvalid`，其次任一失败错误（为 nil 时调用方兜底）
public enum UpdateSourceRace {
    public static func firstAvailable(sources: [UpdateCheckSource],
                                      load: @escaping @Sendable (UpdateCheckSource) async -> UpdateSourceOutcome,
                                      onLateOutcome: @escaping @Sendable (UpdateSourceOutcome) -> Void) async -> UpdateSourceOutcome {
        guard !sources.isEmpty else {
            let fallback = URL(string: "https://github.com")!
            return UpdateSourceOutcome(releasesPageURL: fallback, feed: nil, failureError: nil)
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<UpdateSourceOutcome, Never>) in
            let state = RaceState(remaining: sources.count, continuation: continuation, onLateOutcome: onLateOutcome)
            for source in sources {
                Task.detached {
                    let outcome = await load(source)
                    state.finish(outcome)
                }
            }
        }
    }

    /// 共享状态（锁内读写）：首个成功立即 resume（且只 resume 一次）；全部失败时在最后一个 finish 里 resume。
    /// 已决定后的结果一律走 `onLateOutcome`（锁外回调）。
    private final class RaceState: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var continuation: CheckedContinuation<UpdateSourceOutcome, Never>?
        private var failures: [UpdateSourceOutcome] = []
        private var decided = false
        private let onLateOutcome: @Sendable (UpdateSourceOutcome) -> Void

        init(remaining: Int,
             continuation: CheckedContinuation<UpdateSourceOutcome, Never>,
             onLateOutcome: @escaping @Sendable (UpdateSourceOutcome) -> Void) {
            self.remaining = remaining
            self.continuation = continuation
            self.onLateOutcome = onLateOutcome
        }

        func finish(_ outcome: UpdateSourceOutcome) {
            var resume: (CheckedContinuation<UpdateSourceOutcome, Never>, UpdateSourceOutcome)?
            var late: UpdateSourceOutcome?

            lock.lock()
            remaining -= 1
            if !decided {
                if outcome.feed != nil {
                    decided = true
                    if let continuation { resume = (continuation, outcome) }
                    continuation = nil
                } else {
                    failures.append(outcome)
                    if remaining == 0 {
                        decided = true
                        let preferred = failures.first { $0.failureError == .signatureInvalid } ?? failures[0]
                        if let continuation { resume = (continuation, preferred) }
                        continuation = nil
                    }
                }
            } else {
                late = outcome
            }
            lock.unlock()

            if let (continuation, value) = resume {
                continuation.resume(returning: value)
            }
            if let late {
                onLateOutcome(late)
            }
        }
    }
}
