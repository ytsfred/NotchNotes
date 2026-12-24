import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes
import NotchNotesCore

@Suite(.serialized)
@MainActor
struct TodayPageRound4RecheckTests {
    private final class KeyableTestWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotes-TodayR4-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeIsolatedDefaults(_ label: String) -> (UserDefaults, String) {
        let suite = "io.github.oiloil.NotchNotes.tests.r4.\(label).\(UUID().uuidString)"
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

    // MARK: - Bug A: Write failure restart preserves edits, completions, deletes, adds, and deterministic legacy goal ID

    @Test
    func bugA_writeFailureRestartPreservesEditsCompletionsDeletesAddsAndDeterministicLegacyGoalID() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults("bugA")
        defer { defaults.removePersistentDomain(forName: suite) }

        // A1: Edit 1st, complete 2nd, delete 3rd, add 4th while locked -> flush -> unlock -> restart
        do {
            let dir = try Self.makeTempDir("bugA-edits")
            let goalURL = dir.appendingPathComponent("goal.json")
            defer {
                _ = chflags(goalURL.path, 0)
                try? FileManager.default.removeItem(at: dir)
            }

            let store = GoalStore(baseDirectoryURL: dir, defaults: defaults)
            store.handlePanelOpening()
            let first = try #require(store.appendTodo(text: "first"))
            let second = try #require(store.appendTodo(text: "second"))
            let third = try #require(store.appendTodo(text: "third"))

            #expect(chflags(goalURL.path, UInt32(UF_IMMUTABLE)) == 0)
            store.updateTodoText("edited", for: first.id, persistImmediately: true)
            _ = store.completeTodo(id: second.id)
            _ = store.removeTodo(id: third.id)
            _ = store.appendTodo(text: "new item")
            _ = store.flush()

            #expect(store.todos.map { "\($0.text):\($0.isDone)" } == ["edited:false", "second:true", "new item:false"])

            #expect(chflags(goalURL.path, 0) == 0)
            let restarted = GoalStore(baseDirectoryURL: dir, defaults: defaults)
            #expect(
                restarted.todos.map { "\($0.text):\($0.isDone)" } == ["edited:false", "second:true", "new item:false"],
                "Restart after write failure must preserve edits, completions, deletes, and additions"
            )
            // Also persisted cleanly back to disk.
            let diskVerify = GoalStore(baseDirectoryURL: dir)
            #expect(diskVerify.todos.map { "\($0.text):\($0.isDone)" } == ["edited:false", "second:true", "new item:false"])
        }

        // A2: Legacy goal migration while locked -> rename -> unlock -> restart must NOT duplicate legacy + renamed
        do {
            let dir = try Self.makeTempDir("bugA-legacy")
            let goalURL = dir.appendingPathComponent("goal.json")
            defer {
                _ = chflags(goalURL.path, 0)
                try? FileManager.default.removeItem(at: dir)
            }
            try Data(#"{"goal":"legacy","todos":[]}"#.utf8).write(to: goalURL)
            #expect(chflags(goalURL.path, UInt32(UF_IMMUTABLE)) == 0)

            let legacyStore = GoalStore(baseDirectoryURL: dir, defaults: defaults)
            #expect(legacyStore.todos.map(\.text) == ["legacy"])
            legacyStore.updateTodoText("renamed", for: legacyStore.todos[0].id, persistImmediately: true)
            _ = legacyStore.flush()

            #expect(chflags(goalURL.path, 0) == 0)
            let restarted = GoalStore(baseDirectoryURL: dir, defaults: defaults)
            #expect(
                restarted.todos.map(\.text) == ["renamed"],
                "Deterministic legacy migration ID must prevent duplicating legacy and renamed on restart"
            )
        }
    }

    // MARK: - Bug B: Migration to empty directory preserves external disk additions on both source and target

    @Test
    func bugB_migrationToEmptyDirPreservesExternalDiskAdditionsOnBothSourceAndTarget() throws {
        let source = try Self.makeTempDir("bugB-src")
        let stage = try Self.makeTempDir("bugB-stage")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: stage)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults("bugB")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = GoalStore(baseDirectoryURL: source, defaults: defaults)
        _ = store.appendTodo(text: "original")

        // External sync tool appends "external" directly to source/goal.json while local is clean.
        var diskState = try #require(try GoalStore.checkedArchive(in: source))
        diskState.todos.append(GoalTodoItem(text: "external", isDone: false))
        try JSONEncoder().encode(diskState).write(to: store.fileURL, options: .atomic)

        try store.prepareMigration(to: stage)

        let sourceAfter = try #require(try GoalStore.checkedArchive(in: source))
        let stageAfter = try #require(try GoalStore.checkedArchive(in: stage))
        #expect(sourceAfter.todos.map(\.text) == ["original", "external"], "Source must NOT be overwritten with stale memory")
        #expect(stageAfter.todos.map(\.text) == ["original", "external"], "Staged migration must include external disk addition")
    }

    // MARK: - Bug C: Late-restored valid archive after same-day empty-file open still cleans old-day completed todos

    @Test
    func bugC_lateRestoredArchiveAfterSameDayEmptyOpenStillCleansOldDayCompletedTodos() throws {
        let dir = try Self.makeTempDir("bugC-late")
        let goalURL = dir.appendingPathComponent("goal.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("bugC")
        defer { defaults.removePersistentDomain(forName: suite) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Self.makeDate(2025, 12, 25, 10, 0)

        try Data().write(to: goalURL)
        let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { today }, defaults: defaults)
        _ = store.handlePanelOpening(now: today)

        // Sync restores archive from 2024-03-01 with a completed item from 2024-03-01.
        let oldDone = GoalTodoItem(text: "yesterday", isDone: true, completedDay: "2024-03-01")
        let oldUndone = GoalTodoItem(text: "carry-over", isDone: false)
        let restored = PersistedGoalState(
            todos: [oldDone, oldUndone],
            lastOpenedDay: "2024-03-01",
            lastCleanupDay: "2024-03-01"
        )
        try JSONEncoder().encode(restored).write(to: goalURL, options: .atomic)

        _ = store.handlePanelOpening(now: today)
        #expect(store.doneTodos.isEmpty, "Old-day completed todo from late-restored archive must be cleaned up")
        #expect(store.undoneTodos.map(\.text) == ["carry-over"])
        #expect(store.lastCleanupDay == "2025-12-25")
    }

    // MARK: - Bug D: Completing another todo while addRow is focused & composing preserves selection, markedText, and focus

    @Test
    func bugD_completingHeroWhileAddRowIsComposingPreservesSelectionMarkedTextAndFocus() throws {
        let dir = try Self.makeTempDir("bugD")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("bugD")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "第一条大字")
        _ = goalStore.appendTodo(text: "第二条小字")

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
        #expect(win.firstResponder === addTV)

        // Type "abcdef", place caret after "ab" (location 2), start composing "pin" -> marked range {2, 3}, selection {5, 0}.
        addTV.insertText("abcdef", replacementRange: NSRange(location: NSNotFound, length: 0))
        addTV.setSelectedRange(NSRange(location: 2, length: 0))
        addTV.setMarkedText(
            "pin",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let selectionBefore = addTV.selectedRange()
        #expect(selectionBefore == NSRange(location: 5, length: 0))
        #expect(addTV.hasMarkedText() == true)
        #expect(addTV.string == "abpincdef")

        // Complete Hero while addRow is actively composing -> must NOT touch addRow's selection, marked text, or focus!
        #expect(drawerState.triggerTodayHeroCompleteForTesting?() == true)
        Self.pump(0.15)

        #expect(win.firstResponder === addTV, "Focus must stay on addRow")
        #expect(addTV.hasMarkedText() == true, "IME markedText must remain active (not committed)")
        #expect(addTV.selectedRange() == selectionBefore, "Selection must stay at \(selectionBefore), got \(addTV.selectedRange())")

        // Collapsing/committing now must strip uncommitted marked "pin" and save only committed "abcdef"!
        drawerState.commitPendingTodayEditsIfNeeded()
        #expect(goalStore.undoneTodos.last?.text == "abcdef", "Uncommitted pinyin must NOT become literal body text")
    }

    // MARK: - Bug E: Editing 2nd todo while Hero tears preserves textView, selection, markedText, and focus, then promotes on end-edit

    @Test
    func bugE_editingSecondTodoWhileHeroTearsPreservesTextViewSelectionMarkedTextAndFocusThenPromotesOnEndEdit() async throws {
        let dir = try Self.makeTempDir("bugE")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults("bugE")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "第一条大字")
        let second = try #require(goalStore.appendTodo(text: "test"))
        _ = goalStore.appendTodo(text: "第三条小字")

        let drawerState = DrawerState()
        drawerState.isShowingGoalPage = true

        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }

        let secondTV = try #require(Self.findAllTextViews(in: host).first(where: { $0.string == second.text }))
        #expect(win.makeFirstResponder(secondTV))
        secondTV.setSelectedRange(NSRange(location: 4, length: 0))
        secondTV.setMarkedText(
            "pin",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let expectedSel = secondTV.selectedRange()
        #expect(secondTV.hasMarkedText() == true)
        #expect(win.firstResponder === secondTV)

        // Complete Hero while user is editing & composing in 2nd todo.
        #expect(drawerState.triggerTodayHeroCompleteForTesting?() == true)

        // Wait asynchronously until the tearing slip finishes falling AND promotion has deferred
        // (polling avoids timing flakiness under 38-suite parallel MainActor contention).
        // Measured: an empty 1s MainActor task can fire after 5.6s in the full parallel run, so 6s was too tight.
        let tearDeadline = Date().addingTimeInterval(30.0)
        while (!drawerState.todayAnimationCoordinator.activeTearingSlips.isEmpty
               || drawerState.todayAnimationCoordinator.deferredPromotionTodoID == nil)
              && Date() < tearDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Self.pump(0.08)

        // Paper slip finished tearing away cleanly, while 2nd todo's editor stayed untouched!
        #expect(drawerState.todayAnimationCoordinator.activeTearingSlips.isEmpty)
        #expect(secondTV.window === win, "Original editing textView must NOT be dismantled")
        #expect(win.firstResponder === secondTV, "Focus must stay on the actively edited row")
        #expect(secondTV.hasMarkedText() == true, "IME markedText must remain intact past tear end")
        #expect(secondTV.selectedRange() == expectedSel, "Selection must remain intact")
        #expect(secondTV.string == "testpin")

        // Now user commits IME & finishes editing -> 2nd todo smoothly promotes into Hero!
        secondTV.insertText("拼", replacementRange: NSRange(location: NSNotFound, length: 0))
        secondTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        Self.pump(0.15)

        #expect(drawerState.todayAnimationCoordinator.isHoldingHeroSlot == false, "Ending edit must release deferred hero slot and promote")
        let heroTV = try #require(Self.findAllTextViews(in: host).first(where: { $0.role == .hero }))
        #expect(heroTV.string == "test拼")
    }

    // MARK: - Bug F: Switching to existing-notes dir commits draft to old dir, aborts on failure, and clears input box

    @Test
    func bugF_switchingToExistingNotesDirCommitsDraftToOldDirAbortsOnFailureAndClearsInputBox() throws {
        let dirOld = try Self.makeTempDir("bugF-old")
        let dirExisting = try Self.makeTempDir("bugF-existing")
        defer {
            _ = chflags(dirOld.appendingPathComponent("goal.json").path, 0)
            try? FileManager.default.removeItem(at: dirOld)
            try? FileManager.default.removeItem(at: dirExisting)
        }
        let (defaultsNew, suiteNew) = Self.makeIsolatedDefaults("bugF-existing")
        defer { defaultsNew.removePersistentDomain(forName: suiteNew) }
        let noteExisting = NoteStore(defaults: defaultsNew, archiveURL: dirExisting.appendingPathComponent("notes.json"))
        noteExisting.updateText("existing dir note")
        noteExisting.flush(waitForDisk: true)
        let goalExisting = GoalStore(baseDirectoryURL: dirExisting)
        _ = goalExisting.appendTodo(text: "新目录已有待办")

        let (defaults, suite) = Self.makeIsolatedDefaults("bugF-old")
        defer { defaults.removePersistentDomain(forName: suite) }
        let noteStore = NoteStore(defaults: defaults, archiveURL: dirOld.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dirOld, defaults: defaults)
        _ = goalStore.appendTodo(text: "旧目录已有待办")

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

        controller.expand(animated: false, activate: false)
        controller.drawerPanel.allowsKeyActivation = true
        controller.drawerState.showGoalPage(store: noteStore, editor: editorState)
        Self.pump(0.15)

        let contentView = try #require(controller.drawerPanel.contentView)
        let addTV = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.makeFirstResponder(addTV))
        addTV.insertText("旧目录草稿", replacementRange: NSRange(location: NSNotFound, length: 0))
        Self.pump(0.05)

        // F1: If old goal.json is locked, switching to existing-notes dir MUST abort and stay in dirOld!
        #expect(chflags(goalStore.fileURL.path, UInt32(UF_IMMUTABLE)) == 0)
        var threwLocked = false
        do {
            _ = try noteStore.switchStorageDirectory(to: dirExisting)
        } catch is StorageDirectoryError {
            threwLocked = true
        }
        #expect(threwLocked, "Switching to existing-notes dir must abort when old goal.json cannot persist")
        #expect(noteStore.storageDirectoryURL == dirOld.standardizedFileURL)
        #expect(goalStore.baseDirectoryURL == dirOld.standardizedFileURL)

        // F2: Unlock old goal.json, type another draft in addRow, then switch to dirExisting ->
        // draft commits to dirOld, input box clears, and collapsing NEVER writes old draft into dirExisting!
        #expect(chflags(goalStore.fileURL.path, 0) == 0)
        let addTVUnlocked = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.makeFirstResponder(addTVUnlocked))
        addTVUnlocked.insertText("提交到旧目录", replacementRange: NSRange(location: NSNotFound, length: 0))
        Self.pump(0.05)

        _ = try noteStore.switchStorageDirectory(to: dirExisting)
        Self.pump(0.12)

        let oldDisk = GoalStore(baseDirectoryURL: dirOld)
        #expect(oldDisk.undoneTodos.map(\.text).contains("旧目录草稿"))
        #expect(oldDisk.undoneTodos.map(\.text).contains("提交到旧目录"))

        let addTVAfterSwitch = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(addTVAfterSwitch.string.isEmpty, "Input box must be cleared after switching directories")

        controller.collapse(animated: false)
        let newDisk = GoalStore(baseDirectoryURL: dirExisting)
        #expect(newDisk.undoneTodos.map(\.text) == ["新目录已有待办"], "Old draft must NEVER leak into new directory")
    }

    // MARK: - Bug G: Aborted directory switch restores focus and caret to original row

    @Test
    func bugG_abortedDirectorySwitchRestoresFocusAndCaretToOriginalRow() throws {
        let dirOld = try Self.makeTempDir("bugG-old")
        let dirEmpty = try Self.makeTempDir("bugG-empty")
        defer {
            _ = chflags(dirOld.appendingPathComponent("goal.json").path, 0)
            try? FileManager.default.removeItem(at: dirOld)
            try? FileManager.default.removeItem(at: dirEmpty)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults("bugG")
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dirOld.appendingPathComponent("notes.json"))
        let settingsStore = AppSettingsStore(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: dirOld, defaults: defaults)
        _ = goalStore.appendTodo(text: "第一条")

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

        controller.expand(animated: false, activate: false)
        controller.drawerPanel.allowsKeyActivation = true
        controller.drawerState.showGoalPage(store: noteStore, editor: editorState)
        Self.pump(0.12)

        let contentView = try #require(controller.drawerPanel.contentView)
        let addTV = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.makeFirstResponder(addTV))
        addTV.insertText("pending", replacementRange: NSRange(location: NSNotFound, length: 0))

        // Lock old goal.json so switch fails and aborts.
        #expect(chflags(goalStore.fileURL.path, UInt32(UF_IMMUTABLE)) == 0)
        do {
            _ = try noteStore.switchStorageDirectory(to: dirEmpty)
            Issue.record("Expected switchStorageDirectory to throw when goal.json is locked")
        } catch is StorageDirectoryError {
            // Expected abort
        }
        Self.pump(0.12)

        let addTVAfterAbort = try #require(Self.findAllTextViews(in: contentView).first(where: { $0.role == .addRow }))
        #expect(controller.drawerPanel.firstResponder === addTVAfterAbort, "Focus must return to addRow after aborted switch")
        #expect(addTVAfterAbort.isCaretHidden == false, "Caret must remain visible after aborted switch when user was typing")

        // Also test direct standalone prepareMigration abort (matching ui2 probe).
        let standaloneState = DrawerState()
        standaloneState.isShowingGoalPage = true
        standaloneState.requestGoalDefaultFocus()
        let (win, host) = Self.makeHostWindow(
            goalStore: goalStore,
            drawerState: standaloneState,
            settingsStore: settingsStore
        )
        defer { win.orderOut(nil) }
        let standaloneAdd = try #require(Self.findAllTextViews(in: host).first(where: { $0.role == .addRow }))
        standaloneAdd.insertText("more", replacementRange: NSRange(location: NSNotFound, length: 0))
        standaloneState.commitPendingTodayEditsIfNeeded()
        do {
            try goalStore.prepareMigration(to: dirEmpty)
        } catch {}
        Self.pump(0.12)
        #expect(win.firstResponder === standaloneAdd, "Standalone aborted prepareMigration must restore focus to addRow")
    }

    // MARK: - Persistence Rule Matrix: Local (5) x Disk (8) x Restart (2) = 80 Cases

    private enum LocalAction: CaseIterable {
        case unchanged, editText, complete, delete, add
    }

    private enum DiskAction: CaseIterable {
        case unchanged, editText, complete, delete, add, empty0Byte, corruptJSON, unreadable
    }

    @Test
    func persistenceRuleMatrixCoversLocalByDiskByRestartWithoutLossDuplicateOrResurrection() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = Self.makeDate(2026, 4, 13, 10, 0)
        var executedCells = 0

        for localAction in LocalAction.allCases {
            for diskAction in DiskAction.allCases {
                for isRestart in [false, true] {
                    executedCells += 1
                    let dir = try Self.makeTempDir("matrix-\(executedCells)")
                    let goalURL = dir.appendingPathComponent("goal.json")
                    let (defaults, suite) = Self.makeIsolatedDefaults("matrix-\(executedCells)")
                    defer {
                        _ = chflags(goalURL.path, 0)
                        _ = chmod(goalURL.path, 0o644)
                        defaults.removePersistentDomain(forName: suite)
                        try? FileManager.default.removeItem(at: dir)
                    }

                    // Establish common baseline: [A(undone), B(undone)] on day1.
                    let seedStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 }, defaults: defaults)
                    _ = seedStore.handlePanelOpening(now: day1)
                    let itemA = try #require(seedStore.appendTodo(text: "A"))
                    let itemB = try #require(seedStore.appendTodo(text: "B"))
                    _ = seedStore.flush()

                    let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 }, defaults: defaults)

                    // For local mutations, lock file first so local edit stays pending (unsaved) while we simulate external disk change!
                    if localAction != .unchanged {
                        #expect(chflags(goalURL.path, UInt32(UF_IMMUTABLE)) == 0)
                    }
                    switch localAction {
                    case .unchanged:
                        break
                    case .editText:
                        store.updateTodoText("A-local", for: itemA.id, persistImmediately: true)
                    case .complete:
                        _ = store.completeTodo(id: itemA.id)
                    case .delete:
                        _ = store.removeTodo(id: itemA.id)
                    case .add:
                        _ = store.appendTodo(text: "LocalNew")
                    }
                    if isRestart && localAction != .unchanged {
                        _ = store.flush() // writes recovery envelope (base + local) to defaults
                    }
                    if localAction != .unchanged {
                        #expect(chflags(goalURL.path, 0) == 0)
                    }

                    // Apply external disk action.
                    func mutateDisk(_ transform: (inout PersistedGoalState) -> Void) throws {
                        var state = try #require(try GoalStore.checkedArchive(in: dir))
                        transform(&state)
                        let enc = JSONEncoder()
                        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                        try enc.encode(state).write(to: goalURL, options: .atomic)
                    }

                    switch diskAction {
                    case .unchanged:
                        break
                    case .editText:
                        try mutateDisk { s in
                            if let idx = s.todos.firstIndex(where: { $0.id == itemA.id }) {
                                s.todos[idx].text = "A-disk"
                            }
                        }
                    case .complete:
                        try mutateDisk { s in
                            if let idx = s.todos.firstIndex(where: { $0.id == itemA.id }) {
                                s.todos[idx].isDone = true
                                s.todos[idx].completedDay = "2026-04-13"
                            }
                        }
                    case .delete:
                        try mutateDisk { s in
                            s.todos.removeAll { $0.id == itemA.id }
                        }
                    case .add:
                        try mutateDisk { s in
                            s.todos.append(GoalTodoItem(text: "DiskNew", isDone: false))
                        }
                    case .empty0Byte:
                        try Data().write(to: goalURL, options: .atomic)
                    case .corruptJSON:
                        try Data("{not-json".utf8).write(to: goalURL, options: .atomic)
                    case .unreadable:
                        #expect(chmod(goalURL.path, 0o000) == 0)
                    }

                    // Execute either restart or in-process reconcile/persist.
                    let activeStore: GoalStore
                    if isRestart {
                        activeStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 }, defaults: defaults)
                    } else {
                        activeStore = store
                        if localAction == .unchanged {
                            _ = activeStore.handlePanelOpening(now: day1)
                        } else {
                            _ = activeStore.persistNow()
                        }
                    }

                    let todos = activeStore.todos
                    let texts = todos.map(\.text)
                    let ids = todos.map(\.id)
                    let ctxText = "local=\(localAction) disk=\(diskAction) restart=\(isRestart) todos=\(todos.map { "\($0.text):\($0.isDone)" })"
                    let ctx = Comment(rawValue: ctxText)

                    // Universal invariant 1: no duplicate UUIDs ever.
                    #expect(Set(ids).count == ids.count, "Duplicate UUID in \(ctxText)")

                    // Universal invariant 2: unreadable disk keeps store write-blocked and never destroys local edits.
                    if diskAction == .unreadable {
                        #expect(activeStore.isWriteBlockedDueToLoadError == true, "Unreadable must block writes: \(ctxText)")
                        if localAction == .add {
                            #expect(texts.contains("LocalNew"), "Local addition must remain in memory: \(ctxText)")
                        } else if localAction == .editText {
                            #expect(texts.contains("A-local"), "Local edit must remain in memory: \(ctxText)")
                        }
                        continue
                    }

                    // Empty / corrupt disk:
                    if diskAction == .empty0Byte || diskAction == .corruptJSON {
                        if localAction == .unchanged {
                            if isRestart {
                                #expect(todos.isEmpty, "Empty/corrupt on clean restart starts empty: \(ctxText)")
                            }
                        } else {
                            // Local had unsaved edits against base [A, B]: corrupt backup created, local preserved!
                            #expect(texts.contains("B"), "Untouched item B must not be lost: \(ctxText)")
                            switch localAction {
                            case .editText: #expect(texts.contains("A-local"), ctx)
                            case .complete: #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true, ctx)
                            case .delete: #expect(!todos.contains(where: { $0.id == itemA.id }), ctx)
                            case .add: #expect(texts.contains("LocalNew"), ctx)
                            case .unchanged: break
                            }
                        }
                        continue
                    }

                    // Both disk and local are valid states -> exact 3-way merge assertions!
                    #expect(todos.contains(where: { $0.id == itemB.id }), "Untouched item B must always survive: \(ctxText)")

                    switch (localAction, diskAction) {
                    case (.unchanged, .unchanged):
                        #expect(texts == ["A", "B"], ctx)
                    case (.unchanged, .editText):
                        #expect(texts == ["A-disk", "B"], ctx)
                    case (.unchanged, .complete):
                        #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true, ctx)
                    case (.unchanged, .delete):
                        #expect(texts == ["B"], "Disk-only delete must NOT resurrect: \(ctx)")
                    case (.unchanged, .add):
                        #expect(texts == ["A", "B", "DiskNew"], ctx)

                    case (.editText, .unchanged):
                        #expect(texts == ["A-local", "B"], ctx)
                    case (.editText, .editText):
                        // Both edited A's text -> keep BOTH copies!
                        #expect(texts.contains("A-disk") && texts.contains("A-local"), "Both-edited text must keep both copies: \(ctx)")
                    case (.editText, .complete):
                        let a = try #require(todos.first(where: { $0.id == itemA.id }))
                        #expect(a.text == "A-local" && a.isDone == true, "Combine local text edit + disk completion: \(ctx)")
                    case (.editText, .delete):
                        // Delete vs edit -> keep the edited version!
                        #expect(texts.contains("A-local"), "Edit vs delete must keep edited item: \(ctx)")
                    case (.editText, .add):
                        #expect(texts.contains("A-local") && texts.contains("DiskNew"), ctx)

                    case (.complete, .unchanged):
                        #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true, ctx)
                    case (.complete, .editText):
                        let a = try #require(todos.first(where: { $0.id == itemA.id }))
                        #expect(a.text == "A-disk" && a.isDone == true, "Combine disk text edit + local completion: \(ctx)")
                    case (.complete, .complete):
                        #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true, ctx)
                    case (.complete, .delete):
                        // Disk deleted A, local did not edit A's text -> deletion wins (no resurrection).
                        #expect(!todos.contains(where: { $0.id == itemA.id }), ctx)
                    case (.complete, .add):
                        #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true && texts.contains("DiskNew"), ctx)

                    case (.delete, .unchanged):
                        #expect(!todos.contains(where: { $0.id == itemA.id }), "Local delete must NOT resurrect: \(ctx)")
                    case (.delete, .editText):
                        // Local deleted A, disk edited A's text -> keep edited version!
                        #expect(texts.contains("A-disk"), "Delete vs disk edit must keep edited item: \(ctx)")
                    case (.delete, .complete):
                        #expect(!todos.contains(where: { $0.id == itemA.id }), ctx)
                    case (.delete, .delete):
                        #expect(!todos.contains(where: { $0.id == itemA.id }), ctx)
                    case (.delete, .add):
                        #expect(!todos.contains(where: { $0.id == itemA.id }) && texts.contains("DiskNew"), ctx)

                    case (.add, .unchanged):
                        #expect(texts == ["A", "B", "LocalNew"], ctx)
                    case (.add, .editText):
                        #expect(texts.contains("A-disk") && texts.contains("LocalNew"), ctx)
                    case (.add, .complete):
                        #expect(todos.first(where: { $0.id == itemA.id })?.isDone == true && texts.contains("LocalNew"), ctx)
                    case (.add, .delete):
                        #expect(!todos.contains(where: { $0.id == itemA.id }) && texts.contains("LocalNew"), ctx)
                    case (.add, .add):
                        #expect(texts.contains("DiskNew") && texts.contains("LocalNew"), ctx)

                    default:
                        break
                    }
                }
            }
        }
        #expect(executedCells == 80)
    }
}

extension TodayPageRound4RecheckTests {
    @Test
    func finalConflictKeepsEditorIDAcrossRepeatedSaves() throws {
        let dir = try Self.makeTempDir("conflict")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GoalStore(baseDirectoryURL: dir)
        let item = try #require(store.appendTodo(text: "base"))
        var disk = try #require(try GoalStore.checkedArchive(in: dir))
        disk.todos[0].text = "external"
        try JSONEncoder().encode(disk).write(to: store.fileURL, options: .atomic)
        store.updateTodoText("local", for: item.id, persistImmediately: true)
        let external = try #require(store.todos.first { $0.text == "external" })
        #expect(external.id != item.id)
        for text in ["local2", "local3"] {
            store.updateTodoText(text, for: item.id, persistImmediately: true)
            let saved = GoalStore(baseDirectoryURL: dir).todos
            #expect(saved.count == 2)
            #expect(saved.contains(external))
            #expect(saved.first { $0.id == item.id }?.text == text)
        }
    }

    @Test
    func finalMissingFilePreservesRecoveryAndMigrationButRespectsExplicitDeletion() throws {
        let dir = try Self.makeTempDir("missing")
        let stage = try Self.makeTempDir("stage")
        let (defaults, suite) = Self.makeIsolatedDefaults("missing")
        let file = dir.appendingPathComponent("goal.json")
        defer {
            _ = chflags(file.path, 0)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: stage)
        }
        let store = GoalStore(baseDirectoryURL: dir, defaults: defaults)
        _ = store.appendTodo(text: "unchanged")
        let item = try #require(store.appendTodo(text: "done"))
        try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        _ = store.completeTodo(id: item.id)
        _ = store.appendTodo(text: "new")
        try #require(chflags(file.path, 0) == 0)
        try FileManager.default.removeItem(at: file)
        let recovered = GoalStore(baseDirectoryURL: dir, defaults: defaults)
        #expect(recovered.todos == store.todos)
        #expect(try GoalStore.checkedArchive(in: dir)?.todos == store.todos)
        try FileManager.default.removeItem(at: file)
        #expect(recovered.flush())
        #expect(try GoalStore.checkedArchive(in: dir)?.todos == store.todos)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        try recovered.prepareMigration(to: stage)
        #expect(try GoalStore.checkedArchive(in: dir)?.todos == store.todos)
        #expect(try GoalStore.checkedArchive(in: stage)?.todos == store.todos)
        for todo in recovered.todos { recovered.removeTodo(id: todo.id) }
        #expect(GoalStore(baseDirectoryURL: dir, defaults: defaults).todos.isEmpty)
    }

    @Test
    func finalReducedMotionDefersPromotionDuringComposition() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults("reduced")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = GoalStore.ephemeral()
        let hero = try #require(store.appendTodo(text: "first"))
        let second = try #require(store.appendTodo(text: "test"))
        let drawer = DrawerState()
        drawer.isShowingGoalPage = true
        let (window, host) = Self.makeHostWindow(
            goalStore: store, drawerState: drawer, settingsStore: AppSettingsStore(defaults: defaults)
        )
        defer { window.orderOut(nil) }
        let tv = try #require(Self.findAllTextViews(in: host).first { $0.string == second.text })
        try #require(window.makeFirstResponder(tv))
        tv.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
                         replacementRange: NSRange(location: 4, length: 0))
        let animation = drawer.todayAnimationCoordinator
        let snapshot = TodayHeroTearSnapshot(
            originInRoot: .zero, contentWidth: 100, contentHeight: 60, underlineWidth: 70,
            ringSize: 18, ringTopOffset: 4, gap: 10, font: .systemFont(ofSize: 30), lineHeight: 36
        )
        animation.completeHero(item: hero, in: store, reduceMotion: true, snapshot: snapshot)
        Self.pump(0.3)
        #expect(animation.deferredPromotionTodoID == second.id)
        #expect(window.firstResponder === tv)
        try #require(tv.window === window && tv.hasMarkedText())
        tv.insertText("拼", replacementRange: tv.markedRange())
        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        Self.pump()
        #expect(!animation.isHoldingHeroSlot)
        #expect(animation.activeHeroPromotion == nil)
        #expect(Self.findAllTextViews(in: host).first { $0.role == .hero }?.string == "test拼")
    }

    @Test
    func finalReenteredLegacyGoalSurvivesRollback() throws {
        let dir = try Self.makeTempDir("rollback")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("goal.json")
        try Data(#"{"goal":"pay","todos":[]}"#.utf8).write(to: file)
        let store = GoalStore(baseDirectoryURL: dir)
        let item = try #require(store.heroTodo)
        store.updateTodoText("book", for: item.id, persistImmediately: true)
        var disk = try #require(try GoalStore.checkedArchive(in: dir))
        disk.goal = "pay"
        try JSONEncoder().encode(disk).write(to: file, options: .atomic)
        let upgraded = GoalStore(baseDirectoryURL: dir)
        #expect(upgraded.todos.map(\.text) == ["pay", "book"])
        #expect(Set(upgraded.todos.map(\.id)).count == 2)
        #expect(GoalStore(baseDirectoryURL: dir).todos == upgraded.todos)
    }
}
