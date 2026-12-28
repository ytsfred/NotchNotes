import AppKit
import SwiftUI
import Testing
@testable import NotchNotes

private final class LeanSnapshotLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct NotchLeanRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_LEAN_SNAPSHOT_DIR"]

    private static let notchSize = NSSize(width: 185, height: 32)
    private static let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)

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

    private func makeFixture(
        notes: [String],
        currentIndex: Int = 0,
        mode: AppearanceMode,
        now: @escaping () -> Date = Date.init
    ) throws -> Fixture {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchLeanSnapshots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.NotchLeanSnapshots.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(notes.first ?? "")
        for extra in notes.dropFirst() {
            store.addTab(text: extra, select: false)
        }
        if store.tabs.indices.contains(currentIndex) {
            store.selectTab(store.tabs[currentIndex].id)
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LeanSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let timer = FocusTimer(now: now, chime: {})
        return Fixture(
            store: store,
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

    /// 模拟真实 MacBook Pro 桌面背景 + 顶部菜单栏 + 185×32 物理刘海。
    @ViewBuilder
    private func desktopBackdrop(mode: AppearanceMode, width: CGFloat, height: CGFloat) -> some View {
        let gradientColors: [Color] = mode == .dark
            ? [
                Color(red: 0.14, green: 0.16, blue: 0.21),
                Color(red: 0.11, green: 0.13, blue: 0.17),
                Color(red: 0.16, green: 0.14, blue: 0.15)
            ]
            : [
                Color(red: 0.84, green: 0.86, blue: 0.89),
                Color(red: 0.79, green: 0.82, blue: 0.86),
                Color(red: 0.86, green: 0.83, blue: 0.79)
            ]
        LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing)
            .frame(width: width, height: height)
    }

    @ViewBuilder
    private func menuBarChrome(
        mode: AppearanceMode,
        width: CGFloat,
        highlightStatusIcon: Bool = false,
        drawNotchCutout: Bool = true
    ) -> some View {
        let barHeight = Self.notchSize.height
        let textColor = mode == .dark ? Color.white.opacity(0.88) : Color.black.opacity(0.82)
        let barFill = mode == .dark
            ? Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.72)
            : Color.white.opacity(0.56)

        ZStack(alignment: .top) {
            Rectangle()
                .fill(barFill)
                .frame(width: width, height: barHeight)

            HStack(spacing: 12) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 13, weight: .semibold))
                Text("访达")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("文件")
                    .font(.system(size: 12.5, weight: .regular))
                Text("编辑")
                    .font(.system(size: 12.5, weight: .regular))
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    ZStack {
                        if highlightStatusIcon {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(mode == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.14))
                                .frame(width: 26, height: 22)
                        }
                        Image(systemName: "note.text")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .frame(width: 26, height: 22)

                    Image(systemName: "wifi")
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "battery.75percent")
                        .font(.system(size: 13, weight: .medium))
                    Text("10:28")
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                }
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, 16)
            .frame(width: width, height: barHeight)

            if drawNotchCutout {
                physicalNotchCutout()
            }
        }
        .frame(width: width, height: barHeight, alignment: .top)
    }

    private func physicalNotchCutout() -> some View {
        UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 12,
            bottomTrailingRadius: 12,
            topTrailingRadius: 0,
            style: .continuous
        )
        .fill(Color.black)
        .frame(width: Self.notchSize.width, height: Self.notchSize.height)
        .overlay(alignment: .center) {
            Circle()
                .fill(Color(red: 0.08, green: 0.10, blue: 0.14))
                .frame(width: 6, height: 6)
                .overlay(
                    Circle()
                        .fill(Color(red: 0.14, green: 0.22, blue: 0.34).opacity(0.65))
                        .frame(width: 2.5, height: 2.5)
                )
        }
    }

    private func renderToPNG<V: View>(
        _ view: V,
        size: CGSize,
        appearance: NSAppearance.Name,
        wait: TimeInterval = 0.25,
        to url: URL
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
        RunLoop.current.run(until: Date().addingTimeInterval(wait))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)

        // Ensure 2x crisp Retina PNG output.
        let scale: CGFloat = 2.0
        let pixelW = Int((size.width * scale).rounded())
        let pixelH = Int((size.height * scale).rounded())
        let scaled = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        scaled.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: scaled)
        NSGraphicsContext.current?.imageInterpolation = .high
        rep.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()

        let data = try #require(scaled.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    private func renderNotebookScene(
        name: String,
        directory: URL,
        mode: AppearanceMode,
        notes: [String],
        bottomBarVisible: Bool
    ) throws {
        let fixture = try makeFixture(notes: notes, currentIndex: 0, mode: mode)
        defer { fixture.cleanup() }

        let layout = NotchGeometry.layout(
            screenFrame: Self.screenFrame,
            measuredNotchSize: Self.notchSize,
            sizePreference: fixture.settings.drawerSizePreference
        )
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = false

        let panelSize = layout.expandedSize
        let canvas = CGSize(width: max(panelSize.width + 380, 860), height: panelSize.height + 76)

        let notebook = NotebookView(
            store: fixture.store,
            settingsStore: fixture.settings,
            imageStore: fixture.imageStore,
            fileShelfStore: fixture.shelf,
            workspaceState: fixture.workspace,
            drawerState: fixture.drawer,
            editorInteractionState: fixture.editor,
            slashSession: fixture.slash,
            layout: layout
        )
        .frame(width: panelSize.width, height: panelSize.height)
        .environment(\.bottomBarPreviewVisible, bottomBarVisible)

        let scene = ZStack(alignment: .top) {
            desktopBackdrop(mode: mode, width: canvas.width, height: canvas.height)
            menuBarChrome(mode: mode, width: canvas.width, drawNotchCutout: false)
            notebook
                .shadow(color: Color.black.opacity(mode == .dark ? 0.45 : 0.20), radius: 18, y: 10)
            physicalNotchCutout()
        }
        .frame(width: canvas.width, height: canvas.height)

        try renderToPNG(
            scene,
            size: canvas,
            appearance: fixture.settings.theme.appearanceName,
            wait: 0.30,
            to: directory.appendingPathComponent(name + ".png")
        )
    }

    private func renderNotchCountdownScene(
        name: String,
        directory: URL,
        mode: AppearanceMode
    ) throws {
        var clock = Date(timeIntervalSince1970: 10_000)
        let fixture = try makeFixture(notes: [""], mode: mode, now: { clock })
        defer { fixture.cleanup() }

        fixture.drawer.focusTimer.start()
        clock += 8 * 60 + 25
        fixture.drawer.focusTimer.refresh()

        let layout = NotchGeometry.layout(
            screenFrame: Self.screenFrame,
            measuredNotchSize: Self.notchSize,
            sizePreference: fixture.settings.drawerSizePreference
        )
        let hotWidth = layout.notchSize.width + 2 * FocusTimer.wingWidth
        let hotHeight = layout.notchSize.height
        let canvas = CGSize(width: 740, height: 156)

        let compactNotch = CompactNotchView(
            focusTimer: fixture.drawer.focusTimer,
            layout: layout,
            settingsStore: fixture.settings,
            drawerState: fixture.drawer
        )
        .frame(width: hotWidth, height: hotHeight)

        let scene = ZStack(alignment: .top) {
            desktopBackdrop(mode: mode, width: canvas.width, height: canvas.height)
            menuBarChrome(mode: mode, width: canvas.width, drawNotchCutout: false)
            compactNotch
                .shadow(color: Color.black.opacity(0.28), radius: 10, y: 4)
            physicalNotchCutout()
        }
        .frame(width: canvas.width, height: canvas.height)

        try renderToPNG(
            scene,
            size: canvas,
            appearance: fixture.settings.theme.appearanceName,
            wait: 0.16,
            to: directory.appendingPathComponent(name + ".png")
        )
    }

    private struct MenuRowData: Identifiable {
        let id = UUID()
        let title: String
        let shortcut: String
        let hasSubmenu: Bool
        let isSeparator: Bool
        let isEnabled: Bool
        let isSelected: Bool
        let isHighlightedFocus: Bool
    }

    private func extractVisibleRows(from menu: NSMenu, focusActions: Set<Selector>) -> [MenuRowData] {
        menu.items.compactMap { item in
            if item.isHidden { return nil }
            if item.isSeparatorItem {
                return MenuRowData(
                    title: "",
                    shortcut: "",
                    hasSubmenu: false,
                    isSeparator: true,
                    isEnabled: false,
                    isSelected: false,
                    isHighlightedFocus: false
                )
            }
            var shortcut = ""
            if !item.keyEquivalent.isEmpty {
                let flags = item.keyEquivalentModifierMask
                if flags.contains(.control) { shortcut += "⌃" }
                if flags.contains(.option) { shortcut += "⌥" }
                if flags.contains(.shift) { shortcut += "⇧" }
                if flags.contains(.command) { shortcut += "⌘" }
                shortcut += item.keyEquivalent.uppercased()
            }
            let isFocus = item.action.map { focusActions.contains($0) } ?? false
            return MenuRowData(
                title: item.title,
                shortcut: shortcut,
                hasSubmenu: item.hasSubmenu,
                isSeparator: false,
                isEnabled: item.isEnabled,
                isSelected: item.state == .on,
                isHighlightedFocus: isFocus
            )
        }
    }

    @ViewBuilder
    private func nativeStyledMenuCard(
        rows: [MenuRowData],
        caption: String,
        mode: AppearanceMode
    ) -> some View {
        let isDark = mode == .dark
        let fill = isDark ? Color(red: 0.16, green: 0.16, blue: 0.17).opacity(0.96) : Color(red: 0.96, green: 0.96, blue: 0.97).opacity(0.97)
        let stroke = isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
        let primaryText = isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.88)
        let secondaryText = isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.42)
        let separator = isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)

        VStack(alignment: .leading, spacing: 6) {
            Text(caption)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isDark ? Color.white.opacity(0.62) : Color.black.opacity(0.55))
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    if row.isSeparator {
                        Rectangle()
                            .fill(separator)
                            .frame(height: 1)
                            .padding(.vertical, 5)
                            .padding(.horizontal, 10)
                    } else {
                        HStack(spacing: 8) {
                            Text(row.isSelected ? "✓" : "")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 11, alignment: .leading)
                            Text(row.title)
                                .font(.system(size: 12.5, weight: .regular))
                                .foregroundStyle(row.isEnabled ? primaryText : secondaryText)
                                .lineLimit(1)
                            Spacer(minLength: 10)
                            if !row.shortcut.isEmpty {
                                Text(row.shortcut)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundStyle(secondaryText)
                            }
                            if row.hasSubmenu {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(secondaryText)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 5)
            .frame(width: 252)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(stroke, lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.18), radius: 16, y: 8)
        }
    }

    private func renderMenuBarEntryScene(
        name: String,
        directory: URL,
        mode: AppearanceMode
    ) throws {
        var clock = Date(timeIntervalSince1970: 20_000)
        let fixture = try makeFixture(notes: [""], mode: mode, now: { clock })
        defer { fixture.cleanup() }

        let delegate = AppDelegate()
        delegate.settingsStoreOverrideForTesting = fixture.settings
        delegate.noteStoreOverrideForTesting = fixture.store
        delegate.focusTimerOverrideForTesting = fixture.drawer.focusTimer

        let focusActions: Set<Selector> = [
            #selector(AppDelegate.toggleFocusStartOrStopFromMenu),
            #selector(AppDelegate.toggleFocusPauseFromMenu),
            #selector(AppDelegate.repeatFocusFromMenu)
        ]

        // 1. 闲时菜单（真实 AppDelegate.makeStatusContextMenu）
        let idleMenu = delegate.makeStatusContextMenu(language: .chinese)
        let idleRows = extractVisibleRows(from: idleMenu, focusActions: focusActions)

        // 2. 专注中菜单（真实 menuNeedsUpdate 刷新）
        fixture.drawer.focusTimer.start()
        clock += 8 * 60 + 25
        fixture.drawer.focusTimer.refresh()
        let runningMenu = delegate.makeStatusContextMenu(language: .chinese)
        delegate.menuNeedsUpdate(runningMenu)
        let runningRows = extractVisibleRows(from: runningMenu, focusActions: focusActions)

        let canvas = CGSize(width: 740, height: 470)
        let scene = ZStack(alignment: .top) {
            desktopBackdrop(mode: mode, width: canvas.width, height: canvas.height)
            menuBarChrome(mode: mode, width: canvas.width, highlightStatusIcon: true, drawNotchCutout: true)

            HStack(alignment: .top, spacing: 26) {
                nativeStyledMenuCard(rows: idleRows, caption: "闲时 · 右键菜单栏图标", mode: mode)
                nativeStyledMenuCard(rows: runningRows, caption: "专注中 · 右键菜单栏图标", mode: mode)
            }
            .padding(.top, Self.notchSize.height + 16)
        }
        .frame(width: canvas.width, height: canvas.height)

        try renderToPNG(
            scene,
            size: canvas,
            appearance: fixture.settings.theme.appearanceName,
            wait: 0.16,
            to: directory.appendingPathComponent(name + ".png")
        )
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderLeanAcceptanceSnapshots() throws {
        guard let dirPath = Self.outputDirectory else { return }
        let directory = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let sampleNote = """
        # 周末随手记
        拉下刘海就是一张干净的纸，随时记两句。

        - [ ] 给刘海笔记把多余功能都收掉
        - [x] 普通笔记里的手写勾选框保留
        - [ ] 番茄钟放到菜单栏和快捷键，安静贴着刘海走
        """

        let themes: [(label: String, mode: AppearanceMode)] = [
            ("深色", .dark),
            ("浅色", .light)
        ]

        for theme in themes {
            // 1. 刚拉下的空白笔记（默认隐藏底栏）
            try renderNotebookScene(
                name: "01-空白笔记-\(theme.label)",
                directory: directory,
                mode: theme.mode,
                notes: [""],
                bottomBarVisible: false
            )

            // 2. 有内容的笔记（默认隐藏底栏，多篇圆点可见）
            try renderNotebookScene(
                name: "02-有内容笔记-\(theme.label)",
                directory: directory,
                mode: theme.mode,
                notes: [sampleNote, "# 灵感碎片\n少即是多。", "# 书摘\n简单比复杂更难。"],
                bottomBarVisible: false
            )

            // 3. 底栏需要出现时的样子（鼠标移到底部淡入）
            try renderNotebookScene(
                name: "03-底栏出现-\(theme.label)",
                directory: directory,
                mode: theme.mode,
                notes: [sampleNote, "# 灵感碎片\n少即是多。", "# 书摘\n简单比复杂更难。"],
                bottomBarVisible: true
            )

            // 4. 番茄钟运行时刘海边上的倒计时
            try renderNotchCountdownScene(
                name: "04-番茄钟刘海倒计时-\(theme.label)",
                directory: directory,
                mode: theme.mode
            )

            // 5. 菜单栏入口（闲时 & 专注中，带真实刘海和菜单栏）
            try renderMenuBarEntryScene(
                name: "05-菜单栏入口-\(theme.label)",
                directory: directory,
                mode: theme.mode
            )
        }
    }
}
