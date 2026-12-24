import AppKit
@testable import MarkdownEngine
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class NoNotchSleepGuardStub: SystemSleepGuardControlling {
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

private final class NoNotchLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct NoNotchTopLayoutTests {
    private static let notchedDisplay = DisplayMetrics(
        displayID: 701,
        frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
        measuredNotchSize: NSSize(width: 185, height: 32),
        isBuiltIn: true,
        isMain: true
    )

    private static let noNotchBuiltIn = DisplayMetrics(
        displayID: 702,
        frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NSRect(x: 0, y: 40, width: 1440, height: 836),
        measuredNotchSize: .zero,
        isBuiltIn: true,
        isMain: true
    )

    private static let externalDisplayRight = DisplayMetrics(
        displayID: 703,
        frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1416),
        measuredNotchSize: .zero,
        isBuiltIn: false,
        isMain: false
    )

    private struct Env {
        let controller: NotchPanelController
        let store: NoteStore
        let settings: AppSettingsStore
        let defaults: UserDefaults
        let suiteName: String
        let editorState: EditorInteractionState
        let cleanup: @MainActor () -> Void
    }

    private func makeEnv(
        initialNotes: [String] = ["# 笔记一\n内容", "# 笔记二\n第二篇", "# 笔记三\n第三篇"],
        triggerMode: TriggerMode = .hover,
        preset: DrawerSizePreset = .medium,
        mode: AppearanceMode = .light,
        displays: [DisplayMetrics],
        pointer: @escaping () -> NSPoint = { .zero }
    ) throws -> Env {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoNotchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let suiteName = "NotchNotesTests.NoNotch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        store.updateText(initialNotes[0])
        for note in initialNotes.dropFirst() {
            store.addTab(text: note, select: false)
        }
        store.selectTab(store.tabs[0].id)

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: NoNotchSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: NoNotchLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode
        settings.triggerMode = triggerMode
        settings.drawerSizePreset = preset

        let shelf = FileShelfStore(defaults: defaults)
        let editorState = EditorInteractionState()
        let slash = SlashCommandSession()
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: shelf,
            editorInteractionState: editorState,
            slashSession: slash,
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: pointer,
            displaysProvider: { displays }
        )
        controller.goalStore.markOpenedTodayForTesting()

        return Env(
            controller: controller,
            store: store,
            settings: settings,
            defaults: defaults,
            suiteName: suiteName,
            editorState: editorState,
            cleanup: {
                controller.collapse(animated: false)
                controller.flush()
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: tempDir)
            }
        )
    }

    private func spin(_ milliseconds: Int = 80) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private func findEditor(in view: NSView?) -> NativeTextView? {
        guard let view else { return nil }
        if let tv = view as? NativeTextView { return tv }
        for sub in view.subviews {
            if let match = findEditor(in: sub) { return match }
        }
        return nil
    }

    private func renderNotebookBitmap(
        layout: NotchLayout,
        mode: AppearanceMode
    ) throws -> NSBitmapImageRep {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoNotchRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.NoNotchRender.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 测试标题\n正文内容")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: NoNotchSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: NoNotchLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1

        let view = NotebookView(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: layout
        )
        .frame(width: layout.expandedSize.width, height: layout.expandedSize.height)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: layout.expandedSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: settings.theme.appearanceName)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        return rep
    }

    private func sampleSRGBColor(in rep: NSBitmapImageRep, point: CGPoint, viewSize: CGSize) throws -> NSColor {
        let scaleX = CGFloat(rep.pixelsWide) / max(viewSize.width, 1)
        let scaleY = CGFloat(rep.pixelsHigh) / max(viewSize.height, 1)
        let px = min(max(Int((point.x * scaleX).rounded()), 0), rep.pixelsWide - 1)
        let py = min(max(Int((point.y * scaleY).rounded()), 0), rep.pixelsHigh - 1)
        let color = try #require(rep.colorAt(x: px, y: py))
        return try #require(color.usingColorSpace(.sRGB))
    }

    // MARK: - 1. Geometry: Menu bar height & auto-hide fallback & notched unchanged

    @Test func noNotchBuiltInUsesMenuBarHeightAndZeroTopInset() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 876) // 24pt menu bar
        let layout = NotchGeometry.layout(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            measuredNotchSize: .zero,
            sizePreference: .defaultPreference
        )
        let activation = NotchGeometry.activationFrame(for: layout, in: screenFrame)
        let metrics = NotebookContentLayoutMetrics(layout: layout, isFileShelfVisible: false, isPinned: false)

        #expect(layout.notchSize.height == 24)
        #expect(layout.compactSize.height == 24)
        #expect(activation.height == 24)
        #expect(activation.maxY == screenFrame.maxY)
        #expect(activation.minY == visibleFrame.maxY)
        #expect(metrics.toolbarTopPadding == NoteDotsStyle.floatingTopInset)
    }

    @Test func externalDisplay25ptMenuBarAndScaleBelowCameraMatchMenuBarHeight() {
        let externalFrame = NSRect(x: 1512, y: 0, width: 2560, height: 1440)
        let externalVisible = NSRect(x: 1512, y: 0, width: 2560, height: 1415) // 25pt menu bar
        let externalLayout = NotchGeometry.layout(
            screenFrame: externalFrame,
            visibleFrame: externalVisible,
            measuredNotchSize: .zero
        )
        #expect(externalLayout.notchSize.height == 25)
        #expect(externalLayout.compactSize.height == 25)
        #expect(NotchGeometry.activationFrame(for: externalLayout, in: externalFrame).height == 25)
        #expect(NotebookContentLayoutMetrics(layout: externalLayout, isFileShelfVisible: false).toolbarTopPadding == 0)

        // Scale to fit below built-in camera: logical screen starts below black letterbox, measuredNotchSize == .zero
        let scaledFrame = NSRect(x: 0, y: 0, width: 1512, height: 945)
        let scaledVisible = NSRect(x: 0, y: 0, width: 1512, height: 921) // 24pt menu bar
        let scaledLayout = NotchGeometry.layout(
            screenFrame: scaledFrame,
            visibleFrame: scaledVisible,
            measuredNotchSize: .zero
        )
        #expect(scaledLayout.notchSize.height == 24)
        #expect(scaledLayout.compactSize.height == 24)
        #expect(NotebookContentLayoutMetrics(layout: scaledLayout, isFileShelfVisible: false).toolbarTopPadding == 0)
    }

    @Test func autoHiddenMenuBarZeroInsetFallsBackToReasonableMinimumHeight() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Menu bar auto-hidden: visibleFrame.maxY == screenFrame.maxY (menuBarHeight == 0)
        let visibleFrame = NSRect(x: 0, y: 40, width: 1440, height: 860)
        let layout = NotchGeometry.layout(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            measuredNotchSize: .zero
        )
        let activation = NotchGeometry.activationFrame(for: layout, in: screenFrame)

        #expect(layout.notchSize.height >= 22)
        #expect(layout.notchSize.height <= 24)
        #expect(layout.compactSize.height == layout.notchSize.height)
        #expect(activation.height == layout.notchSize.height)
        #expect(NotebookContentLayoutMetrics(layout: layout, isFileShelfVisible: false).toolbarTopPadding == 0)
    }

    @Test func notchedScreenGeometryAndTopInsetRemainUnchanged() {
        let d = Self.notchedDisplay
        let layout = NotchGeometry.layout(
            screenFrame: d.frame,
            visibleFrame: d.visibleFrame,
            measuredNotchSize: d.measuredNotchSize
        )
        let metrics = NotebookContentLayoutMetrics(layout: layout, isFileShelfVisible: false, isPinned: false)

        #expect(layout.notchSize == NSSize(width: 185, height: 32))
        #expect(layout.compactSize == NSSize(width: 182, height: 32))
        #expect(layout.expandedSize == NSSize(width: 480, height: 408))
        #expect(metrics.toolbarTopPadding == 34)
    }

    // MARK: - 2. Expanded Panel Background: No Black Strip or Black Gradient When No Physical Notch

    @Test func noNotchExpandedPanelRemovesBlackStripAndGradientInLightAndDarkModes() throws {
        let noNotchLayout = NotchGeometry.layout(
            screenFrame: Self.noNotchBuiltIn.frame,
            visibleFrame: Self.noNotchBuiltIn.visibleFrame,
            measuredNotchSize: .zero
        )
        let notchedLayout = NotchGeometry.layout(
            screenFrame: Self.notchedDisplay.frame,
            visibleFrame: Self.notchedDisplay.visibleFrame,
            measuredNotchSize: Self.notchedDisplay.measuredNotchSize
        )

        // Light mode, no notch: top edge (y=6pt, x=80pt away from dots) must be warm paper (#F9F5EC), NOT black (#060606).
        let lightNoNotchRep = try renderNotebookBitmap(layout: noNotchLayout, mode: .light)
        let lightNoNotchTop = try sampleSRGBColor(in: lightNoNotchRep, point: CGPoint(x: 80, y: 6), viewSize: noNotchLayout.expandedSize)
        #expect(lightNoNotchTop.redComponent > 0.88, "Light no-notch top should be warm paper, got r=\(lightNoNotchTop.redComponent)")
        #expect(lightNoNotchTop.greenComponent > 0.85)
        #expect(lightNoNotchTop.blueComponent > 0.80)

        // Dark mode, no notch: top edge must match surfaceTop (~0.106, 0.098, 0.086), NOT notchBlack (~0.024).
        let darkNoNotchRep = try renderNotebookBitmap(layout: noNotchLayout, mode: .dark)
        let darkNoNotchTop = try sampleSRGBColor(in: darkNoNotchRep, point: CGPoint(x: 80, y: 6), viewSize: noNotchLayout.expandedSize)
        #expect(darkNoNotchTop.redComponent > 0.075, "Dark no-notch top should be surfaceTop without black gradient, got r=\(darkNoNotchTop.redComponent)")

        // Notched screen: light mode now fills warm paper all the way to the top edge (no black strip);
        // dark mode MUST keep the black-to-surface gradient.
        let lightNotchedRep = try renderNotebookBitmap(layout: notchedLayout, mode: .light)
        let lightNotchedTop = try sampleSRGBColor(in: lightNotchedRep, point: CGPoint(x: 80, y: 6), viewSize: notchedLayout.expandedSize)
        #expect(lightNotchedTop.redComponent > 0.88, "Light notched top should be warm paper, got r=\(lightNotchedTop.redComponent)")
        #expect(lightNotchedTop.greenComponent > 0.85)
        #expect(lightNotchedTop.blueComponent > 0.80)

        let darkNotchedRep = try renderNotebookBitmap(layout: notchedLayout, mode: .dark)
        let darkNotchedTop = try sampleSRGBColor(in: darkNotchedRep, point: CGPoint(x: 80, y: 6), viewSize: notchedLayout.expandedSize)
        #expect(darkNotchedTop.redComponent < 0.06, "Dark notched top must remain black gradient, got r=\(darkNotchedTop.redComponent)")
    }

    private func renderNotebookBitmap(
        layout: NotchLayout,
        mode: AppearanceMode,
        revealProgress: CGFloat
    ) throws -> NSBitmapImageRep {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoNotchAnimRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.NoNotchAnimRender.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 测试标题\n正文内容")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: NoNotchSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: NoNotchLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let drawer = DrawerState()
        drawer.isExpanded = revealProgress > 0
        drawer.revealProgress = revealProgress

        let view = NotebookView(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: layout
        )
        .frame(width: layout.expandedSize.width, height: layout.expandedSize.height)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: layout.expandedSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: settings.theme.appearanceName)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        return rep
    }

    private func renderCompactNotchBitmap(
        layout: NotchLayout,
        size: CGSize,
        mode: AppearanceMode,
        snapTargeted: Bool,
        timerActive: Bool
    ) throws -> NSBitmapImageRep {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoNotchCompactRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.NoNotchCompactRender.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: NoNotchSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: NoNotchLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let drawer = DrawerState()
        drawer.isNotchSnapTargeted = snapTargeted
        if timerActive {
            drawer.focusTimer.start(title: "专注计时")
        }
        defer { drawer.focusTimer.stop() }

        let view = CompactNotchView(
            focusTimer: drawer.focusTimer,
            layout: layout,
            settingsStore: settings,
            drawerState: drawer
        )
        .frame(width: size.width, height: size.height)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: settings.theme.appearanceName)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        return rep
    }

    @Test func notchedLightExpandedAndSnapHintUseSeamlessPaperWhileTimerStaysBlack() throws {
        let d = Self.notchedDisplay
        let notchedLayout = NotchGeometry.layout(
            screenFrame: d.frame,
            visibleFrame: d.visibleFrame,
            measuredNotchSize: d.measuredNotchSize
        )

        // 1. Expanded light notched panel fills warm paper all the way into both top corners (no black strip, no top rounded cutout).
        let lightRep = try renderNotebookBitmap(layout: notchedLayout, mode: .light)
        for samplePoint in [
            CGPoint(x: 4, y: 4),
            CGPoint(x: 80, y: 6),
            CGPoint(x: notchedLayout.expandedSize.width - 80, y: 6),
            CGPoint(x: notchedLayout.expandedSize.width - 4, y: 4)
        ] {
            let color = try sampleSRGBColor(in: lightRep, point: samplePoint, viewSize: notchedLayout.expandedSize)
            #expect(color.redComponent > 0.88, "Top point \(samplePoint) must be warm paper, got r=\(color.redComponent)")
            #expect(color.greenComponent > 0.85)
            #expect(color.blueComponent > 0.80)
        }
        // Top inset stays 34pt so dots/buttons/content remain below the physical notch.
        #expect(notchedLayout.dockedTopInset == 34)
        #expect(NotebookContentLayoutMetrics(layout: notchedLayout, isFileShelfVisible: false, isPinned: false).toolbarTopPadding == 34)

        // 2. Light snap-back hint on notched display has no black strip at the top edges beside the notch.
        let hintFrame = NotchGeometry.snapHintFrame(for: notchedLayout, in: d.frame, timing: false)
        let lightSnapRep = try renderCompactNotchBitmap(
            layout: notchedLayout,
            size: hintFrame.size,
            mode: .light,
            snapTargeted: true,
            timerActive: false
        )
        let lightSnapTopLeft = try sampleSRGBColor(in: lightSnapRep, point: CGPoint(x: 12, y: 10), viewSize: hintFrame.size)
        let lightSnapTopRight = try sampleSRGBColor(in: lightSnapRep, point: CGPoint(x: hintFrame.width - 12, y: 10), viewSize: hintFrame.size)
        #expect(lightSnapTopLeft.redComponent > 0.88, "Light notched snap hint top-left should be warm paper, got r=\(lightSnapTopLeft.redComponent)")
        #expect(lightSnapTopRight.redComponent > 0.88, "Light notched snap hint top-right should be warm paper, got r=\(lightSnapTopRight.redComponent)")

        // 3. Dark snap-back hint on notched display stays dark.
        let darkSnapRep = try renderCompactNotchBitmap(
            layout: notchedLayout,
            size: hintFrame.size,
            mode: .dark,
            snapTargeted: true,
            timerActive: false
        )
        let darkSnapTopLeft = try sampleSRGBColor(in: darkSnapRep, point: CGPoint(x: 12, y: 10), viewSize: hintFrame.size)
        #expect(darkSnapTopLeft.redComponent < 0.08, "Dark notched snap hint must stay dark, got r=\(darkSnapTopLeft.redComponent)")

        // 4. Collapsed Pomodoro timer bar stays black in light mode.
        let activation = NotchGeometry.activationFrame(for: notchedLayout, in: d.frame)
        let timerSize = CGSize(width: activation.width + 2 * FocusTimer.wingWidth, height: activation.height)
        let lightTimerRep = try renderCompactNotchBitmap(
            layout: notchedLayout,
            size: timerSize,
            mode: .light,
            snapTargeted: false,
            timerActive: true
        )
        let timerWing = try sampleSRGBColor(in: lightTimerRep, point: CGPoint(x: 12, y: 6), viewSize: timerSize)
        #expect(timerWing.redComponent < 0.05 && timerWing.greenComponent < 0.05 && timerWing.blueComponent < 0.05,
                "Collapsed Pomodoro bar must stay black in light mode")
    }

    @Test func notchedLightAnimationMidFramesAvoidBlackStripAndStayInsideNotchAtZero() throws {
        let d = Self.notchedDisplay
        let notchedLayout = NotchGeometry.layout(
            screenFrame: d.frame,
            visibleFrame: d.visibleFrame,
            measuredNotchSize: d.measuredNotchSize
        )
        let size = notchedLayout.expandedSize
        let midX = size.width / 2
        let notchHalfW = notchedLayout.notchSize.width / 2

        // At revealProgress = 0, nothing leaks outside the 185×32 hardware notch (no white flash).
        let p00Rep = try renderNotebookBitmap(layout: notchedLayout, mode: .light, revealProgress: 0)
        let outsideLeft = try sampleSRGBColor(in: p00Rep, point: CGPoint(x: midX - notchHalfW - 4, y: 16), viewSize: size)
        let outsideRight = try sampleSRGBColor(in: p00Rep, point: CGPoint(x: midX + notchHalfW + 4, y: 16), viewSize: size)
        let outsideBottom = try sampleSRGBColor(in: p00Rep, point: CGPoint(x: midX, y: notchedLayout.notchSize.height + 4), viewSize: size)
        #expect(outsideLeft.alphaComponent < 0.02, "p=0 must not leak paper left of notch, alpha=\(outsideLeft.alphaComponent)")
        #expect(outsideRight.alphaComponent < 0.02, "p=0 must not leak paper right of notch, alpha=\(outsideRight.alphaComponent)")
        #expect(outsideBottom.alphaComponent < 0.02, "p=0 must not leak paper below notch, alpha=\(outsideBottom.alphaComponent)")

        // During expand/collapse mid-frames, the expanding top wings beside the notch are warm paper, never a black strip.
        for progress in [CGFloat(0.15), CGFloat(0.35), CGFloat(0.65)] {
            let rep = try renderNotebookBitmap(layout: notchedLayout, mode: .light, revealProgress: progress)
            let visibleW = notchedLayout.compactSize.width + (size.width - notchedLayout.compactSize.width) * progress
            let leftWingX = midX - visibleW / 2 + 8
            let rightWingX = midX + visibleW / 2 - 8
            let leftWing = try sampleSRGBColor(in: rep, point: CGPoint(x: leftWingX, y: 10), viewSize: size)
            let rightWing = try sampleSRGBColor(in: rep, point: CGPoint(x: rightWingX, y: 10), viewSize: size)
            #expect(leftWing.redComponent > 0.88, "Mid-frame p=\(progress) left top wing should be warm paper, got r=\(leftWing.redComponent)")
            #expect(rightWing.redComponent > 0.88, "Mid-frame p=\(progress) right top wing should be warm paper, got r=\(rightWing.redComponent)")
        }
    }

    // MARK: - 3. Collapsed Hot Zone & Pomodoro Timer Match Menu Bar Height

    @Test func collapsedHotPanelAndPomodoroTimerMatchMenuBarHeightOnNoNotchDisplay() throws {
        let d = Self.noNotchBuiltIn
        let env = try makeEnv(
            triggerMode: .hover,
            displays: [d],
            pointer: { NSPoint(x: d.frame.midX, y: d.frame.midY) }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.showDocked()
        #expect(c.currentHotFrame.height == 24)
        #expect(c.currentHotFrame.maxY == d.frame.maxY)
        #expect(c.currentHotFrame.minY == d.visibleFrame.maxY)

        c.focusTimer.start(title: "专注计时")
        #expect(c.currentHotFrame.height == 24)
        #expect(c.currentHotFrame.width == 210 + 2 * FocusTimer.wingWidth)
        #expect(c.currentHotFrame.minY == d.visibleFrame.maxY)

        c.focusTimer.stop()
        #expect(c.currentHotFrame.height == 24)
        #expect(c.currentHotFrame.width == 210)
    }

    // MARK: - 4. Click Mode on No-Notch Screen: Dots Switch Notes, Blank Top Collapses / Drags Out

    @Test func clickModeNoNotchDotsSwitchNotesWhileBlankTopCollapsesAndDragsOut() async throws {
        let d = Self.noNotchBuiltIn
        let env = try makeEnv(
            triggerMode: .click,
            displays: [d],
            pointer: { NSPoint(x: d.frame.midX, y: d.frame.midY) }
        )
        defer { env.cleanup() }
        let c = env.controller
        c.expand(animated: false, activate: true)
        await spin(100)
        #expect(c.isExpanded)

        let frame = c.currentDrawerFrame
        let barCenterY = NoteDotsStyle.floatingTopInset + NoteDotsStyle.barHeight / 2
        let dotsLayout = NoteDotsLayout(
            count: env.store.tabs.count,
            current: 0,
            barWidth: frame.width,
            centerY: barCenterY
        )

        // Point directly on dot index 1 (inside the 210x24 top activation band!).
        let dot1Local = CGPoint(x: dotsLayout.dots[1].cell.midX, y: dotsLayout.dots[1].cell.midY)
        let dot1Screen = NSPoint(x: frame.minX + dot1Local.x, y: frame.maxY - dot1Local.y)
        let t = ProcessInfo.processInfo.systemUptime + 10

        // Clicking a dot must NOT trigger collapse via handleTriggerClick or drawerPanel.onTriggerClick.
        let dotMouseDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: dot1Local.x, y: frame.height - dot1Local.y),
            modifierFlags: [],
            timestamp: t,
            windowNumber: c.drawerPanel.windowNumber,
            context: nil,
            eventNumber: 101,
            clickCount: 1,
            pressure: 1
        ))
        #expect(c.drawerPanel.onTriggerClick?(dotMouseDown) == false)
        #expect(c.handleTriggerClick(at: dot1Screen, timestamp: t + 0.1) == false)
        #expect(c.isExpanded)

        // Click directly on dot 1 through the hosted view hierarchy -> switches to tab 1 without closing.
        let dot1WindowPoint = NSPoint(x: dot1Local.x, y: frame.height - dot1Local.y)
        let dotDownEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: dot1WindowPoint,
            modifierFlags: [],
            timestamp: t + 0.2,
            windowNumber: c.drawerPanel.windowNumber,
            context: nil,
            eventNumber: 102,
            clickCount: 1,
            pressure: 1
        ))
        let dotUpEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: dot1WindowPoint,
            modifierFlags: [],
            timestamp: t + 0.25,
            windowNumber: c.drawerPanel.windowNumber,
            context: nil,
            eventNumber: 103,
            clickCount: 1,
            pressure: 0
        ))
        c.drawerPanel.contentView?.layoutSubtreeIfNeeded()
        c.drawerPanel.sendEvent(dotDownEvent)
        c.drawerPanel.sendEvent(dotUpEvent)
        await spin(60)
        #expect(c.isExpanded)
        #expect(env.store.activeTabID == env.store.tabs[1].id)

        // Blank area inside the top 210x24 activation band, clearly outside the dots track.
        let blankLocalX = dotsLayout.trackFrame.minX - 30
        let blankScreen = NSPoint(x: frame.minX + blankLocalX, y: frame.maxY - 12)
        #expect(dotsLayout.hitIndex(at: CGPoint(x: blankLocalX, y: 12)) == nil)

        // Click without dragging on blank top area collapses the drawer.
        c.beginWindowDrag(at: blankScreen, pendingNotchToggle: (point: blankScreen, timestamp: t + 1))
        c.endWindowDrag(at: blankScreen, animated: false)
        #expect(!c.isExpanded)

        // Re-expand and pull downward from blank top area -> detaches into floating window.
        c.expand(animated: false, activate: true)
        await spin(80)
        #expect(c.isExpanded && !c.isPinned)
        c.beginWindowDrag(at: blankScreen, pendingNotchToggle: (point: blankScreen, timestamp: t + 2))
        c.updateWindowDrag(to: NSPoint(x: blankScreen.x, y: blankScreen.y - 26))
        #expect(c.isPinned && c.isExpanded)
        c.endWindowDrag(at: NSPoint(x: blankScreen.x, y: blankScreen.y - 26), animated: false)
        #expect(c.isPinned && c.isExpanded)
    }

    // MARK: - 5. Dual Display Switching: Notched <-> No-Notch

    @Test func dualDisplaySwitchesImmediatelyBetweenNotchedAndNoNotch() async throws {
        let d1 = Self.notchedDisplay
        let d2 = Self.externalDisplayRight
        var pointer = NSPoint(x: d1.frame.midX, y: d1.frame.midY)
        let env = try makeEnv(
            triggerMode: .hover,
            displays: [d1, d2],
            pointer: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller

        // 1. Collapsed hotPanel tracks pointer across notched (32pt) and no-notch (24pt) screens.
        c.showDocked()
        let d1Layout = NotchGeometry.layout(
            screenFrame: d1.frame,
            visibleFrame: d1.visibleFrame,
            measuredNotchSize: d1.measuredNotchSize
        )
        #expect(c.currentHotDisplayID == d1.displayID)
        #expect(c.currentHotFrame == NotchGeometry.activationFrame(for: d1Layout, in: d1.frame))
        #expect(c.currentHotFrame.height == 32)

        pointer = NSPoint(x: d2.frame.midX, y: d2.frame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        #expect(c.currentHotDisplayID == d2.displayID)
        #expect(c.currentHotFrame.height == 24)
        #expect(c.currentHotFrame.width == 210)

        pointer = NSPoint(x: d1.frame.midX, y: d1.frame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        #expect(c.currentHotDisplayID == d1.displayID)
        #expect(c.currentHotFrame.height == 32)

        // 2. Expand on notched Display 1 -> detach to floating -> move to no-notch Display 2 -> ⇧⌘P docks with no-notch layout!
        c.expand(animated: false, activate: true)
        await spin(100)
        #expect(c.currentExpandedDisplayID == d1.displayID)
        let notchedEditorTopY = try editorTopOffsetFromPanelTop(in: c.drawerPanel)

        c.setPinned(true, animated: false)
        // Drag floating window over to Display 2.
        let grab = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: grab)
        let onD2 = NSPoint(x: d2.frame.midX, y: d2.frame.midY)
        pointer = onD2
        c.updateWindowDrag(to: onD2)
        c.endWindowDrag(at: onD2, animated: false)

        // ⇧⌘P returns to top of Display 2 (no-notch): panel moves to Display 2 top AND editor moves up immediately!
        c.togglePinned(animated: false)
        await spin(120)
        #expect(!c.isPinned && c.isExpanded)
        #expect(c.currentExpandedDisplayID == d2.displayID)
        #expect(abs(c.currentDrawerFrame.maxY - d2.frame.maxY) <= 1)
        let noNotchEditorTopY = try editorTopOffsetFromPanelTop(in: c.drawerPanel)
        #expect(
            notchedEditorTopY - noNotchEditorTopY >= 24,
            "Switching from notched to no-notch did not move content up: notchedTop=\(notchedEditorTopY) vs noNotchTop=\(noNotchEditorTopY)"
        )

        // 3. Move back to notched Display 1 and ⇧⌘P -> restores notched top inset immediately!
        c.togglePinned(animated: false)
        let grab2 = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: grab2)
        let onD1 = NSPoint(x: d1.frame.midX, y: d1.frame.midY)
        pointer = onD1
        c.updateWindowDrag(to: onD1)
        c.endWindowDrag(at: onD1, animated: false)

        c.togglePinned(animated: false)
        await spin(120)
        #expect(!c.isPinned && c.isExpanded)
        #expect(c.currentExpandedDisplayID == d1.displayID)
        let restoredNotchedTopY = try editorTopOffsetFromPanelTop(in: c.drawerPanel)
        #expect(abs(restoredNotchedTopY - notchedEditorTopY) <= 2)

        // 4. Snap hint stops use seamless paper in light mode (notched & no-notch) and keep notch black on dark notched screens.
        let lightNoNotchStops = NotchVisualPalette.light.snapHintStops(hasPhysicalNotch: false)
        let darkNoNotchStops = NotchVisualPalette.dark.snapHintStops(hasPhysicalNotch: false)
        #expect(lightNoNotchStops.first?.color == NotchVisualPalette.light.surfaceTop)
        #expect(darkNoNotchStops.first?.color == NotchVisualPalette.dark.surfaceTop)
        let lightNotchedStops = NotchVisualPalette.light.snapHintStops(hasPhysicalNotch: true)
        let darkNotchedStops = NotchVisualPalette.dark.snapHintStops(hasPhysicalNotch: true)
        #expect(lightNotchedStops.count == 2)
        #expect(lightNotchedStops.first?.color == NotchVisualPalette.light.surfaceTop)
        #expect(lightNotchedStops.last?.color == NotchVisualPalette.light.surfaceBottom)
        #expect(darkNotchedStops.first?.color == NotchVisualPalette.dark.notchBlack)
    }

    // MARK: - 6. Full Interaction Flow on No-Notch Screen (Drag, Snap, Edge Dock, ⇧⌘P, Auto-Grow & 70% Cap)

    @Test func noNotchFullInteractionsAutoGrowCapDragEdgeDockAndPinShortcut() async throws {
        let d = Self.noNotchBuiltIn // 1440x900, visibleFrame height=836 -> 70% cap = 585pt
        var pointer = NSPoint(x: d.frame.midX, y: d.frame.midY)
        let env = try makeEnv(
            initialNotes: ["- [ ] 无刘海首行"],
            triggerMode: .hover,
            preset: .small,
            mode: .dark,
            displays: [d],
            pointer: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller

        // 1. Expand on no-notch display & verify auto-grow + 70% cap.
        c.expand(animated: false, activate: true)
        await spin(120)
        let baseline = c.currentDrawerFrame
        #expect(abs(baseline.height - 340) <= 1)
        #expect(abs(baseline.maxY - d.frame.maxY) <= 1)

        let tv = try #require(findEditor(in: c.drawerPanel.contentView))
        c.drawerPanel.makeFirstResponder(tv)
        let manyLines = (1...45).map { "- [ ] 无刘海自动长高第\($0)行" }.joined(separator: "\n")
        let fullRange = NSRange(location: 0, length: (tv.string as NSString).length)
        if tv.shouldChangeText(in: fullRange, replacementString: manyLines) {
            tv.textStorage?.replaceCharacters(in: fullRange, with: manyLines)
            tv.didChangeText()
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        }
        await spin(150)

        let expectedCap = floor(d.visibleFrame.height * 0.70) // 585pt
        let grown = c.currentDrawerFrame
        #expect(grown.height > baseline.height + 100)
        #expect(grown.height <= expectedCap + 1)
        #expect(abs(grown.maxY - d.frame.maxY) <= 1)
        #expect(grown.minY >= d.visibleFrame.minY)

        // 2. Drag down from top to detach into floating window.
        let dragStart = NSPoint(x: grown.midX, y: grown.maxY - 12)
        c.beginWindowDrag(at: dragStart)
        let detachedAt = NSPoint(x: dragStart.x + 20, y: dragStart.y - 30)
        c.updateWindowDrag(to: detachedAt)
        #expect(c.isPinned && c.isExpanded)

        // 3. Continue dragging to right outer edge -> docks to right-edge handle.
        let atRightEdge = NSPoint(x: d.frame.maxX - 4, y: 450)
        pointer = atRightEdge
        c.updateWindowDrag(to: atRightEdge)
        #expect(c.rightEdgeDockTargetDisplayID == d.displayID)
        c.endWindowDrag(at: atRightEdge, animated: false)
        #expect(c.isRightEdgeDocked && !c.isRightEdgeRevealed && c.isEdgeHandleVisible)

        // 4. ⇧⌘P (togglePinned) undocks from right edge back to top of no-notch display.
        c.togglePinned(animated: false)
        #expect(!c.isRightEdgeDocked && !c.isPinned && c.isExpanded)
        #expect(abs(c.currentDrawerFrame.maxY - d.frame.maxY) <= 1)

        // 5. ⇧⌘P pins to floating, then drag back to top center snaps & collapses to 210x24 hot zone.
        c.togglePinned(animated: false)
        #expect(c.isPinned && c.isExpanded)
        let snapGrab = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: snapGrab)
        let nearTop = NSPoint(x: d.frame.midX, y: d.frame.maxY - 18)
        pointer = nearTop
        c.updateWindowDrag(to: nearTop)
        #expect(c.drawerState.isNotchSnapTargeted)
        #expect(c.notchSnapTargetDisplayID == d.displayID)
        c.endWindowDrag(at: nearTop, animated: false)
        #expect(!c.isPinned && !c.isExpanded)
        #expect(c.currentHotFrame.height == 24)
        #expect(c.currentHotFrame.maxY == d.frame.maxY)
    }

    private func editorTopOffsetFromPanelTop(in panel: NSWindow) throws -> CGFloat {
        let contentView = try #require(panel.contentView)
        contentView.layoutSubtreeIfNeeded()
        let tv = try #require(findEditor(in: contentView))
        let scroll = try #require(tv.enclosingScrollView)
        let scrollInContent = scroll.convert(scroll.bounds, to: contentView)
        return contentView.isFlipped
            ? scrollInContent.minY
            : (contentView.bounds.maxY - scrollInContent.maxY)
    }
}
