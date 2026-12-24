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
    开头就写，为什么我把提醒全关了。通知少了，一天能多出 **2 小时整块时间**，*斜体语气强调*，这个数字 120min 还要再核一下。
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
    }
}
