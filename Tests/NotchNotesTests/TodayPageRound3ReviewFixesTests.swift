import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes
import NotchNotesCore

@Suite(.serialized)
@MainActor
struct TodayPageRound3ReviewFixesTests {
    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotes-TodayR3-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeIsolatedDefaults(_ label: String) -> (UserDefaults, String) {
        let suite = "io.github.oiloil.NotchNotes.tests.r3.\(label).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private static func findAllTextViews(in root: NSView) -> [GoalRowNSTextView] {
        var result: [GoalRowNSTextView] = []
        if let tv = root as? GoalRowNSTextView {
            result.append(tv)
        }
        for sub in root.subviews {
            result.append(contentsOf: findAllTextViews(in: sub))
        }
        return result
    }

    private static func pump(_ seconds: TimeInterval = 0.08) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private final class KeyableTestWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private static func makeHostWindow(
        goalStore: GoalStore,
        drawerState: DrawerState,
        settingsStore: AppSettingsStore,
        size: CGSize = CGSize(width: 480, height: 340)
    ) -> (window: NSWindow, host: NSHostingView<AnyView>) {
        let palette = NotchTheme.dark.palette
        let root = AnyView(
            GoalPageView(
                goalStore: goalStore,
                settingsStore: settingsStore,
                drawerState: drawerState,
                size: size
            )
            .frame(width: size.width, height: size.height)
            .environment(\.notchPalette, palette)
        )
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = KeyableTestWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        pump(0.1)
        return (window, host)
    }

    // MARK: - 1. Completed list resets on collapse, page flip, first open, and 0 done (even unmounted)

    @Test
    func completedListResetsOnCollapsePageFlipFirstOpenAndZeroDoneEvenWhenUnmounted() throws {
        let dir = try Self.makeTempDir("completed-reset")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("completed-reset")
        defer { defaults.removePersistentDomain(forName: suite) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var currentNow = Self.makeDate(2026, 4, 13, 10, 0)

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { currentNow })
        let editorState = EditorInteractionState()
        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settingsStore,
            fileShelfStore: FileShelfStore(defaults: defaults),
            editorInteractionState: editorState,
            startsEventMonitoring: false,
            calendar: cal,
            nowProvider: { currentNow }
        )

        let undone = goalStore.appendTodo(text: "留到明天")!
        let done = goalStore.appendTodo(text: "今天完成")!
        _ = goalStore.completeTodo(id: done.id)
        _ = undone

        // Day 1: open panel (routes to Today), enter completed list.
        controller.expand(animated: false, activate: false)
        controller.drawerState.isShowingCompletedTodayList = true

        // 1a. Switching to a note page must exit completed list.
        controller.drawerState.selectNote(
            noteStore.activeTabID,
            store: noteStore,
            editor: editorState
        )
        #expect(controller.drawerState.isShowingCompletedTodayList == false)

        // 1b. Collapsing while in completed list must reset completed list.
        controller.drawerState.showGoalPage(store: noteStore, editor: editorState)
        controller.drawerState.isShowingCompletedTodayList = true
        controller.collapse(animated: false)
        #expect(controller.drawerState.isShowingCompletedTodayList == false)

        // 1c. Simulate review scenario: leave Today in completed list, unmounted, cross midnight ->
        // done count drops to 0 while GoalPageView is unmounted.
        controller.drawerState.isShowingGoalPage = false
        controller.drawerState.isShowingCompletedTodayList = true
        currentNow = Self.makeDate(2026, 4, 14, 9, 0)
        controller.expand(animated: false, activate: false)

        #expect(goalStore.doneTodos.isEmpty)
        #expect(controller.drawerState.isShowingGoalPage == true)
        #expect(
            controller.drawerState.isShowingCompletedTodayList == false,
            "Cross-day cleanup while unmounted + first open must reset completed list"
        )

        // 1d. Even in a standalone GoalPageView without NotchPanelController, mounting with
        // isShowingCompletedTodayList == true and 0 done items must never render an empty completed page.
        let standaloneState = DrawerState()
        standaloneState.isShowingGoalPage = true
        standaloneState.isShowingCompletedTodayList = true
        standaloneState.requestGoalDefaultFocus()
        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: standaloneState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        #expect(standaloneState.isShowingCompletedTodayList == false)
        let textViews = Self.findAllTextViews(in: host)
        #expect(textViews.contains(where: { $0.role == .addRow }), "Must render main undone list with add row")
    }

    // MARK: - 2. Write failure: preserve memory, retry, abort migration, no false success animation, visible notice, quit recovery

    @Test
    func writeFailureKeepsMemoryRetriesAbortsMigrationBlocksSuccessAnimationAndShowsVisibleNotice() throws {
        let sourceDir = try Self.makeTempDir("write-fail-src")
        let destDir = try Self.makeTempDir("write-fail-dest")
        defer {
            let goalPath = sourceDir.appendingPathComponent("goal.json").path
            _ = chflags(goalPath, 0)
            _ = chmod(goalPath, 0o644)
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults("write-fail")
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: sourceDir.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: sourceDir)
        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settingsStore,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsEventMonitoring: false
        )

        let before = goalStore.appendTodo(text: "before")!
        let second = goalStore.appendTodo(text: "second")!
        #expect(goalStore.lastSaveErrorMessage == nil)

        // Lock goal.json with UF_IMMUTABLE while keeping parent directory writable (exact review probe).
        let goalPath = goalStore.fileURL.path
        let lockResult = chflags(goalPath, UInt32(UF_IMMUTABLE))
        #expect(lockResult == 0, "UF_IMMUTABLE should succeed in temp directory")

        // Adding a todo must keep it in memory AND surface visible save failure.
        let after = goalStore.appendTodo(text: "after")
        #expect(after != nil)
        #expect(goalStore.undoneTodos.map(\.text) == ["before", "second", "after"])
        #expect(goalStore.lastSaveErrorMessage != nil, "Write failure must set lastSaveErrorMessage")

        // Completing Hero while save fails must NOT play tear-off success animation.
        let coord = controller.drawerState.todayAnimationCoordinator
        let snap = TodayHeroTearSnapshot(
            originInRoot: CGPoint(x: 26, y: 20),
            contentWidth: 428,
            contentHeight: 56,
            underlineWidth: 200,
            ringSize: 26,
            ringTopOffset: 9.5,
            gap: 15,
            font: NSFont.systemFont(ofSize: 33),
            lineHeight: 45
        )
        coord.completeHero(item: before, in: goalStore, reduceMotion: false, snapshot: snap)
        #expect(coord.activeTearingSlips.isEmpty, "Must NOT play success tear animation when save failed")
        #expect(!coord.isHoldingHeroSlot)
        #expect(goalStore.doneTodos.contains(where: { $0.id == before.id }), "In-memory completion must be preserved for retry")

        // Completing Secondary while save fails must NOT play fade success animation.
        coord.completeSecondary(item: second, in: goalStore, reduceMotion: false)
        #expect(coord.fadingSecondaryItems.isEmpty, "Must NOT play secondary fade animation when save failed")

        // GoalPageView must visibly render the save-failure toast pill in the bottom band,
        // and clear it once retry succeeds after unlocking.
        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: controller.drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }
        func renderBottomToastBandChecksum() -> Data? {
            host.layoutSubtreeIfNeeded()
            let bandHeight: CGFloat = 100
            let y = host.isFlipped ? max(0, host.bounds.height - bandHeight) : 0
            let rect = NSRect(x: 20, y: y, width: host.bounds.width - 40, height: bandHeight)
            guard let rep = host.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
            host.cacheDisplay(in: rect, to: rep)
            return rep.tiffRepresentation
        }
        let pixelsWithError = renderBottomToastBandChecksum()

        // Switching storage directory MUST fail and abort migration, staying on sourceDir!
        var migrationThrew = false
        do {
            _ = try noteStore.switchStorageDirectory(to: destDir)
        } catch let err as StorageDirectoryError {
            migrationThrew = true
            _ = err
        }
        #expect(migrationThrew, "Migration MUST abort with StorageDirectoryError when goal.json fails to persist")
        #expect(noteStore.storageDirectoryURL == sourceDir.standardizedFileURL)
        #expect(goalStore.baseDirectoryURL == sourceDir.standardizedFileURL)
        #expect(!FileManager.default.fileExists(atPath: destDir.appendingPathComponent("goal.json").path))

        // Unlock goal.json and retry -> pending in-memory edits persist cleanly, error clears,
        // and the visible save-failure toast disappears from the rendered view!
        _ = chflags(goalPath, 0)
        #expect(goalStore.persistNow() == true)
        #expect(goalStore.lastSaveErrorMessage == nil)
        Self.pump(0.1)
        let pixelsAfterRecovered = renderBottomToastBandChecksum()
        #expect(pixelsWithError != nil && pixelsAfterRecovered != nil)
        #expect(
            pixelsWithError != pixelsAfterRecovered,
            "GoalPageView must visibly render the save-failure toast while failing and remove it upon recovery"
        )

        let reloaded = GoalStore(baseDirectoryURL: sourceDir)
        #expect(reloaded.undoneTodos.map(\.text) == ["after"])
        #expect(reloaded.doneTodos.map(\.text) == ["before", "second"])
    }

    @Test
    func unreadableGoalJsonPreservesEditsAcrossQuitFlushAndRecoversWhenPermissionsRestored() throws {
        let dir = try Self.makeTempDir("write-fail-unreadable")
        let goalURL = dir.appendingPathComponent("goal.json")
        defer {
            _ = chmod(goalURL.path, 0o644)
            try? FileManager.default.removeItem(at: dir)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults("write-fail-unreadable")
        defer { defaults.removePersistentDomain(forName: suite) }

        // Write valid initial goal.json
        let initial = PersistedGoalState(
            version: 1,
            goal: "",
            todos: [GoalTodoItem(text: "original", isDone: false)],
            lastOpenedDay: "2026-04-13",
            lastCleanupDay: "2026-04-13"
        )
        let data = try JSONEncoder().encode(initial)
        try data.write(to: goalURL, options: .atomic)

        // Make goal.json unreadable (000) before launch.
        #expect(chmod(goalURL.path, 0o000) == 0)

        let store = GoalStore(baseDirectoryURL: dir, defaults: defaults)
        #expect(store.isWriteBlockedDueToLoadError == true)

        // User adds "lost" while unreadable -> kept in memory, save error shown, flush saves recovery copy.
        _ = store.appendTodo(text: "lost")
        #expect(store.undoneTodos.map(\.text) == ["lost"])
        #expect(store.lastSaveErrorMessage != nil)
        store.flush()

        // Restore permissions and simulate relaunch with same isolated defaults.
        #expect(chmod(goalURL.path, 0o644) == 0)
        let relaunched = GoalStore(baseDirectoryURL: dir, defaults: defaults)
        #expect(relaunched.isWriteBlockedDueToLoadError == false)
        #expect(relaunched.undoneTodos.map(\.text).contains("original"))
        #expect(relaunched.undoneTodos.map(\.text).contains("lost"))
        #expect(relaunched.lastSaveErrorMessage == nil)
    }

    // MARK: - 3. Startup empty/corrupt goal.json never overwrites later-restored valid archive

    @Test
    func startupEmptyOrCorruptArchiveNeverOverwritesRestoredDiskArchiveAndMergesLocalAdds() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = Self.makeDate(2026, 4, 13, 9, 0)

        // Subcase A: 0-byte goal.json at startup -> sync restores valid legacy goal.json -> first open recovers it!
        do {
            let dir = try Self.makeTempDir("empty-restore-a")
            defer { try? FileManager.default.removeItem(at: dir) }
            let goalURL = dir.appendingPathComponent("goal.json")
            try Data().write(to: goalURL) // 0 bytes

            let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
            #expect(store.todos.isEmpty)

            // Sync tool restores valid legacy archive before first panel open.
            let restored = PersistedGoalState(
                version: 1,
                goal: "restored",
                todos: [GoalTodoItem(text: "disk-todo", isDone: false)],
                lastOpenedDay: "2026-04-12",
                lastCleanupDay: "2026-04-12"
            )
            try JSONEncoder().encode(restored).write(to: goalURL, options: .atomic)

            let outcome = store.handlePanelOpening(now: day1)
            #expect(outcome.shouldRouteToTodayPage == true)
            #expect(store.undoneTodos.map(\.text) == ["restored", "disk-todo"])

            let verify = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
            #expect(verify.undoneTodos.map(\.text) == ["restored", "disk-todo"])
        }

        // Subcase B: 0-byte goal.json at startup -> sync restores valid archive -> user adds a new local todo ->
        // both disk todos and local todo are merged with zero loss and zero duplicates.
        do {
            let dir = try Self.makeTempDir("empty-restore-b")
            defer { try? FileManager.default.removeItem(at: dir) }
            let goalURL = dir.appendingPathComponent("goal.json")
            try Data().write(to: goalURL)

            let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })

            // First open while still 0 bytes must NOT overwrite 0-byte file with empty list!
            _ = store.handlePanelOpening(now: day1)

            // Now sync tool restores valid archive on disk.
            let restored = PersistedGoalState(
                version: 1,
                goal: "",
                todos: [
                    GoalTodoItem(text: "from-disk", isDone: false),
                    GoalTodoItem(text: "shared-item", isDone: false)
                ],
                lastOpenedDay: "2026-04-13",
                lastCleanupDay: "2026-04-13"
            )
            try JSONEncoder().encode(restored).write(to: goalURL, options: .atomic)

            // User adds a new item after disk was restored -> merges disk + local without losing either.
            _ = store.appendTodo(text: "local-new")

            let texts = store.undoneTodos.map(\.text)
            #expect(texts.contains("from-disk"), "Restored disk todo must not be overwritten")
            #expect(texts.contains("shared-item"), "Restored disk todo must remain intact")
            #expect(texts.contains("local-new"), "Locally added todo must be preserved")

            let reloaded = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
            #expect(reloaded.undoneTodos.map(\.text) == texts)
        }

        // Subcase C: Unreadable archive at startup -> user adds both a brand-new item and an item
        // that already exists in the archive -> archive becomes readable -> merge preserves both
        // sides with zero duplicates!
        do {
            let dir = try Self.makeTempDir("empty-restore-c")
            let goalURL = dir.appendingPathComponent("goal.json")
            defer {
                _ = chmod(goalURL.path, 0o644)
                try? FileManager.default.removeItem(at: dir)
            }
            let existing = PersistedGoalState(
                version: 1,
                goal: "",
                todos: [
                    GoalTodoItem(text: "from-disk", isDone: false),
                    GoalTodoItem(text: "shared-item", isDone: false)
                ],
                lastOpenedDay: "2026-04-13",
                lastCleanupDay: "2026-04-13"
            )
            try JSONEncoder().encode(existing).write(to: goalURL, options: .atomic)
            #expect(chmod(goalURL.path, 0o000) == 0)

            let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
            _ = store.appendTodo(text: "shared-item")
            _ = store.appendTodo(text: "local-only")

            #expect(chmod(goalURL.path, 0o644) == 0)
            #expect(store.persistNow() == true)

            let texts = store.undoneTodos.map(\.text)
            #expect(texts.contains("from-disk"))
            #expect(texts.contains("local-only"))
            #expect(texts.filter { $0 == "shared-item" }.count == 1, "Merged todos must not duplicate")
        }
    }

    // MARK: - 4. Cross-midnight / wake-from-sleep completion survives until next day & backward-compatible JSON

    @Test
    func completingTodoAfterMidnightWhilePanelOpenSurvivesDay2AndStaysBackwardCompatible() throws {
        let dir = try Self.makeTempDir("midnight-complete")
        defer { try? FileManager.default.removeItem(at: dir) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var now = Self.makeDate(2026, 4, 13, 23, 55)

        let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { now })
        _ = store.handlePanelOpening(now: now)
        let day1Done = store.appendTodo(text: "day1-done")!
        let day2Target = store.appendTodo(text: "day2-complete-me")!
        let keepUndone = store.appendTodo(text: "keep-undone")!
        _ = store.completeTodo(id: day1Done.id)
        _ = keepUndone

        // Panel stays open past midnight into Day 2 (or wakes from sleep on Day 2).
        now = Self.makeDate(2026, 4, 14, 0, 10)

        // User checks off day2Target BEFORE collapsing and reopening.
        #expect(store.completeTodo(id: day2Target.id) == true)

        // Day 1 done item should have been cleaned up; day2Target must remain done for Day 2!
        #expect(!store.doneTodos.contains(where: { $0.id == day1Done.id }))
        #expect(store.doneTodos.contains(where: { $0.id == day2Target.id }))

        // User collapses and reopens on Day 2 -> day2Target MUST still be in doneTodos!
        _ = store.handlePanelOpening(now: now)
        #expect(
            store.doneTodos.contains(where: { $0.id == day2Target.id }),
            "Todo completed after midnight must survive Day 2 reopen so user can restore it"
        )

        // Verify backward compatibility with build 48 schema (no completedDay field in legacy decoder).
        struct LegacyBuild48Todo: Codable {
            var id: UUID
            var text: String
            var isDone: Bool
        }
        struct LegacyBuild48State: Codable {
            var version: Int
            var goal: String
            var todos: [LegacyBuild48Todo]
            var lastOpenedDay: String?
            var lastCleanupDay: String?
            var updatedAt: Date
        }
        let rawBytes = try Data(contentsOf: store.fileURL)
        let legacyDecoded = try JSONDecoder().decode(LegacyBuild48State.self, from: rawBytes)
        #expect(legacyDecoded.todos.count == 2)

        // Verify legacy file WITHOUT completedDay decodes cleanly into new PersistedGoalState.
        let legacyJSON = """
        {"version":1,"goal":"","todos":[{"id":"\(UUID().uuidString)","text":"old-done","isDone":true}],"lastOpenedDay":"2026-04-13","lastCleanupDay":"2026-04-13","updatedAt":0}
        """.data(using: .utf8)!
        let modernDecoded = try JSONDecoder().decode(PersistedGoalState.self, from: legacyJSON)
        #expect(modernDecoded.todos.count == 1)

        // On Day 3, day2Target IS cleaned up as expected.
        now = Self.makeDate(2026, 4, 15, 9, 0)
        _ = store.handlePanelOpening(now: now)
        #expect(store.doneTodos.isEmpty)
        #expect(store.undoneTodos.map(\.text) == ["keep-undone"])
    }

    // MARK: - 5. Post-complete focus returns to addRow (stealth caret) & first click from note focuses addRow; never steals active row edit

    @Test
    func completingTodoAndClickingTodayDotFocusAddRowWithHiddenCaretWithoutStealingActiveRowEdit() throws {
        let dir = try Self.makeTempDir("post-complete-focus")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("post-complete-focus")
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        let hero = goalStore.appendTodo(text: "第一件")!
        let second = goalStore.appendTodo(text: "第二件")!
        let third = goalStore.appendTodo(text: "第三件")!
        _ = hero

        let drawerState = DrawerState()
        let editorState = EditorInteractionState()

        // 5a. Starting on a normal note (goalFocusRequestID == 0), clicking Today dot must request default focus!
        #expect(drawerState.isShowingGoalPage == false)
        #expect(drawerState.goalFocusRequestID == 0)
        drawerState.showGoalPage(store: noteStore, editor: editorState)
        #expect(drawerState.isShowingGoalPage == true)
        #expect(drawerState.goalFocusRequestID > 0, "Clicking Today dot from note must request default focus")

        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        func findAddTV() -> GoalRowNSTextView? {
            Self.findAllTextViews(in: host).first(where: { $0.role == .addRow })
        }
        let addTV = try #require(findAddTV())
        #expect(win.firstResponder === addTV, "Initial entry from note dot must focus addRow")
        #expect(addTV.isCaretHidden == true, "Initial focus must keep caret hidden")

        // 5b. Completing a secondary todo must keep/return focus to addRow with hidden caret so immediate typing works.
        #expect(drawerState.triggerTodaySecondaryCompleteForTesting?(second.id) == true)
        Self.pump(0.12)
        let addTVAfterSec = try #require(findAddTV())
        #expect(win.firstResponder === addTVAfterSec, "After completing secondary todo, focus must be on addRow")
        #expect(addTVAfterSec.isCaretHidden == true, "Caret must stay hidden after completion until typing starts")
        addTVAfterSec.insertText("新", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(addTVAfterSec.string == "新", "First typed character after completion must not be lost")
        #expect(addTVAfterSec.isCaretHidden == false)

        // Reset addRow back to empty stealth focus for hero test.
        addTVAfterSec.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        Self.pump(0.08)

        // 5c. Completing Hero must return focus to addRow with hidden caret.
        #expect(drawerState.triggerTodayHeroCompleteForTesting?() == true)
        Self.pump(0.12)
        let addTVAfterHero = try #require(findAddTV())
        #expect(win.firstResponder === addTVAfterHero, "After completing hero todo, focus must return to addRow")
        #expect(addTVAfterHero.isCaretHidden == true)

        // 5d. While user is actively editing another todo row, completing a different todo must NOT steal focus.
        drawerState.cancelTodayAnimationsIfNeeded()
        Self.pump(0.08)
        let secondaryTVs = Self.findAllTextViews(in: host).filter { $0.role == .secondary }
        let editingRow = try #require(secondaryTVs.first(where: { $0.string == "新" || $0.string == third.text }))
        #expect(win.makeFirstResponder(editingRow))
        editingRow.isCaretHidden = false
        Self.pump(0.05)
        #expect(win.firstResponder === editingRow)

        #expect(drawerState.triggerTodayHeroCompleteForTesting?() == true)
        Self.pump(0.12)
        #expect(
            win.firstResponder === editingRow,
            "Completing another todo must NOT steal focus from the row the user is actively editing"
        )
    }

    // MARK: - 6. Hero promotion animation ending must NOT dismantle editor or lose IME composition

    @Test
    func clickingHeroDuringPromotionAnimationPreservesTextViewAndIMEMarkedTextWhenAnimationEnds() async throws {
        let dir = try Self.makeTempDir("promo-ime")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("promo-ime")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        let drawerState = DrawerState()
        drawerState.isShowingGoalPage = true

        let first = goalStore.appendTodo(text: "one")!
        drawerState.todayAnimationCoordinator.triggerFirstHeroEntrance(
            todoID: first.id,
            reduceMotion: false
        )
        #expect(drawerState.todayAnimationCoordinator.activeHeroPromotion?.todoID == first.id)

        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        let heroTV = try #require(Self.findAllTextViews(in: host).first(where: { $0.role == .hero }))
        #expect(win.makeFirstResponder(heroTV))
        heroTV.setSelectedRange(NSRange(location: (heroTV.string as NSString).length, length: 0))
        heroTV.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(heroTV.hasMarkedText() == true)
        #expect(win.firstResponder === heroTV)

        // Wait asynchronously until activeHeroPromotion finishes and clears to nil (~0.65s;
        // allow generous slack under heavy parallel full-suite MainActor contention).
        let waitUntil = Date().addingTimeInterval(4.0)
        while drawerState.todayAnimationCoordinator.activeHeroPromotion != nil && Date() < waitUntil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(drawerState.todayAnimationCoordinator.activeHeroPromotion == nil, "Promotion animation should have finished")
        Self.pump(0.08)

        let heroTVAfter = try #require(Self.findAllTextViews(in: host).first(where: { $0.role == .hero }))
        #expect(heroTVAfter === heroTV, "Hero GoalRowNSTextView must NOT be dismantled when promotion animation ends")
        #expect(heroTV.window === win, "Original hero textView must remain attached to window")
        #expect(win.firstResponder === heroTV, "Focus must remain on hero textView after promotion ends")
        #expect(heroTV.hasMarkedText() == true, "IME marked text must survive promotion animation ending")
        #expect(heroTV.string.contains("nihao"))
    }

    // MARK: - 7. Enter in addRow synchronously clears NSTextView (no duplicate on collapse, no concatenation on rapid type)

    @Test
    func enterInAddRowClearsNSTextViewSynchronouslyPreventingDuplicateAndConcatenation() throws {
        let dir = try Self.makeTempDir("enter-sync-clear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("enter-sync-clear")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        let drawerState = DrawerState()
        drawerState.isShowingGoalPage = true
        drawerState.requestGoalDefaultFocus()

        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        let addTV = try #require(Self.findAllTextViews(in: host).first(where: { $0.role == .addRow }))
        #expect(win.makeFirstResponder(addTV))

        // 7a. Type "test", press Enter, and IMMEDIATELY commitPendingEdits (collapse) in the SAME turn (no runloop pump!).
        addTV.insertText("test", replacementRange: NSRange(location: NSNotFound, length: 0))
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(addTV.string.isEmpty, "NSTextView.string must be cleared synchronously on Enter")
        drawerState.commitPendingTodayEditsIfNeeded()
        #expect(goalStore.undoneTodos.map(\.text) == ["test"], "Immediate collapse after Enter must NOT duplicate todo")

        // 7b. Type "a", Enter, IMMEDIATELY type "b", Enter in the SAME turn (no runloop pump!).
        addTV.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        addTV.insertText("b", replacementRange: NSRange(location: NSNotFound, length: 0))
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(
            goalStore.undoneTodos.map(\.text) == ["test", "a", "b"],
            "Immediate typing after Enter must NOT concatenate into 'ab'"
        )
    }

    // MARK: - Bonus 1: Completing lower secondary todo fades out in place instead of jumping to row 1

    @Test
    func completingLowerSecondaryTodoFadesOutInPlaceBelowEarlierSecondaryRows() throws {
        let dir = try Self.makeTempDir("inplace-fade")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("inplace-fade")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "第一条大字")
        let sec0 = goalStore.appendTodo(text: "第二条保持不动")!
        let sec1 = goalStore.appendTodo(text: "第三条原位淡出")!

        let drawerState = DrawerState()
        drawerState.isShowingGoalPage = true
        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        let sec0TVBefore = try #require(Self.findAllTextViews(in: host).first(where: { $0.string == sec0.text }))
        let sec0YBefore = sec0TVBefore.convert(sec0TVBefore.bounds, to: host).minY

        #expect(drawerState.triggerTodaySecondaryCompleteForTesting?(sec1.id) == true)
        Self.pump(0.06)

        // Sec0 must NOT get pushed down by a fading ghost inserted above it!
        let sec0TVAfter = try #require(Self.findAllTextViews(in: host).first(where: { $0.string == sec0.text }))
        let sec0YAfter = sec0TVAfter.convert(sec0TVAfter.bounds, to: host).minY
        #expect(
            abs(sec0YAfter - sec0YBefore) <= 1.0,
            "Completing lower secondary row must fade in place without pushing earlier row down (before=\(sec0YBefore), after=\(sec0YAfter))"
        )
        #expect(drawerState.todayAnimationCoordinator.fadingSecondaryItems.first?.originalSecondaryIndex == 1)
    }

    // MARK: - Bonus 2: Switching storage directory immediately cancels active tear animation

    @Test
    func switchingStorageDirectoryImmediatelyCancelsTearAnimationAndHeroSlotHold() throws {
        let dirA = try Self.makeTempDir("dir-switch-a")
        let dirB = try Self.makeTempDir("dir-switch-b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults("dir-switch")
        defer { defaults.removePersistentDomain(forName: suite) }

        // Prepare existing notes + goal in dirB so switching loads existing directory cleanly.
        let noteB = NoteStore(defaults: defaults, archiveURL: dirB.appendingPathComponent("notes.json"))
        noteB.updateText("dirB note")
        noteB.flush(waitForDisk: true)
        let goalB = GoalStore(baseDirectoryURL: dirB)
        _ = goalB.appendTodo(text: "目录B的新待办")

        let (defaultsA, suiteA) = Self.makeIsolatedDefaults("dir-switch-a")
        defer { defaultsA.removePersistentDomain(forName: suiteA) }
        let noteStore = NoteStore(defaults: defaultsA, archiveURL: dirA.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaultsA)
        let goalStore = GoalStore(baseDirectoryURL: dirA)
        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settingsStore,
            fileShelfStore: FileShelfStore(defaults: defaultsA),
            startsEventMonitoring: false
        )
        let heroA = goalStore.appendTodo(text: "目录A的大字")!
        _ = goalStore.appendTodo(text: "目录A的小字")!

        // Start a hero tear animation in dirA.
        let coord = controller.drawerState.todayAnimationCoordinator
        let snap = TodayHeroTearSnapshot(
            originInRoot: CGPoint(x: 26, y: 20),
            contentWidth: 428,
            contentHeight: 56,
            underlineWidth: 200,
            ringSize: 26,
            ringTopOffset: 9.5,
            gap: 15,
            font: NSFont.systemFont(ofSize: 33),
            lineHeight: 45
        )
        coord.completeHero(item: heroA, in: goalStore, reduceMotion: false, snapshot: snap)
        #expect(coord.activeTearingSlips.count == 1)
        #expect(coord.isHoldingHeroSlot == true)

        // Immediately switch to dirB while tear animation is mid-flight.
        _ = try noteStore.switchStorageDirectory(to: dirB)

        #expect(coord.activeTearingSlips.isEmpty, "Directory switch must clear old tearing paper slips immediately")
        #expect(coord.isHoldingHeroSlot == false, "Directory switch must clear old hero slot hold immediately")
        #expect(coord.holdingHeroSlotHeight == 0)
        #expect(coord.activeHeroPromotion == nil)
        #expect(controller.drawerState.isShowingCompletedTodayList == false)
        #expect(goalStore.undoneTodos.map(\.text) == ["目录B的新待办"])
    }

    // MARK: - Real NotchPanelController Window Verification for Items 5 & 6

    @Test
    func realNotchPanelWindowVerifiesItems5And6EndToEnd() async throws {
        let dir = try Self.makeTempDir("real-panel-5-6")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("real-panel-5-6")
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir, defaults: defaults)
        goalStore.markOpenedTodayForTesting()
        let first = goalStore.appendTodo(text: "真窗首条")!
        let second = goalStore.appendTodo(text: "真窗次条")!
        _ = goalStore.appendTodo(text: "真窗第三条")!

        let editorState = EditorInteractionState()
        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settingsStore,
            fileShelfStore: FileShelfStore(defaults: defaults),
            editorInteractionState: editorState,
            startsEventMonitoring: false
        )
        defer { controller.collapse(animated: false) }

        // Start expanded on a normal note (no activate(), won't steal foreground from user).
        controller.expand(animated: false, activate: false)
        controller.drawerPanel.allowsKeyActivation = true
        Self.pump(0.1)
        #expect(controller.drawerState.isShowingGoalPage == false)

        // Item 5 (Real Window): First click on Today dot from a normal note focuses addRow with hidden caret.
        controller.drawerState.showGoalPage(store: noteStore, editor: editorState)
        Self.pump(0.15)
        let contentView = try #require(controller.drawerPanel.contentView)
        let addTV = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.firstResponder === addTV)
        #expect(addTV.isCaretHidden == true)

        // Complete secondary todo in real panel -> focus stays/returns to addRow with hidden caret & first char works.
        #expect(controller.drawerState.triggerTodaySecondaryCompleteForTesting?(second.id) == true)
        Self.pump(0.15)
        let addTVAfterSec = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.firstResponder === addTVAfterSec)
        #expect(addTVAfterSec.isCaretHidden == true)
        addTVAfterSec.insertText("首", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(addTVAfterSec.string == "首")
        #expect(addTVAfterSec.isCaretHidden == false)
        addTVAfterSec.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        Self.pump(0.1)

        // Complete Hero in real panel -> focus returns to addRow with hidden caret.
        #expect(controller.drawerState.triggerTodayHeroCompleteForTesting?() == true)
        Self.pump(0.15)
        let addTVAfterHero = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.firstResponder === addTVAfterHero)
        #expect(addTVAfterHero.isCaretHidden == true)

        // Item 6 (Real Window): Wait for Hero tear to promote next item, click into promoted Hero
        // mid-promotion and start IME composition -> animation end must preserve exact NSTextView & marked text!
        let promoWait = Date().addingTimeInterval(4.0)
        while controller.drawerState.todayAnimationCoordinator.activeHeroPromotion == nil && Date() < promoWait {
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        #expect(controller.drawerState.todayAnimationCoordinator.activeHeroPromotion != nil)
        #expect(controller.drawerState.todayAnimationCoordinator.activeHeroPromotion?.todoID != first.id)
        Self.pump(0.05)

        let promotedHeroTV = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .hero }))
        #expect(controller.drawerPanel.makeFirstResponder(promotedHeroTV))
        promotedHeroTV.setMarkedText(
            "pinying",
            selectedRange: NSRange(location: 7, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(promotedHeroTV.hasMarkedText() == true)

        let promoEndWait = Date().addingTimeInterval(4.0)
        while controller.drawerState.todayAnimationCoordinator.activeHeroPromotion != nil && Date() < promoEndWait {
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        #expect(controller.drawerState.todayAnimationCoordinator.activeHeroPromotion == nil)
        Self.pump(0.08)

        let heroAfter = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .hero }))
        #expect(heroAfter === promotedHeroTV, "Real drawerPanel hero editor must remain identical instance across promotion end")
        #expect(controller.drawerPanel.firstResponder === promotedHeroTV)
        #expect(promotedHeroTV.hasMarkedText() == true)
        #expect(promotedHeroTV.string.contains("pinying"))
    }
}
