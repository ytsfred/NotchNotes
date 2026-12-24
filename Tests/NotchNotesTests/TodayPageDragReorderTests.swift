import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class TodayDragLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct TodayPageDragReorderTests {
    private func makeTempDir(_ prefix: String = "TodayDrag") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay() -> DisplayMetrics {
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

    // MARK: - Store reorder logic

    @Test func movingSecondaryTodoToTopPromotesToHeroAndPersistsWhilePreservingDoneTodos() throws {
        let dir = try makeTempDir("StoreReorder")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoalStore(baseDirectoryURL: dir)
        let a = try #require(store.appendTodo(text: "第一件"))
        let done1 = try #require(store.appendTodo(text: "做完的甲"))
        store.completeTodo(id: done1.id)
        let b = try #require(store.appendTodo(text: "第二件"))
        let c = try #require(store.appendTodo(text: "第三件"))
        let done2 = try #require(store.appendTodo(text: "做完的乙"))
        store.completeTodo(id: done2.id)

        #expect(store.heroTodo?.id == a.id)
        #expect(store.undoneTodos.map(\.id) == [a.id, b.id, c.id])
        #expect(store.doneTodos.map(\.id) == [done1.id, done2.id])

        // Dragging index 2 ("第三件") to top (index 0) makes it the new Hero!
        #expect(store.moveUndoneTodo(id: c.id, toUndoneIndex: 0) == true)
        #expect(store.heroTodo?.id == c.id)
        #expect(store.undoneTodos.map(\.text) == ["第三件", "第一件", "第二件"])
        #expect(store.doneTodos.map(\.text) == ["做完的甲", "做完的乙"])

        // Reload from disk verifies immediate persistence.
        let reloaded = GoalStore(baseDirectoryURL: dir)
        #expect(reloaded.heroTodo?.id == c.id)
        #expect(reloaded.undoneTodos.map(\.text) == ["第三件", "第一件", "第二件"])
        #expect(reloaded.doneTodos.map(\.text) == ["做完的甲", "做完的乙"])

        // Dragging Hero ("第三件") down to index 2 promotes "第一件" back to Hero.
        #expect(store.moveUndoneTodo(id: c.id, toUndoneIndex: 2) == true)
        #expect(store.heroTodo?.id == a.id)
        #expect(store.undoneTodos.map(\.text) == ["第一件", "第二件", "第三件"])

        // Same index / done item / unknown ID are safe no-ops.
        #expect(store.moveUndoneTodo(id: a.id, toUndoneIndex: 0) == false)
        #expect(store.moveUndoneTodo(id: done1.id, toUndoneIndex: 0) == false)
        #expect(store.moveUndoneTodo(id: UUID(), toUndoneIndex: 0) == false)
    }

    // MARK: - Target index geometry calculation

    @Test func dragTargetIndexCalculatorComputesExactSlotFromRowFrames() {
        let frames: [CGRect] = [
            CGRect(x: 0, y: 0, width: 400, height: 60),    // hero: midY = 30
            CGRect(x: 0, y: 82, width: 400, height: 28),   // row 1: midY = 96
            CGRect(x: 0, y: 121, width: 400, height: 28)   // row 2: midY = 135
        ]

        // Dragging row 2 upward above hero midY -> slot 0 (Hero!)
        #expect(TodayDragReorderCalculator.targetIndex(sourceIndex: 2, translationY: -120, rowFrames: frames) == 0)
        // Dragging row 2 upward between hero and row 1 -> slot 1
        #expect(TodayDragReorderCalculator.targetIndex(sourceIndex: 2, translationY: -50, rowFrames: frames) == 1)
        // Dragging row 2 slightly -> stays at slot 2
        #expect(TodayDragReorderCalculator.targetIndex(sourceIndex: 2, translationY: -10, rowFrames: frames) == 2)
        // Dragging hero downward past row 2 -> slot 2
        #expect(TodayDragReorderCalculator.targetIndex(sourceIndex: 0, translationY: 120, rowFrames: frames) == 2)
        // Dragging hero downward past row 1 only -> slot 1
        #expect(TodayDragReorderCalculator.targetIndex(sourceIndex: 0, translationY: 75, rowFrames: frames) == 1)
    }

    // MARK: - UI non-blocking drag promotes row to Hero while click still edits inline

    @Test func uiDragOnUnfocusedSecondaryRowPromotesToHeroWhileClickEntersInlineEditing() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("UIDrag")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.UIDrag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let goalStore = GoalStore(baseDirectoryURL: dir)
        let first = try #require(goalStore.appendTodo(text: "原本头一件"))
        let second = try #require(goalStore.appendTodo(text: "拖上来的第二件"))
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: TodayDragLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese

        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [makeDisplay()] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        let panel = controller.drawerPanel
        panel.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        panel.layoutIfNeeded()

        func findTextViews(in view: NSView?) -> [GoalRowNSTextView] {
            guard let view else { return [] }
            var out: [GoalRowNSTextView] = []
            if let tv = view as? GoalRowNSTextView { out.append(tv) }
            for sub in view.subviews { out.append(contentsOf: findTextViews(in: sub)) }
            return out
        }

        let secondaryTV = try #require(findTextViews(in: panel.contentView).first { $0.role == .secondary })
        #expect(panel.firstResponder !== secondaryTV)

        // Simulate non-blocking mouseDown -> mouseDragged (upward 95pt in AppKit coords = +95 y) -> mouseUp.
        let downInWindow = secondaryTV.convert(NSPoint(x: 40, y: 12), to: nil)
        let dragInWindow = NSPoint(x: downInWindow.x, y: downInWindow.y + 95)

        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: downInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let dragEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: dragInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: dragInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.04,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))

        secondaryTV.mouseDown(with: downEvent)
        secondaryTV.mouseDragged(with: dragEvent)
        secondaryTV.mouseUp(with: upEvent)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))

        // Dragging secondary row above hero promoted it to hero!
        #expect(goalStore.heroTodo?.id == second.id)
        #expect(goalStore.undoneTodos.map(\.id) == [second.id, first.id])

        // Now verify a plain click (mouseDown + mouseUp with 0 movement) on the new hero enters inline editing!
        let newHeroTV = try #require(findTextViews(in: panel.contentView).first { $0.role == .hero })
        let clickPoint = newHeroTV.convert(NSPoint(x: 30, y: 20), to: nil)
        let clickDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.10,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 1
        ))
        let clickUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.12,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 5,
            clickCount: 1,
            pressure: 0
        ))
        newHeroTV.mouseDown(with: clickDown)
        newHeroTV.mouseUp(with: clickUp)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        #expect(panel.firstResponder === newHeroTV)
        #expect(newHeroTV.isCaretHidden == false)
        // Order did not change on click.
        #expect(goalStore.heroTodo?.id == second.id)
    }
}
