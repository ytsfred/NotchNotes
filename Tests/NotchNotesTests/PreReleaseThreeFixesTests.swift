import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class PreReleaseFixLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct PreReleaseThreeFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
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

    private func makeController(
        dir: URL,
        defaults: UserDefaults,
        goalStore: GoalStore,
        nowProvider: @escaping () -> Date = Date.init
    ) -> NotchPanelController {
        _ = NSApplication.shared
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 普通笔记")
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PreReleaseFixLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese
        let display = makeDisplay()
        return NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            nowProvider: nowProvider,
            reduceMotionProvider: { true }
        )
    }

    @Test func goalPagePassiveHoverExpandDoesNotStealFocusOrMutateTodos() throws {
        let dir = try makeTempDir("GoalPassiveHover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalPassiveHover.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixedNow = Date(timeIntervalSince1970: 1_766_563_200)
        let goalStore = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
        goalStore.markOpenedTodayForTesting(now: fixedNow)
        _ = goalStore.appendTodo(text: "仅此一项")
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore, nowProvider: { fixedNow })
        defer { controller.flush() }
        controller.drawerState.isShowingGoalPage = true

        // Passive hover expand (activate: false) must NOT steal focus or mutate todos.
        controller.expand(animated: false, activate: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        #expect(controller.drawerPanel.allowsKeyActivation == false)
        #expect(goalStore.todos.map(\.text) == ["仅此一项"])
        #expect(!(controller.drawerPanel.firstResponder is NSTextView))
    }

    // MARK: - Fix 3: RestWindow overrides worksWhenModal == true

    @Test func restWindowWorksWhenModalReturnsTrue() {
        _ = NSApplication.shared
        let window = RestWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 320, height: 240),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        #expect(window.worksWhenModal == true)
        #expect(window.canBecomeKey == true)
        #expect(window.canBecomeMain == true)
    }
}
