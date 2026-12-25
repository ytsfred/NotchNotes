import AppKit
@testable import MarkdownEngine
import SwiftUI
import Testing
@testable import NotchNotes

private final class AutoGrowLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct AutoGrowEditorTests {
    nonisolated private static let snapshotDirectory = ProcessInfo.processInfo.environment["NOTCH_AUTOGROW_SNAPSHOT_DIR"]

    @MainActor
    private struct Env {
        let controller: NotchPanelController
        let store: NoteStore
        let settings: AppSettingsStore
        let defaults: UserDefaults
        let suiteName: String
        let editorState: EditorInteractionState
        let cleanup: @MainActor () -> Void
    }

    private func makeEnv(
        initialText: String = "",
        preset: DrawerSizePreset = .small,
        mode: AppearanceMode = .dark,
        displays: [DisplayMetrics]? = nil
    ) throws -> Env {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoGrowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let suiteName = "NotchNotesTests.AutoGrow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        store.updateText(initialText)
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: AutoGrowLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode
        settings.drawerSizePreset = preset

        let shelf = FileShelfStore(defaults: defaults)
        let editorState = EditorInteractionState()
        let slash = SlashCommandSession()
        let resolvedDisplays = displays ?? [
            DisplayMetrics(
                displayID: 901,
                frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
                visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
                measuredNotchSize: NSSize(width: 185, height: 32),
                isBuiltIn: true,
                isMain: true
            )
        ]

        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: shelf,
            editorInteractionState: editorState,
            slashSession: slash,
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: resolvedDisplays[0].frame.midX, y: resolvedDisplays[0].frame.midY) },
            displaysProvider: { resolvedDisplays }
        )
        controller.goalStore.markOpenedTodayForTesting()

        let cleanup: @MainActor () -> Void = {
            controller.collapse(animated: false)
            controller.flush()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        return Env(
            controller: controller,
            store: store,
            settings: settings,
            defaults: defaults,
            suiteName: suiteName,
            editorState: editorState,
            cleanup: cleanup
        )
    }

    private func spin(_ milliseconds: Int = 60) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private func findEditor(in panel: NSWindow) -> NativeTextView? {
        guard let root = panel.contentView else { return nil }
        func walk(_ view: NSView) -> NativeTextView? {
            if let tv = view as? NativeTextView { return tv }
            for sub in view.subviews {
                if let match = walk(sub) { return match }
            }
            return nil
        }
        return walk(root)
    }

    private func pressReturn(in textView: NativeTextView) {
        let range = textView.selectedRange()
        if textView.shouldChangeText(in: range, replacementString: "\n") {
            textView.insertNewline(nil)
        }
    }

    private func typeText(_ text: String, in textView: NativeTextView) {
        let range = textView.selectedRange()
        if textView.shouldChangeText(in: range, replacementString: text) {
            textView.textStorage?.replaceCharacters(in: range, with: text)
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        }
    }

    private func replaceAllText(_ text: String, in textView: NativeTextView) {
        let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
        if textView.shouldChangeText(in: fullRange, replacementString: text) {
            textView.textStorage?.replaceCharacters(in: fullRange, with: text)
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    /// Computes how many points of blank breathing room remain between the active caret line's bottom
    /// and the bottom edge of the editor's scroll clip view (just above the bottom toolbar divider).
    private func caretBottomClearance(in textView: NativeTextView) -> CGFloat? {
        guard let scrollView = textView.enclosingScrollView else { return nil }
        let fullLength = (textView.string as NSString).length
        let caretLoc: Int
        if textView.hasMarkedText(), textView.markedRange().location != NSNotFound {
            caretLoc = min(NSMaxRange(textView.markedRange()), fullLength)
        } else {
            caretLoc = min(NSMaxRange(textView.selectedRange()), fullLength)
        }
        let queryRange = caretLoc > 0
            ? NSRange(location: caretLoc - 1, length: 1)
            : NSRange(location: 0, length: 0)
        guard let rect = textView.viewportRect(forCharacterRange: queryRange) else { return nil }
        let visibleHeight = scrollView.contentView.bounds.height
        return visibleHeight - rect.maxY
    }

    // MARK: - 1. Root Cause: List Return at Bottom Never Clipped by Bottom Toolbar

    @Test func listReturnAtBottomNeverClipsNewTodoCheckboxBehindToolbar() async throws {
        // Reproduce exact scenario from user screenshot: todo items reaching the bottom of the viewport,
        // then pressing Return to create a new `- [ ] ` line at max height.
        let initialLines = (1...35).map { "- [ ] 大家大家大家 第\($0)项" }.joined(separator: "\n")
        let env = try makeEnv(initialText: initialLines, preset: .small)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        let tv = try #require(findEditor(in: c.drawerPanel))
        let scroll = try #require(tv.enclosingScrollView)
        c.drawerPanel.makeFirstResponder(tv)

        // Move caret to end of the last todo item and press Return to create a new `- [ ] ` item.
        let endLoc = (tv.string as NSString).length
        tv.setSelectedRange(NSRange(location: endLoc, length: 0))
        pressReturn(in: tv)
        await spin(120)

        #expect(tv.string.hasSuffix("\n- [ ] "))
        // Scroll must have followed the new todo item AND left ~2 lines (>= 36pt) clearance above the toolbar.
        #expect(scroll.contentView.bounds.origin.y > 0)
        let clearance = try #require(caretBottomClearance(in: tv))
        #expect(
            clearance >= 36,
            "New todo line after Return was too close to or clipped by bottom toolbar: clearance=\(clearance)pt"
        )
    }

    // MARK: - 2. Docked Notch Auto-Grow, 70% Cap, Scroll at Cap, Shrink to Baseline, Never Persisted

    @Test func dockedNotchAutoGrowsWithFixedTopCapsAt70PercentScrollsAndShrinksToBaseline() async throws {
        let display = DisplayMetrics(
            displayID: 911,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeEnv(initialText: "- [ ] 第一条待办", preset: .small, displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        let baselineFrame = c.currentDrawerFrame
        #expect(abs(baselineFrame.height - 340) <= 1)

        let tv = try #require(findEditor(in: c.drawerPanel))
        let scroll = try #require(tv.enclosingScrollView)
        c.drawerPanel.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))

        // Press Return + type 14 lines -> must grow downward past 340pt while keeping top & horizontal edges fixed.
        for i in 2...15 {
            pressReturn(in: tv)
            typeText("第\(i)行内容自动长高测试", in: tv)
            await spin(20)
        }
        await spin(100)
        let midFrame = c.currentDrawerFrame
        #expect(midFrame.height > baselineFrame.height + 60, "Docked notch failed to auto-grow: \(midFrame.height) vs \(baselineFrame.height)")
        #expect(abs(midFrame.maxY - baselineFrame.maxY) <= 1, "Top edge moved during docked auto-grow")
        #expect(abs(midFrame.minX - baselineFrame.minX) <= 1, "Left edge moved during docked auto-grow")
        #expect(abs(midFrame.width - baselineFrame.width) <= 1, "Width changed during docked auto-grow")
        let midClearance = try #require(caretBottomClearance(in: tv))
        #expect(midClearance >= 36, "Expected ~2 lines bottom clearance while auto-growing, got \(midClearance)")

        // Keep adding lines past 70% cap (910 * 0.70 = 637pt) -> height caps, bottom stays inside visibleFrame, scroll takes over.
        for i in 16...36 {
            pressReturn(in: tv)
            typeText("超上限继续打字第\(i)行", in: tv)
            await spin(15)
        }
        await spin(100)
        let cappedFrame = c.currentDrawerFrame
        let expectedCap = floor(display.visibleFrame.height * 0.70)
        #expect(cappedFrame.height <= expectedCap + 1, "Exceeded 70% cap: \(cappedFrame.height) > \(expectedCap)")
        #expect(cappedFrame.height >= expectedCap - 40, "Did not reach near 70% cap: \(cappedFrame.height) vs \(expectedCap)")
        #expect(cappedFrame.minY >= display.visibleFrame.minY, "Bottom edge exceeded visibleFrame.minY")
        #expect(abs(cappedFrame.maxY - baselineFrame.maxY) <= 1, "Top edge moved at cap")
        #expect(scroll.contentView.bounds.origin.y > 40, "Editor did not auto-scroll after reaching cap")
        let capClearance = try #require(caretBottomClearance(in: tv))
        #expect(capClearance >= 36, "Expected ~2 lines clearance after cap scrolling, got \(capClearance)")

        // Delete content back to 1 short line -> shrinks back to baseline (340pt), never below.
        replaceAllText("- [ ] 只剩一行", in: tv)
        await spin(120)
        let shrunkFrame = c.currentDrawerFrame
        #expect(abs(shrunkFrame.height - baselineFrame.height) <= 2, "Did not shrink back to baseline: \(shrunkFrame.height) vs \(baselineFrame.height)")
        #expect(abs(shrunkFrame.maxY - baselineFrame.maxY) <= 1, "Top edge moved on shrink")

        // Saved settings must remain untouched; collapsing and re-opening restores baseline height even if long.
        #expect(env.settings.drawerSizePreset == .small)
        #expect(env.defaults.object(forKey: "notchNotes.customDrawerHeight") == nil)
        for i in 2...20 {
            pressReturn(in: tv)
            typeText("重开回到基准第\(i)行", in: tv)
        }
        await spin(100)
        #expect(c.currentDrawerFrame.height > baselineFrame.height + 60)
        c.collapse(animated: false)
        await spin(80)
        c.expand(animated: false, activate: true)
        await spin(100)
        #expect(abs(c.currentDrawerFrame.height - baselineFrame.height) <= 1, "Re-opening did not return to baseline height")
    }

    // MARK: - 2b. 正文留白：刘海态离圆点更远，悬浮窗不因此变高

    @Test func noteTextSitsLowerInNotchPanelButKeepsCompactTopInFloatingPanel() async throws {
        let env = try makeEnv(initialText: "说到底，做任何助手 agent，抢的都是上下文", preset: .medium)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        let docked = try #require(findEditor(in: c.drawerPanel))
        #expect(docked.textContainerInset == NSSize(width: 28, height: 32))
        #expect(abs(c.currentDrawerFrame.height - 408) <= 1, "短笔记不该把刘海面板撑高")

        c.setPinned(true, animated: false)
        await spin(200)
        let floating = try #require(findEditor(in: c.drawerPanel))
        #expect(floating.textContainerInset == NSSize(width: 28, height: 14))
    }

    @Test func detachingFromNotchMeasuresFloatingHeightWithFloatingInsets() async throws {
        let text = (1...12).map { "第 \($0) 行" }.joined(separator: "\n")
        let env = try makeEnv(initialText: text, preset: .medium)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        c.setPinned(true, animated: false)
        let heightRightAfterDetach = c.currentDrawerFrame.height
        await spin(250)
        let tv = try #require(findEditor(in: c.drawerPanel))
        let measured = tv.measuredBaseContentHeight(minimumHeight: 22)
        let chrome = NoteDotsStyle.floatingTopInset
            + NotebookContentLayoutMetrics.toolbarHeight
            + NotebookContentLayoutMetrics.editorSpacing
            + NotebookContentLayoutMetrics.markdownSeparatorHeight
            + NotebookContentLayoutMetrics.markdownToolbarHeight
        let expected = ceil(chrome + measured + 36)
        #expect(tv.textContainerInset.height == 14)
        #expect(abs(c.currentDrawerFrame.height - expected) <= 2, "\(c.currentDrawerFrame.height) vs \(expected)")
        #expect(abs(heightRightAfterDetach - expected) <= 2, "切换瞬间 \(heightRightAfterDetach) vs \(expected)")
    }

    // MARK: - 3. Floating Panel Manual Baseline, Screen Bottom Safety, Reset Button, Never Persisted

    @Test func floatingPanelRespectsManualBaselineScreenBottomAndResetButton() async throws {
        let display = DisplayMetrics(
            displayID: 912,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeEnv(initialText: "短内容", preset: .small, displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        await spin(120)

        // Position floating window near lower portion of screen and manually resize height to 300pt.
        // topY = 480 -> availableDownward = 480 - (40 + 12) = 428pt (< 70% cap 637pt).
        let manualFrame = NSRect(x: 200, y: 180, width: 420, height: 300)
        c.drawerPanel.setFrame(manualFrame, display: true)
        c.drawerPanel.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: c.drawerPanel))
        await spin(80)
        #expect(c.drawerState.hasManualFloatingHeight)
        #expect(abs(c.currentDrawerFrame.height - 300) <= 1)

        let tv = try #require(findEditor(in: c.drawerPanel))
        let scroll = try #require(tv.enclosingScrollView)
        c.drawerPanel.makeFirstResponder(tv)

        // Short edit must stay at manual baseline (300pt).
        replaceAllText("还是短内容", in: tv)
        await spin(100)
        #expect(abs(c.currentDrawerFrame.height - 300) <= 1)

        // While user is actively live-resizing, auto-grow must not fight the drag.
        c.drawerPanel.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: c.drawerPanel))
        let duringDragLines = (1...25).map { "- [ ] 拖动中第\($0)行" }.joined(separator: "\n")
        replaceAllText(duringDragLines, in: tv)
        await spin(100)
        #expect(abs(c.currentDrawerFrame.height - 300) <= 1, "Auto-grow fought user during live resize: \(c.currentDrawerFrame.height)")
        c.drawerPanel.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: c.drawerPanel))

        // Growing past 300pt (e.g. paste) must grow downward with topY=480 fixed and stop at screen bottom margin (minY >= 40 + 12).
        let manyLines = (1...30).map { "- [ ] 悬浮窗长高第\($0)行" }.joined(separator: "\n")
        replaceAllText(manyLines, in: tv)
        await spin(120)
        let grown = c.currentDrawerFrame
        #expect(grown.height > 360, "Floating window did not auto-grow past manual baseline: \(grown.height)")
        #expect(abs(grown.maxY - manualFrame.maxY) <= 1, "Floating top edge shifted: \(grown.maxY) vs \(manualFrame.maxY)")
        #expect(abs(grown.minX - manualFrame.minX) <= 1, "Floating left edge shifted")
        #expect(grown.minY >= display.visibleFrame.minY + 11, "Floating bottom edge exceeded visible screen bottom: \(grown.minY)")
        #expect(scroll.contentView.bounds.origin.y > 0, "Floating editor did not scroll after hitting bottom limit")
        let clearance = try #require(caretBottomClearance(in: tv))
        #expect(clearance >= 36, "Floating caret lacked 2-line clearance at bottom limit: \(clearance)")

        // Deleting back to short text shrinks to manual baseline (300pt), not below it.
        replaceAllText("删完了", in: tv)
        await spin(120)
        #expect(abs(c.currentDrawerFrame.height - 300) <= 2, "Should shrink back to manual baseline 300, got \(c.currentDrawerFrame.height)")
        #expect(abs(c.currentDrawerFrame.maxY - manualFrame.maxY) <= 1)

        // Bottom-bar fit-height reset button clears manual baseline and shrinks to floatingMinHeight (228pt).
        c.resetFloatingHeightToAutoFit(animated: false)
        await spin(100)
        #expect(!c.drawerState.hasManualFloatingHeight)
        #expect(abs(c.currentDrawerFrame.height - NotchPanelController.floatingMinHeight) <= 1)
    }

    // MARK: - 4. Dual Display Cap Uses Panel's Current Screen

    @Test func dualDisplayCapsAutoGrowToPanelsCurrentScreen() async throws {
        let smallScreen = DisplayMetrics(
            displayID: 921,
            frame: NSRect(x: 0, y: 0, width: 1280, height: 720),
            visibleFrame: NSRect(x: 0, y: 40, width: 1280, height: 650),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let tallScreen = DisplayMetrics(
            displayID: 922,
            frame: NSRect(x: 1280, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1280, y: 0, width: 2560, height: 1400),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let longText = (1...50).map { "- [ ] 双屏上限测试第\($0)行" }.joined(separator: "\n")
        let env = try makeEnv(initialText: "初始", preset: .small, displays: [smallScreen, tallScreen])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        // Place near top of smallScreen (650 * 0.70 = 455pt cap).
        c.drawerPanel.setFrame(NSRect(x: 200, y: 440, width: 420, height: 228), display: true)
        await spin(100)
        let tv = try #require(findEditor(in: c.drawerPanel))
        c.drawerPanel.makeFirstResponder(tv)
        replaceAllText(longText, in: tv)
        await spin(120)
        let smallCapHeight = c.currentDrawerFrame.height
        #expect(smallCapHeight <= floor(smallScreen.visibleFrame.height * 0.70) + 1)

        // Move panel to top of tallScreen (1400 * 0.70 = 980pt cap) and trigger edit.
        c.drawerPanel.setFrame(NSRect(x: 1600, y: 1100, width: 420, height: 228), display: true)
        c.drawerPanel.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: c.drawerPanel))
        await spin(80)
        typeText(" 再加一点", in: tv)
        await spin(120)
        let tallCapHeight = c.currentDrawerFrame.height
        #expect(tallCapHeight > smallCapHeight + 180, "Tall display should allow much larger 70% cap: \(tallCapHeight) vs \(smallCapHeight)")
        #expect(tallCapHeight <= floor(tallScreen.visibleFrame.height * 0.70) + 1)
    }

    // MARK: - 5. Chinese IME Composition Follows Without Canceling Marked Text or Jitter

    @Test func chineseIMECompositionFollowsWithoutCancelingMarkedTextOrShrinkingMidComposition() async throws {
        let baseLines = (1...11).map { "- [ ] 输入法测试第\($0)行" }.joined(separator: "\n")
        let env = try makeEnv(initialText: baseLines, preset: .small)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        let tv = try #require(findEditor(in: c.drawerPanel))
        c.drawerPanel.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        pressReturn(in: tv)
        await spin(100)
        let heightBeforeIME = c.currentDrawerFrame.height

        // Compose a long Chinese pinyin string that wraps onto 2+ visual lines while still marked (uncommitted).
        let longMarked = "zhongwen shurufa zuzi ceshi xuyao huanhang genzhe zhanggao"
        tv.setMarkedText(
            longMarked,
            selectedRange: NSRange(location: (longMarked as NSString).length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        await spin(120)
        #expect(tv.hasMarkedText(), "Auto-grow must never cancel active IME composition")
        let heightDuringLongMarked = c.currentDrawerFrame.height
        #expect(heightDuringLongMarked > heightBeforeIME, "Panel should grow when IME marked text wraps to new lines")
        let clearanceDuringIME = try #require(caretBottomClearance(in: tv))
        #expect(clearanceDuringIME >= 36, "Composing IME line lacked 2-line bottom clearance: \(clearanceDuringIME)")

        // Candidate temporarily shortens mid-composition -> must NOT shrink/jitter while hasMarkedText is true.
        let shortMarked = "中文"
        tv.setMarkedText(
            shortMarked,
            selectedRange: NSRange(location: (shortMarked as NSString).length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        await spin(120)
        #expect(tv.hasMarkedText())
        #expect(c.currentDrawerFrame.height == heightDuringLongMarked, "Panel jittered/shrank mid-IME composition")

        // Commit composition -> marked text ends cleanly and height settles.
        tv.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        await spin(120)
        #expect(!tv.hasMarkedText())
        #expect(c.currentDrawerFrame.height <= heightDuringLongMarked)
    }

    // MARK: - 6. Scrolling Up to Read Old Content Must Not Pull Back to Caret

    @Test func scrollingUpToReadOldContentNeverPullsViewportBackToCaret() async throws {
        let lines = (1...55).map { "- [ ] 历史记录第\($0)条" }.joined(separator: "\n")
        let env = try makeEnv(initialText: lines, preset: .small)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        await spin(120)
        let tv = try #require(findEditor(in: c.drawerPanel))
        let scroll = try #require(tv.enclosingScrollView)
        c.drawerPanel.makeFirstResponder(tv)

        // Type at the bottom so panel is at cap and scrolled to bottom.
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        pressReturn(in: tv)
        typeText("最新一行", in: tv)
        await spin(120)
        #expect(scroll.contentView.bounds.origin.y > 100)

        // User scrolls all the way up with mouse wheel to read old content (without typing).
        let upWheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 10_000, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try #require(NSEvent(cgEvent: upWheel)))
        await spin(120)
        let scrolledUpY = scroll.contentView.bounds.origin.y
        #expect(scrolledUpY <= 1, "Failed to scroll to top: \(scrolledUpY)")

        // Mouse hovers & idle runloop passes must NOT pull the viewport back to the bottom caret.
        c.handleMouseLocation(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY), pressedMouseButtons: 0)
        await spin(200)
        #expect(
            scroll.contentView.bounds.origin.y <= 1,
            "Viewport was pulled back toward caret while reading old content: y=\(scroll.contentView.bounds.origin.y)"
        )
    }

    // MARK: - 7. Isolated Dark & Light Acceptance Screenshots + Continuous Return Sequence

    private func capturePanel(_ panel: NSWindow, to url: URL, mode: AppearanceMode) async throws {
        guard let contentView = panel.contentView else {
            Issue.record("Missing contentView for snapshot \(url.lastPathComponent)")
            return
        }
        panel.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
        contentView.layoutSubtreeIfNeeded()
        await spin(120)
        contentView.layoutSubtreeIfNeeded()
        let rep = try #require(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
        contentView.cacheDisplay(in: contentView.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    @Test(.enabled(if: snapshotDirectory != nil))
    func renderAutoGrowAcceptanceSnapshots() async throws {
        guard let rootDir = Self.snapshotDirectory else { return }
        let dirURL = URL(fileURLWithPath: rootDir, isDirectory: true)
        let seqURL = dirURL.appendingPathComponent("sequence", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seqURL, withIntermediateDirectories: true)

        let display = DisplayMetrics(
            displayID: 930,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )

        let modes: [(label: String, mode: AppearanceMode)] = [("深色", .dark), ("浅色", .light)]
        let placements: [(label: String, pinned: Bool)] = [("刘海态", false), ("悬浮态", true)]

        for modeEntry in modes {
            for placement in placements {
                let env = try makeEnv(
                    initialText: "# 测试笔记\n- [ ] 第一条待办\n- [ ] 第二条待办",
                    preset: .small,
                    mode: modeEntry.mode,
                    displays: [display]
                )
                defer { env.cleanup() }
                let c = env.controller
                c.expand(animated: false, activate: true)
                if placement.pinned {
                    c.setPinned(true, animated: false)
                    c.drawerPanel.setFrame(NSRect(x: 200, y: 660, width: 420, height: 228), display: true)
                }
                await spin(120)
                let tv = try #require(findEditor(in: c.drawerPanel))
                c.drawerPanel.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))

                // 1. 基准高度
                try await capturePanel(
                    c.drawerPanel,
                    to: dirURL.appendingPathComponent("\(modeEntry.label)-\(placement.label)-01-基准高度.png"),
                    mode: modeEntry.mode
                )

                // 2. 自动长高中
                for i in 3...13 {
                    pressReturn(in: tv)
                    typeText("自动长高第\(i)行内容", in: tv)
                    await spin(20)
                }
                await spin(120)
                try await capturePanel(
                    c.drawerPanel,
                    to: dirURL.appendingPathComponent("\(modeEntry.label)-\(placement.label)-02-自动长高中.png"),
                    mode: modeEntry.mode
                )

                // 3. 到上限后滚动
                for i in 14...32 {
                    pressReturn(in: tv)
                    typeText("到上限后继续输入第\(i)行", in: tv)
                    await spin(15)
                }
                await spin(120)
                try await capturePanel(
                    c.drawerPanel,
                    to: dirURL.appendingPathComponent("\(modeEntry.label)-\(placement.label)-03-到上限后滚动.png"),
                    mode: modeEntry.mode
                )

                // 4. 中文组字时在底部（处于上限底部，验证组字不被遮挡且留空）
                pressReturn(in: tv)
                let marked = "zhongwen shurufa zuzi ceshi"
                tv.setMarkedText(
                    marked,
                    selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
                await spin(120)
                try await capturePanel(
                    c.drawerPanel,
                    to: dirURL.appendingPathComponent("\(modeEntry.label)-\(placement.label)-04-中文组字在底部.png"),
                    mode: modeEntry.mode
                )
                tv.insertText("中文组字提交", replacementRange: NSRange(location: NSNotFound, length: 0))
                await spin(80)

                // 5. 删内容缩回基准高度
                replaceAllText("# 测试笔记\n- [ ] 删掉长内容后缩回基准高度", in: tv)
                await spin(120)
                try await capturePanel(
                    c.drawerPanel,
                    to: dirURL.appendingPathComponent("\(modeEntry.label)-\(placement.label)-05-删内容缩回.png"),
                    mode: modeEntry.mode
                )
            }
        }

        // 连续回车从基准长到上限的逐帧截图（深色刘海态，每回车 2–3 行截 1 帧，共 10 帧）
        let seqEnv = try makeEnv(
            initialText: "- [ ] 连续回车长高测试 1",
            preset: .small,
            mode: .dark,
            displays: [display]
        )
        defer { seqEnv.cleanup() }
        let sc = seqEnv.controller
        sc.expand(animated: false, activate: true)
        await spin(120)
        let stv = try #require(findEditor(in: sc.drawerPanel))
        sc.drawerPanel.makeFirstResponder(stv)
        stv.setSelectedRange(NSRange(location: (stv.string as NSString).length, length: 0))

        try await capturePanel(sc.drawerPanel, to: seqURL.appendingPathComponent("frame-01-baseline.png"), mode: .dark)
        var frameIdx = 2
        for line in 2...28 {
            pressReturn(in: stv)
            typeText("连续回车待办第 \(line) 条", in: stv)
            await spin(25)
            if line % 3 == 1 || line == 28 {
                let h = Int(sc.currentDrawerFrame.height.rounded())
                let name = String(format: "frame-%02d-line%02d-h%d.png", frameIdx, line, h)
                try await capturePanel(sc.drawerPanel, to: seqURL.appendingPathComponent(name), mode: .dark)
                frameIdx += 1
            }
        }
    }
}
