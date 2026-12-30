// AppUpdater 通用包：设置页（关于 / 更新）用的状态模型与 AppKit 视图。
// 出自 tShot 设置窗「通用 → 更新」区的 appVersionText / updateReminderToggled / checkForUpdatesFromSettings，
// 抽取为可被 SwiftUI（ObservableObject）或 AppKit 宿主直接嵌入的组件。
import AppKit
import Combine
import AppUpdaterCore

/// 设置页「更新」区的状态模型：
/// - `automaticallyChecksForUpdates` 读写偏好里的「不再提醒」反向开关；
/// - `versionText` 是「版本 x.y.z（构建号）」；
/// - `checkForUpdates()` 触发手动检查（与菜单「检查更新…」同一路径）。
@MainActor
public final class UpdaterSettingsModel: ObservableObject {
    public let controller: UpdaterController
    public let strings: UpdaterStrings
    public let versionText: String
    public let autoCheckLabel: String
    public let checkNowTitle: String
    public let hintText: String

    @Published public var automaticallyChecksForUpdates: Bool {
        didSet {
            guard automaticallyChecksForUpdates != oldValue else { return }
            controller.session.setAutoRemindersEnabled(automaticallyChecksForUpdates)
        }
    }

    /// - Parameter currentBuild: 构建号（Info.plist `CFBundleVersion`）；nil 读主 bundle
    public init(controller: UpdaterController, currentBuild: String? = nil) {
        self.controller = controller
        let strings = controller.strings
        self.strings = strings
        self.autoCheckLabel = strings.settingsAutoCheckLabel
        self.checkNowTitle = strings.settingsCheckNowButton
        self.hintText = strings.settingsAutoCheckHint
        let build = currentBuild ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "-"
        self.versionText = strings.format(strings.settingsVersionFormat, [controller.session.currentVersion, build])
        self.automaticallyChecksForUpdates = !controller.session.loadPreferences().autoRemindersDisabled
    }

    public func checkForUpdates() {
        controller.checkForUpdates()
    }
}

/// AppKit 版设置区视图：自动检查复选框 + 提示 + 版本 + 「检查更新…」按钮。
/// （SwiftUI 宿主可直接用 `UpdaterSettingsModel` 自己排 Form。）
@MainActor
public final class UpdaterSettingsView: NSView {
    public let model: UpdaterSettingsModel
    private let checkbox: NSButton
    private let versionLabel: NSTextField

    public init(model: UpdaterSettingsModel) {
        self.model = model
        let strings = model.strings
        self.checkbox = NSButton(checkboxWithTitle: model.autoCheckLabel,
                                 target: nil, action: nil)
        self.versionLabel = NSTextField(labelWithString: model.versionText)
        super.init(frame: .zero)

        checkbox.target = self
        checkbox.action = #selector(toggleAutoCheck)

        let hint = NSTextField(labelWithString: model.hintText)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byWordWrapping
        hint.maximumNumberOfLines = 2
        hint.preferredMaxLayoutWidth = 360

        versionLabel.font = .systemFont(ofSize: 12)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.lineBreakMode = .byTruncatingTail

        let button = NSButton(title: model.checkNowTitle, target: self, action: #selector(checkNow))
        button.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonRow = NSStackView(views: [versionLabel, spacer, button])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.alignment = .centerY

        let stack = NSStackView(views: [checkbox, hint, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        _ = strings
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func toggleAutoCheck() {
        model.automaticallyChecksForUpdates = checkbox.state == .on
    }

    @objc private func checkNow() {
        model.checkForUpdates()
    }
}
