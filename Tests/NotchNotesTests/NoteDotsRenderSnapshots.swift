import AppKit
import SwiftUI
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
private final class RenderSleepGuardStub: SystemSleepGuardControlling {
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

private final class RenderLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Offscreen screenshots of the dots bar. Skipped unless NOTCH_DOTS_RENDER_DIR is set:
///   NOTCH_DOTS_RENDER_DIR=/tmp/dots swift test --filter NoteDotsRenderSnapshots
@MainActor
struct NoteDotsRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_DOTS_RENDER_DIR"]

    private static let sampleNotes: [String] = [
        "# 今日重点\n- [ ] 从刘海往下拖成悬浮窗\n- [ ] 拖回刘海吸回并收起\n- [ ] 拖到右边缘缩成小把手\n- [ ] 跨屏时不误触贴边\n- [ ] 番茄钟显示倒计时",
        "# 购物清单\n- [ ] 牛奶\n- [ ] 绘本两册\n- [ ] 咖啡豆\n- [ ] 洗衣液\n- [ ] 电池",
        "# 会议记录\n- [ ] 确认排期\n- [ ] 补一版原型\n- [ ] 周五前对齐口径\n- [ ] 整理问题清单\n- [ ] 发会议纪要",
        ""
    ] + ["选题", "读书摘录", "周末安排", "账号清单", "灵感", "待回复", "装修", "旅行"].map {
        "# \($0)\n- [ ] 第一条\n- [ ] 第二条\n- [ ] 第三条"
    }

    @MainActor
    private struct Fixture {
        let store: NoteStore
        let settings: AppSettingsStore
        let imageStore: LocalImageStore
        let shelf: FileShelfStore
        let workspace: NotebookWorkspaceState
        let drawer: DrawerState
        let editor: EditorInteractionState
        let slash: SlashCommandSession
        let cleanup: () -> Void
    }

    private func makeFixture(noteCount: Int, current: Int) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoteDotsRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.Dots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(Self.sampleNotes[0])
        for index in 1..<noteCount {
            store.addTab(text: Self.sampleNotes[index % Self.sampleNotes.count], select: false)
        }
        store.selectTab(store.tabs[current].id)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: RenderSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: RenderLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.appearanceMode = .dark
        return Fixture(
            store: store,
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

    private enum Placement { case notch, floating, rightEdge }

    private func render(
        _ name: String,
        noteCount: Int = 4,
        current: Int = 1,
        placement: Placement,
        configure: (Fixture) -> Void = { _ in }
    ) throws {
        guard let directory = Self.outputDirectory else { return }
        let fixture = try makeFixture(noteCount: noteCount, current: current)
        defer { fixture.cleanup() }
        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32)
        )
        let drawer = fixture.drawer
        drawer.isExpanded = true
        drawer.revealProgress = 1
        let panelSize: CGSize
        switch placement {
        case .notch:
            panelSize = layout.expandedSize
        case .floating, .rightEdge:
            panelSize = CGSize(width: 420, height: 330)
            drawer.isPinned = true
            drawer.floatingSize = panelSize
            drawer.isRightEdgeDocked = placement == .rightEdge
            drawer.isRightEdgeRevealed = placement == .rightEdge
        }
        configure(fixture)

        let notebook = NotebookView(
            store: fixture.store,
            settingsStore: fixture.settings,
            imageStore: fixture.imageStore,
            fileShelfStore: fixture.shelf,
            workspaceState: fixture.workspace,
            drawerState: drawer,
            editorInteractionState: fixture.editor,
            slashSession: fixture.slash,
            layout: layout
        )
        .frame(width: panelSize.width, height: panelSize.height)

        let canvas = CGSize(width: panelSize.width + 160, height: panelSize.height + 90)
        let root = ZStack(alignment: alignment(for: placement)) {
            LinearGradient(
                colors: [Color(red: 0.23, green: 0.27, blue: 0.32), Color(red: 0.13, green: 0.15, blue: 0.19)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            notebook
                .shadow(color: .black.opacity(placement == .notch ? 0 : 0.45), radius: 18, y: 8)
                .padding(.top, placement == .notch ? 0 : 40)
        }
        .frame(width: canvas.width, height: canvas.height)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: canvas)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
        try data.write(to: url)
        window.contentView = nil
    }

    private func alignment(for placement: Placement) -> Alignment {
        switch placement {
        case .notch: .top
        case .floating: .top
        case .rightEdge: .topTrailing
        }
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderAllStates() throws {
        if let directory = Self.outputDirectory {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        try render("01-展开态", placement: .notch)
        try render("02-悬浮态", placement: .floating)
        try render("03-贴边滑出态", placement: .rightEdge)
        try render("04-鼠标靠近态", placement: .notch) { fixture in
            fixture.drawer.dotsHover.isPanelHovered = true
            fixture.drawer.dotsHover.isBarHovered = true
            fixture.drawer.dotsHover.hoveredIndex = 2
        }
        try render("05-12篇-居中", noteCount: 12, current: 6, placement: .notch)
        try render("05b-12篇-开头", noteCount: 12, current: 0, placement: .floating)
        try render("06-1篇", noteCount: 1, current: 0, placement: .floating)
        try render("07-列表打开", placement: .notch) { fixture in
            fixture.drawer.highlightedNoteID = fixture.store.activeTabID
            fixture.drawer.dotsHover.isPanelHovered = true
        }
        try render("08-按住拖动-琥珀色", placement: .floating) { fixture in
            fixture.drawer.isWindowDragging = true
            fixture.drawer.dotsHover.isBarHovered = true
            fixture.drawer.dotsHover.isPanelHovered = true
        }
    }
}
