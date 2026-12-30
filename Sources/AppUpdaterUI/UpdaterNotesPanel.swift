// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 UI/UpdateNotesPanel.swift，
// 抽取为 AppUpdaterUI：文案走注入的 UpdaterStrings，类名加 Updater 前缀避免与宿主旧代码冲突。
import AppKit
import AppUpdaterCore

/// 「发现新版本」面板：**固定尺寸**（不随更新说明长短伸缩）、可滚动、原生富文本排版。
/// 跨版本更新时把当前版本之后每个版本的说明都列出来（`AppcastFeed.notesSince`）。
@MainActor
public final class UpdaterNotesPanel: NSObject, NSWindowDelegate {
    public enum Choice: Sendable {
        case install
        case openReleases
        /// 跳过这个版本：不再自动提示它，出了更高版本仍会提醒
        case skipVersion
        /// 关闭自动更新提醒（手动检查与设置里可重新打开）
        case disableReminders
        case later
    }

    /// 面板固定内容尺寸（宽 × 高）
    public static let contentSize = NSSize(width: 520, height: 430)

    private let strings: UpdaterStrings
    private var window: NSWindow?
    private var choice: Choice = .later
    private var continuation: CheckedContinuation<Choice, Never>?
    private var hasFinished = false
    /// 当前还开着、等用户选的面板（同一时间只会有这一个）
    private static var active: UpdaterNotesPanel?

    private init(strings: UpdaterStrings) {
        self.strings = strings
    }

    /// 手动「检查更新…」时若面板还开着（只是被别的窗口压到后面）：把已有面板提到最前，不重复开
    @discardableResult
    public static func bringActiveToFront() -> Bool {
        guard let active, active.window != nil else { return false }
        active.bringToFront()
        return true
    }

    /// 当前是否有面板正在等用户选择
    public static var hasActivePanel: Bool {
        active?.window != nil
    }

    private func bringToFront() {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window?.makeKeyAndOrderFront(nil)
    }

    /// 异步弹窗（非模态，不阻塞主 RunLoop），等用户选完返回选择
    /// - Parameter showsDisableReminders: 已经是「不再提醒」状态时不用再摆一次那个按钮（手动检查仍会弹本面板）
    public static func run(version: String, currentVersion: String,
                           entries: [AppcastFeed.HistoryEntry],
                           showsDisableReminders: Bool = true,
                           strings: UpdaterStrings = UpdaterStrings()) async -> Choice {
        let controller = UpdaterNotesPanel(strings: strings)
        return await controller.runPanel(version: version, currentVersion: currentVersion,
                                         entries: entries, showsDisableReminders: showsDisableReminders)
    }

    private func runPanel(version: String, currentVersion: String,
                          entries: [AppcastFeed.HistoryEntry],
                          showsDisableReminders: Bool) async -> Choice {
        await withCheckedContinuation { (continuation: CheckedContinuation<Choice, Never>) in
            self.continuation = continuation
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }

            let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                  styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
            window.title = strings.notesWindowTitle
            window.isReleasedWhenClosed = false
            // 浮窗层级 + 跟随所有 Space：点别处（设置窗口 / 别的 App）不会被压到后面「看不见」，
            // 非模态 panel 必须自己保证始终在最前，用户没选完就不会消失
            window.level = .floating
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.delegate = self
            window.center()
            window.contentView = makeContentView(version: version, currentVersion: currentVersion,
                                                 entries: entries, showsDisableReminders: showsDisableReminders)
            self.window = window
            Self.active = self

            window.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - 内容

    private func makeContentView(version: String, currentVersion: String,
                                 entries: [AppcastFeed.HistoryEntry],
                                 showsDisableReminders: Bool) -> NSView {
        let width = Self.contentSize.width
        let height = Self.contentSize.height
        let content = UpdaterNotesContentView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let margin: CGFloat = 24
        let innerWidth = width - margin * 2

        // 底部两行按钮：主操作行在底，次要操作（跳过此版本 / 不再提醒）在上一行
        let buttonHeight: CGFloat = 30
        let buttonY = height - 24 - buttonHeight
        let secondaryHeight: CGFloat = 22
        let secondaryY = buttonY - 8 - secondaryHeight
        let separatorY = secondaryY - 10

        // 标题
        let title = NSTextField(labelWithString: strings.format(strings.notesTitle, [version]))
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: margin, y: 20, width: innerWidth, height: 24)
        content.addSubview(title)

        // 副标题：当前版本 → 目标版本
        let subtitleText: String
        if entries.count > 1 {
            subtitleText = strings.format(strings.notesSubtitleMulti, [currentVersion, version, "\(entries.count)"])
        } else {
            subtitleText = strings.format(strings.notesSubtitle, [currentVersion, version])
        }
        let subtitle = NSTextField(labelWithString: subtitleText)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.frame = NSRect(x: margin, y: 48, width: innerWidth, height: 18)
        content.addSubview(subtitle)

        // 可滚动的说明正文（固定大小）：圆角卡片底 + 透明文本视图（去掉旧式 bezel 边框）
        let scrollFrame = NSRect(x: margin, y: 78, width: innerWidth,
                                 height: separatorY - 10 - 78)
        content.addSubview(UpdaterNotesCardView(frame: scrollFrame))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = scrollFrame
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // 滚动样式全部交回系统默认（跟随「系统设置 → 外观 → 显示滚动条」）；不放大滚动步长
        if let textView = scroll.documentView as? NSTextView {
            textView.drawsBackground = false
            textView.isEditable = false
            textView.isSelectable = true
            textView.textContainerInset = NSSize(width: 14, height: 12)
            let body: NSAttributedString
            if entries.isEmpty {
                body = NSAttributedString(string: strings.notesEmpty,
                                          attributes: [
                                              .font: NSFont.systemFont(ofSize: UpdaterNotesFormatter.bodyFontSize),
                                              .foregroundColor: NSColor.secondaryLabelColor
                                          ])
            } else {
                body = UpdaterNotesFormatter.attributedNotes(entries: entries)
            }
            textView.textStorage?.setAttributedString(body)
            textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        content.addSubview(scroll)

        // 底部按钮：稍后 / 打开发布页 / 下载并安装（默认）
        let later = makeButton(title: strings.buttonLater, action: #selector(laterTapped))
        later.keyEquivalent = "\u{1b}"
        later.frame = NSRect(x: margin, y: buttonY, width: 72, height: buttonHeight)

        let install = makeButton(title: strings.buttonInstall, action: #selector(installTapped))
        install.keyEquivalent = "\r"
        install.frame = NSRect(x: width - margin - 116, y: buttonY, width: 116, height: buttonHeight)

        let releases = makeButton(title: strings.buttonOpenReleases, action: #selector(releasesTapped))
        releases.frame = NSRect(x: install.frame.minX - 10 - 110, y: buttonY, width: 110, height: buttonHeight)

        // 次要操作行：「跳过此版本」「不再提醒」（不想要这个版本 / 不想被打扰）
        let skip = makeSmallButton(title: strings.buttonSkipVersion, action: #selector(skipVersionTapped))
        skip.toolTip = strings.format(strings.skipVersionTooltip, [version])
        let noRemind = makeSmallButton(title: strings.buttonDontRemind, action: #selector(disableRemindersTapped))
        noRemind.toolTip = strings.dontRemindTooltip
        var secondary: [NSButton] = [skip]
        if showsDisableReminders { secondary.append(noRemind) }
        var secondaryX = margin
        for button in secondary {
            button.sizeToFit()
            let buttonWidth = ceil(button.frame.width) + 10
            button.frame = NSRect(x: secondaryX, y: secondaryY, width: buttonWidth, height: secondaryHeight)
            secondaryX = button.frame.maxX + 8
            content.addSubview(button)
        }

        let separator = NSBox(frame: NSRect(x: 0, y: separatorY, width: width, height: 1))
        separator.boxType = .custom
        separator.borderWidth = 0
        separator.fillColor = .separatorColor
        separator.contentViewMargins = .zero
        content.addSubview(separator)

        content.addSubview(later)
        content.addSubview(releases)
        content.addSubview(install)
        return content
    }

    private func makeButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func makeSmallButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }

    // MARK: - 交互

    @objc private func installTapped() {
        choice = .install
        finishModal()
    }

    @objc private func releasesTapped() {
        choice = .openReleases
        finishModal()
    }

    @objc private func skipVersionTapped() {
        choice = .skipVersion
        finishModal()
    }

    @objc private func disableRemindersTapped() {
        choice = .disableReminders
        finishModal()
    }

    @objc private func laterTapped() {
        choice = .later
        finishModal()
    }

    private func finishModal() {
        finish(with: choice)
    }

    /// 点窗口关闭按钮 = 稍后
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        finish(with: .later)
        return false
    }

    private func finish(with result: Choice) {
        guard !hasFinished else { return }
        hasFinished = true
        choice = result
        if Self.active === self { Self.active = nil }
        let w = window
        window = nil
        w?.orderOut(nil)
        w?.delegate = nil
        w?.close()
        let cont = continuation
        continuation = nil
        cont?.resume(returning: result)
    }
}

/// 面板内容视图：左上原点（方便按顶边排布）
private final class UpdaterNotesContentView: NSView {
    override var isFlipped: Bool { true }
}

/// 更新说明正文的圆角卡片底（跟随系统深浅色）
private final class UpdaterNotesCardView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
