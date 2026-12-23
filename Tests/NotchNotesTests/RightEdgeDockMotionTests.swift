import AppKit
import Foundation
import QuartzCore
import SleepGuardCore
import Testing
@testable import NotchNotes

private final class StubMotionLaunchAtLoginController: LaunchAtLoginControlling {
    var canConfigure = true
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
    func openApprovalSettings() {}
}

@MainActor
private final class StubMotionSystemSleepGuard: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    func start() throws { isRunning = true }
    func waitUntilReady() async throws {}
    func requestStop() { isRunning = false }
    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool { isRunning = false; return true }
}

@MainActor
struct RightEdgeDockMotionTests {

    // MARK: - 1. Four-State Machine & Physics Spring

    @Test func revealSpringConvergesSmoothlyWithoutVisibleOvershoot() throws {
        var motion = RightEdgeDockMotion()
        #expect(motion.phase == .collapsed)
        #expect(motion.progress == 0)
        #expect(motion.velocity == 0)

        motion.beginReveal()
        #expect(motion.phase == .revealing)

        let dt = 1.0 / 120.0
        var elapsed = 0.0
        var maxProgress = 0.0
        var prevProgress = 0.0
        var reached95At: Double?

        for _ in 0..<180 {
            motion.step(dt: dt)
            elapsed += dt
            maxProgress = max(maxProgress, motion.progress)
            if reached95At == nil && motion.progress >= 0.95 {
                reached95At = elapsed
            }
            // Monotonic or effectively no visible overshoot (< 0.5%)
            #expect(motion.progress <= 1.005)
            prevProgress = motion.progress
            if motion.phase == .revealed { break }
        }

        #expect(motion.phase == .revealed)
        #expect(motion.progress == 1.0)
        #expect(motion.velocity == 0.0)
        #expect(maxProgress <= 1.005)
        #expect(prevProgress == 1.0)
        let settle95 = try #require(reached95At)
        #expect(settle95 >= 0.16 && settle95 <= 0.36)
    }

    @Test func collapseSpringIsCriticallyDampedWithZeroUndershoot() throws {
        var motion = RightEdgeDockMotion()
        motion.snapRevealed()
        #expect(motion.phase == .revealed)
        #expect(motion.progress == 1.0)

        motion.beginCollapse()
        #expect(motion.phase == .collapsing)

        let dt = 1.0 / 120.0
        var elapsed = 0.0
        var minProgress = 1.0
        var reached05At: Double?

        for _ in 0..<180 {
            motion.step(dt: dt)
            elapsed += dt
            minProgress = min(minProgress, motion.progress)
            if reached05At == nil && motion.progress <= 0.05 {
                reached05At = elapsed
            }
            if motion.phase == .collapsed { break }
        }

        #expect(motion.phase == .collapsed)
        #expect(motion.progress == 0.0)
        #expect(motion.velocity == 0.0)
        #expect(minProgress >= -0.001)
        let settle05 = try #require(reached05At)
        #expect(settle05 >= 0.12 && settle05 <= 0.32)
    }

    @Test func midFlightInterruptionPreservesPositionAndVelocityWithoutTeleport() {
        var motion = RightEdgeDockMotion()
        motion.snapRevealed()
        motion.beginCollapse()

        // Advance partway through collapse (~100ms).
        for _ in 0..<12 {
            motion.step(dt: 1.0 / 120.0)
        }
        #expect(motion.phase == .collapsing)
        let midPosition = motion.progress
        let midVelocity = motion.velocity
        #expect(midPosition > 0.15 && midPosition < 0.85)
        #expect(midVelocity < 0)

        // Reverse direction mid-flight -> must keep exact position & velocity (no teleport to 0).
        motion.beginReveal()
        #expect(motion.phase == .revealing)
        #expect(motion.progress == midPosition)
        #expect(motion.velocity == midVelocity)

        // Stepping forward smoothly decelerates negative velocity then climbs back to 1.0.
        motion.step(dt: 1.0 / 120.0)
        #expect(abs(motion.progress - midPosition) < 0.08)

        for _ in 0..<180 {
            motion.step(dt: 1.0 / 120.0)
            if motion.phase == .revealed { break }
        }
        #expect(motion.phase == .revealed)
        #expect(motion.progress == 1.0)
    }

    @Test func dtClampingPreventsLargeJumpsAfterMainThreadStall() {
        var motion = RightEdgeDockMotion()
        motion.beginReveal()
        // Simulate a 2-second Space-switch stall; dt must be clamped so it does not jump straight to 1.
        motion.step(dt: 2.0)
        #expect(motion.phase == .revealing)
        #expect(motion.progress > 0 && motion.progress < 0.5)
    }

    @Test func handleAlphaAndShiftStayContinuousAcrossZeroToQuarterProgress() {
        var motion = RightEdgeDockMotion()
        #expect(motion.handleAlpha == 1.0)
        #expect(motion.handleHorizontalShift == 0.0)
        #expect(motion.shouldShowHandleWindow)

        motion.setProgressForTesting(0.125, phase: .revealing)
        #expect(abs(motion.handleAlpha - 0.5) < 0.02)
        #expect(motion.handleHorizontalShift > 0 && motion.handleHorizontalShift < RightEdgeDockMotion.handleRetractOffset)
        #expect(motion.shouldShowHandleWindow)

        motion.setProgressForTesting(0.25, phase: .revealing)
        #expect(motion.handleAlpha == 0.0)
        #expect(motion.handleHorizontalShift == RightEdgeDockMotion.handleRetractOffset)
        #expect(!motion.shouldShowHandleWindow)

        motion.setProgressForTesting(0.6, phase: .collapsing)
        #expect(motion.handleAlpha == 0.0)
        #expect(!motion.shouldShowHandleWindow)

        // Crossing back below 0.25 re-enables handle seamlessly near alpha 0.
        motion.setProgressForTesting(0.20, phase: .collapsing)
        #expect(motion.shouldShowHandleWindow)
        #expect(motion.handleAlpha > 0 && motion.handleAlpha < 0.3)

        // Drawer translation maps 0 -> full travel (panel + shadow), 1 -> exact 0.
        let travel: CGFloat = 420 + NotchGeometry.edgeShadowInset
        motion.snapCollapsed()
        #expect(motion.drawerTranslationX(travelDistance: travel) == travel)
        motion.snapRevealed()
        #expect(motion.drawerTranslationX(travelDistance: travel) == 0)
    }

    // MARK: - 2. Ergonomics: Widened Hover Zone, 140ms Anti-Accidental Delay & 0ms Click

    @Test func hoverRequires140msDwellWhileEarlyExitCancelsAndClickRevealsImmediately() async throws {
        let display = makeBuiltInDisplay()
        var pointer = NSPoint(x: 700, y: 500)
        let env = try makeController(
            displays: [display],
            pointerLocationProvider: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // Widened hover zone must be at least 24pt wide and 110pt tall.
        let hoverZone = c.currentEdgeHandleHoverFrame
        #expect(hoverZone.width >= NotchGeometry.edgeHandleHoverWidth)
        #expect(hoverZone.height >= NotchGeometry.edgeHandleMinHoverHeight)
        #expect(abs(hoverZone.maxX - display.frame.maxX) <= 1)

        // 1. Brush across handle and leave before 140ms -> must NOT reveal.
        let edgePoint = NSPoint(x: display.frame.maxX - 18, y: hoverZone.midY)
        pointer = edgePoint
        c.handleMouseLocation(edgePoint, pressedMouseButtons: 0)
        #expect(!c.isRightEdgeRevealed)

        try await Task.sleep(for: .milliseconds(60))
        pointer = NSPoint(x: 600, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(130))
        #expect(!c.isRightEdgeRevealed)

        // 2. Dwell in widened hover zone for >= 140ms -> reveals passively (without stealing focus).
        pointer = edgePoint
        c.handleMouseLocation(edgePoint, pressedMouseButtons: 0)
        #expect(!c.isRightEdgeRevealed)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.isRightEdgeRevealed)
        #expect(!c.drawerPanel.allowsKeyActivation)

        // Hide back to collapsed.
        c.hideEdgeDockedPanel(animated: false, returnFocus: false)
        #expect(!c.isRightEdgeRevealed)

        // 3. Clicking the handle triggers 0ms immediate reveal + key activation.
        c.handleEdgeHandleClick()
        #expect(c.isRightEdgeRevealed)
        #expect(c.drawerPanel.allowsKeyActivation)
    }

    // MARK: - 3. Focus Protection, 350ms Leave Grace, Shadow Margin Outside Click, Esc & App Switch

    @Test func hoverPreviewAutoCollapsesAfter350msWhileActivatedPanelStaysOpenUntilOutsideClickOrEsc() async throws {
        let display = makeBuiltInDisplay()
        var pointer = NSPoint(x: 700, y: 500)
        let env = try makeController(
            displays: [display],
            pointerLocationProvider: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // Passive hover preview: stays open inside 16pt left margin, collapses after 350ms when leaving.
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(c.isRightEdgeRevealed)

        // Point inside 16pt left stay margin -> stays open.
        let withinMargin = NSPoint(x: c.currentDrawerFrame.minX - 10, y: c.currentDrawerFrame.midY)
        pointer = withinMargin
        c.handleMouseLocation(withinMargin, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(400))
        #expect(c.isRightEdgeRevealed)

        // Move far outside -> NOT collapsed at 200ms (< 350ms), collapsed after 420ms.
        pointer = NSPoint(x: 300, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(c.isRightEdgeRevealed)
        try await Task.sleep(for: .milliseconds(230))
        #expect(!c.isRightEdgeRevealed)

        // Activated (clicked) panel: moving pointer far away must NOT auto-collapse even after 450ms.
        c.revealEdgeDockedPanel(animated: false, activate: true)
        #expect(c.isRightEdgeRevealed)
        #expect(c.drawerPanel.allowsKeyActivation)
        pointer = NSPoint(x: 200, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(450))
        #expect(c.isRightEdgeRevealed)

        // Clicking inside the transparent left shadow inset (outside content rect) counts as outside click -> collapses immediately.
        let shadowMarginClick = NSPoint(x: c.currentDrawerFrame.minX - 12, y: c.currentDrawerFrame.midY)
        #expect(c.drawerPanel.frame.contains(shadowMarginClick))
        #expect(!c.currentDrawerFrame.contains(shadowMarginClick))
        c.handleRightEdgeOutsideClick(at: shadowMarginClick)
        #expect(!c.isRightEdgeRevealed)

        // Switching app (resign active) collapses activated right-edge panel immediately.
        c.revealEdgeDockedPanel(animated: false, activate: true)
        #expect(c.isRightEdgeRevealed)
        c.handleApplicationDidResignActiveForTesting()
        #expect(!c.isRightEdgeRevealed)

        // Esc collapses activated right-edge panel immediately.
        c.revealEdgeDockedPanel(animated: false, activate: true)
        #expect(c.isRightEdgeRevealed)
        #expect(c.handleDrawerEscape())
        #expect(!c.isRightEdgeRevealed)
    }

    // MARK: - 4. Rendering, Zero-Jump Undock & Performance Contracts

    @Test func fixedHostWindowShadowInsetIdentityTransformAndZeroJumpUndock() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        #expect(c.drawerPanel.hasShadow)

        // Dock to right edge: native window shadow disabled; host window carries shadow inset;
        // content layer sits clipped off right edge when collapsed.
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        #expect(!c.drawerPanel.hasShadow)
        #expect(abs(c.drawerPanel.frame.maxX - display.frame.maxX) <= 1)
        #expect(abs(c.drawerPanel.frame.width - (c.currentDrawerFrame.width + NotchGeometry.edgeShadowInset)) <= 1)

        // Reveal: host frame stays fixed at right edge, content layer transform is exact CATransform3DIdentity.
        let hostFrameBeforeReveal = c.drawerPanel.frame
        c.revealEdgeDockedPanel(animated: false, activate: true)
        #expect(!c.drawerPanel.hasShadow)
        #expect(abs(c.drawerPanel.frame.maxX - display.frame.maxX) <= 1)
        #expect(abs(c.drawerPanel.frame.minX - hostFrameBeforeReveal.minX) <= 1)
        #expect(CATransform3DEqualToTransform(c.currentEdgeSlideLayerTransform, CATransform3DIdentity))

        // Mid-collapse animation keeps drawerState.isExpanded == true until settled (no early UI flash-out),
        // and updates layer translation smoothly without moving drawerPanel.frame.
        let hostFrameBeforeStep = c.drawerPanel.frame
        c.beginRightEdgeMotionCollapseForTesting()
        c.stepRightEdgeMotion(dt: 0.05)
        #expect(c.rightEdgeMotionPhase == .collapsing)
        #expect(c.drawerState.isExpanded)
        #expect(c.drawerPanel.frame == hostFrameBeforeStep)
        #expect(c.currentEdgeSlideTranslationX > 0)

        // Mid-flight reversal: pointer re-entering stay region during collapse smoothly reverses
        // without teleporting back to full travel distance or resetting drawerPanel.frame.
        let txBeforeReverse = c.currentEdgeSlideTranslationX
        let midContentPoint = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
        c.handleMouseLocation(midContentPoint, pressedMouseButtons: 0)
        #expect(c.rightEdgeMotionPhase == .revealed)
        #expect(c.drawerPanel.frame == hostFrameBeforeStep)
        #expect(txBeforeReverse > 0)

        // Now step a full collapse to completion -> drawerState.isExpanded turns false & translation reaches full travel.
        c.beginRightEdgeMotionCollapseForTesting()
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .collapsed { break }
        }
        #expect(c.rightEdgeMotionPhase == .collapsed)
        #expect(!c.drawerState.isExpanded)
        #expect(!c.isRightEdgeRevealed)
        #expect(abs(c.currentEdgeSlideTranslationX - c.drawerPanel.frame.width) <= 1)

        // Reveal again and undock by dragging left -> zero content-frame jump & native shadow restored.
        c.revealEdgeDockedPanel(animated: false, activate: true)
        let contentBeforeDrag = c.currentDrawerFrame
        let grab = NSPoint(x: contentBeforeDrag.midX, y: contentBeforeDrag.maxY - 12)
        c.beginWindowDrag(at: grab)
        let pullDeltaX: CGFloat = 40
        let pulled = NSPoint(x: grab.x - pullDeltaX, y: grab.y)
        c.updateWindowDrag(to: pulled)
        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned)
        #expect(c.drawerPanel.hasShadow)
        #expect(abs(c.drawerPanel.frame.minX - (contentBeforeDrag.minX - pullDeltaX)) <= 1)
        #expect(abs(c.drawerPanel.frame.width - contentBeforeDrag.width) <= 1)
        #expect(CATransform3DEqualToTransform(c.currentEdgeSlideLayerTransform, CATransform3DIdentity))
        c.endWindowDrag(at: pulled, animated: false)
    }

    @Test func idleRightEdgeModeCachesDisplaysAndDoesNotPollFullScreenOnMouseTick() throws {
        let display = makeBuiltInDisplay()
        var displayProviderCalls = 0
        var fullScreenCheckCalls = 0
        let env = try makeController(
            displaysProvider: {
                displayProviderCalls += 1
                return [display]
            },
            fullScreenChecker: { _ in
                fullScreenCheckCalls += 1
                return false
            }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // Idle right-edge docked state must NOT run the 60Hz mouse polling timer.
        #expect(!c.isMousePollingTimerActive)

        // Reset counters after initial docking.
        let callsAfterDock = displayProviderCalls
        let fsCallsAfterDock = fullScreenCheckCalls

        // Repeated pointer moves & hover queries reuse cached display topology (0 extra provider calls).
        for i in 0..<40 {
            c.handleMouseLocation(NSPoint(x: 400 + CGFloat(i), y: 500), pressedMouseButtons: 0)
        }
        #expect(displayProviderCalls == callsAfterDock)
        // Must NOT trigger 0.25s synchronous full-screen polling during mouse handling.
        #expect(fullScreenCheckCalls == fsCallsAfterDock)

        // Posting screenParametersChanged refreshes the cached display topology once (and re-checks full-screen once).
        c.handleScreenParametersChangedForTesting()
        #expect(displayProviderCalls == callsAfterDock + 1)
        let fsCallsAfterScreenChange = fullScreenCheckCalls
        #expect(fsCallsAfterScreenChange == fsCallsAfterDock + 1)

        // Space change triggers event-driven full-screen refresh.
        c.activeSpaceChanged()
        #expect(fullScreenCheckCalls == fsCallsAfterScreenChange + 1)
    }

    @Test func rightEdgeRevealedAutoGrowKeepsRightEdgeFlushAndIdentityTransform() async throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.noteStore.updateText("短内容")
        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: true)

        let beforeContent = c.currentDrawerFrame
        let longText = (1...18).map { "- [ ] 贴边自动长高第 \($0) 行测试内容" }.joined(separator: "\n")
        c.noteStore.updateText(longText)
        try await Task.sleep(for: .milliseconds(100))

        let afterContent = c.currentDrawerFrame
        #expect(afterContent.height > beforeContent.height + 60)
        #expect(abs(afterContent.maxX - display.frame.maxX) <= 1)
        #expect(abs(c.drawerPanel.frame.maxX - display.frame.maxX) <= 1)
        #expect(CATransform3DEqualToTransform(c.currentEdgeSlideLayerTransform, CATransform3DIdentity))
    }

    // MARK: - Helpers

    private func makeBuiltInDisplay(scale: CGFloat = 2.0) -> DisplayMetrics {
        DisplayMetrics(
            displayID: 701,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: scale
        )
    }

    private func makeController(
        displays: [DisplayMetrics]? = nil,
        displaysProvider: (() -> [DisplayMetrics])? = nil,
        pointerLocationProvider: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        fullScreenChecker: ((CGDirectDisplayID) -> Bool)? = nil
    ) throws -> (
        controller: NotchPanelController,
        cleanup: @MainActor () -> Void
    ) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RightEdgeDockMotionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let suiteName = "NotchNotesTests.RightEdgeMotion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NoteStore(
            defaults: defaults,
            archiveURL: tempDir.appendingPathComponent("notes.json")
        )
        let settingsStore = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubMotionSystemSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: StubMotionLaunchAtLoginController()
        )
        settingsStore.triggerMode = .hover
        let fileShelfStore = FileShelfStore(defaults: defaults)
        let resolvedDisplaysProvider: () -> [DisplayMetrics] = displaysProvider
            ?? displays.map { fixed in { fixed } }
            ?? { NSScreen.screens.compactMap(\.displayMetrics) }

        let controller = NotchPanelController(
            store: store,
            settingsStore: settingsStore,
            fileShelfStore: fileShelfStore,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: pointerLocationProvider,
            displaysProvider: resolvedDisplaysProvider,
            fullScreenChecker: fullScreenChecker
        )

        let cleanup: @MainActor () -> Void = {
            controller.flush()
            defaults.removeTestSuiteAndPlist(named: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        return (controller, cleanup)
    }
}
