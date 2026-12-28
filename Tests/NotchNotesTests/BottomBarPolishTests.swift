import AppKit
import SwiftUI
import Testing
@testable import NotchNotes

private final class BottomBarTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct BottomBarPolishTests {
    nonisolated private static let snapshotDir = ProcessInfo.processInfo.environment["NOTCH_BOTTOM_BAR_SNAPSHOT_DIR"]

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
        language: AppLanguage = .chinese,
        now: @escaping () -> Date = Date.init
    ) throws -> Fixture {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BottomBarPolishTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.BottomBarPolish.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: BottomBarTestLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = language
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

    private struct RenderedToolbar {
        let naturalFittingSize: CGSize
        let minimumFittingSize: CGSize
        let bitmap: NSBitmapImageRep
        let boundsSize: CGSize
    }

    private func renderToolbar(
        fixture: Fixture,
        width: CGFloat,
        isPinned: Bool,
        isRightEdgeDocked: Bool = false,
        hasManualFloatingHeight: Bool = false,
        timerActive: Bool = false,
        paused: Bool = false,
        previewHover: ToolbarPreviewHoverTarget? = nil
    ) throws -> RenderedToolbar {
        fixture.drawer.isExpanded = true
        fixture.drawer.revealProgress = 1
        fixture.drawer.isPinned = isPinned
        fixture.drawer.isRightEdgeDocked = isRightEdgeDocked
        fixture.drawer.hasManualFloatingHeight = hasManualFloatingHeight
        fixture.drawer.floatingSize = isPinned ? CGSize(width: width, height: 280) : nil
        if timerActive {
            fixture.drawer.focusTimer.start()
            if paused {
                fixture.drawer.focusTimer.togglePause()
            }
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
        .environment(\.toolbarPreviewHoverTarget, previewHover)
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

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return RenderedToolbar(
            naturalFittingSize: host.fittingSize,
            minimumFittingSize: controller.sizeThatFits(in: CGSize(width: 0, height: size.height)),
            bitmap: rep,
            boundsSize: size
        )
    }

    private func inkBoundingBox(
        in bitmap: NSBitmapImageRep,
        boundsSize: CGSize,
        rect: CGRect,
        threshold: CGFloat = 0.08
    ) -> (count: Int, bounds: CGRect?) {
        let scaleX = CGFloat(bitmap.pixelsWide) / max(boundsSize.width, 1)
        let scaleY = CGFloat(bitmap.pixelsHigh) / max(boundsSize.height, 1)
        let bg = bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB)
        let bgR = bg?.redComponent ?? 0
        let bgG = bg?.greenComponent ?? 0
        let bgB = bg?.blueComponent ?? 0

        let minPx = max(0, Int(floor(rect.minX * scaleX)))
        let maxPx = min(bitmap.pixelsWide - 1, Int(ceil(rect.maxX * scaleX)))
        let minPy = max(0, Int(floor(rect.minY * scaleY)))
        let maxPy = min(bitmap.pixelsHigh - 1, Int(ceil(rect.maxY * scaleY)))
        guard minPx <= maxPx, minPy <= maxPy else { return (0, nil) }

        var count = 0
        var loX = Int.max
        var hiX = Int.min
        var loY = Int.max
        var hiY = Int.min
        for y in minPy...maxPy {
            for x in minPx...maxPx {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let diff = abs(c.redComponent - bgR) + abs(c.greenComponent - bgG) + abs(c.blueComponent - bgB)
                if diff > threshold {
                    count += 1
                    loX = min(loX, x)
                    hiX = max(hiX, x)
                    loY = min(loY, y)
                    hiY = max(hiY, y)
                }
            }
        }
        guard count > 0 else { return (0, nil) }
        let ptRect = CGRect(
            x: CGFloat(loX) / scaleX,
            y: CGFloat(loY) / scaleY,
            width: CGFloat(hiX - loX + 1) / scaleX,
            height: CGFloat(hiY - loY + 1) / scaleY
        )
        return (count, ptRect)
    }

    private func colorDelta(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let sa = a.usingColorSpace(.sRGB) ?? a
        let sb = b.usingColorSpace(.sRGB) ?? b
        return abs(sa.redComponent - sb.redComponent)
            + abs(sa.greenComponent - sb.greenComponent)
            + abs(sa.blueComponent - sb.blueComponent)
    }

    @Test func sharedSettingsMenuModelDrivesBothTriggerAppearanceFontAndSyncsState() throws {
        let suite = "NotchNotesTests.SharedMenuModel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: BottomBarTestLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )

        SettingsMenuModel.perform(.selectTriggerMode(.menuBar), settingsStore: settings, noteStore: nil)
        SettingsMenuModel.perform(.selectAppearanceMode(.light), settingsStore: settings, noteStore: nil)
        SettingsMenuModel.perform(.selectEditorFontStyle(.system), settingsStore: settings, noteStore: nil)
        SettingsMenuModel.perform(.selectLanguage(.korean), settingsStore: settings, noteStore: nil)

        let snap = SettingsMenuModel.snapshot(settingsStore: settings, noteStore: nil, language: settings.language, displays: [])
        #expect(snap.openTriggerTitle == "NotchNotes 열기")
        #expect(snap.appearanceTitle == "화면 모드")
        #expect(snap.fontTitle == "서체")
        #expect(snap.triggerOptions.first { $0.action == .selectTriggerMode(.menuBar) }?.isSelected == true)
        #expect(snap.appearanceOptions.first { $0.action == .selectAppearanceMode(.light) }?.isSelected == true)
        #expect(snap.fontOptions.first { $0.action == .selectEditorFontStyle(.system) }?.isSelected == true)
        #expect(snap.languageOptions.first { $0.action == .selectLanguage(.korean) }?.isSelected == true)
    }

    // MARK: - Requirement 1: Inline code uses a clear SF Symbol, not a tiny backtick

    @Test func inlineCodeButtonRendersSubstantialSymbolComparableToNeighbors() throws {
        #expect(MarkdownCommand.inlineCode.symbolName == "chevron.left.forwardslash.chevron.right")

        let fixture = try makeFixture(text: "内容", mode: .dark, language: .chinese)
        defer { fixture.cleanup() }
        let rendered = try renderToolbar(fixture: fixture, width: 480, isPinned: false)

        // Formatting buttons: index 3 is inlineCode, index 4 is link.
        let inlineCodeSlot = CGRect(x: 12 + 3 * 26, y: 2, width: 24, height: rendered.boundsSize.height - 4)
        let linkSlot = CGRect(x: 12 + 4 * 26, y: 2, width: 24, height: rendered.boundsSize.height - 4)

        let codeMetrics = inkBoundingBox(in: rendered.bitmap, boundsSize: rendered.boundsSize, rect: inlineCodeSlot)
        let linkMetrics = inkBoundingBox(in: rendered.bitmap, boundsSize: rendered.boundsSize, rect: linkSlot)

        let codeBox = try #require(codeMetrics.bounds)
        let linkBox = try #require(linkMetrics.bounds)

        // A dust-like backtick is ~3pt wide and ~4pt tall; an SF Symbol like chevron.left.forwardslash.chevron.right
        // should have substantial width (>= 9pt) and height (>= 7pt), vertically centered with neighbors.
        #expect(codeBox.width >= 9.0, "Inline code glyph too narrow (\(codeBox.width)pt) — still looks like a tiny backtick")
        #expect(codeBox.height >= 7.0, "Inline code glyph too short (\(codeBox.height)pt) — still looks like a tiny backtick")
        #expect(abs(codeBox.midY - linkBox.midY) <= 1.5, "Inline code glyph vertical center (\(codeBox.midY)) misaligned with link (\(linkBox.midY))")
    }

    // MARK: - Requirement 2: Gear has no resting background box & right icons are optically aligned

    @Test func settingsGearHasNoPermanentBackgroundBoxAtRest() throws {
        for mode in [AppearanceMode.dark, .light] {
            let fixture = try makeFixture(text: "内容", mode: mode, language: .chinese)
            defer { fixture.cleanup() }
            let rendered = try renderToolbar(fixture: fixture, width: 480, isPinned: false)

            let scaleX = CGFloat(rendered.bitmap.pixelsWide) / rendered.boundsSize.width
            let scaleY = CGFloat(rendered.bitmap.pixelsHigh) / rendered.boundsSize.height
            let bg = try #require(rendered.bitmap.colorAt(x: 2, y: 2))

            // Sample top-center and left-center edges of the gear slot (outside the glyph) to confirm zero resting box.
            let samplePoints: [CGPoint] = [
                CGPoint(x: 480 - 12 - 12, y: 5),
                CGPoint(x: 480 - 12 - 23, y: 16.5),
                CGPoint(x: 480 - 12 - 1, y: 16.5),
                CGPoint(x: 480 - 12 - 12, y: 27.5)
            ]
            for pt in samplePoints {
                let px = Int((pt.x * scaleX).rounded())
                let py = Int((pt.y * scaleY).rounded())
                let sampled = try #require(rendered.bitmap.colorAt(x: px, y: py))
                #expect(
                    colorDelta(sampled, bg) < 0.015,
                    "Settings gear still has a permanent resting background box in \(mode) at \(pt): delta=\(colorDelta(sampled, bg))"
                )
            }

            // In hover state, gear renders a subtle light background fill inside its 24x24 slot.
            let hovered = try renderToolbar(fixture: fixture, width: 480, isPinned: false, previewHover: .settings)
            let hoverBg = try #require(hovered.bitmap.colorAt(x: 2, y: 2))
            let hoverCorner = try #require(
                hovered.bitmap.colorAt(
                    x: Int(((480 - 12 - 12) * scaleX).rounded()),
                    y: Int((6.0 * scaleY).rounded())
                )
            )
            #expect(
                colorDelta(hoverCorner, hoverBg) > 0.02,
                "Settings gear hover state did not render subtle background fill in \(mode)"
            )
        }
    }

    @Test func everyRightSideIconRendersUnifiedSubtleHoverBackground() throws {
        let fixture = try makeFixture(text: "悬停测试", mode: .dark, language: .chinese)
        defer { fixture.cleanup() }
        let resting = try renderToolbar(fixture: fixture, width: 580, isPinned: true, isRightEdgeDocked: false)
        let targets: [ToolbarPreviewHoverTarget] = [.heightReset, .settings]
        for target in targets {
            let hovered = try renderToolbar(
                fixture: fixture,
                width: 580,
                isPinned: true,
                isRightEdgeDocked: false,
                previewHover: target
            )
            // Hovering each right-side icon changes pixels in the right half of the bar (subtle fill + brighter glyph).
            var changedPixels = 0
            let startX = hovered.bitmap.pixelsWide / 2
            for py in 0..<hovered.bitmap.pixelsHigh {
                for px in startX..<hovered.bitmap.pixelsWide {
                    guard let a = resting.bitmap.colorAt(x: px, y: py),
                          let b = hovered.bitmap.colorAt(x: px, y: py) else { continue }
                    if colorDelta(a, b) > 0.02 {
                        changedPixels += 1
                    }
                }
            }
            #expect(changedPixels > 80, "Right-side icon \(target) hover state had insufficient visible feedback (\(changedPixels) px)")
        }
    }

    @Test func rightSideIconsHaveUnifiedVisualHeightAndVerticalAlignment() throws {
        let fixture = try makeFixture(text: "测试内容", mode: .dark, language: .chinese)
        defer { fixture.cleanup() }
        // Floating 580pt shows 2 right-side icons evenly spaced at 24pt width + 2pt gap:
        // heightReset [518, 542], gear [544, 568] (Pomodoro moved out of the bottom bar).
        let rendered = try renderToolbar(fixture: fixture, width: 580, isPinned: true, isRightEdgeDocked: false)

        let gearSlot = CGRect(x: 580 - 12 - 24, y: 2, width: 24, height: rendered.boundsSize.height - 4)
        let heightResetSlot = CGRect(x: 580 - 12 - 24 - 2 - 24, y: 2, width: 24, height: rendered.boundsSize.height - 4)

        let gearBox = try #require(inkBoundingBox(in: rendered.bitmap, boundsSize: rendered.boundsSize, rect: gearSlot).bounds)
        let heightResetBox = try #require(inkBoundingBox(in: rendered.bitmap, boundsSize: rendered.boundsSize, rect: heightResetSlot).bounds)

        // Check even horizontal spacing and vertical alignment between heightReset and gear (24 + 2 = 26pt apart).
        #expect(abs((gearBox.midX - heightResetBox.midX) - 26) <= 2.5, "Gear/heightReset spacing uneven: \(gearBox.midX - heightResetBox.midX)")
        #expect(abs(gearBox.midY - heightResetBox.midY) <= 1.5, "Gear midY \(gearBox.midY) vs heightReset midY \(heightResetBox.midY) misaligned")

        // Unpinned 580pt shows only the gear icon on the right; the slot immediately left of gear has no Pomodoro icon.
        let unpinned = try renderToolbar(fixture: fixture, width: 580, isPinned: false, isRightEdgeDocked: false, timerActive: true)
        let unpinnedGearBox = try #require(inkBoundingBox(in: unpinned.bitmap, boundsSize: unpinned.boundsSize, rect: gearSlot).bounds)
        #expect(unpinnedGearBox.height >= 8.0)
        // Even with Pomodoro active, toolbar width does not expand because Pomodoro is completely out of the note bar.
        let unpinnedIdle = try renderToolbar(fixture: fixture, width: 580, isPinned: false, isRightEdgeDocked: false, timerActive: false)
        #expect(abs(unpinned.naturalFittingSize.width - unpinnedIdle.naturalFittingSize.width) < 0.5)
    }

    @Test func bottomBarTracksPanelMovesAndTheLastPixelWithoutKeyFocus() async throws {
        enum Placement: CaseIterable { case notch, floating, edge }
        for placement in Placement.allCases {
            let fixture = try makeFixture(text: "Test")
            defer { fixture.cleanup() }
            let layout = NotchGeometry.layout(
                screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
                measuredNotchSize: NSSize(width: 185, height: 32),
                sizePreference: DrawerSizePreference(preset: .custom, customSize: NSSize(width: 460, height: 390))
            )
            let size = layout.expandedSize
            let drawer = fixture.drawer
            drawer.isExpanded = true
            drawer.revealProgress = 1
            drawer.isPinned = placement != .notch
            drawer.floatingSize = drawer.isPinned ? size : nil
            drawer.isRightEdgeDocked = placement == .edge
            drawer.isRightEdgeRevealed = placement == .edge
            let notebook = NotebookView(
                store: fixture.store, settingsStore: fixture.settings, imageStore: fixture.imageStore,
                fileShelfStore: fixture.shelf, workspaceState: fixture.workspace, drawerState: drawer,
                editorInteractionState: fixture.editor, slashSession: fixture.slash, layout: layout
            )
            let panel = NotchPanel(previous: nil)
            panel.isPinnedFloating = drawer.isPinned
            if placement == .floating { panel.styleMask.insert(.resizable) }
            panel.acceptsMouseMovedEvents = true
            panel.alphaValue = 0
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            let x = placement == .edge ? NotchGeometry.edgeShadowInset : 0
            let y = placement == .edge ? NotchGeometry.edgeShadowVerticalInset : 0
            let container = EdgeSlideContainerView(hostingView: FirstMouseHostingView(rootView: notebook))
            panel.contentView = container
            panel.placeAtNotch(NSRect(x: -20000, y: -20000, width: size.width + x, height: size.height + 2 * y))
            container.configureEdgeInsets(leading: x, vertical: y)
            panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            panel.displayIfNeeded()
            #expect(!panel.isKeyWindow)

            func findSensor(_ view: NSView) -> BottomBarHoverSensor.TrackingNSView? {
                if let sensor = view as? BottomBarHoverSensor.TrackingNSView { return sensor }
                for child in view.subviews {
                    if let sensor = findSensor(child) { return sensor }
                }
                return nil
            }
            let sensor = try #require(findSensor(container))
            let gate = try #require(sensor.gate)
            func move(_ height: CGFloat) -> NSEvent {
                NSEvent.mouseEvent(
                    with: .mouseMoved, location: NSPoint(x: x + size.width / 2, y: y + height),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
                )!
            }
            // A move can reach the panel without a corresponding tracking-area enter.
            NSApp.sendEvent(move(25))
            try await Task.sleep(for: .milliseconds(400))
            #expect(!gate.isVisible, "Outside entry zone in \(placement)")
            NSApp.sendEvent(move(12))
            try await Task.sleep(for: .milliseconds(400))
            #expect(gate.isVisible, "Panel move in \(placement)")
            NSApp.sendEvent(move(50))
            try await Task.sleep(for: .milliseconds(250))
            #expect(!gate.isVisible, "Left the bar in \(placement)")
            // Check the tracking callback independently, including the final row of pixels.
            sensor.mouseMoved(with: move(3))
            sensor.mouseMoved(with: move(0))
            try await Task.sleep(for: .milliseconds(400))
            #expect(gate.isVisible, "Bottom edge in \(placement)")
        }
    }

    @Test func bottomBarIsHiddenByDefaultAndAppearsOnlyWhenRevealed() throws {
        for mode in [AppearanceMode.dark, .light] {
            let fixture = try makeFixture(text: "", mode: mode, language: .chinese)
            defer { fixture.cleanup() }
            fixture.drawer.isExpanded = true
            fixture.drawer.revealProgress = 1

            let size = CGSize(width: 480, height: 220)
            func renderPanel(previewVisible: Bool?) throws -> NSBitmapImageRep {
                let panel = MarkdownEditorPanel(
                    store: fixture.store,
                    settingsStore: fixture.settings,
                    imageStore: fixture.imageStore,
                    workspaceState: fixture.workspace,
                    drawerState: fixture.drawer,
                    editorInteractionState: fixture.editor,
                    slashSession: fixture.slash,
                    size: size,
                    drawerSize: size
                )
                .frame(width: size.width, height: size.height)
                .background(fixture.settings.theme.palette.surfaceBottom)
                .notchTheme(fixture.settings.theme)
                .environment(\.bottomBarPreviewVisible, previewVisible)
                .environment(\.locale, fixture.settings.language.locale)

                let host = NSHostingView(rootView: panel)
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
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                return rep
            }

            let resting = try renderPanel(previewVisible: nil)
            let revealed = try renderPanel(previewVisible: true)

            // Bottom strip (last 34pt) at rest must show zero toolbar icons / divider ink.
            let bottomStrip = CGRect(x: 10, y: size.height - 34, width: size.width - 20, height: 32)
            let restingInk = inkBoundingBox(in: resting, boundsSize: size, rect: bottomStrip, threshold: 0.08)
            let revealedInk = inkBoundingBox(in: revealed, boundsSize: size, rect: bottomStrip, threshold: 0.08)
            #expect(restingInk.count == 0, "Bottom bar should be completely hidden at rest in \(mode), found \(restingInk.count) ink px")
            #expect(revealedInk.count > 200, "Revealed bottom bar should render visible icons in \(mode), found \(revealedInk.count) ink px")
        }
    }

    // MARK: - Requirement 3: Right-edge docked hides height-reset button

    @Test func rightEdgeDockedHidesHeightResetButton() throws {
        for mode in [AppearanceMode.dark, .light] {
            let fixture = try makeFixture(text: "右侧贴边内容", mode: mode, language: .chinese)
            defer { fixture.cleanup() }

            let unpinned = try renderToolbar(fixture: fixture, width: 480, isPinned: false, isRightEdgeDocked: false)
            let floating = try renderToolbar(fixture: fixture, width: 480, isPinned: true, isRightEdgeDocked: false)
            let edgeDocked = try renderToolbar(fixture: fixture, width: 480, isPinned: true, isRightEdgeDocked: true)

            // Floating has the extra height-reset button, so its natural width is strictly wider than unpinned.
            #expect(floating.naturalFittingSize.width > unpinned.naturalFittingSize.width + 18)
            // Right-edge docked hides the height-reset button, so its natural width matches unpinned.
            #expect(
                abs(edgeDocked.naturalFittingSize.width - unpinned.naturalFittingSize.width) < 1.0,
                "Right-edge docked toolbar should hide height-reset button (edge=\(edgeDocked.naturalFittingSize.width), unpinned=\(unpinned.naturalFittingSize.width), floating=\(floating.naturalFittingSize.width))"
            )
        }
    }

    // MARK: - Requirement 4: Dark theme character count & placeholder contrast >= 3.5:1 and weaker than body

    @Test func darkThemePlaceholderAndCharacterCountMeetMinimumContrastWhileRemainingSofterThanBody() throws {
        let palette = NotchTheme.dark.palette
        let body = NotchTheme.dark.editorTheme.bodyText

        // 1. Placeholder contrast on every dark surface >= 3.5:1 and weaker than body text.
        for surface in [palette.surfaceTop, palette.surfaceBottom, palette.floatingTop, palette.floatingBottom] {
            let placeholderRatio = ContrastMath.ratio(NSColor(palette.placeholderText), on: NSColor(surface))
            let bodyRatio = ContrastMath.ratio(body, on: NSColor(surface))
            #expect(placeholderRatio >= 3.5, "Dark placeholder contrast \(placeholderRatio):1 is below 3.5:1")
            #expect(placeholderRatio < bodyRatio, "Dark placeholder should remain weaker than body text")
        }

        // 2. Character count rendered in dark toolbar (at 580pt so count is visible) must reach >= 3.5:1
        // against footerSurface, while remaining weaker than body text.
        let fixture = try makeFixture(text: "测试字数对比度", mode: .dark, language: .chinese)
        defer { fixture.cleanup() }
        let rendered = try renderToolbar(fixture: fixture, width: 580, isPinned: false)

        // Character count sits immediately left of the settings gear (gear starts at 580 - 12 - 24 = 544).
        let countSearchRect = CGRect(x: 450, y: 6, width: 90, height: 22)
        let scaleX = CGFloat(rendered.bitmap.pixelsWide) / rendered.boundsSize.width
        let scaleY = CGFloat(rendered.bitmap.pixelsHigh) / rendered.boundsSize.height
        let bg = try #require(rendered.bitmap.colorAt(x: 2, y: 2))
        var maxRatio = 1.0
        for py in Int(countSearchRect.minY * scaleY)...Int(countSearchRect.maxY * scaleY) {
            for px in Int(countSearchRect.minX * scaleX)...Int(countSearchRect.maxX * scaleX) {
                guard let c = rendered.bitmap.colorAt(x: px, y: py) else { continue }
                maxRatio = max(maxRatio, ContrastMath.ratio(c, on: bg))
            }
        }
        let bodyOnFooter = ContrastMath.ratio(body, on: NSColor(palette.footerSurface))
        #expect(maxRatio >= 3.5, "Dark character count peak contrast \(String(format: "%.2f", maxRatio)):1 is below 3.5:1")
        #expect(maxRatio < bodyOnFooter, "Dark character count should remain weaker than body text")
    }

    // MARK: - Requirement 5: Tooltips include real active shortcuts across all languages, no fake ones

    @Test func toolbarAndNewNoteTooltipsMatchActualShortcutsInAllLanguages() throws {
        let appDelegate = AppDelegate()
        let editMenu = appDelegate.makeEditMenu(language: .english)

        // Build map of commandID -> actual shortcut display string from real Edit menu items.
        var realShortcutsByCommandID: [String: String] = [:]
        for item in editMenu.items {
            guard let commandID = item.representedObject as? String, !item.keyEquivalent.isEmpty else { continue }
            var prefix = ""
            if item.keyEquivalentModifierMask.contains(.control) { prefix += "⌃" }
            if item.keyEquivalentModifierMask.contains(.option) { prefix += "⌥" }
            if item.keyEquivalentModifierMask.contains(.shift) { prefix += "⇧" }
            if item.keyEquivalentModifierMask.contains(.command) { prefix += "⌘" }
            realShortcutsByCommandID[commandID] = prefix + item.keyEquivalent.uppercased()
        }
        #expect(realShortcutsByCommandID.count == MarkdownCommand.allCases.count)

        for language in AppLanguage.allCases {
            let strings = AppStrings(language: language)
            for command in MarkdownCommand.allCases {
                let expectedShortcut = try #require(realShortcutsByCommandID[command.id])
                let help = command.help(for: language)
                #expect(
                    help.contains(expectedShortcut),
                    "\(language) help '\(help)' for \(command.id) missing real shortcut \(expectedShortcut)"
                )
            }

            // New note button (+) in NoteDotsTopBar has real ⌘N shortcut in App menu.
            #expect(strings.newNoteHelp == "\(strings.newNote) ⌘N")
            #expect(strings.newNoteHelp.contains("⌘N"), "\(language) newNoteHelp '\(strings.newNoteHelp)' missing ⌘N")

            // Right-side controls have no real keyboard shortcuts -> tooltips must NOT claim any ⌘ shortcut.
            #expect(!strings.fitHeightToContent.contains("⌘"))
            #expect(!strings.startFocus.contains("⌘"))
            #expect(!strings.settings.contains("⌘"))
        }
    }

    // MARK: - Requirement 6: Status bar right-click menu aligns with gear menu (Open Trigger, Appearance, Font)

    @Test func statusContextMenuIncludesTriggerAppearanceAndFontInAllLanguagesAndSyncsLive() throws {
        let suite = "NotchNotesTests.StatusMenuSync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: BottomBarTestLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = settings

        let expectedTitles: [(AppLanguage, trigger: String, appearance: String, font: String)] = [
            (.chinese, "打开方式", "外观", "字体"),
            (.english, "Open NotchNotes", "Appearance", "Font"),
            (.korean, "NotchNotes 열기", "화면 모드", "서체")
        ]

        for entry in expectedTitles {
            settings.language = entry.0
            let menu = appDelegate.makeStatusContextMenu(language: entry.0)

            let triggerSubmenu = try #require(
                menu.items.first { $0.title == entry.trigger }?.submenu,
                "Missing trigger submenu '\(entry.trigger)' in \(entry.0)"
            )
            #expect(triggerSubmenu.items.count == TriggerMode.allCases.count)

            let appearanceSubmenu = try #require(
                menu.items.first { $0.title == entry.appearance }?.submenu,
                "Missing appearance submenu '\(entry.appearance)' in \(entry.0)"
            )
            #expect(appearanceSubmenu.items.count == AppearanceMode.allCases.count)

            let fontSubmenu = try #require(
                menu.items.first { $0.title == entry.font }?.submenu,
                "Missing font submenu '\(entry.font)' in \(entry.0)"
            )
            #expect(fontSubmenu.items.count == EditorFontStyle.allCases.count)
        }

        // Verify clicking items updates AppSettingsStore and menuNeedsUpdate reflects external changes.
        settings.language = .chinese
        let menu = appDelegate.makeStatusContextMenu(language: .chinese)

        let triggerSubmenu = try #require(menu.items.first { $0.title == "打开方式" }?.submenu)
        let clickItem = try #require(triggerSubmenu.items.first { $0.title == "点击" })
        #expect(clickItem.state == .off)
        NSApp.sendAction(clickItem.action!, to: clickItem.target, from: clickItem)
        #expect(settings.triggerMode == .click)
        appDelegate.menuNeedsUpdate(menu)
        #expect(clickItem.state == .on)

        let appearanceSubmenu = try #require(menu.items.first { $0.title == "外观" }?.submenu)
        let lightItem = try #require(appearanceSubmenu.items.first { $0.title == "浅色" })
        NSApp.sendAction(lightItem.action!, to: lightItem.target, from: lightItem)
        #expect(settings.appearanceMode == .light)
        #expect(settings.theme == .light)
        appDelegate.menuNeedsUpdate(menu)
        #expect(lightItem.state == .on)

        let fontSubmenu = try #require(menu.items.first { $0.title == "字体" }?.submenu)
        let systemFontItem = try #require(fontSubmenu.items.first { $0.title == "系统" })
        NSApp.sendAction(systemFontItem.action!, to: systemFontItem.target, from: systemFontItem)
        #expect(settings.editorFontStyle == .system)
        appDelegate.menuNeedsUpdate(menu)
        #expect(systemFontItem.state == .on)

        // Mutating settingsStore directly (as Gear menu does) must update status menu checkmarks on menuNeedsUpdate.
        settings.triggerMode = .menuBar
        settings.appearanceMode = .dark
        settings.editorFontStyle = .handwritten
        appDelegate.menuNeedsUpdate(menu)
        #expect(triggerSubmenu.items.first { $0.title == "仅菜单栏" }?.state == .on)
        #expect(appearanceSubmenu.items.first { $0.title == "深色" }?.state == .on)
        #expect(fontSubmenu.items.first { $0.title == "手札体" }?.state == .on)
    }

    // MARK: - Narrow Window Acceptance: 400pt & 420pt across all timer states & languages

    @Test func narrowWindowsNeverClipOrOverlapGearAcrossAllTimerStates() throws {
        let configs: [(width: CGFloat, isPinned: Bool, isEdge: Bool)] = [
            (400, false, false),
            (420, false, false),
            (420, true, false),
            (420, true, true)
        ]
        for config in configs {
            for language in [AppLanguage.chinese, .english] {
                for state in [(false, false), (true, false), (true, true)] {
                    let fixture = try makeFixture(text: "# 窄窗测试", mode: .dark, language: language)
                    defer { fixture.cleanup() }
                    let rendered = try renderToolbar(
                        fixture: fixture,
                        width: config.width,
                        isPinned: config.isPinned,
                        isRightEdgeDocked: config.isEdge,
                        timerActive: state.0,
                        paused: state.1
                    )
                    #expect(
                        rendered.naturalFittingSize.width <= config.width,
                        "Overflow at width=\(config.width) pinned=\(config.isPinned) edge=\(config.isEdge) lang=\(language) state=\(state): natural=\(rendered.naturalFittingSize.width)"
                    )
                    // Gear occupies rightmost 24pt inside 12pt trailing padding.
                    let gearSlot = CGRect(x: config.width - 12 - 24, y: 2, width: 24, height: rendered.boundsSize.height - 4)
                    let gearInk = inkBoundingBox(in: rendered.bitmap, boundsSize: rendered.boundsSize, rect: gearSlot)
                    #expect(gearInk.count > 0, "Gear clipped at width=\(config.width) state=\(state)")
                    if let box = gearInk.bounds {
                        #expect(box.maxX <= config.width - 12 + 0.5, "Gear overflowed trailing inset at width=\(config.width)")
                    }
                }
            }
        }
    }
}
