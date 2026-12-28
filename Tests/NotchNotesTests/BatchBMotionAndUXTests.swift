import AppKit
import Foundation
import Testing
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct BatchBMotionAndUXTests {
    private final class StubLaunchAtLogin: LaunchAtLoginControlling {
        var canConfigure = false
        var status: LaunchAtLoginStatus = .notRegistered
        func register() throws {}
        func unregister() throws {}
        func openApprovalSettings() {}
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeBuiltInDisplay(id: CGDirectDisplayID = 9601) -> DisplayMetrics {
        DisplayMetrics(
            displayID: id,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    // MARK: - Module 1: Note List Navigation & Haptics

    @Test func noteListKeyboardNavigatesNotesAndWrapsCleanly() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBShortcuts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBShortcuts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 第一篇")
        let second = store.addTab(text: "# 第二篇", select: false)
        store.selectTab(store.tabs[0].id)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)

        // Opening note list highlights active note tab[0].
        controller.drawerState.showNotes(store)
        #expect(controller.drawerState.highlightedNoteID == store.tabs[0].id)

        // Down arrow moves to second note -> Enter selects second note.
        #expect(controller.handleNoteKey(code: 125, characters: "", modifiers: []))
        #expect(controller.drawerState.highlightedNoteID == second.id)
        #expect(controller.handleNoteKey(code: 36, characters: "", modifiers: []))
        #expect(store.activeTabID == second.id)
        #expect(controller.drawerState.highlightedNoteID == nil)

        // From tab[0], Up arrow wraps to last note.
        controller.drawerState.highlightedNoteID = store.tabs[0].id
        #expect(controller.handleNoteKey(code: 126, characters: "", modifiers: []))
        #expect(controller.drawerState.highlightedNoteID == second.id)
        #expect(controller.handleNoteKey(code: 36, characters: "", modifiers: []))
        #expect(store.activeTabID == second.id)
    }

    @Test func hapticsFireOncePerPhysicalMilestoneWithoutSpam() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBHaptics")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBHaptics.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var events: [NotchHaptics.Event] = []
        NotchHaptics.observerForTesting = { events.append($0) }
        defer { NotchHaptics.observerForTesting = nil }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 第一篇")

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: display.frame.midX, y: display.frame.midY) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)

        // 1. Detach from notch by dragging down past threshold -> .detachToFloating once.
        let docked = controller.currentDrawerFrame
        let start = NSPoint(x: docked.midX, y: docked.maxY - 12)
        controller.beginWindowDrag(at: start)
        controller.updateWindowDrag(to: NSPoint(x: start.x, y: start.y - 24))
        #expect(events.contains(.detachToFloating), "Detaching from notch must emit .detachToFloating haptic")
        controller.endWindowDrag(at: NSPoint(x: start.x, y: start.y - 24), animated: false)

        // 2. Entering notch snap zone twice in a row fires .snapTargetHit ONCE (not spamming per mouseDragged).
        events.removeAll()
        let snapPoint = NSPoint(x: display.frame.midX, y: display.frame.maxY - 10)
        let nearTopFrame = NSRect(x: display.frame.midX - 210, y: display.frame.maxY - 240, width: 420, height: 228)
        controller.updateNotchSnapHint(pointer: snapPoint, floatingFrame: nearTopFrame)
        controller.updateNotchSnapHint(pointer: NSPoint(x: snapPoint.x + 2, y: snapPoint.y), floatingFrame: nearTopFrame)
        #expect(events == [.snapTargetHit], "Snap zone entry must emit .snapTargetHit exactly once (got \(events))")

        // 3. Entering right-edge dock zone twice fires .edgeDockTargetHit ONCE.
        events.removeAll()
        let edgePoint = NSPoint(x: display.frame.maxX - 8, y: display.frame.midY)
        let nearRightFrame = NSRect(x: display.frame.maxX - 400, y: display.frame.midY - 120, width: 420, height: 228)
        controller.updateRightEdgeDockHint(pointer: edgePoint, floatingFrame: nearRightFrame)
        controller.updateRightEdgeDockHint(pointer: NSPoint(x: edgePoint.x - 1, y: edgePoint.y + 2), floatingFrame: nearRightFrame)
        #expect(events == [.edgeDockTargetHit], "Right-edge dock zone entry must emit .edgeDockTargetHit exactly once (got \(events))")
    }

    // MARK: - Module 2: Notch <-> Floating Physical Transitions & No-Notch Unfurl

    @Test func noNotchRevealShapeUnfurlsFromZeroHeightWhilePhysicalNotchPreservesCompactOrigin() {
        let compact = CGSize(width: 190, height: 32)
        let canvas = CGRect(x: 0, y: 0, width: 480, height: 408)

        // Physical notch keeps exact compact start height at progress = 0 (hidden behind hardware notch).
        let notchedAtZero = NotchRevealShape(compact: compact, progress: 0, hasPhysicalNotch: true)
            .path(in: canvas).boundingRect
        #expect(abs(notchedAtZero.height - 32) < 0.01)

        // No physical notch must start at height == 0 so no paper strip pops in the menu bar at frame 0.
        let noNotchAtZero = NotchRevealShape(compact: compact, progress: 0, hasPhysicalNotch: false)
            .path(in: canvas).boundingRect
        #expect(noNotchAtZero.isEmpty || noNotchAtZero.height < 0.1, "No-notch reveal at t=0 must have 0 height, got \(noNotchAtZero)")

        let noNotchHalf = NotchRevealShape(compact: compact, progress: 0.5, hasPhysicalNotch: false)
            .path(in: canvas).boundingRect
        #expect(abs(noNotchHalf.minY - canvas.minY) < 0.01)
        #expect(abs(noNotchHalf.height - canvas.height * 0.5) < 1.0)
    }

    @Test func notchPullPrePeelProgressTracksDownwardPullAndResetsOnCancelOrDetach() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBPrePeel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBPrePeel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        let docked = controller.currentDrawerFrame
        let start = NSPoint(x: docked.midX, y: docked.maxY - 12)
        controller.beginWindowDrag(at: start)

        // Pulling 5pt downward (halfway to 10pt threshold) produces ~0.5 pre-peel tension without detaching.
        controller.updateWindowDrag(to: NSPoint(x: start.x, y: start.y - 5))
        #expect(!controller.isPinned)
        #expect(controller.drawerState.notchPullProgress > 0.4 && controller.drawerState.notchPullProgress < 0.6)

        // Releasing before threshold resets pre-peel tension cleanly to 0.
        controller.endWindowDrag(at: NSPoint(x: start.x, y: start.y - 5), animated: false)
        #expect(controller.drawerState.notchPullProgress == 0)

        // Pulling past threshold detaches AND resets pre-peel tension to 0.
        controller.beginWindowDrag(at: start)
        controller.updateWindowDrag(to: NSPoint(x: start.x, y: start.y - 16))
        #expect(controller.isPinned)
        #expect(controller.drawerState.notchPullProgress == 0)
        controller.endWindowDrag(at: NSPoint(x: start.x, y: start.y - 16), animated: false)
    }

    @Test func snapBackToNotchKeepsWindowSizeConstantWithoutCrushingLayout() async throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBSnapSuction")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBSnapSuction.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 防挤压测试\n正文内容")
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { NSPoint(x: display.frame.midX, y: display.frame.midY) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { false }
        )
        defer {
            controller.drawerPanel.orderOut(nil)
            controller.hotPanelForTesting.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        controller.drawerPanel.alphaValue = 0
        controller.setPinned(true, animated: false)
        let floatingSize = controller.drawerPanel.frame.size
        #expect(floatingSize.width >= NotchPanelController.floatingMinWidth - 1)
        #expect(floatingSize.height >= NotchPanelController.floatingMinHeight - 1)

        var recordedSizes: [NSSize] = []
        controller.drawerPanel.onSetFrameForTesting = { rect in
            recordedSizes.append(rect.size)
        }

        controller.snapFloatingWindowBackToNotch(displayID: display.displayID, animated: true)
        for _ in 0..<80 where controller.isExpanded {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!controller.isExpanded)
        #expect(!controller.isPinned)
        // Must NEVER crush window size down to 185x32 notch rect during snap-back!
        let minWidthSeen = recordedSizes.map(\.width).min() ?? floatingSize.width
        let minHeightSeen = recordedSizes.map(\.height).min() ?? floatingSize.height
        #expect(
            minWidthSeen >= floatingSize.width - 1 && minHeightSeen >= floatingSize.height - 1,
            "Snap-back crushed window size down to \(minWidthSeen)x\(minHeightSeen) instead of GPU suction"
        )
    }

    @Test func unpinAnimatedKeepsShadowDuringFlightAndClearsOnLanding() async throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBUnpinMorph")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBUnpinMorph.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        settings.appearanceMode = .dark
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { NSPoint(x: display.frame.midX, y: display.frame.midY) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { false }
        )
        defer {
            controller.drawerPanel.orderOut(nil)
            controller.hotPanelForTesting.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        controller.drawerPanel.alphaValue = 0
        controller.setPinned(true, animated: false)
        #expect(controller.drawerPanel.hasShadow)

        // Start animated ⇧⌘P return to notch: shadow must NOT hard-cut off at frame 0 mid-air.
        controller.setPinned(false, animated: true)
        #expect(!controller.isPinned)
        #expect(controller.drawerPanel.hasShadow, "⇧⌘P unpin must keep shadow during mid-air flight instead of hard-cutting at t=0")

        // After 0.20s flight lands on dark notch, shadow cleanly turns off.
        for _ in 0..<80 where controller.drawerPanel.hasShadow {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!controller.drawerPanel.hasShadow, "Shadow must turn off cleanly after landing on dark notch")
    }

    // MARK: - Module 3: Right-Edge Dock Polish

    @Test func rightEdgeDockFromOverhangingFloatingPositionContinuesWithoutBackwardJump() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBEdgeOverhang")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBEdgeOverhang.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        controller.simulatesLiveEdgeAnimationForTesting = true
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)
        // Simulate floating window pushed 100pt past display's outer right edge at drop time.
        let overhang: CGFloat = 100
        let droppedOrigin = NSPoint(
            x: display.frame.maxX - controller.drawerPanel.frame.width + overhang,
            y: display.frame.midY - 120
        )
        controller.drawerPanel.isDraggingFloatingWindow = true
        controller.drawerPanel.setFrameOrigin(droppedOrigin)
        controller.drawerPanel.isDraggingFloatingWindow = false

        controller.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: true)
        #expect(controller.rightEdgeMotionPhase == .collapsing)
        // Frame-0 translation must start near the dropped overhang (~100pt), NOT jump back to 0pt!
        #expect(
            abs(controller.currentEdgeSlideTranslationX - overhang) <= 4.0,
            "Right-edge dock jumped backward to tx=\(controller.currentEdgeSlideTranslationX) instead of continuing from overhang=\(overhang)"
        )
    }

    @Test func rightEdgeShadowVerticalInsetClearsFullShadowSpread() {
        // Dark shadowRadius = 14, shadowOffset.y = -2 -> needs >= 28pt bottom headroom to prevent flat clipping.
        #expect(
            NotchGeometry.edgeShadowVerticalInset >= 28,
            "edgeShadowVerticalInset (\(NotchGeometry.edgeShadowVerticalInset)) is too tight for radius-14 shadow"
        )
    }

    @Test func autoGrowDefersWhileRightEdgeDisplayLinkIsAnimating() async throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchBEdgeHeightRace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchBEdgeHeightRace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = makeBuiltInDisplay()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("短")
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        controller.simulatesLiveEdgeAnimationForTesting = true
        controller.simulatesLiveHeightAnimationForTesting = true
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)
        try await Task.sleep(for: .milliseconds(60))
        controller.dockFloatingWindowToRightEdge(displayID: display.displayID, animated: false)
        controller.revealEdgeDockedPanel(animated: true, activate: false)
        #expect(controller.rightEdgeMotionPhase == .revealing)

        // Updating text to trigger auto-grow mid-edge-slide must NOT start heightDisplayLink concurrently!
        let heightBefore = controller.currentDrawerFrame.height
        store.updateText((1...25).map { "- [ ] 贴边滑出中增高测试第\($0)行" }.joined(separator: "\n"))
        try await Task.sleep(for: .milliseconds(80))
        controller.updateFloatingHeightToFitContent(animated: true)
        #expect(!controller.isHeightAnimatingForTesting, "heightDisplayLink must not run concurrently with edgeDisplayLink")
        #expect(abs(controller.currentDrawerFrame.height - heightBefore) <= 1)

        // Once edge reveal settles, deferred auto-grow runs cleanly.
        for _ in 0..<180 where controller.rightEdgeMotionPhase == .revealing {
            controller.stepRightEdgeMotion(dt: 1.0 / 120.0)
        }
        #expect(controller.rightEdgeMotionPhase == .revealed)
        try await Task.sleep(for: .milliseconds(80))
        #expect(controller.isHeightAnimatingForTesting || controller.currentDrawerFrame.height > heightBefore + 40)
    }
}
