import AppKit
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class TimerSnapshotSleepGuardStub: SystemSleepGuardControlling {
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

private final class TimerSnapshotLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Isolated offscreen screenshots for independent Pomodoro acceptance verification.
/// Skipped unless NOTCH_TIMER_SNAPSHOT_DIR is set:
///   NOTCH_TIMER_SNAPSHOT_DIR=/tmp/notch-timer-verify DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter FocusTimerRenderSnapshots
@Suite(.serialized)
@MainActor
struct FocusTimerRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_TIMER_SNAPSHOT_DIR"]

    private static let sampleNotes = [
        """
        # 今日待办
        待办行右侧已去掉番茄钟按钮，勾选、编辑或切页都不影响倒计时。
        - [ ] 整理本周产品评审要点
        - [ ] 核对番茄钟独立化验收清单 🍅
        - [x] 确认浅色纸面配色
        """,
        "# 写作草稿\n打开便签时只想记两句话，或者顺手开个 25 分钟倒计时。"
    ]

    private static func layout(width: CGFloat = 480, height: CGFloat = 380) -> NotchLayout {
        NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32),
            sizePreference: DrawerSizePreference(preset: .custom, customSize: NSSize(width: width, height: height))
        )
    }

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

    private func makeFixture(
        mode: AppearanceMode,
        now: @escaping () -> Date = Date.init
    ) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FocusTimerRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.FocusTimerRender.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(Self.sampleNotes[0])
        for extra in Self.sampleNotes.dropFirst() {
            store.addTab(text: extra, select: false)
        }
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("一年内开通 X 创作者收益")
        if let first = goalStore.todos.first {
            goalStore.updateTodoText("完成本周长文终稿", for: first.id)
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: TimerSnapshotSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: TimerSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode
        settings.editorFontStyle = .handwritten

        let timer = FocusTimer(focusMinutes: settings.focusMinutes, now: now, chime: {})
        return Fixture(
            store: store,
            goalStore: goalStore,
            settings: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            shelf: FileShelfStore(defaults: defaults),
            workspace: NotebookWorkspaceState(),
            drawer: DrawerState(focusTimer: timer),
            editor: EditorInteractionState(),
            slash: SlashCommandSession(),
            cleanup: {
                timer.stop()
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

    private func writeSnapshot<V: View>(
        _ view: V,
        size: CGSize,
        appearance: NSAppearance.Name,
        name: String,
        directory: String
    ) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        defer { window.contentView = nil }

        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    private func renderPanel(
        _ name: String,
        directory: String,
        mode: AppearanceMode,
        width: CGFloat = 480,
        height: CGFloat = 340,
        isPinned: Bool = false,
        showingGoalPage: Bool = false,
        now: @escaping () -> Date = Date.init,
        configure: (Fixture) -> Void
    ) throws {
        let fixture = try makeFixture(mode: mode, now: now)
        defer { fixture.cleanup() }

        let layout = Self.layout(width: width, height: height)
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = isPinned
        fixture.drawer.isShowingGoalPage = showingGoalPage
        fixture.drawer.floatingSize = isPinned ? CGSize(width: width, height: height) : nil
        configure(fixture)

        let notebook = NotebookView(
            store: fixture.store,
            goalStore: fixture.goalStore,
            settingsStore: fixture.settings,
            imageStore: fixture.imageStore,
            fileShelfStore: fixture.shelf,
            workspaceState: fixture.workspace,
            drawerState: fixture.drawer,
            editorInteractionState: fixture.editor,
            slashSession: fixture.slash,
            layout: layout
        )
        .frame(width: width, height: height)

        let canvas = CGSize(width: width + 80, height: height + 64)
        let root = ZStack(alignment: .top) {
            desk
            if !isPinned {
                Color.white.opacity(0.45)
                    .frame(height: layout.compactSize.height)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            notebook
                .shadow(color: Color.black.opacity(mode == .dark ? 0.40 : 0.22), radius: 14, y: 6)
                .padding(.top, isPinned ? 28 : 0)
        }
        try writeSnapshot(
            root,
            size: canvas,
            appearance: fixture.settings.theme.appearanceName,
            name: name,
            directory: directory
        )
    }

    private func renderClosedNotch(
        _ name: String,
        directory: String,
        mode: AppearanceMode,
        now: @escaping () -> Date,
        configure: (Fixture) -> Void
    ) throws {
        let fixture = try makeFixture(mode: mode, now: now)
        defer { fixture.cleanup() }
        configure(fixture)

        let layout = Self.layout()
        let notchW = layout.notchSize.width + 2 * FocusTimer.wingWidth
        let root = ZStack(alignment: .top) {
            desk
            Color.white.opacity(0.52)
                .frame(height: layout.notchSize.height)
                .frame(maxHeight: .infinity, alignment: .top)
            CompactNotchView(
                focusTimer: fixture.drawer.focusTimer,
                layout: layout,
                settingsStore: fixture.settings,
                drawerState: fixture.drawer
            )
            .frame(width: notchW, height: layout.notchSize.height)
        }
        try writeSnapshot(
            root,
            size: CGSize(width: 480, height: 96),
            appearance: fixture.settings.theme.appearanceName,
            name: name,
            directory: directory
        )
    }

    private func renderEdgeHandle(
        _ name: String,
        directory: String,
        mode: AppearanceMode,
        now: @escaping () -> Date,
        configure: (Fixture) -> Void
    ) throws {
        let fixture = try makeFixture(mode: mode, now: now)
        defer { fixture.cleanup() }
        configure(fixture)
        fixture.drawer.isPinned = true
        fixture.drawer.isRightEdgeDocked = true

        let size = NotchGeometry.edgeHandleTimingSize
        let root = ZStack(alignment: .trailing) {
            desk
            EdgeDockHandleView(
                focusTimer: fixture.drawer.focusTimer,
                drawerState: fixture.drawer,
                settingsStore: fixture.settings
            )
            .frame(width: size.width, height: size.height)
        }
        try writeSnapshot(
            root,
            size: CGSize(width: 160, height: 100),
            appearance: fixture.settings.theme.appearanceName,
            name: name,
            directory: directory
        )
    }

    private func renderRestOverlay(
        _ name: String,
        directory: String,
        finished: Bool
    ) throws {
        var now = Date(timeIntervalSince1970: 10_000)
        let timer = FocusTimer(now: { now }, chime: {})
        timer.start()
        now += 25 * 60
        timer.refresh()
        if finished {
            now += 5 * 60
            timer.refresh()
        } else {
            now += 42
            timer.refresh()
        }
        defer { timer.stop() }

        let view = RestOverlayView(timer: timer, strings: AppStrings(language: .chinese))
        try writeSnapshot(
            view,
            size: CGSize(width: 720, height: 480),
            appearance: .darkAqua,
            name: name,
            directory: directory
        )
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderAcceptanceSnapshots() throws {
        guard let directory = Self.outputDirectory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        for (tag, mode) in [("dark", AppearanceMode.dark), ("light", AppearanceMode.light)] {
            // 1. 未开始 (idle, 480px notch)
            try renderPanel("01-idle-\(tag)", directory: directory, mode: mode) { _ in }

            // 2. 计时中 (running, 480px notch, progressed ~35%)
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("02-running-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 8 * 60 + 25
                    f.drawer.focusTimer.refresh()
                }
            }

            // 3. 暂停 (paused, 480px notch)
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("03-paused-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 6 * 60 + 15
                    f.drawer.focusTimer.togglePause()
                }
            }

            // 4. 结束确认 (confirming stop, 480px notch)
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("04-confirm-stop-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 5 * 60
                    f.drawer.focusTimer.refresh()
                    f.drawer.focusTimer.requestStop()
                }
            }

            // 5. 窄面板 400px 刘海（计时中 + 结束确认）
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("05-narrow400-running-\(tag)", directory: directory, mode: mode, width: 400, height: 320, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 4 * 60 + 10
                    f.drawer.focusTimer.refresh()
                }
            }
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("06-narrow400-confirm-\(tag)", directory: directory, mode: mode, width: 400, height: 320, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 4 * 60 + 10
                    f.drawer.focusTimer.refresh()
                    f.drawer.focusTimer.requestStop()
                }
            }

            // 6. 悬浮窗 420px（计时中 & 结束确认）
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("07-floating420-running-\(tag)", directory: directory, mode: mode, width: 420, height: 280, isPinned: true, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 7 * 60 + 30
                    f.drawer.focusTimer.refresh()
                }
            }
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("08-floating420-confirm-\(tag)", directory: directory, mode: mode, width: 420, height: 280, isPinned: true, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 7 * 60 + 30
                    f.drawer.focusTimer.refresh()
                    f.drawer.focusTimer.requestStop()
                }
            }

            // 7. 合着刘海（专注中 & 已暂停；启用手札体，验证刘海计时文字仍为系统字体）
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderClosedNotch("09-notch-running-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 9 * 60 + 12
                    f.drawer.focusTimer.refresh()
                }
            }
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderClosedNotch("10-notch-paused-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 9 * 60 + 12
                    f.drawer.focusTimer.togglePause()
                }
            }

            // 8. 右侧贴边把手（计时中 & 暂停）
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderEdgeHandle("11-edge-handle-running-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 10 * 60
                    f.drawer.focusTimer.refresh()
                }
            }
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderEdgeHandle("12-edge-handle-paused-\(tag)", directory: directory, mode: mode, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 10 * 60
                    f.drawer.focusTimer.togglePause()
                }
            }

            // 9. 目标页上计时中
            do {
                var now = Date(timeIntervalSince1970: 1_000)
                try renderPanel("13-goal-page-running-\(tag)", directory: directory, mode: mode, showingGoalPage: true, now: { now }) { f in
                    f.drawer.focusTimer.start()
                    now += 3 * 60 + 40
                    f.drawer.focusTimer.refresh()
                }
            }
        }

        // 10. 休息中 & 休息结束（全屏黑底，无任务/笔记标题）
        try renderRestOverlay("14-resting", directory: directory, finished: false)
        try renderRestOverlay("15-rest-done", directory: directory, finished: true)
    }
}
