import AppKit
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class GoalSnapshotSleepGuardStub: SystemSleepGuardControlling {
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

private final class GoalSnapshotLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Offscreen screenshots for Goal Page & Handwritten Font verification.
/// Skipped unless NOTCH_GOAL_RENDER_DIR is set:
///   NOTCH_GOAL_RENDER_DIR=/path/to/dir DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GoalPageRenderSnapshots
@MainActor
struct GoalPageRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_GOAL_RENDER_DIR"]

    private static let handwrittenShowcaseNote = """
    # 长文草稿：把提醒全关了
    ## 二级标题 · 专注 2026
    通知少了，一天多出 **2 小时整块时间**，*中文斜体强调* 与 *Italic Note*，还有 ***中文粗斜体 Bold Italic***，数字 120min 要再核一下。
    - 找一张手机通知中心的截图
    - [ ] 核对 X 创作者收益门槛（500万曝光）
    - [x] 整理 3 条读者留言
    ```swift
    let focusHours = 2.5 // 保持等宽字体
    ```
    """

    private static let sampleNotes = [
        handwrittenShowcaseNote,
        "# 周末计划\n带女儿去看灯，准备相机和外套。"
    ]

    private static let layout = NotchGeometry.layout(
        screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
        measuredNotchSize: NSSize(width: 185, height: 32)
    )

    private enum Placement { case notch, floating, rightEdge }

    @MainActor
    private struct Fixture {
        let store: NoteStore
        let goalStore: GoalStore
        let settings: AppSettingsStore
        let imageStore: LocalImageStore
        let shelf: FileShelfStore
        let workspace: NotebookWorkspaceState
        let drawer: DrawerState
        let editor: EditorInteractionState
        let slash: SlashCommandSession
        let cleanup: () -> Void
    }

    private func makeFixture(mode: AppearanceMode, fontStyle: EditorFontStyle = .handwritten) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.GoalRender.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(Self.sampleNotes[0])
        for extra in Self.sampleNotes.dropFirst() {
            store.addTab(text: extra, select: false)
        }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalSnapshotSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode
        settings.editorFontStyle = fontStyle

        return Fixture(
            store: store,
            goalStore: goalStore,
            settings: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            shelf: FileShelfStore(defaults: defaults),
            workspace: NotebookWorkspaceState(),
            drawer: DrawerState(),
            editor: EditorInteractionState(),
            slash: SlashCommandSession(),
            cleanup: {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }
        )
    }

    private var desk: some View {
        LinearGradient(
            stops: [
                .init(color: Color(hex: 0x9FB2C4), location: 0),
                .init(color: Color(hex: 0xC3CCD2), location: 0.48),
                .init(color: Color(hex: 0xD6CFC2), location: 1)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func render(
        _ name: String,
        mode: AppearanceMode,
        placement: Placement = .notch,
        showingGoalPage: Bool = true,
        floatingSize: CGSize = CGSize(width: 440, height: 340),
        configure: (Fixture) -> Void
    ) throws {
        guard let directory = Self.outputDirectory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        let fixture = try makeFixture(mode: mode)
        defer {
            fixture.drawer.focusTimer.stop()
            fixture.cleanup()
        }

        let drawer = fixture.drawer
        drawer.isExpanded = true
        drawer.revealProgress = 1
        drawer.isShowingGoalPage = showingGoalPage

        let panelSize: CGSize
        switch placement {
        case .notch:
            panelSize = Self.layout.expandedSize
        case .floating, .rightEdge:
            panelSize = floatingSize
            drawer.isPinned = true
            drawer.floatingSize = panelSize
            drawer.isRightEdgeDocked = placement == .rightEdge
            drawer.isRightEdgeRevealed = placement == .rightEdge
        }

        configure(fixture)

        let notebook = NotebookView(
            store: fixture.store,
            goalStore: fixture.goalStore,
            settingsStore: fixture.settings,
            imageStore: fixture.imageStore,
            fileShelfStore: fixture.shelf,
            workspaceState: fixture.workspace,
            drawerState: drawer,
            editorInteractionState: fixture.editor,
            slashSession: fixture.slash,
            layout: Self.layout
        )
        .frame(width: panelSize.width, height: panelSize.height)

        let canvas = CGSize(width: panelSize.width + 140, height: panelSize.height + 80)
        let topPadding: CGFloat = placement == .notch ? 0 : 36
        let root = ZStack(alignment: placement == .rightEdge ? .topTrailing : .top) {
            desk
            if placement == .notch {
                // Menu bar strip + physical notch silhouette
                ZStack(alignment: .top) {
                    Color.white.opacity(0.45)
                        .frame(height: Self.layout.compactSize.height)
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: 11,
                        bottomTrailingRadius: 11,
                        topTrailingRadius: 0
                    )
                    .fill(Color.black)
                    .frame(width: Self.layout.notchSize.width, height: Self.layout.notchSize.height)
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            notebook
                .shadow(color: Color(hex: 0x2A2216).opacity(mode == .dark ? 0.36 : 0.22), radius: 18, y: 8)
                .padding(.top, topPadding)
        }
        .frame(width: canvas.width, height: canvas.height)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: canvas)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: fixture.settings.theme.appearanceName)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        window.contentView = nil
    }

    @Test func captureAllGoalAndHandwrittenSnapshots() throws {
        guard Self.outputDirectory != nil else { return }

        // 1-2: Empty goal page (dark & light)
        try render("01-goal-empty-dark", mode: .dark) { _ in }
        try render("02-goal-empty-light", mode: .light) { _ in }

        // 3-4: Written goal + blank first-step todo row (dark & light)
        try render("03-goal-written-dark", mode: .dark) { f in
            f.goalStore.updateGoal("一年内开通 X 创作者收益")
        }
        try render("04-goal-written-light", mode: .light) { f in
            f.goalStore.updateGoal("一年内开通 X 创作者收益")
        }

        // 5-6: Goal with multiple todos (checked + unchecked in place + trailing blank row)
        let seedTodos: (GoalStore) -> Void = { gs in
            gs.updateGoal("一年内开通 X 创作者收益")
            if let first = gs.todos.first {
                gs.updateTodoText("整理手机通知中心对比截图", for: first.id)
                gs.toggleTodoDone(for: first.id)
                let t2 = gs.insertTodo(after: first.id)
                gs.updateTodoText("写完长文第三段和结尾", for: t2.id)
                let t3 = gs.insertTodo(after: t2.id)
                gs.updateTodoText("核对 2 小时专注时间数据", for: t3.id)
                gs.toggleTodoDone(for: t3.id)
                let t4 = gs.insertTodo(after: t3.id)
                gs.updateTodoText("给封面挑两版候选图", for: t4.id)
                _ = gs.insertTodo(after: t4.id)
            }
        }
        try render("05-goal-todos-dark", mode: .dark) { f in seedTodos(f.goalStore) }
        try render("06-goal-todos-light", mode: .light) { f in seedTodos(f.goalStore) }

        // 7-8: Next day after cross-day rollover (completed removed, undone stay in place, blank row at bottom)
        let seedNextDay: (GoalStore) -> Void = { gs in
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
            let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
            gs.markOpenedTodayForTesting(now: day1)
            seedTodos(gs)
            _ = gs.handlePanelOpening(now: day2, reduceMotion: true)
        }
        try render("07-goal-nextday-dark", mode: .dark) { f in seedNextDay(f.goalStore) }
        try render("08-goal-nextday-light", mode: .light) { f in seedNextDay(f.goalStore) }

        // 9-10: Handwritten note page (headings, bold, italic, list, todo, code, CJK+Latin+digits, amber 1st dot)
        try render("09-note-handwritten-dark", mode: .dark, showingGoalPage: false) { f in
            f.goalStore.updateGoal("一年内开通 X 创作者收益")
        }
        try render("10-note-handwritten-light", mode: .light, showingGoalPage: false) { f in
            f.goalStore.updateGoal("一年内开通 X 创作者收益")
        }

        // 11-12: Floating Goal page (dark & light)
        try render("11-goal-floating-dark", mode: .dark, placement: .floating) { f in seedTodos(f.goalStore) }
        try render("12-goal-floating-light", mode: .light, placement: .floating) { f in seedTodos(f.goalStore) }

        // 13-14: Right-edge docked Goal page (dark & light)
        try render("13-goal-right-edge-dark", mode: .dark, placement: .rightEdge) { f in seedTodos(f.goalStore) }
        try render("14-goal-right-edge-light", mode: .light, placement: .rightEdge) { f in seedTodos(f.goalStore) }

        // 15: First open of the day via Create Note -> lands on the brand new note (not covered by Goal page)
        try renderFirstOpenCreateNote("15-first-open-create-note-dark")

        // 16: Goal title edited without pressing Enter, panel collapsed, then reopened -> draft preserved (starts with 收)
        try renderGoalEditCollapseReopen("16-goal-edit-collapse-reopen-light")

        // 17-18: Leading-glyph left-edge stroke checks for 一 and 人
        try render("17-goal-leading-yi-light", mode: .light) { f in
            f.goalStore.updateGoal("一年内开通 X 创作者收益")
            if let first = f.goalStore.todos.first {
                f.goalStore.updateTodoText("核对首字左缘与笔线对齐", for: first.id)
            }
        }
        try render("18-goal-leading-ren-light", mode: .light) { f in
            f.goalStore.updateGoal("人生第一次独立产品上线")
            if let first = f.goalStore.todos.first {
                f.goalStore.updateTodoText("核对「人」字撇画左缘完整无裁切", for: first.id)
            }
        }
    }

    private func renderFirstOpenCreateNote(_ name: String) throws {
        guard let directory = Self.outputDirectory else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalRenderCreate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.GoalRenderCreate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 昨天的笔记\n内容保留")
        let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: { day2 })
        goalStore.markOpenedTodayForTesting(now: day1)
        goalStore.updateGoal("一年内开通 X 创作者收益")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalSnapshotSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese
        settings.appearanceMode = .dark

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
            nowProvider: { day2 },
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        // Day 2 first open via createNote -> must stay on the new note
        controller.createNote()
        #expect(controller.drawerState.isShowingGoalPage == false)
        controller.drawerState.revealProgress = 1

        let panelSize = Self.layout.expandedSize
        let notebook = NotebookView(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: controller.workspaceState,
            drawerState: controller.drawerState,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: Self.layout
        )
        .frame(width: panelSize.width, height: panelSize.height)

        try captureNotebookView(notebook, panelSize: panelSize, mode: .dark, name: name, directory: directory)
    }

    private func renderGoalEditCollapseReopen(_ name: String) throws {
        guard let directory = Self.outputDirectory else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoalRenderDraft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.GoalRenderDraft.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 笔记")
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("旧目标")
        if let firstID = goalStore.todos.first?.id {
            goalStore.updateTodoText("写完第三段草稿", for: firstID)
        }
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: GoalSnapshotSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: GoalSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: false
        )
        settings.language = .chinese
        settings.appearanceMode = .light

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
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        // Open on Goal page, edit goal title without pressing Enter, collapse, then reopen
        controller.expand(animated: false, activate: true)
        controller.drawerPanel.allowsKeyActivation = true
        controller.drawerPanel.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))

        func findGoalField(in view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let field = view as? NSTextField, field.isEditable { return field }
            for sub in view.subviews { if let found = findGoalField(in: sub) { return found } }
            return nil
        }
        let field = try #require(findGoalField(in: controller.drawerPanel.contentView))
        controller.drawerPanel.makeFirstResponder(field)
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = "收起前未回车也已自动保存的目标"
            editor.didChangeText()
        } else {
            field.stringValue = "收起前未回车也已自动保存的目标"
        }

        controller.collapse(animated: false)
        controller.expand(animated: false, activate: true)
        #expect(goalStore.goal == "收起前未回车也已自动保存的目标")
        #expect(controller.drawerState.isShowingGoalPage == true)
        controller.drawerState.revealProgress = 1

        let panelSize = Self.layout.expandedSize
        let notebook = NotebookView(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: controller.workspaceState,
            drawerState: controller.drawerState,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: Self.layout
        )
        .frame(width: panelSize.width, height: panelSize.height)

        try captureNotebookView(notebook, panelSize: panelSize, mode: .light, name: name, directory: directory)
    }

    private func captureNotebookView<V: View>(
        _ notebook: V,
        panelSize: CGSize,
        mode: AppearanceMode,
        name: String,
        directory: String
    ) throws {
        let canvas = CGSize(width: panelSize.width + 140, height: panelSize.height + 80)
        let root = ZStack(alignment: .top) {
            desk
            ZStack(alignment: .top) {
                Color.white.opacity(0.45)
                    .frame(height: Self.layout.compactSize.height)
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 11,
                    bottomTrailingRadius: 11,
                    topTrailingRadius: 0
                )
                .fill(Color.black)
                .frame(width: Self.layout.notchSize.width, height: Self.layout.notchSize.height)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            notebook
                .shadow(color: Color(hex: 0x2A2216).opacity(mode == .dark ? 0.36 : 0.22), radius: 18, y: 8)
        }
        .frame(width: canvas.width, height: canvas.height)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: canvas)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        window.contentView = nil
    }
}
