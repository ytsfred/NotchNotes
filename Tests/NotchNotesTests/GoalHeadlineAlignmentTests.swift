import AppKit
import Foundation
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class HeadlineAlignSleepGuardStub: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    func start() throws {}
    func waitUntilReady() async throws {}
    func requestStop() {}
    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool { true }
}

private final class HeadlineAlignLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
private final class HeadlineTestPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
@Suite(.serialized)
struct GoalHeadlineAlignmentTests {
    nonisolated private static let liveShotDir = ProcessInfo.processInfo.environment["NOTCH_HEADLINE_LIVE_SHOT_DIR"]

    private func makeFixture(mode: AppearanceMode = .dark, goal: String = "", todos: [String] = []) throws -> (
        panel: HeadlineTestPanel,
        goalStore: GoalStore,
        drawerState: DrawerState,
        cleanup: () -> Void
    ) {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalHeadlineAlign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.GoalHeadlineAlign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let goalStore = GoalStore(baseDirectoryURL: dir)
        if !goal.isEmpty {
            goalStore.updateGoal(goal)
            for (idx, item) in todos.enumerated() {
                if idx == 0, let first = goalStore.todos.first {
                    goalStore.updateTodoText(item, for: first.id)
                } else {
                    let created = goalStore.insertTodo(after: goalStore.todos.last?.id)
                    goalStore.updateTodoText(item, for: created.id)
                }
            }
            goalStore.flush()
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: HeadlineAlignSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: HeadlineAlignLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let drawerState = DrawerState()
        drawerState.isExpanded = true
        drawerState.revealProgress = 1
        drawerState.isShowingGoalPage = true

        let size = CGSize(width: 480, height: 300)
        let view = GoalPageView(
            goalStore: goalStore,
            settingsStore: settings,
            drawerState: drawerState,
            size: size
        )
        .background(settings.theme.palette.surfaceTop)
        .notchTheme(settings.theme)
        .environment(\.locale, settings.language.locale)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let panel = HeadlineTestPanel(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: settings.theme.appearanceName)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()

        return (panel, goalStore, drawerState, {
            panel.orderOut(nil)
            panel.contentView = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    private func findHeadlineField(in view: NSView?) -> GoalTitleTextField? {
        guard let view else { return nil }
        if let f = view as? GoalTitleTextField { return f }
        for sub in view.subviews {
            if let found = findHeadlineField(in: sub) { return found }
        }
        return nil
    }

    private struct InkMeasurement {
        let topInContent: CGFloat
        let bottomInContent: CGFloat
        let topInField: CGFloat
        let bottomInField: CGFloat
        let fieldHeight: CGFloat
        var height: CGFloat { bottomInContent - topInContent }
    }

    /// Measures top-down Y coordinates of the headline glyph ink (prefix x = 18..130) inside the panel's contentView
    /// and relative to the GoalTitleTextField's own clipping bounds.
    private func measureHeadlineInk(in panel: NSWindow, field: GoalTitleTextField) throws -> InkMeasurement {
        let contentView = try #require(panel.contentView)
        if let editor = field.currentEditor() as? NSTextView {
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            editor.insertionPointColor = .clear
        }
        contentView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        contentView.layoutSubtreeIfNeeded()

        let rep = try #require(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
        contentView.cacheDisplay(in: contentView.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / max(contentView.bounds.width, 1)
        let scaleY = CGFloat(rep.pixelsHigh) / max(contentView.bounds.height, 1)
        // Sample background from an empty bottom area of the dark panel.
        let bg = try #require(rep.colorAt(x: Int(10 * scaleX), y: Int((contentView.bounds.height - 10) * scaleY))?.usingColorSpace(.sRGB))

        // Scan only the top 48pt headline region and prefix x = 16..135 (covers "写下一个目标" while excluding IME suffix).
        let minPx = Int(16 * scaleX)
        let maxPx = min(rep.pixelsWide - 1, Int(135 * scaleX))
        let maxPy = min(rep.pixelsHigh - 1, Int(44 * scaleY))

        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for py in 0...maxPy {
            for px in minPx...maxPx {
                guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                // Exclude amber underline (high R, low B) and detect neutral text ink in both dark and light themes.
                let dr = abs(c.redComponent - bg.redComponent)
                let dg = abs(c.greenComponent - bg.greenComponent)
                let db = abs(c.blueComponent - bg.blueComponent)
                let isAmber = (c.redComponent - c.blueComponent) > 0.22
                if !isAmber && dr > 0.14 && dg > 0.14 && db > 0.12 {
                    let y = CGFloat(py) / scaleY
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        #expect(minY < maxY, "Expected visible headline glyph ink")

        // Convert field's frame into top-down contentView coordinates.
        let fieldRectInContent = field.convert(field.bounds, to: contentView)
        let fieldTopDownMinY: CGFloat
        if contentView.isFlipped {
            fieldTopDownMinY = fieldRectInContent.minY
        } else {
            fieldTopDownMinY = contentView.bounds.height - fieldRectInContent.maxY
        }

        return InkMeasurement(
            topInContent: minY,
            bottomInContent: maxY,
            topInField: minY - fieldTopDownMinY,
            bottomInField: maxY - fieldTopDownMinY,
            fieldHeight: field.bounds.height
        )
    }

    private func measureAmberUnderlineY(in panel: NSWindow) throws -> CGFloat {
        let contentView = try #require(panel.contentView)
        contentView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let rep = try #require(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
        contentView.cacheDisplay(in: contentView.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / max(contentView.bounds.width, 1)
        let scaleY = CGFloat(rep.pixelsHigh) / max(contentView.bounds.height, 1)
        let minPx = Int(22 * scaleX)
        let maxPx = min(rep.pixelsWide - 1, Int(120 * scaleX))
        let minPy = Int(40 * scaleY)
        let maxPy = min(rep.pixelsHigh - 1, Int(62 * scaleY))

        var sumY: CGFloat = 0
        var count: CGFloat = 0
        for py in minPy...maxPy {
            for px in minPx...maxPx {
                guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                if (c.redComponent - c.blueComponent) > 0.20 {
                    sumY += CGFloat(py) / scaleY
                    count += 1
                }
            }
        }
        #expect(count > 10, "Expected visible amber underline")
        return sumY / max(count, 1)
    }

    private func verifyAllFiveStates(mode: AppearanceMode) throws {
        // 1 & 2: Placeholder unfocused and focused ("写下一个目标")
        let emptyFixture = try makeFixture(mode: mode, goal: "")
        defer { emptyFixture.cleanup() }
        let emptyField = try #require(findHeadlineField(in: emptyFixture.panel.contentView))

        let placeholderUnfocused = try measureHeadlineInk(in: emptyFixture.panel, field: emptyField)

        #expect(emptyFixture.panel.makeFirstResponder(emptyField))
        let placeholderFocused = try measureHeadlineInk(in: emptyFixture.panel, field: emptyField)

        // 3, 4 & 5: Filled goal unfocused, editing, and IME composing (same text "写下一个目标" for exact glyph comparison)
        let filledFixture = try makeFixture(mode: mode, goal: "写下一个目标", todos: ["测试待办"])
        defer { filledFixture.cleanup() }
        let filledField = try #require(findHeadlineField(in: filledFixture.panel.contentView))

        let textUnfocused = try measureHeadlineInk(in: filledFixture.panel, field: filledField)
        let underlineBefore = try measureAmberUnderlineY(in: filledFixture.panel)

        #expect(filledFixture.panel.makeFirstResponder(filledField))
        let textEditing = try measureHeadlineInk(in: filledFixture.panel, field: filledField)
        let underlineEditing = try measureAmberUnderlineY(in: filledFixture.panel)

        let editor = try #require(filledField.currentEditor() as? NSTextView)
        let endLoc = (editor.string as NSString).length
        editor.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: endLoc, length: 0)
        )
        #expect(editor.hasMarkedText())
        let textIME = try measureHeadlineInk(in: filledFixture.panel, field: filledField)

        let states: [(String, InkMeasurement)] = [
            ("placeholderUnfocused", placeholderUnfocused),
            ("placeholderFocused", placeholderFocused),
            ("textUnfocused", textUnfocused),
            ("textEditing", textEditing),
            ("textIME", textIME)
        ]

        let tops = states.map(\.1.topInContent)
        let bottoms = states.map(\.1.bottomInContent)
        let topSpread = (tops.max() ?? 0) - (tops.min() ?? 0)
        let bottomSpread = (bottoms.max() ?? 0) - (bottoms.min() ?? 0)

        let summary = states.map { name, m in
            "\(name): content=(\(String(format: "%.1f", m.topInContent))..\(String(format: "%.1f", m.bottomInContent))) field=(\(String(format: "%.1f", m.topInField))..\(String(format: "%.1f", m.bottomInField)))"
        }.joined(separator: " | ")

        #expect(topSpread <= 0.5, "[\(mode)] Headline ink top shifted by \(topSpread)pt across states (> 0.5pt): \(summary)")
        #expect(bottomSpread <= 0.5, "[\(mode)] Headline ink bottom shifted by \(bottomSpread)pt across states (> 0.5pt): \(summary)")
        #expect(abs(underlineBefore - underlineEditing) <= 0.5, "[\(mode)] Underline shifted on focus: \(underlineBefore) vs \(underlineEditing)")

        if EditorFontResolver.isHandwrittenFontAvailable() {
            // Preserve the original unfocused goal position (content top ~13.5, bottom ~32.5).
            #expect(
                abs(textUnfocused.topInContent - 13.5) <= 0.5,
                "[\(mode)] Headline vertical position drifted from original unfocused reference (expected ~13.5, got \(textUnfocused.topInContent)): \(summary)"
            )
            // Preserve original amber underline center (~50.5pt inside GoalPageView).
            #expect(
                underlineBefore >= 47.0 && underlineBefore <= 55.0,
                "[\(mode)] Underline Y drifted unexpectedly: \(underlineBefore)"
            )
        }

        for (name, m) in states {
            #expect(
                m.topInField >= 1.0,
                "[\(mode)] \(name) ink touches/clips top edge of field (topInField=\(m.topInField)): \(summary)"
            )
            #expect(
                m.bottomInField <= m.fieldHeight - 1.0,
                "[\(mode)] \(name) ink touches/clips bottom edge of field (bottomInField=\(m.bottomInField), fieldH=\(m.fieldHeight)): \(summary)"
            )
        }
    }

    @Test func allFiveHeadlineStatesShareIdenticalBaselineWithinHalfPointAndNeverClip() throws {
        try verifyAllFiveStates(mode: .dark)
        try verifyAllFiveStates(mode: .light)
    }

    @Test func pastingMultilineTextIntoHeadlineStaysSingleLine() throws {
        let fixture = try makeFixture(mode: .dark, goal: "原目标")
        defer { fixture.cleanup() }
        let field = try #require(findHeadlineField(in: fixture.panel.contentView))
        #expect(fixture.panel.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.string = "第一行\n第二行\r\n第三行"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(!editor.string.contains("\n"))
        #expect(!editor.string.contains("\r"))
        #expect(editor.string == "第一行 第二行 第三行")
    }

    @Test(.enabled(if: liveShotDir != nil))
    func captureRealWindowGoalHeadlineScreenshots() throws {
        let outDir = try #require(Self.liveShotDir)
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        func capture(mode: AppearanceMode, goal: String, todos: [String], focusHeadline: Bool, filename: String) throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("GoalHeadlineLive-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let suite = "NotchNotesTests.GoalHeadlineLive.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!

            let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
            noteStore.updateText("# 示例笔记")
            let goalStore = GoalStore(baseDirectoryURL: dir)
            if !goal.isEmpty {
                goalStore.updateGoal(goal)
                for (idx, item) in todos.enumerated() {
                    if idx == 0, let first = goalStore.todos.first {
                        goalStore.updateTodoText(item, for: first.id)
                    } else {
                        let created = goalStore.insertTodo(after: goalStore.todos.last?.id)
                        goalStore.updateTodoText(item, for: created.id)
                    }
                }
                goalStore.flush()
            }

            let settings = AppSettingsStore(
                defaults: defaults,
                systemSleepGuard: HeadlineAlignSleepGuardStub(),
                sleepDisabledState: { false },
                launchAtLoginController: HeadlineAlignLaunchAtLoginStub(),
                systemAppearanceIsDark: mode == .dark
            )
            settings.language = .chinese
            settings.appearanceMode = mode

            let screen = NSScreen.main
            let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
            let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 950)
            let display = DisplayMetrics(
                displayID: 1,
                frame: screenFrame,
                visibleFrame: visibleFrame,
                measuredNotchSize: NSSize(width: 185, height: 32),
                isBuiltIn: true,
                isMain: true,
                backingScaleFactor: screen?.backingScaleFactor ?? 2
            )
            let controller = NotchPanelController(
                store: noteStore,
                goalStore: goalStore,
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                startsIPCServer: false,
                startsEventMonitoring: false,
                displaysProvider: { [display] },
                fullScreenChecker: { _ in false },
                reduceMotionProvider: { true }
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

            controller.drawerState.isShowingGoalPage = true
            controller.expand(animated: false, activate: false)
            panel.setFrameOrigin(NSPoint(
                x: visibleFrame.maxX - panel.frame.width - 40,
                y: visibleFrame.minY + 40
            ))
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            panel.contentView?.layoutSubtreeIfNeeded()

            let field = try #require(findHeadlineField(in: panel.contentView))
            if focusHeadline {
                #expect(panel.makeFirstResponder(field))
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
                if let editor = field.currentEditor() as? NSTextView {
                    editor.insertionPointColor = field.caretColor
                    let end = (editor.string as NSString).length
                    editor.setSelectedRange(NSRange(location: end, length: 0))
                    editor.updateInsertionPointStateAndRestartTimer(true)
                }
            } else {
                panel.makeFirstResponder(nil)
            }

            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            if focusHeadline {
                let activeEditor = try #require(field.currentEditor() as? NSTextView, "Expected active field editor in \(filename)")
                #expect(panel.firstResponder === activeEditor, "Expected headline editor as firstResponder in \(filename)")
                #expect(activeEditor.selectedRange().length == 0, "Expected caret selection in \(filename)")
            }

            let path = URL(fileURLWithPath: outDir).appendingPathComponent(filename).path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-o", "-l\(panel.windowNumber)", path]
            try proc.run()
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0, "screencapture failed for \(filename)")
            #expect(FileManager.default.fileExists(atPath: path))
        }

        let sampleGoal = "收整并发布 NotchNotes 0.3.0"
        let sampleTodos = ["核对底栏图标与悬停态", "完成双架构打包与验签"]

        try capture(mode: .dark, goal: "", todos: [], focusHeadline: true, filename: "01-empty-focused-dark.png")
        try capture(mode: .dark, goal: sampleGoal, todos: sampleTodos, focusHeadline: false, filename: "02-filled-unfocused-dark.png")
        try capture(mode: .dark, goal: sampleGoal, todos: sampleTodos, focusHeadline: true, filename: "03-filled-editing-dark.png")
        try capture(mode: .light, goal: "", todos: [], focusHeadline: true, filename: "04-empty-focused-light.png")
        try capture(mode: .light, goal: sampleGoal, todos: sampleTodos, focusHeadline: false, filename: "05-filled-unfocused-light.png")
        try capture(mode: .light, goal: sampleGoal, todos: sampleTodos, focusHeadline: true, filename: "06-filled-editing-light.png")
    }
}
