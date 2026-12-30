// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Domain/UpdateFeed.swift，
// 抽取为通用 AppUpdater 包：签名域标签（signingTag）与公钥改为配置注入，文案走 UpdaterStrings。
import Foundation
import CryptoKit

/// 更新源清单（appcast.json）：纯数据 + 严格解析，可单测。
/// 约定 JSON 字段：version / minOS(可选) / zipURL / sha256 / notes(可选) / history(可选) / zipMirrors(可选) / signature(可选)。
public struct AppcastFeed: Equatable, Sendable {
    /// 目标版本号（如 "1.0.1"；必须能被 SemVer 解析）
    public let version: String
    /// 可选：最低 macOS 版本（如 "14.0"）；nil / 解析失败当不限制
    public var minOS: String?
    /// 新版本 zip 下载地址（必须 http/https）
    public let zipURL: URL
    /// 小写 64 位十六进制 SHA-256
    public let sha256: String
    /// 更新说明（最新版的简短说明，可空；老 appcast 只有这个）
    public var notes: String
    /// 历史版本说明（新→旧；来自 appcast.json 的 history；旧 appcast 没有则空）
    public var history: [AppcastFeed.HistoryEntry]
    /// 同版本 zip 的其它镜像下载地址（如 Gitee Release 资产；必须 http/https）
    public var zipMirrors: [URL]
    /// appcast 签名（Ed25519 base64；对所有字段签名，防中间人篡改）
    public var signature: String?

    /// 单个版本的更新说明（markdown-lite 正文）
    public struct HistoryEntry: Equatable, Sendable {
        public let version: String
        public var notes: String

        public init(version: String, notes: String) {
            self.version = version
            self.notes = notes
        }
    }

    public init(version: String, minOS: String?, zipURL: URL, sha256: String, notes: String,
                history: [HistoryEntry] = [], zipMirrors: [URL] = [], signature: String? = nil) {
        self.version = version
        self.minOS = minOS
        self.zipURL = zipURL
        self.sha256 = sha256
        self.notes = notes
        self.history = history
        self.zipMirrors = zipMirrors
        self.signature = signature
    }

    /// 下载候选地址：主地址在前 + 去重后的镜像
    public var downloadURLs: [URL] {
        var urls: [URL] = [zipURL]
        for mirror in zipMirrors where !urls.contains(mirror) {
            urls.append(mirror)
        }
        return urls
    }

    /// 签名原文（v1）：域标签行 + 字段顺序固定、每个字段「UTF-8 字节数:值」+ 换行，避免分隔符歧义。
    /// 与 tShot 的 `scripts/make-release.sh` 里 Python 生成逻辑逐字节一致（域标签换成 `signingTag`）。
    public func signingPayload(signingTag: String) -> Data {
        Self.signingPayload(signingTag: signingTag, version: version, minOS: minOS, zipURL: zipURL,
                            sha256: sha256, notes: notes, zipMirrors: zipMirrors, history: history)
    }

    /// 签名原文的纯函数版本（不依赖 feed 解析结果；发版脚本 / 测试向量对照用）。
    public static func signingPayload(signingTag: String, version: String, minOS: String?, zipURL: URL,
                                      sha256: String, notes: String, zipMirrors: [URL],
                                      history: [HistoryEntry]) -> Data {
        var payload = "\(signingTag)\n"
        func appendField(_ value: String) {
            payload += "\(value.utf8.count):"
            payload += value
            payload += "\n"
        }
        appendField(version)
        appendField(minOS ?? "")
        appendField(zipURL.absoluteString)
        appendField(sha256)
        appendField(notes)
        appendField(String(zipMirrors.count))
        for mirror in zipMirrors { appendField(mirror.absoluteString) }
        appendField(String(history.count))
        for entry in history {
            appendField(entry.version)
            appendField(entry.notes)
        }
        return Data(payload.utf8)
    }

    /// 跨版本更新：给用户看的说明 = 当前版本(不含) → 目标版本(含) 之间每个版本的说明（新→旧）。
    /// - `history` 为空（老 appcast）→ 只有最新版 `notes` 一条
    /// - `history` 没覆盖到目标版本 → 用 `notes` 作为目标版本的说明补在最前
    /// - 当前版本解析不了 → 只显示目标版本那一条
    public func notesSince(currentVersion: String) -> [HistoryEntry] {
        let target = SemVer(version)
        let current = SemVer(currentVersion)
        var entries = history.filter { entry in
            guard let v = SemVer(entry.version), let t = target, v <= t else { return false }
            if let c = current { return v > c }
            return v == t
        }
        entries.sort { lhs, rhs in
            guard let l = SemVer(lhs.version), let r = SemVer(rhs.version) else { return false }
            return l > r
        }
        if !entries.contains(where: { $0.version == version }), !notes.isEmpty {
            entries.insert(HistoryEntry(version: version, notes: notes), at: 0)
        }
        if entries.isEmpty, !notes.isEmpty {
            return [HistoryEntry(version: version, notes: notes)]
        }
        return entries
    }

    /// 解析 appcast.json：任何必需字段缺失 / 版本号非法 / URL 非法 / sha256 不是 64 位 hex → nil
    public static func parse(_ data: Data) -> AppcastFeed? {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }

        let version = raw.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SemVer(version) != nil else { return nil }

        let urlText = raw.zipURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlText),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }

        let digest = raw.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { return nil }

        let notes = raw.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 可选 zipMirrors：只保留合法 http(s) 地址（非法条目忽略，不挡主字段解析）
        var mirrors: [URL] = []
        for rawMirror in raw.zipMirrors ?? [] {
            let text = rawMirror.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mirror = URL(string: text),
                  let scheme = mirror.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = mirror.host, !host.isEmpty,
                  !mirrors.contains(mirror) else { continue }
            mirrors.append(mirror)
        }

        // 可选 history：版本号不合法 / 没正文的条目直接忽略（不影响主字段解析）
        var history: [HistoryEntry] = []
        for item in raw.history ?? [] {
            let entryVersion = (item.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard SemVer(entryVersion) != nil else { continue }
            let entryNotes = item.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !entryNotes.isEmpty else { continue }
            history.append(HistoryEntry(version: entryVersion, notes: entryNotes))
        }
        let minOS = raw.minOS?.trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = raw.signature?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppcastFeed(version: version, minOS: minOS, zipURL: url, sha256: digest,
                           notes: notes, history: history, zipMirrors: mirrors,
                           signature: signature?.isEmpty == true ? nil : signature)
    }

    /// 当前系统版本是否满足 minOS：没写 minOS / 任一边解析失败 → true（不挡更新）
    public func isCompatible(withSystemVersion systemVersion: String) -> Bool {
        guard let minOS, !minOS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let minimum = SemVer(minOS) else { return true }
        guard let current = SemVer(systemVersion) else { return true }
        return current >= minimum
    }

    private struct Raw: Decodable {
        var version: String
        var minOS: String?
        var zipURL: String
        var sha256: String
        var notes: String?
        var history: [RawHistory]?
        var zipMirrors: [String]?
        var signature: String?
    }

    private struct RawHistory: Decodable {
        var version: String?
        var notes: String?
    }
}

/// appcast 签名验证（Ed25519 / CryptoKit；公钥由配置注入，不硬编码在库里）。
public struct AppcastVerifier: Sendable {
    public let publicKeyBase64: String
    public let signingTag: String

    public init(publicKeyBase64: String, signingTag: String) {
        self.publicKeyBase64 = publicKeyBase64
        self.signingTag = signingTag
    }

    public func verify(_ feed: AppcastFeed) -> Bool {
        Self.verify(feed: feed, publicKeyBase64: publicKeyBase64, signingTag: signingTag)
    }

    /// 验签：`signature`（base64）必须是 `feed.signingPayload(signingTag:)` 的 Ed25519 签名。
    public static func verify(feed: AppcastFeed, publicKeyBase64: String, signingTag: String) -> Bool {
        guard let signatureText = feed.signature, let signature = Data(base64Encoded: signatureText),
              let keyData = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return publicKey.isValidSignature(signature, for: feed.signingPayload(signingTag: signingTag))
    }
}

/// 更新包下载策略（纯逻辑，可单测）：
/// - URL 白名单：生产路径只允许 https（`AppcastFeed.parse` 宽松允许 http 只给测试 / Debug 覆盖用）
/// - 体积硬上限：Content-Length 或累计下载字节任一超限就中止，防异常 / 恶意超大包写满磁盘
public enum UpdateDownloadPolicy {
    /// 单个更新包最大 300 MiB（远大于一般安装包体积）
    public static let maxDownloadBytes: Int64 = 300 * 1024 * 1024
    /// 更新元数据（appcast / Gitee Release API）响应体上限 4 MiB（实际 appcast ~10 KB）
    public static let maxMetadataResponseBytes = 4 * 1024 * 1024

    public static func isAllowedDownloadURL(_ url: URL, allowInsecureHTTP: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else { return false }
        if scheme == "https" { return true }
        return allowInsecureHTTP && scheme == "http"
    }

    /// 是否超过体积上限：`totalBytesExpected`（Content-Length，未知传 <= 0）或累计已写字节超过上限
    public static func shouldAbortDownload(totalBytesExpected: Int64, totalBytesWritten: Int64,
                                           maxBytes: Int64 = maxDownloadBytes) -> Bool {
        guard maxBytes > 0 else { return false }
        if totalBytesExpected > maxBytes { return true }
        return totalBytesWritten > maxBytes
    }

    /// 元数据响应的 Content-Length 是否可接受（未知 / <= 0 先放行，靠接收时累计上限兜底）
    public static func isMetadataResponseSizeAllowed(expectedContentLength: Int64,
                                                    maxBytes: Int = maxMetadataResponseBytes) -> Bool {
        guard maxBytes > 0 else { return true }
        guard expectedContentLength > 0 else { return true }
        return expectedContentLength <= Int64(maxBytes)
    }

    /// 再收 `addingBytes` 后是否会超过元数据响应上限（用 Int64 防溢出）
    public static func wouldExceedMetadataLimit(currentBytes: Int, addingBytes: Int,
                                                maxBytes: Int = maxMetadataResponseBytes) -> Bool {
        guard maxBytes > 0 else { return false }
        guard currentBytes >= 0, addingBytes >= 0 else { return true }
        return Int64(currentBytes) + Int64(addingBytes) > Int64(maxBytes)
    }
}

/// 更新器错误（面向用户的描述文案；默认中文，可按 UpdaterStrings 定制）
public enum AppUpdaterError: LocalizedError, Equatable, Sendable {
    case checksumMismatch
    case unzipFailed
    case bundleMismatch
    case signatureInvalid
    case sourceConflict
    case insecureURL
    case downloadTooLarge
    case responseTooLarge

    public var errorDescription: String? { localizedDescription(using: UpdaterStrings()) }

    public func localizedDescription(using strings: UpdaterStrings) -> String {
        switch self {
        case .checksumMismatch: return strings.errorChecksumMismatch
        case .unzipFailed: return strings.errorUnzipFailed
        case .bundleMismatch: return strings.errorBundleMismatch
        case .signatureInvalid: return strings.errorSignatureInvalid
        case .sourceConflict: return strings.errorSourceConflict
        case .insecureURL: return strings.errorInsecureURL
        case .downloadTooLarge: return strings.errorDownloadTooLarge
        case .responseTooLarge: return strings.errorResponseTooLarge
        }
    }
}
