import AppKit
import Foundation
import Testing
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct PreReleaseFollowUpFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay(
        id: CGDirectDisplayID = 1,
        frame: NSRect = NSRect(x: 0, y: 0, width: 1512, height: 982)
    ) -> DisplayMetrics {
        DisplayMetrics(
            displayID: id,
            frame: frame,
            visibleFrame: NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height - 32),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    private func waitUntil(
        panel: NSWindow,
        timeout: TimeInterval = 1.5,
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            panel.layoutIfNeeded()
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.015))
        }
        panel.layoutIfNeeded()
        return predicate()
    }

    private func findGoalTodoTextViews(in view: NSView?) -> [GoalRowNSTextView] {
        guard let view else { return [] }
        var result: [GoalRowNSTextView] = []
        if let tv = view as? GoalRowNSTextView {
            result.append(tv)
        }
        for sub in view.subviews {
            result.append(contentsOf: findGoalTodoTextViews(in: sub))
        }
        return result
    }

    // MARK: - Fix 1: Clicking Goal page must not let EditorInteractionState hijack todo NSTextView

    @Test func clickingGoalPageThenTypingSlashInFirstTodoDoesNotOpenNoteSlashMenu() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("GoalClickSlash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalClickSlash.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 普通笔记")
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("今日目标")
        goalStore.flush()

        let settings = AppSettingsStore(defaults: defaults, systemAppearanceIsDark: true)
        let slashSession = SlashCommandSession()
        let display = makeDisplay()
        let controller = NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            slashSession: slashSession,
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        controller.drawerState.isShowingGoalPage = true
        controller.expand(animated: false, activate: true)

        let hasTodoView = waitUntil(panel: controller.drawerPanel) {
            !self.findGoalTodoTextViews(in: controller.drawerPanel.contentView).isEmpty
        }
        #expect(hasTodoView, "Goal page must render its first todo text view")
        let firstTodo = try #require(findGoalTodoTextViews(in: controller.drawerPanel.contentView).first)

        // Simulate clicking inside the Goal page window.
        let clickPoint = firstTodo.convert(NSPoint(x: 8, y: 8), to: nil)
        let mouseDown = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: clickPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: controller.drawerPanel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        controller.drawerPanel.onMouseEvent?(mouseDown)

        // Type "/" into the first todo on the Goal page.
        _ = controller.drawerPanel.makeFirstResponder(firstTodo)
        firstTodo.string = "/"
        firstTodo.setSelectedRange(NSRange(location: 1, length: 0))
        NotificationCenter.default.post(name: NSText.didChangeNotification, object: firstTodo)
        NotificationCenter.default.post(name: NSTextView.didChangeSelectionNotification, object: firstTodo)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        #expect(
            slashSession.isPresented == false,
            "Typing '/' in a Goal page todo after clicking Goal page must never trigger the note slash menu"
        )
    }
}
