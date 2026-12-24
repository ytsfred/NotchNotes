import AppKit
import SwiftUI
import Testing
@testable import NotchNotes

private final class BarSnapLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Captures zoomed bottom-bar and full-panel snapshots across all acceptance scenarios.
/// Skipped unless NOTCH_BOTTOM_BAR_SNAPSHOT_DIR is set.
@Suite(.serialized)
@MainActor
struct BottomBarSnapshotTests {
    nonisolated private static let outputDir = ProcessInfo.processInfo.environment["NOTCH_BOTTOM_BAR_SNAPSHOT_DIR"]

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
        text: String,
        mode: AppearanceMode,
        now: @escaping () -> Date = Date.init
    ) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarSnap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.BarSnap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("收整刘海笔记底栏细节")
        if let first = goalStore.todos.first {
            goalStore.updateTodoText("统一右侧图标尺寸与悬停态", for: first.id)
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: BarSnapLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let timer = FocusTimer(focusMinutes: 25, now: now, chime: {})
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

    private func renderToBitmap<V: View>(
        _ view: V,
        size: CGSize,
        appearance: NSAppearance.Name,
        wait: TimeInterval = 0.20
    ) throws -> NSBitmapImageRep {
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
        return rep
    }

    /// Saves a crisp upscaled PNG (nearest/high-DPI) so bottom-bar icons are clearly inspectable.
    private func saveBitmap(_ rep: NSBitmapImageRep, scale: CGFloat = 1, to path: URL) throws {
        if scale <= 1.01 {
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: path)
            return
        }
        guard let cg = rep.cgImage else { return }
        let outW = Int((CGFloat(cg.width) * scale).rounded())
        let outH = Int((CGFloat(cg.height) * scale).rounded())
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        guard let scaled = ctx.makeImage() else { return }
        let outRep = NSBitmapImageRep(cgImage: scaled)
        let data = try #require(outRep.representation(using: .png, properties: [:]))
        try data.write(to: path)
    }

    private func renderPanelAndZoomedBar(
        name: String,
        directory: URL,
        mode: AppearanceMode,
        width: CGFloat,
        height: CGFloat,
        isPinned: Bool,
        isRightEdgeDocked: Bool = false,
        showingGoalPage: Bool = false,
        text: String,
        timerRunning: Bool = false,
        confirmingStop: Bool = false
    ) throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let fixture = try makeFixture(text: text, mode: mode, now: { now })
        defer { fixture.cleanup() }

        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32),
            sizePreference: DrawerSizePreference(preset: .custom, customSize: NSSize(width: width, height: height))
        )
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = isPinned
        fixture.drawer.isRightEdgeDocked = isRightEdgeDocked
        fixture.drawer.isShowingGoalPage = showingGoalPage
        fixture.drawer.floatingSize = isPinned ? CGSize(width: width, height: height) : nil
        if timerRunning {
            fixture.drawer.focusTimer.start()
            now += 7 * 60 + 18
            fixture.drawer.focusTimer.refresh()
            if confirmingStop {
                fixture.drawer.focusTimer.requestStop()
            }
        }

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

        let panelRep = try renderToBitmap(
            notebook,
            size: CGSize(width: width, height: height),
            appearance: fixture.settings.theme.appearanceName,
            wait: 0.25
        )
        try saveBitmap(panelRep, scale: 1, to: directory.appendingPathComponent("\(name)-panel.png"))

        // Crop bottom 40pt (divider + bottom bar + floating resize grip) and upscale 3x for crisp icon inspection.
        if let cg = panelRep.cgImage {
            let scaleY = CGFloat(cg.height) / height
            let barHeightPx = Int((40 * scaleY).rounded())
            let cropRect = CGRect(x: 0, y: cg.height - barHeightPx, width: cg.width, height: barHeightPx)
            if let cropped = cg.cropping(to: cropRect) {
                let barRep = NSBitmapImageRep(cgImage: cropped)
                try saveBitmap(barRep, scale: 2.0, to: directory.appendingPathComponent("\(name)-bar.png"))
            }
        }
    }

    private func renderToolbarHoverStrip(
        name: String,
        directory: URL,
        mode: AppearanceMode,
        previewHover: ToolbarPreviewHoverTarget?
    ) throws {
        let fixture = try makeFixture(text: "# 悬停态核验\n用于确认四个右侧图标悬停底色一致。", mode: mode)
        defer { fixture.cleanup() }

        let width: CGFloat = 580
        let height = NotebookContentLayoutMetrics.markdownToolbarHeight
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = true
        fixture.drawer.isRightEdgeDocked = false
        fixture.drawer.floatingSize = CGSize(width: width, height: 220)

        let toolbar = MarkdownShortcutToolbar(
            store: fixture.store,
            settingsStore: fixture.settings,
            workspaceState: fixture.workspace,
            drawerState: fixture.drawer,
            editorInteractionState: fixture.editor,
            drawerSize: NSSize(width: width, height: height)
        )
        .frame(width: width, height: height)
        .background(fixture.settings.theme.palette.footerSurface)
        .notchTheme(fixture.settings.theme)
        .environment(\.toolbarPreviewHoverTarget, previewHover)
        .environment(\.locale, fixture.settings.language.locale)

        let rep = try renderToBitmap(
            toolbar,
            size: CGSize(width: width, height: height),
            appearance: fixture.settings.theme.appearanceName,
            wait: 0.12
        )
        // Save right half (character count + all 5 right-side icons) zoomed 3x for pixel-level hover inspection.
        if let cg = rep.cgImage {
            let cropX = Int(CGFloat(cg.width) * 0.56)
            let cropRect = CGRect(x: cropX, y: 0, width: cg.width - cropX, height: cg.height)
            if let cropped = cg.cropping(to: cropRect) {
                try saveBitmap(NSBitmapImageRep(cgImage: cropped), scale: 3.0, to: directory.appendingPathComponent("\(name).png"))
            }
        }
    }

    @Test(.enabled(if: outputDir != nil))
    func captureBottomBarScenarios() throws {
        guard let dirPath = Self.outputDir else { return }
        let directory = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let sampleNote = "# 随手记\n今天把底栏的图标、对比度和快捷键提示都收整干净。"

        for (tag, mode) in [("dark", AppearanceMode.dark), ("light", AppearanceMode.light)] {
            // 1. 刘海展开（含字数 580pt，计时前 & 计时中）
            try renderPanelAndZoomedBar(
                name: "01-notch-idle-\(tag)",
                directory: directory,
                mode: mode,
                width: 580,
                height: 240,
                isPinned: false,
                text: sampleNote,
                timerRunning: false
            )
            try renderPanelAndZoomedBar(
                name: "02-notch-running-\(tag)",
                directory: directory,
                mode: mode,
                width: 580,
                height: 240,
                isPinned: false,
                text: sampleNote,
                timerRunning: true
            )

            // 2. 悬浮窗（含字数 580pt 展示高度复位按钮，计时前 & 计时中）
            try renderPanelAndZoomedBar(
                name: "03-floating-idle-\(tag)",
                directory: directory,
                mode: mode,
                width: 580,
                height: 220,
                isPinned: true,
                text: sampleNote,
                timerRunning: false
            )
            try renderPanelAndZoomedBar(
                name: "04-floating-running-\(tag)",
                directory: directory,
                mode: mode,
                width: 580,
                height: 220,
                isPinned: true,
                text: sampleNote,
                timerRunning: true
            )

            // 3. 右侧贴边（隐藏高度复位按钮）
            try renderPanelAndZoomedBar(
                name: "05-right-edge-\(tag)",
                directory: directory,
                mode: mode,
                width: 480,
                height: 220,
                isPinned: true,
                isRightEdgeDocked: true,
                text: sampleNote,
                timerRunning: false
            )

            // 4. 目标页
            try renderPanelAndZoomedBar(
                name: "06-goal-page-\(tag)",
                directory: directory,
                mode: mode,
                width: 480,
                height: 240,
                isPinned: false,
                showingGoalPage: true,
                text: sampleNote,
                timerRunning: false
            )

            // 5. 空笔记（占位符对比度）
            try renderPanelAndZoomedBar(
                name: "07-empty-note-\(tag)",
                directory: directory,
                mode: mode,
                width: 480,
                height: 200,
                isPinned: false,
                text: "",
                timerRunning: false
            )

            // 6. 窄窗 400pt 刘海 & 420pt 悬浮（计时中 + 结束确认态）
            try renderPanelAndZoomedBar(
                name: "08-narrow400-confirm-\(tag)",
                directory: directory,
                mode: mode,
                width: 400,
                height: 220,
                isPinned: false,
                text: sampleNote,
                timerRunning: true,
                confirmingStop: true
            )
            try renderPanelAndZoomedBar(
                name: "09-narrow420-floating-confirm-\(tag)",
                directory: directory,
                mode: mode,
                width: 420,
                height: 220,
                isPinned: true,
                text: sampleNote,
                timerRunning: true,
                confirmingStop: true
            )
            // 7. 每个右侧图标悬停态（高度复位、分享、番茄钟未开始、齿轮）
            let hoverTargets: [(String, ToolbarPreviewHoverTarget?)] = [
                ("10-hover-none", nil),
                ("11-hover-height-reset", .heightReset),
                ("12-hover-share", .share),
                ("13-hover-focus-idle", .focusStart),
                ("14-hover-settings", .settings)
            ]
            for (prefix, target) in hoverTargets {
                try renderToolbarHoverStrip(
                    name: "\(prefix)-\(tag)",
                    directory: directory,
                    mode: mode,
                    previewHover: target
                )
            }
        }

        // 8. 菜单栏右键菜单 & 齿轮设置菜单（基于真实 AppDelegate.makeStatusContextMenu 与 SettingsMenuModel.snapshot 渲染）
        try renderMenuSnapshots(directory: directory)
    }

    private func renderMenuSnapshots(directory: URL) throws {
        let fixture = try makeFixture(text: "# 菜单验收", mode: .dark)
        defer { fixture.cleanup() }
        let delegate = AppDelegate()
        delegate.settingsStoreOverrideForTesting = fixture.settings
        delegate.noteStoreOverrideForTesting = fixture.store

        let statusMenu = delegate.makeStatusContextMenu(language: .chinese)
        let statusRows: [(title: String, hasSubmenu: Bool, isSeparator: Bool, isSelected: Bool)] = statusMenu.items.map { item in
            (item.title, item.hasSubmenu, item.isSeparatorItem, item.state == .on)
        }
        let statusView = menuPreviewCard(title: "菜单栏右键菜单（AppDelegate.makeStatusContextMenu）", rows: statusRows)
        let statusHeight = CGFloat(statusRows.count) * 24 + 56
        let statusRep = try renderToBitmap(statusView, size: CGSize(width: 340, height: statusHeight), appearance: .darkAqua, wait: 0.12)
        try saveBitmap(statusRep, scale: 2.0, to: directory.appendingPathComponent("16-status-context-menu-zh.png"))

        let snapshot = SettingsMenuModel.snapshot(settingsStore: fixture.settings, noteStore: fixture.store, language: .chinese)
        var gearRows: [(title: String, hasSubmenu: Bool, isSeparator: Bool, isSelected: Bool)] = [
            (snapshot.openTriggerHeader, false, false, false)
        ]
        gearRows.append(contentsOf: snapshot.triggerOptions.map { ($0.title, false, false, $0.isSelected) })
        gearRows.append(("", false, true, false))
        gearRows.append((snapshot.windowSizeHeader, true, false, false))
        gearRows.append((snapshot.displayHeader, true, false, false))
        gearRows.append((snapshot.storageTitle, true, false, false))
        gearRows.append((snapshot.appearanceHeader, true, false, false))
        gearRows.append((snapshot.fontHeader, true, false, false))
        gearRows.append((snapshot.languageHeader, true, false, false))
        gearRows.append(("", false, true, false))
        gearRows.append((snapshot.launchAtLoginOption.title, false, false, snapshot.launchAtLoginOption.isSelected))
        gearRows.append((snapshot.installCLIOption.title, false, false, false))
        gearRows.append((snapshot.copyAgentSkillOption.title, false, false, false))
        gearRows.append(("", false, true, false))
        gearRows.append((snapshot.quitOption.title, false, false, false))

        let gearView = menuPreviewCard(title: "设置菜单（SettingsMenuModel.snapshot）", rows: gearRows)
        let gearHeight = CGFloat(gearRows.count) * 24 + 56
        let gearRep = try renderToBitmap(gearView, size: CGSize(width: 360, height: gearHeight), appearance: .darkAqua, wait: 0.12)
        try saveBitmap(gearRep, scale: 2.0, to: directory.appendingPathComponent("17-settings-menu-zh.png"))
    }

    private func menuPreviewCard(
        title: String,
        rows: [(title: String, hasSubmenu: Bool, isSeparator: Bool, isSelected: Bool)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.6))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    if row.isSeparator {
                        Divider()
                            .background(Color.white.opacity(0.14))
                            .padding(.vertical, 4)
                    } else {
                        HStack(spacing: 6) {
                            Text(row.isSelected ? "✓" : " ")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 14, alignment: .leading)
                            Text(row.title)
                                .font(.system(size: 13))
                                .lineLimit(1)
                            Spacer()
                            if row.hasSubmenu {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.55))
                            }
                        }
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                    }
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(white: 0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
        }
        .padding(14)
        .background(Color(white: 0.08))
    }
}
