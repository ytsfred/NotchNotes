import AppKit
import Foundation
import Testing
@testable import NotchNotes

private final class TodayDataLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct TodayPageDataTests {
    private func makeTempDir(_ prefix: String = "TodayData") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCalendarAndDate(year: Int, month: Int, day: Int, hour: Int = 9, minute: Int = 0) -> (Calendar, Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        return (cal, date)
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

    // MARK: - Requirement 8: Legacy goal.json migration (once, never duplicate, never lose, format compatible)

    @Test func legacyGoalTextMigratesToFirstTodoOnceAndPersistsCompatibleFormat() throws {
        let dir = try makeTempDir("LegacyMigrate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (cal, day1) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        let legacyState = PersistedGoalState(
            version: 1,
            goal: "  一年内开通 X 创作者收益  ",
            todos: [
                GoalTodoItem(text: "写完长文草稿", isDone: false),
                GoalTodoItem(text: "已经做完的旧事", isDone: true),
                GoalTodoItem(text: "   ", isDone: false)
            ],
            lastOpenedDay: "2026-12-24",
            lastCleanupDay: "2026-12-24",
            updatedAt: day1
        )
        let archiveURL = dir.appendingPathComponent("goal.json")
        try JSONEncoder().encode(legacyState).write(to: archiveURL, options: .atomic)

        // First read migrates legacy goal to index 0 (hero), strips blank rows, and clears goal on disk.
        let store1 = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        #expect(store1.heroTodo?.text == "一年内开通 X 创作者收益")
        #expect(store1.undoneTodos.map(\.text) == ["一年内开通 X 创作者收益", "写完长文草稿"])
        #expect(store1.doneTodos.map(\.text) == ["已经做完的旧事"])

        // Disk JSON stays format-compatible (version 1, goal == "", todos intact).
        let rawDisk = try Data(contentsOf: archiveURL)
        let decodedDisk = try JSONDecoder().decode(PersistedGoalState.self, from: rawDisk)
        #expect(decodedDisk.version == 1)
        #expect(decodedDisk.goal == "")
        #expect(decodedDisk.todos.map(\.text) == ["一年内开通 X 创作者收益", "写完长文草稿", "已经做完的旧事"])
        #expect(decodedDisk.lastOpenedDay == "2026-12-24")

        // Second read never duplicates the migrated todo.
        let store2 = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        #expect(store2.undoneTodos.map(\.text) == ["一年内开通 X 创作者收益", "写完长文草稿"])
        #expect(store2.doneTodos.map(\.text) == ["已经做完的旧事"])

        // Even after completing the migrated item and reloading, it never re-appears.
        let migratedID = try #require(store2.heroTodo?.id)
        store2.completeTodo(id: migratedID)
        let store3 = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        #expect(store3.undoneTodos.map(\.text) == ["写完长文草稿"])
        #expect(store3.doneTodos.count == 2)
    }

    @Test func legacyGoalMigratesWhenOfflineDirectoryReconnects() throws {
        let root = try makeTempDir("LegacyReconnect")
        defer { try? FileManager.default.removeItem(at: root) }
        let driveDir = root.appendingPathComponent("Drive", isDirectory: true)

        let (cal, day1) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        let store = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
        #expect(!FileManager.default.fileExists(atPath: driveDir.path))

        try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)
        let legacyState = PersistedGoalState(
            version: 1,
            goal: "外接盘旧目标",
            todos: [GoalTodoItem(text: "外接盘旧待办", isDone: false)],
            lastOpenedDay: "2026-12-23",
            updatedAt: day1
        )
        try JSONEncoder().encode(legacyState).write(to: driveDir.appendingPathComponent("goal.json"), options: .atomic)

        let outcome = store.handlePanelOpening(now: day1)
        #expect(outcome.shouldRouteToTodayPage == true)
        #expect(store.heroTodo?.text == "外接盘旧目标")
        #expect(store.undoneTodos.map(\.text) == ["外接盘旧目标", "外接盘旧待办"])

        let reloaded = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
        #expect(reloaded.undoneTodos.map(\.text) == ["外接盘旧目标", "外接盘旧待办"])
    }

    // MARK: - Hero selection, complete, restore

    @Test func heroIsFirstUndoneTodoAndCompletingOrRestoringUpdatesImmediately() throws {
        let dir = try makeTempDir("HeroAndRestore")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (cal, day1) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 10)
        let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })

        let t1 = try #require(store.appendTodo(text: "改完首页原型"))
        let t2 = try #require(store.appendTodo(text: "给长文想三个标题"))
        let t3 = try #require(store.appendTodo(text: "预约女儿的体检"))

        // Empty text is rejected.
        #expect(store.appendTodo(text: "   \n ") == nil)

        #expect(store.heroTodo?.id == t1.id)
        #expect(store.secondaryUndoneTodos.map(\.id) == [t2.id, t3.id])
        #expect(store.doneTodos.isEmpty)

        // Complete hero -> persists immediately, next undone becomes hero.
        store.completeTodo(id: t1.id)
        #expect(store.heroTodo?.id == t2.id)
        #expect(store.secondaryUndoneTodos.map(\.id) == [t3.id])
        #expect(store.doneTodos.map(\.id) == [t1.id])

        let diskAfterComplete = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        #expect(diskAfterComplete.heroTodo?.id == t2.id)
        #expect(diskAfterComplete.doneTodos.map(\.id) == [t1.id])

        // Restore completed item -> returns to end of undone list and persists immediately.
        store.restoreTodo(id: t1.id)
        #expect(store.doneTodos.isEmpty)
        #expect(store.undoneTodos.map(\.id) == [t2.id, t3.id, t1.id])
        #expect(store.heroTodo?.id == t2.id)

        // Complete all items -> hero is nil, doneTodos has all 3.
        store.completeTodo(id: t2.id)
        store.completeTodo(id: t3.id)
        store.completeTodo(id: t1.id)
        #expect(store.heroTodo == nil)
        #expect(store.hasUndoneTodos == false)
        #expect(store.doneTodos.count == 3)

        // Restore one when all done -> becomes hero immediately!
        store.restoreTodo(id: t3.id)
        #expect(store.heroTodo?.id == t3.id)
        #expect(store.doneTodos.count == 2)
    }

    // MARK: - Requirement 5: Don't force empty page; daily first-open routing

    @Test func firstOpenTodayRoutesOnlyWhenUndoneTodosExistAndRemembersLastPageSameDay() throws {
        let dir = try makeTempDir("DailyRouting")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.DailyRouting.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (cal, day1Morning) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        var now = day1Morning

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        noteStore.updateText("# 上次笔记")
        let settings = AppSettingsStore(defaults: defaults, launchAtLoginController: TodayDataLaunchAtLoginStub())
        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { now })

        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [makeDisplay()] },
            fullScreenChecker: { _ in false },
            calendar: cal,
            nowProvider: { now },
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        // Day 1 first open with NO todos -> goes directly to note, does not force Today page.
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == false)
        controller.collapse(animated: false)

        // User switches to Today page, adds two todos, completes one, then switches back to note and closes.
        controller.expand(animated: false)
        controller.drawerState.showGoalPage(store: noteStore, editor: EditorInteractionState())
        let a = try #require(goalStore.appendTodo(text: "今天已完成"))
        _ = try #require(goalStore.appendTodo(text: "明天还要做"))
        goalStore.completeTodo(id: a.id)
        controller.drawerState.selectNote(noteStore.activeTabID, store: noteStore, editor: EditorInteractionState())
        controller.collapse(animated: false)

        // Day 1 reopen -> stays on last page (note).
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 15))!
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == false)
        controller.collapse(animated: false)

        // Day 2 first open -> clears yesterday's done item, still has 1 undone item -> stops on Today page!
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == true)
        #expect(goalStore.undoneTodos.map(\.text) == ["明天还要做"])
        #expect(goalStore.doneTodos.isEmpty)

        // User completes the last undone item, stays on Today page, closes panel.
        let lastID = try #require(goalStore.heroTodo?.id)
        goalStore.completeTodo(id: lastID)
        controller.collapse(animated: false)

        // Day 2 reopen -> remembers Today page (user left on Today page).
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14))!
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == true)
        controller.collapse(animated: false)

        // Day 3 first open -> yesterday's done item is cleared -> 0 undone todos -> goes directly back to last note!
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 9))!
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == false)
        #expect(goalStore.undoneTodos.isEmpty)
        #expect(goalStore.doneTodos.isEmpty)
    }

    @Test func firstOpenTodayWithOnlyDoneTodosRoutesDirectlyToNote() throws {
        let dir = try makeTempDir("OnlyDoneRouting")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (cal, day1) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        let item = try #require(store.appendTodo(text: "做完的"))
        store.completeTodo(id: item.id)

        let outcome = store.handlePanelOpening(now: day1)
        #expect(outcome.isFirstOpenToday == true)
        #expect(outcome.shouldRouteToTodayPage == false)
    }
}
