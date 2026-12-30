// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Domain/UpdatePreferencesStore.swift，
// 抽取为通用 AppUpdater 包：持久化键由配置的 defaultsKeyPrefix 派生（不再写死 tShot.update.*）。
import Foundation

/// 更新提醒偏好：
/// - `skippedVersion`：「跳过此版本」——只跳过这一个版本，出了更高版本照常提醒
/// - `autoRemindersDisabled`：「不再提醒」——关掉自动检查和弹更新提示（手动「检查更新…」仍可用，设置里可重新打开）
/// 「稍后」不落盘：下次启动照常按 24h 自动检查提醒。
public struct UpdatePreferences: Equatable, Sendable {
    public var skippedVersion: String?
    public var autoRemindersDisabled: Bool = false

    public init(skippedVersion: String? = nil, autoRemindersDisabled: Bool = false) {
        self.skippedVersion = skippedVersion
        self.autoRemindersDisabled = autoRemindersDisabled
    }
}

/// 更新提醒偏好的唯一持久化入口（版本化 JSON 快照）。
/// 缺失 / 损坏 / 未知版本 / 非法版本号一律回退默认值（不崩、不挡更新）。
public enum UpdatePreferencesStore {
    /// 当前快照格式版本
    public static let currentSnapshotVersion = 1

    /// 持久化键：由默认键前缀派生（如 `tShot.update` → `tShot.update.preferences.v1`）
    public static func persistenceKey(prefix: String) -> String { "\(prefix).preferences.v1" }

    private struct Snapshot: Codable, VersionedSnapshot {
        static let currentVersion = UpdatePreferencesStore.currentSnapshotVersion
        var version: Int
        var skippedVersion: String?
        var autoRemindersDisabled: Bool
    }

    // MARK: - 读 / 写

    public static func load(defaults: UserDefaults = .standard, key: String) -> UpdatePreferences {
        preferences(from: defaults.data(forKey: key))
    }

    public static func save(_ preferences: UpdatePreferences, defaults: UserDefaults = .standard, key: String) {
        let snapshot = Snapshot(version: currentSnapshotVersion,
                                skippedVersion: preferences.skippedVersion,
                                autoRemindersDisabled: preferences.autoRemindersDisabled)
        VersionedSnapshotStore.save(snapshot, to: defaults, key: key)
    }

    /// 清除持久化（回到「没跳过任何版本、自动提醒开启」）
    public static func clearPersistence(defaults: UserDefaults = .standard, key: String) {
        VersionedSnapshotStore.clear(in: defaults, key: key)
    }

    // MARK: - 纯编解码（可单测）

    /// 从快照 Data 还原偏好：缺失 / 损坏 / 版本不认 → 默认；跳过的版本号解析不了 → 当没跳过
    public static func preferences(from data: Data?) -> UpdatePreferences {
        guard let snapshot = VersionedSnapshotStore.decode(Snapshot.self, from: data) else {
            return UpdatePreferences()
        }
        var preferences = UpdatePreferences()
        if let skipped = snapshot.skippedVersion, let parsed = SemVer(skipped) {
            preferences.skippedVersion = parsed.string
        }
        preferences.autoRemindersDisabled = snapshot.autoRemindersDisabled
        return preferences
    }
}

/// 自动检查更新时要不要弹「发现新版本」面板（纯逻辑）：
/// - 「不再提醒」开着 → 不弹
/// - 当前要提示的版本正是用户「跳过」的那个 → 不弹（更高版本仍会弹）
/// 手动「检查更新…」不走这个策略，用户主动查就照常显示面板。
public enum UpdateReminderPolicy {
    public static func shouldAutoPrompt(version: String, preferences: UpdatePreferences) -> Bool {
        if preferences.autoRemindersDisabled { return false }
        if let skipped = preferences.skippedVersion,
           let skippedVersion = SemVer(skipped),
           let target = SemVer(version),
           skippedVersion == target {
            return false
        }
        return true
    }
}
