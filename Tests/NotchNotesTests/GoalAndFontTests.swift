import AppKit
import Foundation
import MarkdownEngine
import NotchNotesCore
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class GoalTestSleepGuardStub: SystemSleepGuardControlling {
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

private final class GoalTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
struct GoalStorePersistenceAndRolloverTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCalendarAndDate(year: Int, month: Int, day: Int, hour: Int = 9, minute: Int = 0) -> (Calendar, Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        return (cal, date)
    }

    @Test func persistsGoalAndTodosSeparatelyFromNotes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "NotchNotesTests.GoalSeparate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        noteStore.updateText("# 原有笔记\n内容不变")
        noteStore.flush()

        let (cal, day1) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        goalStore.updateGoal("一年内开通 X 创作者收益")
        let firstID = try #require(goalStore.todos.first?.id)
        goalStore.updateTodoText("写完第三段草稿", for: firstID)
        let second = goalStore.insertTodo(after: firstID)
        goalStore.updateTodoText("配封面图", for: second.id)
        goalStore.toggleTodoDone(for: firstID)
        goalStore.flush()

        // notes.json stays untouched
        let notesData = try Data(contentsOf: dir.appendingPathComponent("notes.json"))
        let notesString = String(decoding: notesData, as: UTF8.self)
        #expect(!notesString.contains("一年内开通 X 创作者收益"))
        #expect(!notesString.contains("写完第三段草稿"))
        #expect(noteStore.tabs.count == 1)
        #expect(noteStore.text == "# 原有笔记\n内容不变")

        // goal.json reloads identically
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("goal.json").path))
        let reloaded = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        #expect(reloaded.goal == "一年内开通 X 创作者收益")
        #expect(reloaded.todos.count == 2)
        #expect(reloaded.todos[0].text == "写完第三段草稿")
        #expect(reloaded.todos[0].isDone == true)
        #expect(reloaded.todos[1].text == "配封面图")
        #expect(reloaded.todos[1].isDone == false)
    }

    @Test func corruptedArchiveIsBackedUpAndNeverSilentlyLost() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptBytes = Data("{ not valid json !!! 重要数据".utf8)
        let archiveURL = dir.appendingPathComponent("goal.json")
        try corruptBytes.write(to: archiveURL)

        let store = GoalStore(baseDirectoryURL: dir)
        #expect(store.lastLoadWarningMessage != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backups = files.filter { $0.hasPrefix("goal.corrupt-") }
        #expect(backups.count == 1)
        let backupData = try Data(contentsOf: dir.appendingPathComponent(backups[0]))
        #expect(backupData == corruptBytes)
    }

    @Test func writeFailurePreservesInMemoryDataWithoutLosingState() throws {
        let dir = try makeTempDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = GoalStore(baseDirectoryURL: dir)
        store.updateGoal("重要目标")
        #expect(store.lastSaveErrorMessage == nil)

        // Make directory read-only so atomic temp file creation fails
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let second = store.insertTodo(after: store.todos.first?.id)
        store.updateTodoText("不能丢的待办", for: second.id)
        let saved = store.persistNow()
        #expect(saved == false)
        #expect(store.lastSaveErrorMessage != nil)
        // In-memory data must remain intact
        #expect(store.goal == "重要目标")
        #expect(store.todos.contains(where: { $0.text == "不能丢的待办" }))
    }

    @Test func crossDayCleanupRemovesDoneKeepsUndoneInPlaceAndAppendsBlankRow() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (cal, day1Morning) = makeCalendarAndDate(year: 2026, month: 12, day: 24, hour: 9)
        var currentNow = day1Morning
        let store = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { currentNow })

        // Day 1 first open (empty goal -> no animation)
        let open1 = store.handlePanelOpening(now: currentNow, reduceMotion: false)
        #expect(open1.isFirstOpenToday == true)
        #expect(open1.shouldAnimateGoal == false)
        #expect(open1.didCleanupCompletedTodos == false)

        store.updateGoal("一年内开通 X 创作者收益")
        let row0 = try #require(store.todos.first?.id)
        store.updateTodoText("任务A-已完成", for: row0)
        let row1 = store.insertTodo(after: row0)
        store.updateTodoText("任务B-未完成", for: row1.id)
        let row2 = store.insertTodo(after: row1.id)
        store.updateTodoText("任务C-已完成", for: row2.id)
        let row3 = store.insertTodo(after: row2.id)
        store.updateTodoText("任务D-未完成", for: row3.id)

        store.toggleTodoDone(for: row0)
        store.toggleTodoDone(for: row2.id)

        // Check order didn't auto-move on toggle
        #expect(store.todos.map(\.text) == ["任务A-已完成", "任务B-未完成", "任务C-已完成", "任务D-未完成"])

        // Same day reopen -> no cleanup, not first open today, no replay
        currentNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 23, minute: 55))!
        let sameDayOpen = store.handlePanelOpening(now: currentNow, reduceMotion: false)
        #expect(sameDayOpen.isFirstOpenToday == false)
        #expect(sameDayOpen.didCleanupCompletedTodos == false)
        #expect(sameDayOpen.shouldAnimateGoal == false)
        #expect(store.todos.count == 4)

        // Midnight passes while app stays open: nothing cleared until handlePanelOpening is called!
        currentNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 0, minute: 5))!
        #expect(store.todos.count == 4)

        // Next day first open -> cleans done items, keeps undone in original order, appends blank row
        let day2Open = store.handlePanelOpening(now: currentNow, reduceMotion: false)
        #expect(day2Open.isFirstOpenToday == true)
        #expect(day2Open.didCleanupCompletedTodos == true)
        #expect(day2Open.shouldAnimateGoal == true)
        #expect(store.todos.map(\.text) == ["任务B-未完成", "任务D-未完成", ""])
        #expect(store.todos.allSatisfy { !$0.isDone })

        // Reopen on Day 2 -> no replay, no extra blank row
        currentNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 0))!
        let day2SecondOpen = store.handlePanelOpening(now: currentNow, reduceMotion: false)
        #expect(day2SecondOpen.isFirstOpenToday == false)
        #expect(day2SecondOpen.shouldAnimateGoal == false)
        #expect(store.todos.map(\.text) == ["任务B-未完成", "任务D-未完成", ""])

        // Day 3 with reduceMotion == true -> shouldAnimateGoal is false
        currentNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 8, minute: 0))!
        let day3Reduced = store.handlePanelOpening(now: currentNow, reduceMotion: true)
        #expect(day3Reduced.isFirstOpenToday == true)
        #expect(day3Reduced.shouldAnimateGoal == false)
    }

    @Test func emptyTodoCannotBeChecked() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoalStore(baseDirectoryURL: dir)
        store.updateGoal("测试目标")
        let emptyID = try #require(store.todos.first?.id)
        store.toggleTodoDone(for: emptyID)
        #expect(store.todos[0].isDone == false)
    }
}

@MainActor
struct EditorFontResolverAndPaperTests {
    @Test func defaultsToHandwrittenAndFallsBackToSystemWhenUnavailable() {
        let resolvedMissing = EditorFontResolver.resolve(style: .handwritten) { _, _ in nil }
        #expect(resolvedMissing.isHandwrittenActive == false)
        #expect(resolvedMissing.fontSize == NoteMetrics.body)
        #expect(resolvedMissing.fontName == NSFont.systemFont(ofSize: NoteMetrics.body).fontName)

        let goalFallback = EditorFontResolver.resolveGoalTitleNSFont { _, _ in nil }
        #expect(goalFallback.pointSize == EditorFontResolver.goalTitleSize)

        let resolvedSystem = EditorFontResolver.resolve(style: .system)
        #expect(resolvedSystem.isHandwrittenActive == false)
        #expect(resolvedSystem.fontSize == NoteMetrics.body)

        if NSFont(name: "HannotateSC-W5", size: 15) != nil {
            let resolvedHandwritten = EditorFontResolver.resolve(style: .handwritten)
            #expect(resolvedHandwritten.isHandwrittenActive == true)
            #expect(resolvedHandwritten.fontName == "HannotateSC-W5")
            #expect(resolvedHandwritten.fontSize == NoteMetrics.body + 1.0)
        }
    }

    @Test func printPaperRenderingIsUnaffectedByEditorFontStyle() throws {
        let suite = "NotchNotesTests.PaperFont.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        let fixedDate = Date(timeIntervalSince1970: 1_766_563_200)
        let sample = "# 测试标题\n正文 **加粗** *斜体* `code`\n- [ ] 待办项\n- [x] 已完成"

        for style in PaperStyle.allCases {
            settings.editorFontStyle = .system
            let snapSystem = PaperSnapshot(markdown: sample, createdAt: fixedDate, style: style)
            let exportSystem = try #require(PrintPaperExporter.renderExport(snapshot: snapSystem))

            settings.editorFontStyle = .handwritten
            let snapHandwritten = PaperSnapshot(markdown: sample, createdAt: fixedDate, style: style)
            let exportHandwritten = try #require(PrintPaperExporter.renderExport(snapshot: snapHandwritten))

            #expect(exportSystem.pngData == exportHandwritten.pngData)
            #expect(style.usesMonospaceBody == (style == .receipt))
        }
    }

    @Test func cliListGetDeleteUnaffectedByGoalStoreData() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalCLITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "NotchNotesTests.GoalCLI.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = [
            NoteStorage.dataDirEnvKey: dir.path,
            NoteStorage.defaultsSuiteEnvKey: suite,
            IPCSocketSecurity.socketPathEnvKey: dir.appendingPathComponent("missing.sock").path,
            NotchNotesCLIRunner.noAutoLaunchEnvKey: "1"
        ]

        // Seed two notes + a populated goal.json in the same data directory
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 第一篇笔记\n内容一")
        let note2 = store.addTab(text: "# 第二篇笔记\n内容二", select: false)
        store.flush()

        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("不该出现在 CLI 笔记列表的目标")
        goalStore.appendTodo(text: "目标页待办")
        goalStore.flush()

        let listResult = NotchNotesCLIRunner.run(arguments: ["list", "--json"], environment: env)
        #expect(listResult.exitCode == 0)
        let notes = try #require(try JSONSerialization.jsonObject(with: Data(listResult.stdout.utf8)) as? [[String: Any]])
        #expect(notes.count == 2)
        #expect(notes[0]["index"] as? Int == 1)
        #expect(notes[0]["title"] as? String == "第一篇笔记")
        #expect(notes[1]["index"] as? Int == 2)
        #expect(notes[1]["title"] as? String == "第二篇笔记")

        let getResult = NotchNotesCLIRunner.run(arguments: ["get", "1", "--json"], environment: env)
        #expect(getResult.exitCode == 0)
        #expect(getResult.stdout.contains("第一篇笔记"))
        #expect(!getResult.stdout.contains("不该出现在 CLI 笔记列表的目标"))

        let deleteResult = NotchNotesCLIRunner.run(arguments: ["delete", note2.id.uuidString, "--json"], environment: env)
        #expect(deleteResult.exitCode == 0)
        let listAfter = NotchNotesCLIRunner.run(arguments: ["list", "--json"], environment: env)
        #expect(listAfter.exitCode == 0)
        #expect(listAfter.stdout.contains("第一篇笔记"))
        #expect(!listAfter.stdout.contains("第二篇笔记"))
        // Goal file must remain untouched by CLI delete
        let reloadedGoal = GoalStore(baseDirectoryURL: dir)
        #expect(reloadedGoal.goal == "不该出现在 CLI 笔记列表的目标")
    }

    @Test func markdownEditorAppliesHandwrittenHeadingBoldObliqueItalicAndKeepsMonospaceCode() throws {
        guard NSFont(name: "HannotateSC-W5", size: 15) != nil else { return }
        let sample = "# 标题\n正文 **粗体** *斜体* `code`"
        var text = sample
        let resolved = EditorFontResolver.resolve(style: .handwritten)
        let wrapper = NativeTextViewWrapper(
            text: Binding(get: { text }, set: { text = $0 }),
            configuration: .default,
            fontName: resolved.fontName,
            fontSize: resolved.fontSize,
            documentId: "handwritten-style-check"
        )
        let host = NSHostingView(rootView: wrapper)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        host.layoutSubtreeIfNeeded()

        func findTextView(_ view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(sub) { return found }
            }
            return nil
        }

        let tv = try #require(findTextView(host))
        let storage = try #require(tv.textStorage)
        let ns = storage.string as NSString

        // Heading uses handwritten bold (HannotateSC-W7)
        let headingRange = ns.range(of: "标题")
        let headingFont = try #require(storage.attribute(.font, at: headingRange.location, effectiveRange: nil) as? NSFont)
        #expect(headingFont.fontName == "HannotateSC-W7")

        // Body uses handwritten regular (HannotateSC-W5) at 15pt
        let bodyRange = ns.range(of: "正文")
        let bodyFont = try #require(storage.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont)
        #expect(bodyFont.fontName == "HannotateSC-W5")
        #expect(bodyFont.pointSize == EditorFontResolver.handwrittenBodySize)

        // Bold uses HannotateSC-W7
        let boldRange = ns.range(of: "粗体")
        let boldFont = try #require(storage.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont)
        #expect(boldFont.fontName == "HannotateSC-W7")

        // Italic uses an affine shear transform matrix so TextKit 2 renders genuine slanted glyphs
        let italicRange = ns.range(of: "斜体")
        let italicFont = try #require(storage.attribute(.font, at: italicRange.location, effectiveRange: nil) as? NSFont)
        #expect(italicFont.matrix[2] > 1.0)

        // Inline code keeps monospaced font
        let codeRange = ns.range(of: "code")
        let codeFont = try #require(storage.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont)
        #expect(codeFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
    }

    @Test func goalPageBlocksPrintShareAndPinToDesktop() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalShareGuardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "NotchNotesTests.GoalShareGuard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 邻居笔记\n这段文字不应该在目标页被吐纸或钉出去")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day1 })
        goalStore.updateGoal("一年内开通 X 创作者收益")
        goalStore.appendTodo(text: "写完长文草稿")

        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
        let controller = NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            calendar: cal,
            nowProvider: { day1 },
            reduceMotionProvider: { false }
        )

        // First open today lands on Goal page
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == true)

        // Toolbar share button is disabled on Goal page even when neighboring note has content
        let toolbarOnGoal = MarkdownShortcutToolbar(
            store: store,
            settingsStore: settings,
            workspaceState: controller.workspaceState,
            drawerState: controller.drawerState,
            editorInteractionState: EditorInteractionState(),
            drawerSize: NSSize(width: 480, height: 408)
        )
        #expect(toolbarOnGoal.isShareEnabled == false)

        // Calling shareCurrentNote() on Goal page is blocked: no preview and no pinned paper
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting == false)
        #expect(controller.printPreviewController.currentSnapshot == nil)
        #expect(controller.pinnedPaperStore.papers.isEmpty == true)

        // Switch to note page -> share becomes enabled and prints the note, not the goal
        controller.drawerState.selectNote(store.activeTabID, store: store, editor: EditorInteractionState())
        #expect(controller.drawerState.isShowingGoalPage == false)
        #expect(toolbarOnGoal.isShareEnabled == true)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting == true)
        #expect(controller.printPreviewController.currentSnapshot?.markdown == "# 邻居笔记\n这段文字不应该在目标页被吐纸或钉出去")
        controller.printPreviewController.dismiss(animated: false)
    }

    @Test func dailyOpenRoutesToGoalOnceThenRemembersLastPageAndSupportsFloatAndEdge() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalLifecycleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "NotchNotesTests.GoalLifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("第一篇笔记")
        let note2 = store.addTab(text: "第二篇笔记", select: true)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var now = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
        var reduceMotion = false

        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { now })
        goalStore.updateGoal("一年内开通 X 创作者收益")
        let t1 = try #require(goalStore.todos.first?.id)
        goalStore.updateTodoText("完成大纲", for: t1)
        let t2 = goalStore.insertTodo(after: t1)
        goalStore.updateTodoText("写完正文", for: t2.id)
        goalStore.toggleTodoDone(for: t1)

        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
        let controller = NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            calendar: cal,
            nowProvider: { now },
            reduceMotionProvider: { reduceMotion }
        )

        // Day 1 first open: lands on Goal page, animation triggered
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == true)
        #expect(controller.drawerState.goalWriteAnimationPhase != GoalWriteAnimationPhase.idle)

        // Flip to note 2 -> animation stops, won't replay on flipping back
        controller.drawerState.selectNote(note2.id, store: store, editor: EditorInteractionState())
        #expect(controller.drawerState.isShowingGoalPage == false)
        #expect(controller.drawerState.goalWriteAnimationPhase == .idle)

        controller.drawerState.showGoalPage(store: store, editor: EditorInteractionState())
        #expect(controller.drawerState.isShowingGoalPage == true)
        #expect(controller.drawerState.goalWriteAnimationPhase == .idle)

        // Switch back to note 2, close and reopen same day -> remembers note 2
        controller.drawerState.selectNote(note2.id, store: store, editor: EditorInteractionState())
        controller.collapse(animated: false)
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 15))!
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == false)
        #expect(store.activeTabID == note2.id)

        // Close, advance to Day 2 -> lands on Goal page and cleans up completed todos
        controller.collapse(animated: false)
        now = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        reduceMotion = true
        controller.expand(animated: false)
        #expect(controller.drawerState.isShowingGoalPage == true)
        #expect(controller.drawerState.goalWriteAnimationPhase == .idle) // Reduce motion skips animation
        #expect(goalStore.todos.map(\.text) == ["写完正文", ""])

        // Float (pin window) keeps Goal page visible
        controller.setPinned(true, animated: false)
        #expect(controller.isPinned == true)
        #expect(controller.drawerState.isShowingGoalPage == true)
        controller.setPinned(false, animated: false)
        #expect(controller.isPinned == false)
        #expect(controller.drawerState.isShowingGoalPage == true)
    }

    @Test func editorFontStyleSettingPersistsAndDefaultsToHandwritten() {
        let suite = "NotchNotesTests.FontSetting.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        #expect(initial.editorFontStyle == .handwritten)

        initial.editorFontStyle = .system
        let restored = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        #expect(restored.editorFontStyle == .system)

        restored.editorFontStyle = .handwritten
        let restoredBack = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        #expect(restoredBack.editorFontStyle == .handwritten)
    }

    @Test func goalTodosHaveNoFocusTimerEntryWhileNoteTodosKeepOriginalBehavior() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalFocusDecoupleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "NotchNotesTests.GoalFocusDecouple.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("- [ ] 写文章")
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("一年内开通 X 创作者收益")
        if let firstID = goalStore.todos.first?.id {
            goalStore.updateTodoText("完成目标页待办", for: firstID)
        }
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalTestLaunchAtLoginStub()
        )
        settings.language = .chinese

        // 1. GoalPageView has no focus timer button or binding on its todos.
        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1
        drawer.isShowingGoalPage = true
        let goalView = GoalPageView(
            goalStore: goalStore,
            settingsStore: settings,
            drawerState: drawer,
            size: CGSize(width: 480, height: 320)
        )
        let goalHost = NSHostingView(rootView: goalView)
        goalHost.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        let goalWindow = NSWindow(contentRect: goalHost.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        goalWindow.contentView = goalHost
        goalHost.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        func collectAccessibilityStrings(_ element: AnyObject) -> [String] {
            var collected: [String] = []
            if let view = element as? NSView {
                if let label = view.accessibilityLabel(), !label.isEmpty { collected.append(label) }
                if let help = view.accessibilityHelp(), !help.isEmpty { collected.append(help) }
                if let tip = view.toolTip, !tip.isEmpty { collected.append(tip) }
                for sub in view.subviews {
                    collected.append(contentsOf: collectAccessibilityStrings(sub))
                }
            }
            if let children = element.accessibilityChildren?() {
                for child in children {
                    if let obj = child as AnyObject? {
                        if let label = obj.accessibilityLabel?(), !label.isEmpty { collected.append(label) }
                        if let help = obj.accessibilityHelp?(), !help.isEmpty { collected.append(help) }
                    }
                }
            }
            return collected
        }

        let goalMeta = collectAccessibilityStrings(goalHost)
        #expect(!goalMeta.contains(where: { $0.contains("开始专注") || $0.contains("Start Focus") || $0.contains("番茄钟") }))
        #expect(drawer.focusTimer.active == false)
        goalWindow.contentView = nil

        // 2. Regular note page keeps its existing hover-to-focus todo behavior untouched.
        let fixture = try ListEnterFixture.make(text: "- [ ] 写文章", theme: .dark, fontStyle: .handwritten, usePanel: true)
        defer { fixture.cleanup() }
        let tv = try #require(fixture.textView())
        fixture.editorState.bind(containerView: tv.enclosingScrollView, textView: tv)
        let glyph = try #require(fixture.editorState.viewportRect(forCharacterRange: NSRange(location: 6, length: 1)))
        let hovered = fixture.editorState.hoveredTask(at: NSPoint(x: glyph.midX, y: glyph.midY))
        #expect(hovered?.title == "写文章")
    }
}
