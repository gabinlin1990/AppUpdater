// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Flows/UpdateCheckingHUD.swift，
// 抽取为 AppUpdaterUI：去掉对 tShot 的 FloatingPanel / PanelStyle / AccessibilityLabels 依赖，自绘小浮窗。
import AppKit
import AppUpdaterCore

/// 手动「检查更新…」的轻提示：居中小浮窗「转圈 + 正在检查更新…」。
/// 非激活、不拦鼠标、不抢键盘焦点；由 `UpdaterController` 在手动检查时显示，结果 / 报错时收起。
@MainActor
public final class UpdaterCheckingHUD {
    /// 小浮窗固定尺寸（点）
    public static let size = CGSize(width: 176, height: 44)

    private let strings: UpdaterStrings
    private var panel: NSPanel?
    /// 延迟显示的待执行任务（还没到点就被 `close()` 取消）
    private var pendingShow: Task<Void, Never>?

    public init(strings: UpdaterStrings = UpdaterStrings()) {
        self.strings = strings
    }

    /// 延迟 `delay` 秒后显示（极快返回时不会闪一下）；已显示则忽略
    public func show(after delay: TimeInterval = 0) {
        guard panel == nil, pendingShow == nil else { return }
        pendingShow = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.pendingShow = nil
            self?.showNow()
        }
    }

    /// 收起提示（含取消还没到点的延迟显示）
    public func close() {
        pendingShow?.cancel()
        pendingShow = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func showNow() {
        guard panel == nil else { return }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: screenFrame.midX - Self.size.width / 2,
                           y: screenFrame.midY - Self.size.height / 2 + 60,
                           width: Self.size.width, height: Self.size.height)
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = UpdaterCheckingView(frame: NSRect(origin: .zero, size: Self.size), text: strings.checkingUpdates)
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

/// 提示内容：小转圈 + 文字
private final class UpdaterCheckingView: NSView {
    private let spinner = NSProgressIndicator()
    private let text: String

    init(frame frameRect: NSRect, text: String) {
        self.text = text
        super.init(frame: frameRect)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.frame = CGRect(x: 14, y: (frameRect.height - 16) / 2, width: 16, height: 16)
        spinner.setAccessibilityElement(false)
        addSubview(spinner)
        spinner.startAnimation(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    // MARK: - 无障碍（VoiceOver）

    /// 提示本身是一句状态文本（不抢键盘焦点），VoiceOver 能直接读到「正在检查更新…」
    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

    override func accessibilityLabel() -> String? { text }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.7).setStroke()
        path.lineWidth = 1
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: CGPoint(x: spinner.frame.maxX + 8, y: bounds.midY - size.height / 2),
            withAttributes: attributes
        )
    }
}
