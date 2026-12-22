import AppKit
import SwiftUI
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
private final class LightRenderSleepGuardStub: SystemSleepGuardControlling {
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

private final class LightRenderLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Offscreen screenshots of the themed panel. Skipped unless NOTCH_LIGHT_RENDER_DIR is set:
///   NOTCH_LIGHT_RENDER_DIR=/tmp/light swift test --filter LightThemeRenderSnapshots
/// Uses temporary notes and an isolated UserDefaults suite.
@MainActor
struct LightThemeRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_LIGHT_RENDER_DIR"]

    private static let sampleNotes: [String] = [
        "# 今日重点\n- [x] 试新版的拖出和拖回\n- [ ] 定浅色主题\n- [ ] 晚上陪女儿读绘本\n\n先看 ==刘海连接处== 顺不顺眼\n命令 `notch-notes list`　[参考链接](https://example.com)",
        "# 购物清单\n- [ ] 牛奶\n- [ ] 绘本两册\n- [x] 咖啡豆",
        "# 会议记录\n- [ ] 确认排期\n- [ ] 补一版原型",
        ""
    ]

    private static let markdownShowcase = """
    # 一级标题
    ## 二级标题
    ### 三级标题
    正文 **加粗**、*斜体*、~~删除线~~、==高亮==、`行内代码` 和 [链接](https://example.com)。
    > 引用：先看刘海连接处顺不顺眼
    - 无序列表
    1. 有序列表
    - [ ] 待办
    - [x] 已完成
    ---
    ```swift
    // 注释
    struct Note: Codable {
        let title = "刘海"
        func count() -> Int { 42 }
    }
    ```
    """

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

    private func makeFixture(notes: [String], current: Int, mode: AppearanceMode) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LightRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.Light.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(notes[0])
        for note in notes.dropFirst() {
            store.addTab(text: note, select: false)
        }
        store.selectTab(store.tabs[current].id)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: LightRenderSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: LightRenderLaunchAtLoginStub(),
            systemAppearanceIsDark: false
        )
        settings.language = .chinese
        settings.appearanceMode = mode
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

    private static let layout = NotchGeometry.layout(
        screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
        measuredNotchSize: NSSize(width: 185, height: 32)
    )

    /// The desk behind the panel, as on the design page.
    private var desk: some View {
        LinearGradient(
            stops: [
                .init(color: Color(hex: 0xA9B8C0), location: 0),
                .init(color: Color(hex: 0xC9C3B6), location: 0.6),
                .init(color: Color(hex: 0xB4A99B), location: 1)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func renderPanel(
        _ name: String,
        notes: [String] = sampleNotes,
        current: Int = 0,
        mode: AppearanceMode = .light,
        placement: Placement,
        floatingSize: CGSize = CGSize(width: 420, height: 330),
        configure: (Fixture) -> Void = { _ in },
        overlay: (Fixture, CGSize) -> AnyView? = { _, _ in nil },
        afterLayout: (Fixture, NSView) -> Void = { _, _ in }
    ) throws {
        guard let directory = Self.outputDirectory else { return }
        let fixture = try makeFixture(notes: notes, current: current, mode: mode)
        defer {
            fixture.drawer.focusTimer.stop()
            fixture.cleanup()
        }
        let layout = Self.layout
        let drawer = fixture.drawer
        drawer.isExpanded = true
        drawer.revealProgress = 1
        let panelSize: CGSize
        switch placement {
        case .notch:
            panelSize = layout.expandedSize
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
        let topPadding: CGFloat = placement == .notch ? 0 : 40
        let root = ZStack(alignment: placement == .rightEdge ? .topTrailing : .top) {
            desk
            if placement == .notch {
                // The menu bar strip the notch sits in.
                Color.black.frame(height: layout.compactSize.height).frame(maxHeight: .infinity, alignment: .top)
            }
            notebook
                .shadow(color: Color(hex: 0x2A2216).opacity(placement == .notch ? 0.2 : 0.3), radius: 18, y: 8)
                .padding(.top, topPadding)
            if let extra = overlay(fixture, panelSize) {
                extra.padding(.top, topPadding)
            }
        }
        .frame(width: canvas.width, height: canvas.height)

        try snapshot(root, size: canvas, name: name, in: directory, appearance: fixture.settings.theme.appearanceName) { host in
            afterLayout(fixture, host)
        }
    }

    private func snapshot<V: View>(
        _ view: V,
        size: CGSize,
        name: String,
        in directory: String,
        appearance: NSAppearance.Name = .aqua,
        afterLayout: (NSView) -> Void = { _ in }
    ) throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        // Same as the real panels, whose appearance follows the theme.
        window.appearance = NSAppearance(named: appearance)
        if ProcessInfo.processInfo.environment["NOTCH_RENDER_FAR"] != nil {
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(Double(ProcessInfo.processInfo.environment["NOTCH_RENDER_WAIT"] ?? "0.6") ?? 0.6))
        afterLayout(host)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        window.contentView = nil
    }

    private func renderEdgeHandle(_ name: String, timing: Bool) throws {
        guard let directory = Self.outputDirectory else { return }
        let fixture = try makeFixture(notes: Self.sampleNotes, current: 0, mode: .light)
        defer {
            fixture.drawer.focusTimer.stop()
            fixture.cleanup()
        }
        if timing { fixture.drawer.focusTimer.start(title: "定浅色主题") }
        fixture.drawer.isPinned = true
        fixture.drawer.isRightEdgeDocked = true
        let size = timing ? NotchGeometry.edgeHandleTimingSize : NotchGeometry.edgeHandleIdleSize
        let root = ZStack(alignment: .trailing) {
            desk
            EdgeDockHandleView(focusTimer: fixture.drawer.focusTimer, drawerState: fixture.drawer, settingsStore: fixture.settings)
                .frame(width: size.width, height: size.height)
        }
        .frame(width: 160, height: 140)
        try snapshot(root, size: CGSize(width: 160, height: 140), name: name, in: directory)
    }

    private func renderSnapHint(_ name: String) throws {
        guard let directory = Self.outputDirectory else { return }
        let fixture = try makeFixture(notes: Self.sampleNotes, current: 0, mode: .light)
        defer { fixture.cleanup() }
        fixture.drawer.isNotchSnapTargeted = true
        let layout = Self.layout
        let frame = NotchGeometry.activationFrame(for: layout, in: NSRect(x: 0, y: 0, width: 1512, height: 982))
        let hint = CompactNotchView(
            focusTimer: fixture.drawer.focusTimer,
            layout: layout,
            settingsStore: fixture.settings,
            drawerState: fixture.drawer
        )
        .frame(width: max(frame.width, layout.compactSize.width) + 24, height: layout.compactSize.height + 22)
        let root = ZStack(alignment: .top) {
            desk
            Color.black.frame(height: layout.compactSize.height).frame(maxHeight: .infinity, alignment: .top)
            hint
        }
        .frame(width: 420, height: 120)
        try snapshot(root, size: CGSize(width: 420, height: 120), name: name, in: directory)
    }

    /// The gear menu is an AppKit menu built by SwiftUI at click time and can't be
    /// captured offscreen. This draws the same strings and symbols in a menu-like
    /// card so the copy and the three options can be checked.
    private func renderAppearanceMenuMock(_ name: String) throws {
        guard let directory = Self.outputDirectory else { return }
        let strings = AppStrings(language: .chinese)
        let selected = AppearanceMode.system
        let row: (String, String, Bool) -> AnyView = { title, symbol, bold in
            AnyView(HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 16)
                Text(title).fontWeight(bold ? .semibold : .regular)
                Spacer()
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 24))
        }
        let card = HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                row(strings.windowSizeHeader("中"), "aspectratio", false)
                row(strings.displayHeader(strings.automaticDisplay), "display", false)
                row(strings.storageLocationMenuTitle, "folder", false)
                row(strings.appearanceHeader(strings.appearanceModeTitle(selected)), "circle.lefthalf.filled", false)
                    .background(Color.accentColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white)
                row(strings.languageHeader, "globe", false)
            }
            .padding(5)
            .frame(width: 250)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(AppearanceMode.allCases) { mode in
                    row(strings.appearanceModeTitle(mode), mode == selected ? "checkmark" : mode.systemImage, false)
                }
            }
            .padding(5)
            .frame(width: 150)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(.top, 72)
        }
        .environment(\.colorScheme, .light)
        let root = ZStack(alignment: .topLeading) {
            desk
            card.padding(24)
        }
        .frame(width: 480, height: 230)
        try snapshot(root, size: CGSize(width: 480, height: 230), name: name, in: directory)
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderAllStates() throws {
        if let directory = Self.outputDirectory {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        try renderPanel("01-浅色-展开", placement: .notch)
        try renderPanel("02-浅色-悬浮", placement: .floating)
        try renderPanel("03-浅色-贴边滑出", placement: .rightEdge)
        try renderEdgeHandle("04-浅色-贴边把手-平时", timing: false)
        try renderEdgeHandle("05-浅色-贴边把手-番茄钟", timing: true)
        try renderPanel("06-浅色-列表打开", placement: .notch) { fixture in
            fixture.drawer.highlightedNoteID = fixture.store.tabs[2].id
            fixture.drawer.dotsHover.isPanelHovered = true
        }
        try renderPanel("07-浅色-斜杠菜单", notes: ["# 今日重点\n/"], placement: .floating) { _ in
        } overlay: { fixture, _ in
            AnyView(
                SlashCommandMenuView(session: fixture.slash, language: .chinese, theme: fixture.settings.theme) { _ in }
                    .frame(width: SlashCommandEngine.menuWidth)
                    .padding(.top, 76)
                    .padding(.leading, 40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
        } afterLayout: { fixture, host in
            // Put the caret after "/" like typing it would, then open the menu.
            if let textView = host.firstTextView() {
                textView.setSelectedRange(NSRange(location: 8, length: 0))
            }
            fixture.slash.update(text: "# 今日重点\n/", selectedRange: NSRange(location: 8, length: 0))
        }
        try renderAppearanceMenuMock("08-浅色-设置外观选项-示意")
        try renderPanel("09-浅色-Markdown全样式", notes: [Self.markdownShowcase], placement: .floating,
                        floatingSize: CGSize(width: 520, height: 640)) { _ in
        } afterLayout: { fixture, host in
            // Select a few words so the selection color shows; caret stays out of the code block.
            if let textView = host.firstTextView() {
                host.window?.makeFirstResponder(textView)
                let range = (textView.string as NSString).range(of: "正文 **加粗**")
                textView.setSelectedRange(range)
            }
        }
        try renderPanel("10-浅色-鼠标靠近", placement: .notch) { fixture in
            fixture.drawer.dotsHover.isPanelHovered = true
            fixture.drawer.dotsHover.isBarHovered = true
            fixture.drawer.dotsHover.hoveredIndex = 2
        }
        try renderPanel("11-浅色-番茄钟进行中", placement: .floating, floatingSize: CGSize(width: 600, height: 330)) { fixture in
            fixture.drawer.focusTimer.start(title: "定浅色主题")
        }
        try renderSnapHint("12-浅色-吸回刘海提示")
        try renderPanel("13-浅色-空白笔记占位", current: 3, placement: .floating)
        // Opened dark, switched to light while showing: content, caret and links follow.
        try renderPanel("14-深色切到浅色-不重开", notes: [Self.markdownShowcase], mode: .dark, placement: .floating,
                        floatingSize: CGSize(width: 520, height: 640)) { _ in
        } afterLayout: { fixture, host in
            if let textView = host.firstTextView() {
                host.window?.makeFirstResponder(textView)
                textView.setSelectedRange((textView.string as NSString).range(of: "正文 **加粗**"))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            fixture.settings.appearanceMode = .light
            host.window?.appearance = NSAppearance(named: .aqua)
        }
    }
}

private extension NSView {
    func firstTextView() -> NSTextView? {
        if let match = self as? NSTextView { return match }
        for subview in subviews {
            if let match = subview.firstTextView() { return match }
        }
        return nil
    }
}
