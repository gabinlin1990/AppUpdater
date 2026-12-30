import XCTest
import AppUpdaterCore
import AppUpdaterUI

/// 更新说明排版（AppKit NSAttributedString，不弹窗口 / 不起 App）
final class NotesFormatterTests: XCTestCase {
    func testMarkdownLiteFormatting() {
        let attributed = UpdaterNotesFormatter.attributedMarkdown("### 修复\n- 修了 **边框** 问题\n- 改了 `CanvasBuffer`\n普通段落")
        let text = attributed.string
        XCTAssertTrue(text.contains("修复"), "排版含标题文字")
        XCTAssertFalse(text.contains("#"), "标题不留 # 标记")
        XCTAssertTrue(text.contains("•"), "列表项加 • 前缀")
        XCTAssertFalse(text.contains("**"), "加粗标记被吃掉")
        XCTAssertFalse(text.contains("`"), "代码标记被吃掉")
        XCTAssertTrue(text.contains("边框") && text.contains("CanvasBuffer"), "行内文字保留")
        XCTAssertTrue(text.contains("普通段落"))

        // 加粗 / 代码段用上了不同字体
        let ns = attributed.string as NSString
        let boldRange = ns.range(of: "边框")
        XCTAssertNotEqual(boldRange.location, NSNotFound)
        if boldRange.location != NSNotFound, let font = attributed.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont {
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold), "** 内容为加粗字体")
        } else {
            XCTFail("找不到加粗段字体")
        }
        let codeRange = ns.range(of: "CanvasBuffer")
        if codeRange.location != NSNotFound, let font = attributed.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont {
            XCTAssertTrue(font.isFixedPitch, "` 内容为等宽字体")
        } else {
            XCTFail("找不到代码段字体")
        }
        XCTAssertFalse(attributed.string.hasSuffix("\n"), "去掉末尾多余换行")
    }

    func testMultiVersionNotes() {
        let multi = UpdaterNotesFormatter.attributedNotes(entries: [
            .init(version: "1.0.21", notes: "- 新"),
            .init(version: "1.0.20", notes: "- 旧")
        ]).string
        XCTAssertTrue(multi.contains("v1.0.21") && multi.contains("v1.0.20"), "多版本各有版本小标题")
        if let newRange = multi.range(of: "v1.0.21"), let oldRange = multi.range(of: "v1.0.20") {
            XCTAssertLessThan(newRange.lowerBound, oldRange.lowerBound, "新版本在前")
        } else {
            XCTFail("找不到版本小标题")
        }
    }

    func testEmptyAndHeadingEdgeCases() {
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("").string, "")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("   \n  \n").string, "")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("#").string, "#", "只有 # 不算标题（没有文字）")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("# 标题").string, "标题")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("* 项目").string, "•\t项目")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("+ 项目").string, "•\t项目")
        XCTAssertEqual(UpdaterNotesFormatter.attributedMarkdown("-").string, "-", "只有 - 不算列表（空正文）")
        XCTAssertEqual(UpdaterNotesFormatter.attributedNotes(entries: []).string, "")
    }

    func testUpdaterStringsHaveAllUIKeysNonEmpty() {
        for strings in [UpdaterStrings(), UpdaterStrings.english] {
            let fields: [String] = [
                strings.errorChecksumMismatch, strings.errorUnzipFailed, strings.errorBundleMismatch,
                strings.errorSignatureInvalid, strings.errorSourceConflict, strings.errorInsecureURL,
                strings.errorDownloadTooLarge, strings.errorResponseTooLarge, strings.installErrorBundleIDMismatch,
                strings.installErrorStagingFailed, strings.installErrorCannotReplace, strings.installErrorRollbackFailed,
                strings.progressDownloadingWithTotal, strings.progressDownloadingReceived, strings.progressVerifying,
                strings.progressUnzipping, strings.progressInstalling, strings.checkingUpdates,
                strings.notesWindowTitle, strings.notesTitle, strings.notesSubtitle, strings.notesSubtitleMulti,
                strings.notesEmpty, strings.buttonLater, strings.buttonInstall, strings.buttonOpenReleases,
                strings.buttonSkipVersion, strings.buttonDontRemind, strings.skipVersionTooltip, strings.dontRemindTooltip,
                strings.progressWindowTitle, strings.progressTitle, strings.progressBarLabel, strings.downloadSourceLabel,
                strings.buttonCancel, strings.upToDateTitle, strings.upToDateMessage, strings.buttonOK,
                strings.checkFailedTitle, strings.checkFailedMessage, strings.needsSystemTitle, strings.needsSystemMessage,
                strings.downloadFailedTitle, strings.triedDownloadSources, strings.authPanelPrompt, strings.authPanelMessage,
                strings.manualInstallTitle, strings.reasonTranslocated, strings.reasonFolderAccess,
                strings.manualInstallInstructions, strings.relaunchRolledBackTitle, strings.relaunchRolledBackMessage,
                strings.relaunchFailedTitle, strings.relaunchFailedMessage, strings.menuCheckForUpdates,
                strings.settingsAutoCheckLabel, strings.settingsCheckNowButton, strings.settingsVersionFormat,
                strings.settingsAutoCheckHint, strings.settingsStatusChecking, strings.settingsStatusUpToDate,
                strings.settingsStatusFailed
            ]
            XCTAssertTrue(fields.allSatisfy { !$0.isEmpty }, "全部文案非空")
        }
        XCTAssertNotEqual(UpdaterStrings().menuCheckForUpdates, UpdaterStrings.english.menuCheckForUpdates)
    }
}
