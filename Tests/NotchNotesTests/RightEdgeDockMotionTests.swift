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

    // MARK: - 5. Review Regression Tests (P1-1 through P1-6 & P2)

    @Test func explicitCollapseSuppressesHoverReopenUntilPointerExitsHandleZone() async throws {
        let display = makeBuiltInDisplay()
        var pointer = NSPoint(x: display.frame.maxX - 8, y: display.visibleFrame.midY)
        let env = try makeController(
            displays: [display],
            pointerLocationProvider: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller
        c.simulatesLiveEdgeAnimationForTesting = true

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)

        // 1. Just dropped onto right edge (animated collapse): jiggling mouse 1pt on panel/handle must NOT rebound.
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: true)
        #expect(c.rightEdgeMotionPhase == .collapsing)
        c.stepRightEdgeMotion(dt: 0.05)
        pointer = NSPoint(x: display.frame.maxX - 9, y: display.visibleFrame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        #expect(c.rightEdgeMotionPhase == .collapsing)

        // Finish collapse while pointer is still resting inside the handle hover zone.
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .collapsed { break }
        }
        #expect(c.rightEdgeMotionPhase == .collapsed)

        // Jiggling 1pt inside handle hover zone right after explicit collapse must NOT reopen even after 180ms.
        pointer = NSPoint(x: display.frame.maxX - 7, y: display.visibleFrame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.rightEdgeMotionPhase == .collapsed)

        // Move pointer OUTSIDE handle hover zone, then re-enter and dwell 140ms -> now reopens normally.
        pointer = NSPoint(x: 600, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        pointer = NSPoint(x: display.frame.maxX - 8, y: c.currentEdgeHandleHoverFrame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.rightEdgeMotionPhase == .revealing || c.rightEdgeMotionPhase == .revealed)
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .revealed { break }
        }
        #expect(c.rightEdgeMotionPhase == .revealed)

        // 2. Explicit Esc collapse: jiggling mouse over old panel area during collapsing must NOT rebound.
        #expect(c.handleDrawerEscape())
        #expect(c.rightEdgeMotionPhase == .collapsing)
        c.stepRightEdgeMotion(dt: 0.04)
        pointer = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        #expect(c.rightEdgeMotionPhase == .collapsing)

        // Finish collapse, then test hover-leave collapse CAN still reverse mid-flight when pointer returns.
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .collapsed { break }
        }
        pointer = NSPoint(x: 500, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(c.rightEdgeMotionPhase == .revealed)

        // Hover-leave triggers collapse after 350ms; returning pointer mid-flight MUST reverse cleanly.
        pointer = NSPoint(x: 300, y: 500)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(400))
        #expect(c.rightEdgeMotionPhase == .collapsing)
        c.stepRightEdgeMotion(dt: 0.05)
        pointer = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
        c.handleMouseLocation(pointer, pressedMouseButtons: 0)
        #expect(c.rightEdgeMotionPhase == .revealing)
    }

    @Test func localClickOnShadowMarginOrUnrevealedAreaDismissesWithoutActivating() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // 1. Passive hover preview: local click delivered to host window inside left 12pt shadow inset
        // must NOT activate drawerPanel and must dismiss immediately.
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(!c.drawerPanel.allowsKeyActivation)
        let shadowScreenPt = NSPoint(x: c.currentDrawerFrame.minX - 12, y: c.currentDrawerFrame.midY)
        let shadowWindowPt = c.drawerPanel.convertPoint(fromScreen: shadowScreenPt)
        let shadowDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: shadowWindowPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: c.drawerPanel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        c.drawerPanel.sendEvent(shadowDown)
        #expect(!c.drawerPanel.allowsKeyActivation)
        #expect(!c.isRightEdgeRevealed)

        // 2. Early reveal (progress = 0.25): clicking unrevealed left half of target content frame
        // must be treated as outside click and dismiss without activating.
        c.simulatesLiveEdgeAnimationForTesting = true
        c.revealEdgeDockedPanel(animated: true, activate: false)
        // Step until roughly ~25% revealed.
        for _ in 0..<4 {
            c.stepRightEdgeMotion(dt: 1.0 / 60.0)
        }
        let visibleRect = c.currentVisibleRightEdgeContentFrame
        let targetRect = c.currentDrawerFrame
        #expect(visibleRect.width > 0 && visibleRect.width < targetRect.width * 0.7)

        let uncoveredScreenPt = NSPoint(x: targetRect.minX + 12, y: targetRect.midY)
        #expect(!visibleRect.contains(uncoveredScreenPt))
        c.handleRightEdgeOutsideClick(at: uncoveredScreenPt)
        #expect(c.rightEdgeMotionPhase == .collapsing)
        #expect(!c.drawerPanel.allowsKeyActivation)
    }

    @Test func createNoteAndExpandWhileRightEdgeDockedRevealEdgePanelWithFocusAndEscape() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        #expect(c.rightEdgeMotionPhase == .collapsed)

        let initialTabCount = c.noteStore.tabs.count
        c.createNote()
        #expect(c.noteStore.tabs.count == initialTabCount + 1)
        #expect(c.isRightEdgeDocked)
        #expect(c.rightEdgeMotionPhase == .revealed)
        #expect(c.drawerPanel.allowsKeyActivation)
        #expect(CATransform3DEqualToTransform(c.currentEdgeSlideLayerTransform, CATransform3DIdentity))
        #expect(abs(c.currentDrawerFrame.maxX - display.frame.maxX) <= 1)

        // Pressing Esc must cleanly collapse the edge-docked panel.
        #expect(c.handleDrawerEscape())
        #expect(c.rightEdgeMotionPhase == .collapsed)
        #expect(!c.isRightEdgeRevealed)

        // Generic expand() (e.g. "Show Notes" menu item) also reveals right-edge panel instead of notch.
        c.expand(animated: false, activate: true)
        #expect(c.isRightEdgeDocked)
        #expect(c.rightEdgeMotionPhase == .revealed)
        #expect(c.drawerPanel.allowsKeyActivation)
    }

    @Test func staleAsyncFullScreenResultNeverHidesMigratedDisplayAndRecoveryTimerOnlyRunsWhileHidden() throws {
        let displayA = DisplayMetrics(
            displayID: 801,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let displayB = DisplayMetrics(
            displayID: 802,
            frame: NSRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 1512, y: 0, width: 1920, height: 1055),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        var activeDisplays = [displayA, displayB]
        var simulatedFullScreen = false
        let env = try makeController(
            displaysProvider: { activeDisplays },
            fullScreenChecker: { _ in simulatedFullScreen }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: displayB.displayID, verticalCenterRatio: 0.5, animated: false)
        #expect(c.dockedEdgeDisplayID == displayB.displayID)
        #expect(!c.isFullScreenRecoveryTimerActive)

        // Capture generation & displayB before unplugging displayB and migrating to displayA.
        let staleGen = c.currentFullScreenCheckGenerationForTesting
        activeDisplays = [displayA]
        c.handleScreenParametersChangedForTesting()
        #expect(c.dockedEdgeDisplayID == displayA.displayID)
        #expect(c.isEdgeHandleVisible)

        // Stale async result from displayB (or old generation for displayA) must NOT hide displayA's handle.
        c.applyAsyncFullScreenResult(true, generation: staleGen, displayID: displayB.displayID)
        c.applyAsyncFullScreenResult(true, generation: staleGen, displayID: displayA.displayID)
        #expect(!c.isEdgeHandleHiddenForFullScreen)
        #expect(c.isEdgeHandleVisible)
        #expect(!c.isFullScreenRecoveryTimerActive)

        // Entering full-screen starts the low-frequency recovery timer; exiting full-screen restores handle & stops timer.
        simulatedFullScreen = true
        c.refreshFullScreenStateForEdgeDock()
        #expect(c.isEdgeHandleHiddenForFullScreen)
        #expect(c.isFullScreenRecoveryTimerActive)

        simulatedFullScreen = false
        c.triggerFullScreenRecoveryCheckForTesting()
        #expect(!c.isEdgeHandleHiddenForFullScreen)
        #expect(c.isEdgeHandleVisible)
        #expect(!c.isFullScreenRecoveryTimerActive)
    }

    @Test func rightEdgeSizeChangeAndDisplaySwitchMaintainFlushGeometryAndNeverSplitState() throws {
        let leftDisplay = DisplayMetrics(
            displayID: 901,
            frame: NSRect(x: -1680, y: 0, width: 1680, height: 1050),
            visibleFrame: NSRect(x: -1680, y: 0, width: 1680, height: 1025),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let rightDisplay = DisplayMetrics(
            displayID: 902,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeController(displays: [leftDisplay, rightDisplay])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: rightDisplay.displayID, verticalCenterRatio: 0.5, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: true)

        // 1. Change preset size via settings while right-edge revealed:
        // must remain flush to right edge, and floatingSize must equal pure content size (no 32pt/20pt shadow bloat).
        c.appSettingsStore.drawerSizePreset = .large
        let largeExpectedWidth = DrawerSizePreset.large.referenceSize!.width // 620
        #expect(c.isRightEdgeDocked)
        #expect(abs(c.currentDrawerFrame.width - largeExpectedWidth) <= 1)
        #expect(abs(c.currentDrawerFrame.maxX - rightDisplay.frame.maxX) <= 1)
        #expect(abs(c.drawerPanel.frame.maxX - rightDisplay.frame.maxX) <= 1)
        #expect(abs((c.drawerState.floatingSize?.width ?? 0) - largeExpectedWidth) <= 1)
        #expect(abs(c.drawerPanel.frame.width - (largeExpectedWidth + NotchGeometry.edgeShadowInset)) <= 1)

        // Spurious windowDidResize on the host window while right-edge docked must NOT pollute floatingSize with shadow insets.
        c.drawerPanel.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: c.drawerPanel))
        #expect(abs((c.drawerState.floatingSize?.width ?? 0) - largeExpectedWidth) <= 1)

        // 2. Switching fixed display preference to interior leftDisplay (no outer right edge)
        // must cleanly exit right-edge dock into top-notch mode without split state.
        c.appSettingsStore.displaySelection = .fixed(leftDisplay.displayID)
        #expect(!c.isRightEdgeDocked)
        #expect(!c.isPinned)
        #expect(c.isExpanded)
        #expect(c.currentExpandedDisplayID == leftDisplay.displayID)
        #expect(abs(c.currentDrawerFrame.midX - leftDisplay.frame.midX) <= 1)
        #expect(abs(c.currentDrawerFrame.maxY - leftDisplay.frame.maxY) <= 1)
    }

    @Test func ipcPanelCloseAndToggleReportClosedImmediatelyDuringCollapsingWhileKeepingVisualStateAlive() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller
        c.simulatesLiveEdgeAnimationForTesting = true

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // IPC open -> reports true (open).
        #expect(c.handlePanelCommand(.open) == true)
        #expect(c.isPanelOpenForIPC == true)
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .revealed { break }
        }

        // IPC close -> enters collapsing, immediately reports false (closed), while visual drawerState.isExpanded stays true until landed.
        #expect(c.handlePanelCommand(.close) == false)
        #expect(c.rightEdgeMotionPhase == .collapsing)
        #expect(c.isPanelOpenForIPC == false)
        #expect(c.drawerState.isExpanded == true)

        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .collapsed { break }
        }
        #expect(!c.drawerState.isExpanded)

        // IPC toggle open then toggle close -> immediately reports false while still collapsing.
        #expect(c.handlePanelCommand(.toggle) == true)
        for _ in 0..<120 {
            c.stepRightEdgeMotion(dt: 1.0 / 120.0)
            if c.rightEdgeMotionPhase == .revealed { break }
        }
        #expect(c.handlePanelCommand(.toggle) == false)
        #expect(c.rightEdgeMotionPhase == .collapsing)
        #expect(c.isPanelOpenForIPC == false)
        #expect(c.drawerState.isExpanded == true)
    }

    @Test func highScreenAutoGrowUndockPreservesTopEdgeAndEliminatesThresholdHorizontalJump() async throws {
        let tallDisplay = DisplayMetrics(
            displayID: 950,
            frame: NSRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 0, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: true
        )
        let env = try makeController(displays: [tallDisplay])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: tallDisplay.displayID, verticalCenterRatio: 0.55, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: true)

        // Grow beyond floatingMaxManualHeight (860pt) on 1440pt tall display (70% cap = 990pt).
        let manyLines = (1...55).map { "- [ ] 高屏自动长高第 \($0) 行" }.joined(separator: "\n")
        c.noteStore.updateText(manyLines)
        try await Task.sleep(for: .milliseconds(120))

        let tallContent = c.currentDrawerFrame
        #expect(tallContent.height > NotchPanelController.floatingMaxManualHeight)
        let topBeforeDrag = tallContent.maxY

        // Drag leftward across 23pt -> 24pt threshold: horizontal motion must be continuous (1pt step, no 24pt jump)
        // and visual top edge (maxY) must remain continuously anchored across undock and subsequent drag move.
        let grab = NSPoint(x: tallContent.midX, y: tallContent.maxY - 12)
        c.beginWindowDrag(at: grab)

        c.updateWindowDrag(to: NSPoint(x: grab.x - 23, y: grab.y))
        #expect(c.isRightEdgeDocked)
        let visualMinXAt23 = c.currentVisibleRightEdgeContentFrame.minX
        #expect(abs(visualMinXAt23 - (tallContent.minX - 23)) <= 1)

        c.updateWindowDrag(to: NSPoint(x: grab.x - 24, y: grab.y))
        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned)
        let frameAt24 = c.drawerPanel.frame
        #expect(abs(frameAt24.minX - (visualMinXAt23 - 1)) <= 1)
        #expect(abs(frameAt24.maxY - topBeforeDrag) <= 1)

        // Subsequent drag frame must keep maxY glued 1:1 to cursor (no delayed jump!).
        c.updateWindowDrag(to: NSPoint(x: grab.x - 34, y: grab.y - 10))
        let frameAt34 = c.drawerPanel.frame
        #expect(abs(frameAt34.minX - (frameAt24.minX - 10)) <= 1)
        #expect(abs(frameAt34.maxY - (topBeforeDrag - 10)) <= 1)
        c.endWindowDrag(at: NSPoint(x: grab.x - 34, y: grab.y - 10), animated: false)
    }

    // MARK: - 6. Second-Round Review Boundary Tests (P1-①..③ & Narrow Timings ①..②)

    @Test func switchingFromCollapsedRightEdgeToFixedInteriorDisplayRestoresVisibleHotPanel() throws {
        let leftInterior = DisplayMetrics(
            displayID: 1101,
            frame: NSRect(x: -1680, y: 0, width: 1680, height: 1050),
            visibleFrame: NSRect(x: -1680, y: 0, width: 1680, height: 1025),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let rightOuter = DisplayMetrics(
            displayID: 1102,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeController(displays: [leftInterior, rightOuter])
        defer { env.cleanup() }
        let c = env.controller
        c.simulatesLiveEdgeAnimationForTesting = true

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: rightOuter.displayID, verticalCenterRatio: 0.5, animated: false)
        #expect(c.isRightEdgeDocked)
        #expect(c.rightEdgeMotionPhase == .collapsed)
        #expect(!c.hotPanelForTesting.isVisible)

        // Switch display preference while collapsed to fixed leftInterior (no outer right edge):
        // edge handle must hide and top hotPanel must be ordered visible at leftInterior's top center.
        c.appSettingsStore.displaySelection = .fixed(leftInterior.displayID)
        #expect(!c.isRightEdgeDocked)
        #expect(!c.isEdgeHandleVisible)
        #expect(!c.edgeHandlePanelForTesting.isVisible)
        #expect(!c.isExpanded)
        #expect(c.hotPanelForTesting.isVisible)
        #expect(c.currentHotDisplayID == leftInterior.displayID)
        #expect(abs(c.currentHotFrame.midX - leftInterior.frame.midX) <= 1)
        #expect(abs(c.currentHotFrame.maxY - leftInterior.frame.maxY) <= 1)
    }

    @Test func unpluggingTallDisplayToShortDisplayWhileRevealedClampsHeightUpdatesActiveIDAndChecksFullScreen() async throws {
        let shortDisplay = DisplayMetrics(
            displayID: 1201,
            frame: NSRect(x: 0, y: 0, width: 1440, height: 745),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 720),
            measuredNotchSize: .zero,
            isBuiltIn: true,
            isMain: true
        )
        let tallDisplay = DisplayMetrics(
            displayID: 1202,
            frame: NSRect(x: 1440, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1440, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        var activeDisplays = [shortDisplay, tallDisplay]
        var checkedDisplayIDs: [CGDirectDisplayID] = []
        var shortDisplayFullScreen = false

        let env = try makeController(
            displaysProvider: { activeDisplays },
            fullScreenChecker: { displayID in
                checkedDisplayIDs.append(displayID)
                return displayID == shortDisplay.displayID ? shortDisplayFullScreen : false
            }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: tallDisplay.displayID, verticalCenterRatio: 0.75, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: true)

        // Auto-grow near the 70% tall-display cap (~990pt, well above shortDisplay's 720pt visible height).
        let manyLines = (1...55).map { "- [ ] 高屏拔屏测试第 \($0) 行" }.joined(separator: "\n")
        c.noteStore.updateText(manyLines)
        try await Task.sleep(for: .milliseconds(120))
        #expect(c.currentDrawerFrame.height > 900)

        // Unplug tallDisplay while revealed -> migrates to shortDisplay (visibleFrame height 720pt).
        checkedDisplayIDs.removeAll()
        activeDisplays = [shortDisplay]
        c.handleScreenParametersChangedForTesting()

        #expect(c.dockedEdgeDisplayID == shortDisplay.displayID)
        #expect(c.currentExpandedDisplayID == shortDisplay.displayID)
        #expect(c.currentDrawerFrame.height <= shortDisplay.visibleFrame.height - 24 + 1)
        #expect(c.currentDrawerFrame.maxY <= shortDisplay.visibleFrame.maxY + 1)
        #expect(c.currentDrawerFrame.minY >= shortDisplay.visibleFrame.minY - 1)
        #expect(abs(c.currentDrawerFrame.maxX - shortDisplay.frame.maxX) <= 1)
        #expect(checkedDisplayIDs.contains(shortDisplay.displayID))

        // If migrated display is occupied by a full-screen app, check hides panel and activates recovery timer.
        shortDisplayFullScreen = true
        c.handleScreenParametersChangedForTesting()
        #expect(c.isEdgeHandleHiddenForFullScreen)
        #expect(!c.isRightEdgeRevealed)
        #expect(c.isFullScreenRecoveryTimerActive)
    }

    @Test func globalMouseDownDuringEarlyRevealDismissesImmediatelyEvenIfMouseUpLandsInside() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller
        c.simulatesLiveEdgeAnimationForTesting = true

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // Start animated reveal and advance partway (~25% exposed).
        c.revealEdgeDockedPanel(animated: true, activate: false)
        for _ in 0..<4 {
            c.stepRightEdgeMotion(dt: 1.0 / 60.0)
        }
        let targetRect = c.currentDrawerFrame
        let visibleAtDown = c.currentVisibleRightEdgeContentFrame
        let pressPoint = NSPoint(x: targetRect.minX + 16, y: targetRect.midY)
        #expect(targetRect.contains(pressPoint))
        #expect(!visibleAtDown.contains(pressPoint))

        // User presses mouse button down on the uncovered underlying app -> must immediately begin explicit collapse.
        let t = ProcessInfo.processInfo.systemUptime
        c.handleGlobalMouseDownForTesting(at: pressPoint, timestamp: t)
        #expect(c.rightEdgeMotionPhase == .collapsing)

        // Even if mouseUp arrives 200ms later at the same point, it remains collapsing/collapsed and never rebounds.
        c.stepRightEdgeMotion(dt: 0.04)
        c.handleGlobalMouseUpForTesting(at: pressPoint, timestamp: t + 0.20)
        #expect(c.rightEdgeMotionPhase == .collapsing)
    }

    @Test func explicitCloseDuringHoverEnterDwellCancelsPendingRevealAndStaysCollapsed() async throws {
        let display = makeBuiltInDisplay()
        var pointer = NSPoint(x: 600, y: 500)
        let env = try makeController(
            displays: [display],
            pointerLocationProvider: { pointer }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)

        // Enter hover zone to arm the 140ms dwell timer.
        let handlePoint = NSPoint(x: display.frame.maxX - 8, y: c.currentEdgeHandleHoverFrame.midY)
        pointer = handlePoint
        c.handleMouseLocation(handlePoint, pressedMouseButtons: 0)
        #expect(c.rightEdgeMotionPhase == .collapsed)

        // Before 140ms elapses, user/CLI issues close -> must cancel pending dwell and stay collapsed past 160ms.
        try await Task.sleep(for: .milliseconds(40))
        #expect(c.handlePanelCommand(.close) == false)
        try await Task.sleep(for: .milliseconds(160))
        #expect(c.rightEdgeMotionPhase == .collapsed)
        #expect(!c.isRightEdgeRevealed)
    }

    @Test func releasingPreThresholdLeftPeelAnimatesSmoothSnapBackAndCancelsOnNextDragOrCollapse() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: true)

        let content = c.currentDrawerFrame
        let grab = NSPoint(x: content.midX, y: content.maxY - 12)
        c.beginWindowDrag(at: grab)
        c.updateWindowDrag(to: NSPoint(x: grab.x - 18, y: grab.y))
        #expect(c.isRightEdgeDocked)
        #expect(abs(c.currentEdgeSlideTranslationX - (-18)) <= 1)

        // Releasing before 24pt triggers smooth snap-back animation to 0 instead of an abrupt jump.
        c.endWindowDrag(at: NSPoint(x: grab.x - 18, y: grab.y), animated: true)
        #expect(c.isRightEdgeDocked)
        #expect(c.currentEdgeSlideTranslationX == 0)
        #expect(c.hasActiveRightEdgePeelSnapBackAnimationForTesting)

        // Starting a new drag or collapse cleanly cancels the snap-back animation.
        c.beginRightEdgeMotionCollapseForTesting()
        c.stepRightEdgeMotion(dt: 0.02)
        #expect(!c.hasActiveRightEdgePeelSnapBackAnimationForTesting)
    }

    @Test func revealedRightEdgePreservesDropTargetAcrossExternalMouseDownDragBackAndStillDismissesOutsideClick() throws {
        let display = makeBuiltInDisplay()
        let env = try makeController(displays: [display])
        defer { env.cleanup() }
        let c = env.controller
        c.simulatesLiveEdgeAnimationForTesting = true

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(c.rightEdgeMotionPhase == .revealed)

        let outsideFilePoint = NSPoint(x: c.currentDrawerFrame.minX - 120, y: c.currentDrawerFrame.midY)
        let insideDropPoint = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
        let t = ProcessInfo.processInfo.systemUptime

        // 1. In `.revealed`, pressing mouseDown on a Finder file outside the panel must NOT collapse it,
        // so dragging back into the panel and releasing keeps it open for file-shelf drop.
        c.handleGlobalMouseDownForTesting(at: outsideFilePoint, timestamp: t)
        #expect(c.rightEdgeMotionPhase == .revealed)
        #expect(c.isRightEdgeRevealed)

        c.handleMouseLocation(insideDropPoint, pressedMouseButtons: 1)
        c.handleGlobalMouseUpForTesting(at: insideDropPoint, timestamp: t + 0.15)
        #expect(c.rightEdgeMotionPhase == .revealed)
        #expect(c.isRightEdgeRevealed)

        // 2. Ordinary outside click (mouseDown outside + mouseUp outside) still explicitly collapses on mouseUp.
        c.handleGlobalMouseDownForTesting(at: outsideFilePoint, timestamp: t + 0.5)
        #expect(c.rightEdgeMotionPhase == .revealed)
        c.handleGlobalMouseUpForTesting(at: outsideFilePoint, timestamp: t + 0.58)
        #expect(c.rightEdgeMotionPhase == .collapsing)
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
        pointerLocationProvider: (() -> NSPoint)? = nil,
        pressedMouseButtonsProvider: @escaping () -> Int = { 0 },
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
        let resolvedPointerLocationProvider: () -> NSPoint = pointerLocationProvider ?? {
            if let frame = resolvedDisplaysProvider().first?.frame ?? NotchGeometry.targetScreen()?.frame {
                return NSPoint(x: frame.midX, y: frame.midY)
            }
            return .zero
        }

        let controller = NotchPanelController(
            store: store,
            settingsStore: settingsStore,
            fileShelfStore: fileShelfStore,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: resolvedPointerLocationProvider,
            pressedMouseButtonsProvider: pressedMouseButtonsProvider,
            displaysProvider: resolvedDisplaysProvider,
            fullScreenChecker: fullScreenChecker
        )
        controller.goalStore.markOpenedTodayForTesting()

        let cleanup: @MainActor () -> Void = {
            controller.flush()
            defaults.removeTestSuiteAndPlist(named: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        return (controller, cleanup)
    }
}
