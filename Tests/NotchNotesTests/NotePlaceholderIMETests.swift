import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

private final class PlaceholderIMELaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

private final class PlaceholderFrameCollector: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let startUptime: TimeInterval
    private var frames: [(t: TimeInterval, image: CGImage)] = []
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(startUptime: TimeInterval) {
        self.startUptime = startUptime
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime - startUptime
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }
        lock.lock()
        frames.append((t: now, image: cgImage))
        lock.unlock()
    }

    func snapshotFrames() -> [(t: TimeInterval, image: CGImage)] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

@MainActor
private enum PlaceholderTestProbe {
    static func makeTempDir(_ prefix: String = "PlaceholderIME") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeDisplay() -> DisplayMetrics {
        DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    static func makeController(
        dir: URL,
        defaults: UserDefaults,
        initialText: String = "",
        extraNotes: [String] = [],
        fontStyle: EditorFontStyle = .handwritten,
        language: AppLanguage = .chinese,
        mode: AppearanceMode = .dark,
        display: DisplayMetrics? = nil
    ) -> (controller: NotchPanelController, settings: AppSettingsStore, slashSession: SlashCommandSession) {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(initialText)
        for text in extraNotes {
            _ = store.addTab(text: text, select: false)
        }
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.markOpenedTodayForTesting()
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PlaceholderIMELaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = language
        settings.appearanceMode = mode
        settings.editorFontStyle = fontStyle
        settings.drawerSizePreset = .medium

        let resolvedDisplay = display ?? makeDisplay()
        let slashSession = SlashCommandSession()
        let controller = NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            slashSession: slashSession,
            startsIPCServer: false,
            startsEventMonitoring: false,
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [resolvedDisplay] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { true }
        )
        return (controller, settings, slashSession)
    }

    static func findTextView(in root: NSView?) -> NativeTextView? {
        guard let root else { return nil }
        if let tv = root as? NativeTextView { return tv }
        for sub in root.subviews {
            if let found = findTextView(in: sub) { return found }
        }
        return nil
    }

    static func waitUntil(
        panel: NSWindow,
        timeout: TimeInterval = 2.0,
        _ predicate: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.layoutIfNeeded()
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(12))
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        return predicate()
    }

    /// Captures the live panel contentView synchronously (exact same refresh, without yielding
    /// to `DispatchQueue.main.async`), showing what AppKit + SwiftUI render in this commit.
    static func capturePanelContentSync(_ panel: NSWindow) -> NSBitmapImageRep? {
        guard let contentView = panel.contentView else { return nil }
        contentView.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let bounds = contentView.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let scale = max(1, panel.backingScaleFactor)
        let pxW = max(1, Int((bounds.width * scale).rounded()))
        let pxH = max(1, Int((bounds.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = bounds.size
        if let appearance = panel.appearance {
            appearance.performAsCurrentDrawingAppearance {
                contentView.cacheDisplay(in: bounds, to: rep)
            }
        } else {
            contentView.cacheDisplay(in: bounds, to: rep)
        }
        return rep
    }

    /// Counts bright foreground pixels (above dark background luminance) in the tail region of the
    /// `"开始输入…"` placeholder line (x = +58..+112pt inside the editor's scroll view, first line).
    /// Short 1–3 char inputs (`"a"`, `"/"`, `"ni"`, `"d"`, `"你"`) occupy only x = +28..+52pt, so
    /// bright pixels in x = +58..+112pt directly prove `"开始输入…"` is rendered on screen.
    static func placeholderTailBrightPixelCount(
        panel: NSWindow,
        textView: NativeTextView,
        verticalInset: CGFloat = NoteTextInsets.notchVertical
    ) -> Int {
        guard let rep = capturePanelContentSync(panel),
              let contentView = panel.contentView,
              let scrollView = textView.enclosingScrollView else {
            return -1
        }
        let scrollRectInContent = scrollView.convert(scrollView.bounds, to: contentView)
        let editorTopY: CGFloat = contentView.isFlipped
            ? scrollRectInContent.minY
            : (contentView.bounds.height - scrollRectInContent.maxY)
        let editorLeftX = scrollRectInContent.minX

        return countBrightPixels(
            in: rep,
            logicalSize: contentView.bounds.size,
            rectTopLeftPt: CGRect(
                x: editorLeftX + 58,
                y: editorTopY + verticalInset,
                width: 54,
                height: 22
            )
        )
    }

    static func countBrightPixels(
        in cgImage: CGImage,
        logicalSize: CGSize,
        rectTopLeftPt: CGRect,
        luminanceDeltaThreshold: Int = 18
    ) -> Int {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return countBrightPixels(
            in: rep,
            logicalSize: logicalSize,
            rectTopLeftPt: rectTopLeftPt,
            luminanceDeltaThreshold: luminanceDeltaThreshold
        )
    }

    static func countBrightPixels(
        in rep: NSBitmapImageRep,
        logicalSize: CGSize,
        rectTopLeftPt: CGRect,
        luminanceDeltaThreshold: Int = 18
    ) -> Int {
        let pxW = rep.pixelsWide
        let pxH = rep.pixelsHigh
        guard pxW > 0, pxH > 0, logicalSize.width > 0, logicalSize.height > 0,
              let data = rep.bitmapData else {
            return -1
        }
        let scaleX = CGFloat(pxW) / logicalSize.width
        let scaleY = CGFloat(pxH) / logicalSize.height
        let bpr = rep.bytesPerRow
        let bpp = max(rep.bitsPerPixel / 8, 4)

        // Background luminance sampled cleanly below the first line (y + 38pt).
        let bgY = min(pxH - 1, max(0, Int(((rectTopLeftPt.minY + 38) * scaleY).rounded())))
        let bgX = min(pxW - 1, max(0, Int((rectTopLeftPt.midX * scaleX).rounded())))
        let bgOffset = bgY * bpr + bgX * bpp
        let bgLum = (Int(data[bgOffset]) * 299 + Int(data[bgOffset + 1]) * 587 + Int(data[bgOffset + 2]) * 114) / 1000

        let minX = max(0, Int((rectTopLeftPt.minX * scaleX).rounded()))
        let maxX = min(pxW - 1, Int((rectTopLeftPt.maxX * scaleX).rounded()))
        let minY = max(0, Int((rectTopLeftPt.minY * scaleY).rounded()))
        let maxY = min(pxH - 1, Int((rectTopLeftPt.maxY * scaleY).rounded()))
        guard minX < maxX, minY < maxY else { return 0 }

        var count = 0
        for y in minY...maxY {
            let row = y * bpr
            for x in minX...maxX {
                let off = row + x * bpp
                let alpha = Int(data[off + 3])
                guard alpha > 20 else { continue }
                let lum = (Int(data[off]) * 299 + Int(data[off + 1]) * 587 + Int(data[off + 2]) * 114) / 1000
                if abs(lum - bgLum) >= luminanceDeltaThreshold {
                    count += 1
                }
            }
        }
        return count
    }

    static func makeScrollEvent(
        deltaX: Int32,
        deltaY: Int32,
        phase: Int64,
        momentumPhase: Int64 = 0
    ) throws -> NSEvent {
        let cg = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return try #require(NSEvent(cgEvent: cg))
    }
}

// MARK: - Deterministic Same-Frame Placeholder & IME Regression Tests

@MainActor
@Suite(.serialized)
struct NotePlaceholderIMETests {
    @Test func compositionStartHidesPlaceholderInSameRefresh() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("Start")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.Start.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, _) = PlaceholderTestProbe.makeController(dir: dir, defaults: defaults, initialText: "")
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        let ready = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        #expect(ready)
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // Baseline: empty note renders "开始输入…"
        let beforeTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(beforeTailPx > 30, "Empty note must show placeholder before composing, got \(beforeTailPx)px")

        // Start IME composition on empty note -> placeholder MUST vanish synchronously in the same refresh!
        tv.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(tv.hasMarkedText() == true)
        #expect(controller.noteStore.text.isEmpty)

        // Check IMMEDIATELY (same refresh, zero async wait)
        let composingTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(composingTailPx == 0, "Placeholder must vanish on the same frame as setMarkedText, got \(composingTailPx)px")
    }

    @Test func compositionCommitAndUnmarkKeepPlaceholderHiddenWithZeroFlash() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("Commit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.Commit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, _) = PlaceholderTestProbe.makeController(dir: dir, defaults: defaults, initialText: "")
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // 1. Compose -> commit via insertText("你")
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.hasMarkedText() == false)
        #expect(tv.string == "你")

        // Immediately before async store.text sync arrives, placeholder must NOT flash back!
        let immediateTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(immediateTailPx == 0, "Placeholder must not flash on commit before async store sync, got \(immediateTailPx)px")

        // After async sync settles
        let synced = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.noteStore.text == "你"
        }
        #expect(synced)
        let settledTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(settledTailPx == 0)

        // 2. New empty tab -> compose "dh" -> unmarkText() commits raw letters in-place without flash
        controller.noteStore.addTab()
        let emptyReady = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            tv.string.isEmpty && PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30
        }
        #expect(emptyReady)
        tv.setMarkedText("dh", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        tv.unmarkText()
        #expect(tv.hasMarkedText() == false)
        #expect(tv.string == "dh")
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
    }

    @Test func escapeCancelAndDeletingAllPinyinRestorePlaceholderInSameRefresh() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("Cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.Cancel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, _) = PlaceholderTestProbe.makeController(dir: dir, defaults: defaults, initialText: "")
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // 1. Esc cancel: setMarkedText("ni") -> setMarkedText("")
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)

        tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!tv.hasMarkedText())
        #expect(tv.string.isEmpty)
        let afterEscTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(afterEscTailPx > 30, "Placeholder must reappear immediately after Esc cancels composition, got \(afterEscTailPx)px")

        // 2. Delete pinyin char-by-char until empty
        tv.setMarkedText("nih", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        tv.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let afterDeleteTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(afterDeleteTailPx > 30, "Placeholder must reappear immediately when all pinyin is deleted, got \(afterDeleteTailPx)px")
    }

    @Test func englishFirstLetterPasteAndSlashHaveZeroSingleFrameOverlap() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("DirectInput")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.DirectInput.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, slashSession) = PlaceholderTestProbe.makeController(dir: dir, defaults: defaults, initialText: "")
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // A. English first letter "a" — check IMMEDIATELY while store.text is still ""!
        tv.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        #expect(tv.string == "a")
        #expect(controller.noteStore.text == "", "Sanity check: store.text is still awaiting async sync")
        let enTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(enTailPx == 0, "English first letter must not have 1-frame placeholder overlap, got \(enTailPx)px")

        // B. Paste path (without touching NSPasteboard.general) on a fresh empty tab
        controller.noteStore.addTab()
        let tabBReady = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            tv.string.isEmpty && PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30
        }
        #expect(tabBReady)
        tv.isPastingText = true
        tv.insertText("p", replacementRange: NSRange(location: 0, length: 0))
        tv.isPastingText = false
        #expect(controller.noteStore.text == "")
        let pasteTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(pasteTailPx == 0, "Paste must not have 1-frame placeholder overlap, got \(pasteTailPx)px")

        // C. Slash "/" menu trigger on a fresh empty tab
        controller.noteStore.addTab()
        let tabCReady = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            tv.string.isEmpty && PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30
        }
        #expect(tabCReady)
        tv.insertText("/", replacementRange: NSRange(location: 0, length: 0))
        #expect(controller.noteStore.text == "")
        let slashTailPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(slashTailPx == 0, "Typing '/' must not have 1-frame placeholder overlap, got \(slashTailPx)px")
        #expect(slashSession.isPresented == true, "Slash menu must still trigger normally")
    }

    @Test func clearingExistingNoteThenTypingPinyinHidesPlaceholderAcrossAsyncRace() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("ClearThenType")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.ClearThenType.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, _) = PlaceholderTestProbe.makeController(
            dir: dir,
            defaults: defaults,
            initialText: "旧笔记测试内容"
        )
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        let loaded = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            guard let tv = PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) else {
                return false
            }
            return tv.string == "旧笔记测试内容"
        }
        #expect(loaded)
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // Delete all text in existing note
        let fullRange = NSRange(location: 0, length: (tv.string as NSString).length)
        #expect(tv.shouldChangeText(in: fullRange, replacementString: ""))
        tv.textStorage?.replaceCharacters(in: fullRange, with: "")
        tv.didChangeText()
        #expect(tv.string.isEmpty)
        let afterClearPx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(afterClearPx > 30, "Clearing all text in an old note should restore placeholder, got \(afterClearPx)px")

        // Immediately start composing BEFORE the async store.text = "" runs!
        tv.setMarkedText("xi", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)

        // Let the delayed store.text = "" async arrive while STILL composing -> placeholder MUST stay hidden!
        let storeEmptied = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.noteStore.text.isEmpty
        }
        #expect(storeEmptied)
        #expect(tv.hasMarkedText() == true)
        let afterAsyncRacePx = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv)
        #expect(afterAsyncRacePx == 0, "Delayed store.text=\"\" sync during active composition must not bring placeholder back, got \(afterAsyncRacePx)px")

        // Now cancel composition -> placeholder reappears
        tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)

        // Now type pinyin again after settled empty state -> placeholder hides in same refresh
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
    }

    @Test func noteSwitchBlockedDuringCompositionAndNoStaleStateAcrossTransitions() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("Transitions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.Transitions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, settings, _) = PlaceholderTestProbe.makeController(
            dir: dir,
            defaults: defaults,
            initialText: "",
            extraNotes: ["第二篇内容", ""]
        )
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        let tab1 = controller.noteStore.tabs[0].id
        let tab3 = controller.noteStore.tabs[2].id

        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(tv)

        // 1. While composing on empty tab1, all note-switching paths are blocked and placeholder stays hidden.
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        #expect(controller.selectNextNotePage() == false)
        #expect(controller.handleNoteKey(code: 19, characters: "2", modifiers: .command) == false)
        #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: [.option, .command]) == true)
        let swipeBegan = try PlaceholderTestProbe.makeScrollEvent(deltaX: -40, deltaY: 0, phase: 1)
        #expect(controller.handleDrawerScrollWheel(swipeBegan) == false)
        #expect(controller.noteStore.activeTabID == tab1)
        #expect(tv.hasMarkedText() == true)
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)

        // 2. Commit "你" on tab1 -> switch to empty tab3 (⌘3) -> placeholder MUST show (no stale state).
        tv.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(controller.handleNoteKey(code: 20, characters: "3", modifiers: .command) == true)
        let tab3Ready = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.noteStore.activeTabID == tab3 && tv.string.isEmpty
        }
        #expect(tab3Ready)
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)

        // 3. Compose on tab3 -> create new note (addTab) -> new empty note MUST show placeholder!
        tv.setMarkedText("dh", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        controller.noteStore.addTab()
        let newTabReady = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            tv.string.isEmpty && !tv.hasMarkedText()
        }
        #expect(newTabReady)
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)

        // 4. Switch font (.handwritten -> .system -> .handwritten) on empty note -> placeholder stays visible.
        settings.editorFontStyle = .system
        try await Task.sleep(for: .milliseconds(40))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)
        settings.editorFontStyle = .handwritten
        try await Task.sleep(for: .milliseconds(40))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)

        // 5. Compose -> cancel -> close panel -> reopen panel -> empty note shows placeholder.
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.collapse(animated: false)
        try await Task.sleep(for: .milliseconds(30))
        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.drawerState.isExpanded && PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }
        let tvAfterClose = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tvAfterClose) > 30)

        // 6. Collapse directly while marked text is active -> reopen -> visual placeholder matches live editor content.
        _ = controller.drawerPanel.makeFirstResponder(tvAfterClose)
        tvAfterClose.setMarkedText("dhj", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tvAfterClose) == 0)
        controller.collapse(animated: false)
        try await Task.sleep(for: .milliseconds(30))
        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.drawerState.isExpanded
        }
        let liveTV = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        let tailPxAfterDirectCollapse = PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: liveTV)
        if liveTV.string.isEmpty && !liveTV.hasMarkedText() {
            #expect(tailPxAfterDirectCollapse > 30, "Empty note after collapse/reopen must show placeholder")
        } else {
            #expect(tailPxAfterDirectCollapse == 0, "Non-empty note after collapse/reopen must not overlap placeholder")
        }

        // 7. External store update on same empty tab (after Esc) hides placeholder immediately.
        controller.noteStore.addTab()
        let freshTab = controller.noteStore.activeTabID
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            liveTV.string.isEmpty && PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: liveTV) > 30
        }
        liveTV.setMarkedText("ce", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        liveTV.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: liveTV) > 30)
        controller.noteStore.updateText("外部", for: freshTab)
        let extUpdated = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            liveTV.string == "外部"
        }
        #expect(extUpdated)
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: liveTV) == 0)
    }

    @Test func snapshotCacheAndSwipeKeepPlaceholderAccurate() async throws {
        let dir = try PlaceholderTestProbe.makeTempDir("SnapshotSwipe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PlaceholderIME.SnapshotSwipe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (controller, _, _) = PlaceholderTestProbe.makeController(
            dir: dir,
            defaults: defaults,
            initialText: "第一篇非空笔记",
            extraNotes: [""]
        )
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        let tab1 = controller.noteStore.tabs[0].id
        let tab2 = controller.noteStore.tabs[1].id

        controller.expand(animated: false, activate: false)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView) != nil
        }

        // Snapshot of truly empty neighbor (tab2) must draw placeholder.
        let snapEmpty = try #require(controller.snapshotForPage(.note(tab2)))
        let snapEmptyCG = try #require(snapEmpty.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let snapEmptyTailPx = PlaceholderTestProbe.countBrightPixels(
            in: snapEmptyCG,
            logicalSize: snapEmpty.size,
            rectTopLeftPt: CGRect(x: 58, y: NoteTextInsets.notchVertical, width: 54, height: 22)
        )
        #expect(snapEmptyTailPx > 20, "Snapshot of truly empty note must draw placeholder, got \(snapEmptyTailPx)px")

        // Swipe from tab1 to empty tab2 -> after settle, tab2 is active and shows placeholder.
        _ = controller.handleDrawerScrollWheel(try PlaceholderTestProbe.makeScrollEvent(deltaX: -18, deltaY: 0, phase: 1))
        _ = controller.handleDrawerScrollWheel(try PlaceholderTestProbe.makeScrollEvent(deltaX: -120, deltaY: 0, phase: 2))
        _ = controller.handleDrawerScrollWheel(try PlaceholderTestProbe.makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
        let switchedToTab2 = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.noteStore.activeTabID == tab2 && !controller.isNoteSwipeActive
        }
        #expect(switchedToTab2)
        let tv = try #require(PlaceholderTestProbe.findTextView(in: controller.drawerPanel.contentView))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) > 30)

        // Start composing on tab2 -> swipe must NOT start and must NOT restore placeholder!
        _ = controller.drawerPanel.makeFirstResponder(tv)
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)
        let blocked = controller.handleDrawerScrollWheel(try PlaceholderTestProbe.makeScrollEvent(deltaX: 40, deltaY: 0, phase: 1))
        #expect(blocked == false)
        #expect(controller.noteStore.activeTabID == tab2)
        #expect(!controller.isNoteSwipeActive)
        #expect(PlaceholderTestProbe.placeholderTailBrightPixelCount(panel: controller.drawerPanel, textView: tv) == 0)

        // Commit "你" on tab2, switch back to tab1, then snapshot tab2 -> must NOT draw placeholder!
        tv.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(controller.selectPreviousNotePage() == true)
        _ = await PlaceholderTestProbe.waitUntil(panel: controller.drawerPanel) {
            controller.noteStore.activeTabID == tab1
        }
        #expect(controller.noteStore.tabs.first(where: { $0.id == tab2 })?.text == "你")
        let snapAfterCommit = try #require(controller.snapshotForPage(.note(tab2)))
        let snapAfterCommitCG = try #require(snapAfterCommit.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let snapAfterCommitTailPx = PlaceholderTestProbe.countBrightPixels(
            in: snapAfterCommitCG,
            logicalSize: snapAfterCommit.size,
            rectTopLeftPt: CGRect(x: 58, y: NoteTextInsets.notchVertical, width: 54, height: 22)
        )
        #expect(snapAfterCommitTailPx == 0, "Snapshot after commit must not bring placeholder back, got \(snapAfterCommitTailPx)px")
    }
}

// MARK: - Opt-in Real Window Capture & Frame-by-Frame Verification Harness

/// Runs ONLY when `NOTCH_PLACEHOLDER_IME_CAPTURE_DIR` is set.
/// Captures ONLY our own isolated test `NotchPanel` via ScreenCaptureKit (`desktopIndependentWindow`)
/// with `NSApplication.ActivationPolicy.accessory` and `activate: false` (never steals focus, never
/// touches real mouse/keyboard/IME/notes/preferences/clipboard).
@MainActor
@Suite(.serialized)
struct NotePlaceholderIMELiveVerifyTests {
    nonisolated private static let captureDir = ProcessInfo.processInfo.environment["NOTCH_PLACEHOLDER_IME_CAPTURE_DIR"]
    nonisolated private static let phaseTag = ProcessInfo.processInfo.environment["NOTCH_PLACEHOLDER_IME_PHASE"] ?? "after"

    private static func savePNG(_ cgImage: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    @Test(.enabled(if: captureDir != nil))
    func captureAllWindowFormsAndFontsWithFrameVerification() async throws {
        let outDir = URL(fileURLWithPath: try #require(Self.captureDir), isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let display = DisplayMetrics(
            displayID: screen.displayID ?? 1,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: screen.backingScaleFactor
        )

        let placements: [(id: String, label: String, verticalInset: CGFloat)] = [
            ("notch", "刘海", NoteTextInsets.notchVertical),
            ("floating", "悬浮窗", NoteTextInsets.floatingVertical),
            ("rightEdge", "右侧贴边", NoteTextInsets.floatingVertical)
        ]
        let fonts: [(style: EditorFontStyle, id: String, label: String)] = [
            (.handwritten, "handwritten", "手札体"),
            (.system, "system", "系统字体")
        ]

        var logLines: [String] = []
        logLines.append("phase=\(Self.phaseTag)")

        for placement in placements {
            for font in fonts {
                let caseID = "\(placement.id)-\(font.id)"
                let dir = try PlaceholderTestProbe.makeTempDir("Live-\(caseID)")
                let suite = "NotchNotesTests.PlaceholderLive.\(caseID).\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))

                let (controller, _, _) = PlaceholderTestProbe.makeController(
                    dir: dir,
                    defaults: defaults,
                    initialText: "",
                    fontStyle: font.style,
                    language: .chinese,
                    mode: .dark,
                    display: display
                )
                let panel = controller.drawerPanel
                defer {
                    controller.collapse(animated: false)
                    panel.orderOut(nil)
                    panel.close()
                    controller.flush()
                    defaults.removePersistentDomain(forName: suite)
                    try? FileManager.default.removeItem(at: dir)
                }

                controller.expand(animated: false, activate: false)
                if placement.id == "floating" {
                    controller.setPinned(true, animated: false)
                } else if placement.id == "rightEdge" {
                    controller.setPinned(true, animated: false)
                    controller.dockFloatingWindowToRightEdge(
                        displayID: display.displayID,
                        verticalCenterRatio: 0.5,
                        animated: false
                    )
                    controller.revealEdgeDockedPanel(animated: false, activate: false)
                }

                // Keep behind active user windows so we never disrupt the user or steal focus.
                panel.level = .normal
                panel.orderBack(nil)
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(220))

                let tv = try #require(PlaceholderTestProbe.findTextView(in: panel.contentView))
                _ = panel.makeFirstResponder(tv)

                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let scWin = try #require(content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }))
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                let scale = max(1, Int(panel.backingScaleFactor))

                let streamCfg = SCStreamConfiguration()
                streamCfg.width = max(2, Int(panel.frame.width) * scale)
                streamCfg.height = max(2, Int(panel.frame.height) * scale)
                streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                streamCfg.queueDepth = 8
                streamCfg.showsCursor = false
                streamCfg.capturesAudio = false

                let startUptime = ProcessInfo.processInfo.systemUptime
                let collector = PlaceholderFrameCollector(startUptime: startUptime)
                let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
                let queue = DispatchQueue(label: "NotchNotesTests.PlaceholderStream.\(caseID)", qos: .userInitiated)
                try stream.addStreamOutput(collector, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()

                // Capture resting empty state
                try await Task.sleep(for: .milliseconds(120))
                let tBeforeCompose = ProcessInfo.processInfo.systemUptime - startUptime

                // Simulate IME pinyin composition: d -> dh -> dhj
                tv.setMarkedText("d", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(70))
                tv.setMarkedText("dh", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(70))
                tv.setMarkedText("dhj", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(120))

                // Capture clean screenshot at "dhj" composing state
                let shotCfg = SCStreamConfiguration()
                shotCfg.width = max(2, Int(panel.frame.width) * scale)
                shotCfg.height = max(2, Int(panel.frame.height) * scale)
                shotCfg.showsCursor = false
                shotCfg.capturesAudio = false
                let composingShot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: shotCfg)
                try Self.savePNG(composingShot, to: outDir.appendingPathComponent("\(Self.phaseTag)-\(caseID).png"))

                // Commit candidate "电" -> keep recording to verify zero flash on commit
                tv.insertText("电", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(120))

                try await stream.stopCapture()

                let frames = collector.snapshotFrames()
                let postStartFrames = frames.filter { $0.t >= tBeforeCompose + 0.025 }
                let scrollView = try #require(tv.enclosingScrollView)
                let contentView = try #require(panel.contentView)
                let scrollRect = scrollView.convert(scrollView.bounds, to: contentView)
                let editorTopY = contentView.isFlipped ? scrollRect.minY : (contentView.bounds.height - scrollRect.maxY)
                let tailRect = CGRect(
                    x: scrollRect.minX + 58,
                    y: editorTopY + placement.verticalInset,
                    width: 54,
                    height: 22
                )

                var maxOverlapPx = 0
                var overlapFrames = 0
                for f in postStartFrames {
                    let px = PlaceholderTestProbe.countBrightPixels(
                        in: f.image,
                        logicalSize: panel.frame.size,
                        rectTopLeftPt: tailRect
                    )
                    if px > maxOverlapPx { maxOverlapPx = px }
                    if px > 10 { overlapFrames += 1 }
                }

                let shotTailPx = PlaceholderTestProbe.countBrightPixels(
                    in: composingShot,
                    logicalSize: panel.frame.size,
                    rectTopLeftPt: tailRect
                )
                logLines.append("\(caseID): totalFrames=\(frames.count) postComposeFrames=\(postStartFrames.count) overlapFrames=\(overlapFrames) maxOverlapPx=\(maxOverlapPx) shotTailPx=\(shotTailPx)")

                if Self.phaseTag == "after" {
                    #expect(overlapFrames == 0, "\(caseID) had \(overlapFrames) overlapping frames (maxOverlapPx=\(maxOverlapPx))")
                    #expect(shotTailPx == 0, "\(caseID) composing screenshot still showed placeholder (\(shotTailPx)px)")
                } else if Self.phaseTag == "before" {
                    #expect(shotTailPx > 20, "\(caseID) baseline should reproduce overlap before fix, got \(shotTailPx)px")
                }
            }
        }

        try logLines.joined(separator: "\n").write(
            to: outDir.appendingPathComponent("\(Self.phaseTag)-metrics.txt"),
            atomically: true,
            encoding: .utf8
        )
    }
}
