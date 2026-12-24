import AppKit
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class ToolbarTestSleepGuardStub: SystemSleepGuardControlling {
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

private final class ToolbarTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct MarkdownToolbarLayoutTests {
    nonisolated private static let snapshotDirectory = ProcessInfo.processInfo.environment["NOTCH_TOOLBAR_SNAPSHOT_DIR"]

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

    private func makeFixture(
        text: String,
        mode: AppearanceMode = .dark,
        language: AppLanguage = .chinese
    ) throws -> Fixture {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolbarLayoutTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.Toolbar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ToolbarTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ToolbarTestLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = language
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

    private struct RenderedToolbarMeasurement {
        let naturalFittingSize: CGSize
        let minimumFittingSize: CGSize
        let bitmap: NSBitmapImageRep
        let boundsSize: CGSize
    }

    private func renderAndMeasureToolbar(
        fixture: Fixture,
        width: CGFloat,
        isPinned: Bool,
        timerActive: Bool
    ) throws -> RenderedToolbarMeasurement {
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = isPinned
        fixture.drawer.floatingSize = isPinned ? CGSize(width: width, height: 260) : nil
        if timerActive {
            fixture.drawer.focusTimer.start()
        } else {
            fixture.drawer.focusTimer.stop()
        }

        let size = NSSize(width: width, height: NotebookContentLayoutMetrics.markdownToolbarHeight)
        let toolbar = MarkdownShortcutToolbar(
            store: fixture.store,
            settingsStore: fixture.settings,
            workspaceState: fixture.workspace,
            drawerState: fixture.drawer,
            editorInteractionState: fixture.editor,
            drawerSize: size
        )
        .background(fixture.settings.theme.palette.footerSurface)
        .notchTheme(fixture.settings.theme)
        .environment(\.locale, fixture.settings.language.locale)

        let controller = NSHostingController(rootView: AnyView(toolbar))
        let host = controller.view
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: fixture.settings.theme.appearanceName)
        window.contentView = host
        defer { window.contentView = nil }

        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        host.layoutSubtreeIfNeeded()

        let naturalFitting = host.fittingSize
        let minFitting = controller.sizeThatFits(in: CGSize(width: 0, height: size.height))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return RenderedToolbarMeasurement(
            naturalFittingSize: naturalFitting,
            minimumFittingSize: minFitting,
            bitmap: rep,
            boundsSize: size
        )
    }

    /// Counts pixels in a point-space rect whose luminance differs from the toolbar background.
    private func visibleInkPixelCount(
        in bitmap: NSBitmapImageRep,
        boundsSize: CGSize,
        rect: CGRect
    ) -> Int {
        let scaleX = CGFloat(bitmap.pixelsWide) / max(boundsSize.width, 1)
        let scaleY = CGFloat(bitmap.pixelsHigh) / max(boundsSize.height, 1)
        let bgColor = bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB)
        let bgR = bgColor?.redComponent ?? 0
        let bgG = bgColor?.greenComponent ?? 0
        let bgB = bgColor?.blueComponent ?? 0

        let minPx = max(0, Int(floor(rect.minX * scaleX)))
        let maxPx = min(bitmap.pixelsWide - 1, Int(ceil(rect.maxX * scaleX)))
        let minPy = max(0, Int(floor(rect.minY * scaleY)))
        let maxPy = min(bitmap.pixelsHigh - 1, Int(ceil(rect.maxY * scaleY)))
        guard minPx <= maxPx && minPy <= maxPy else { return 0 }

        var inkPixels = 0
        for y in minPy...maxPy {
            for x in minPx...maxPx {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let diff = abs(c.redComponent - bgR) + abs(c.greenComponent - bgG) + abs(c.blueComponent - bgB)
                if diff > 0.08 {
                    inkPixels += 1
                }
            }
        }
        return inkPixels
    }

    private func verifyAllNineFormattingButtonsRenderedWithoutOverflow(
        width: CGFloat,
        isPinned: Bool,
        text: String,
        timerActive: Bool
    ) throws -> RenderedToolbarMeasurement {
        let fixture = try makeFixture(text: text, mode: .dark, language: .chinese)
        defer {
            fixture.drawer.focusTimer.stop()
            fixture.cleanup()
        }
        let result = try renderAndMeasureToolbar(
            fixture: fixture,
            width: width,
            isPinned: isPinned,
            timerActive: timerActive
        )

        // Full untruncated natural width must fit strictly within toolbar width (no overflow, no clipping).
        #expect(
            result.naturalFittingSize.width <= width,
            "Toolbar overflowed width \(width): naturalFitting=\(result.naturalFittingSize.width) (pinned=\(isPinned), timer=\(timerActive))"
        )
        #expect(
            result.minimumFittingSize.width <= width,
            "Toolbar minimum width overflowed \(width): minFitting=\(result.minimumFittingSize.width) (pinned=\(isPinned), timer=\(timerActive))"
        )

        // All 9 formatting buttons occupy x = 12 + i*(24+2), width 24. Each slot must render visible icon pixels.
        for index in 0..<MarkdownCommand.allCases.count {
            let slotX = 12 + CGFloat(index) * 26
            let slot = CGRect(x: slotX, y: 2, width: 24, height: result.boundsSize.height - 4)
            let ink = visibleInkPixelCount(in: result.bitmap, boundsSize: result.boundsSize, rect: slot)
            #expect(
                ink > 0,
                "Formatting button #\(index) (\(MarkdownCommand.allCases[index].id)) was not rendered at width \(width) (pinned=\(isPinned), timer=\(timerActive))"
            )
        }

        // Rightmost Settings gear button occupies [width - 12 - 28, width - 12] and must not be clipped.
        let settingsSlot = CGRect(x: width - 40, y: 2, width: 28, height: result.boundsSize.height - 4)
        let settingsInk = visibleInkPixelCount(in: result.bitmap, boundsSize: result.boundsSize, rect: settingsSlot)
        #expect(settingsInk > 0, "Right-side Settings control was clipped or missing at width \(width)")

        return result
    }

    @Test func formattingButtonsAlwaysVisibleAndFitAtFloating420AndNotch400() throws {
        // Floating 420: empty note, with content, and with Pomodoro countdown running.
        let floatEmpty = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 420, isPinned: true, text: "", timerActive: false)
        let floatContent = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 420, isPinned: true, text: "悬浮窗测试内容", timerActive: false)
        let floatTimer = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 420, isPinned: true, text: "悬浮窗测试内容", timerActive: true)
        #expect(floatEmpty.naturalFittingSize.width == floatContent.naturalFittingSize.width)
        #expect(floatTimer.naturalFittingSize.width > floatContent.naturalFittingSize.width)
        #expect(floatTimer.naturalFittingSize.width <= 420)

        // Notch 420 and minimum custom width 400: idle and with Pomodoro countdown running.
        let notch420Idle = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 420, isPinned: false, text: "刘海态测试内容", timerActive: false)
        let notch420Timer = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 420, isPinned: false, text: "刘海态测试内容", timerActive: true)
        let notch400Idle = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 400, isPinned: false, text: "刘海态最窄测试内容", timerActive: false)
        let notch400Timer = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(width: 400, isPinned: false, text: "刘海态最窄测试内容", timerActive: true)
        #expect(notch420Idle.naturalFittingSize.width == notch400Idle.naturalFittingSize.width)
        #expect(notch420Timer.naturalFittingSize.width == notch400Timer.naturalFittingSize.width)
        #expect(notch400Timer.naturalFittingSize.width > notch400Idle.naturalFittingSize.width)
        #expect(notch400Timer.naturalFittingSize.width <= 400)
    }

    @Test func narrowToolbarNeverClipsSettingsDuringPauseOrStopConfirmation() throws {
        for (width, isPinned) in [(CGFloat(400), false), (CGFloat(420), true), (CGFloat(480), false)] {
            for mode in [AppearanceMode.dark, .light] {
                let fixture = try makeFixture(text: "# 窄底栏测试", mode: mode, language: .chinese)
                defer {
                    fixture.drawer.focusTimer.stop()
                    fixture.cleanup()
                }
                fixture.drawer.isExpanded = true
                fixture.drawer.revealProgress = 1
                fixture.drawer.isPinned = isPinned
                fixture.drawer.floatingSize = isPinned ? CGSize(width: width, height: 260) : nil
                fixture.drawer.focusTimer.start()
                fixture.drawer.focusTimer.togglePause()
                fixture.drawer.focusTimer.requestStop()
                #expect(fixture.drawer.focusTimer.isConfirmingStop)

                let size = NSSize(width: width, height: NotebookContentLayoutMetrics.markdownToolbarHeight)
                let toolbar = MarkdownShortcutToolbar(
                    store: fixture.store,
                    settingsStore: fixture.settings,
                    workspaceState: fixture.workspace,
                    drawerState: fixture.drawer,
                    editorInteractionState: fixture.editor,
                    drawerSize: size
                )
                .background(fixture.settings.theme.palette.footerSurface)
                .notchTheme(fixture.settings.theme)
                .environment(\.locale, fixture.settings.language.locale)

                let controller = NSHostingController(rootView: AnyView(toolbar))
                let host = controller.view
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(
                    contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: fixture.settings.theme.appearanceName)
                window.contentView = host
                defer { window.contentView = nil }

                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.06))
                host.layoutSubtreeIfNeeded()

                #expect(
                    host.fittingSize.width <= width,
                    "Confirming stop overflowed width \(width) (pinned=\(isPinned), mode=\(mode)): \(host.fittingSize.width)"
                )
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let settingsSlot = CGRect(x: width - 40, y: 2, width: 28, height: size.height - 4)
                let settingsInk = visibleInkPixelCount(in: rep, boundsSize: size, rect: settingsSlot)
                #expect(settingsInk > 0, "Settings button clipped during stop confirmation at width \(width)")
            }
        }
    }

    @Test func characterCountAppearsOnlyWhenWideEnoughWithoutSqueezingButtons() throws {
        let longText = String(repeating: "测", count: 10_000)

        let floatThreshold = MarkdownShortcutToolbar.characterCountMinWidth(isPinned: true)
        let notchThreshold = MarkdownShortcutToolbar.characterCountMinWidth(isPinned: false)
        #expect(floatThreshold > 420)
        #expect(notchThreshold > 420)

        // Floating: hidden just below threshold (no squeezing), shown cleanly at threshold even with active timer + 5-digit count.
        let floatBelow = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(
            width: floatThreshold - 1,
            isPinned: true,
            text: longText,
            timerActive: true
        )
        let floatAt = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(
            width: floatThreshold,
            isPinned: true,
            text: longText,
            timerActive: true
        )
        // Showing "10000 字" + trailing padding adds ~55pt to natural width, while still fitting cleanly within threshold.
        #expect(floatAt.naturalFittingSize.width - floatBelow.naturalFittingSize.width >= 40)
        #expect(floatAt.naturalFittingSize.width <= floatThreshold - 12)

        // Notch: hidden just below threshold, shown cleanly at threshold even with active timer + 5-digit count.
        let notchBelow = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(
            width: notchThreshold - 1,
            isPinned: false,
            text: longText,
            timerActive: true
        )
        let notchAt = try verifyAllNineFormattingButtonsRenderedWithoutOverflow(
            width: notchThreshold,
            isPinned: false,
            text: longText,
            timerActive: true
        )
        #expect(notchAt.naturalFittingSize.width - notchBelow.naturalFittingSize.width >= 40)
        #expect(notchAt.naturalFittingSize.width <= notchThreshold - 12)
    }

    // MARK: - Isolated Screenshot Generator (Dark & Light)

    private func renderPanelSnapshot(
        name: String,
        directory: String,
        mode: AppearanceMode,
        isPinned: Bool,
        width: CGFloat,
        height: CGFloat,
        text: String,
        timerActive: Bool
    ) throws {
        let fixture = try makeFixture(text: text, mode: mode, language: .chinese)
        defer {
            fixture.drawer.focusTimer.stop()
            fixture.cleanup()
        }

        let sizePreference = DrawerSizePreference(
            preset: .custom,
            customSize: NSSize(width: width, height: height)
        )
        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32),
            sizePreference: sizePreference
        )
        let drawer = fixture.drawer
        drawer.isExpanded = true
        drawer.revealProgress = 1
        drawer.isPinned = isPinned
        let panelSize = CGSize(width: width, height: height)
        drawer.floatingSize = isPinned ? panelSize : nil
        if timerActive {
            drawer.focusTimer.start()
        }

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

        let canvas = CGSize(width: panelSize.width + 80, height: panelSize.height + 64)
        let topPadding: CGFloat = isPinned ? 28 : 0
        let backdrop = mode == .dark
            ? Color(hex: 0x22201E)
            : Color(hex: 0xC6C0B5)

        let root = ZStack(alignment: .top) {
            backdrop
            if !isPinned {
                Color.black
                    .frame(height: layout.compactSize.height)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            notebook
                .shadow(color: Color.black.opacity(mode == .dark ? 0.45 : 0.22), radius: 14, y: 6)
                .padding(.top, topPadding)
        }
        .frame(width: canvas.width, height: canvas.height)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: canvas)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: canvas.width, height: canvas.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: fixture.settings.theme.appearanceName)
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

    @Test(.enabled(if: snapshotDirectory != nil))
    func renderToolbarAcceptanceSnapshots() throws {
        guard let directory = Self.snapshotDirectory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        let sampleContent = """
        # 测试笔记
        - [ ] 核对 420 宽悬浮窗底栏
        - [ ] 核对番茄钟倒计时布局
        - [x] 验证 400 宽刘海态不溢出
        """

        let themes: [(prefix: String, mode: AppearanceMode, startIndex: Int)] = [
            ("深色", .dark, 1),
            ("浅色", .light, 6)
        ]

        for theme in themes {
            let n = theme.startIndex
            try renderPanelSnapshot(
                name: String(format: "%02d-%@-悬浮窗420-空笔记", n, theme.prefix),
                directory: directory,
                mode: theme.mode,
                isPinned: true,
                width: 420,
                height: 240,
                text: "",
                timerActive: false
            )
            try renderPanelSnapshot(
                name: String(format: "%02d-%@-悬浮窗420-有内容", n + 1, theme.prefix),
                directory: directory,
                mode: theme.mode,
                isPinned: true,
                width: 420,
                height: 260,
                text: sampleContent,
                timerActive: false
            )
            try renderPanelSnapshot(
                name: String(format: "%02d-%@-悬浮窗420-番茄钟计时中", n + 2, theme.prefix),
                directory: directory,
                mode: theme.mode,
                isPinned: true,
                width: 420,
                height: 260,
                text: sampleContent,
                timerActive: true
            )
            try renderPanelSnapshot(
                name: String(format: "%02d-%@-刘海态420", n + 3, theme.prefix),
                directory: directory,
                mode: theme.mode,
                isPinned: false,
                width: 420,
                height: 340,
                text: sampleContent,
                timerActive: true
            )
            try renderPanelSnapshot(
                name: String(format: "%02d-%@-刘海态400", n + 4, theme.prefix),
                directory: directory,
                mode: theme.mode,
                isPinned: false,
                width: 400,
                height: 340,
                text: sampleContent,
                timerActive: true
            )
        }
    }
}
