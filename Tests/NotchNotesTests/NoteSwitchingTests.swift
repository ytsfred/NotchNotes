import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

private final class NoteSwitchLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

// MARK: - Pure State Machine & Probe Tests

@MainActor
struct NoteSwipeStateMachineTests {
    @Test func ignoresMouseWheelWithoutGesturePhases() {
        var sm = NoteSwipeStateMachine()
        let wheel = NoteScrollEventInput(
            deltaX: -120,
            deltaY: 0,
            hasPreciseDeltas: false,
            phase: [],
            momentumPhase: [],
            timestamp: 1.0
        )
        let action = sm.handle(
            wheel,
            pageWidth: 460,
            hasPrevious: true,
            hasNext: true,
            reduceMotion: false,
            canStartNewGesture: true,
            canChildScrollHorizontally: { _ in false }
        )
        #expect(action == .passThrough)
        #expect(sm.lockState == .idle)

        // Even precise scroll without any phase/momentumPhase must not trigger.
        let smoothMouse = NoteScrollEventInput(
            deltaX: -120,
            deltaY: 0,
            hasPreciseDeltas: true,
            phase: [],
            momentumPhase: [],
            timestamp: 1.05
        )
        let action2 = sm.handle(
            smoothMouse,
            pageWidth: 460,
            hasPrevious: true,
            hasNext: true,
            reduceMotion: false,
            canStartNewGesture: true,
            canChildScrollHorizontally: { _ in false }
        )
        #expect(action2 == .passThrough)
        #expect(sm.lockState == .idle)
    }

    @Test func verticalAndDiagonalSwipesNeverMisFlip() {
        // 1. Vertical scroll then swerve horizontally without lifting fingers
        var verticalSM = NoteSwipeStateMachine()
        _ = verticalSM.handle(
            NoteScrollEventInput(deltaX: 0, deltaY: -12, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(verticalSM.lockState == .lockedVertical)
        let swerve = verticalSM.handle(
            NoteScrollEventInput(deltaX: -150, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.05),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(swerve == .passThrough)
        let endVertical = verticalSM.handle(
            NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.1),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(endVertical == .passThrough)

        // 2. 45-degree diagonal swipe must lock vertical and never flip
        var diagonalSM = NoteSwipeStateMachine()
        let steps: [(CGFloat, CGFloat, NSEvent.Phase, TimeInterval)] = [
            (-5, -5, .began, 2.0),
            (-20, -18, .changed, 2.02),
            (-60, -50, .changed, 2.04),
            (0, 0, .ended, 2.06)
        ]
        for (dx, dy, phase, t) in steps {
            let action = diagonalSM.handle(
                NoteScrollEventInput(deltaX: dx, deltaY: dy, hasPreciseDeltas: true, phase: phase, momentumPhase: [], timestamp: t),
                pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
            )
            #expect(action == .passThrough)
        }
    }

    @Test func horizontalSwipeFollowsFingersCommitsOnceAndIgnoresMomentum() {
        var sm = NoteSwipeStateMachine()
        let a1 = sm.handle(
            NoteScrollEventInput(deltaX: -12, deltaY: -1, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 10.0),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(a1 == .updateOffset(-12))
        #expect(sm.isHorizontallyLocked)

        let a2 = sm.handle(
            NoteScrollEventInput(deltaX: -90, deltaY: 2, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 10.05),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(a2 == .updateOffset(-102))

        let end = sm.handle(
            NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 10.10),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        if case let .commit(direction, releaseOffset, releaseVelocityX) = end {
            #expect(direction == 1)
            #expect(releaseOffset == -102)
            #expect(releaseVelocityX < 0)
        } else {
            Issue.record("Expected commit, got \(end)")
        }
        #expect(sm.lockState == .cooldownMomentum)

        // Momentum tail must NEVER trigger a second page flip.
        let m1 = sm.handle(
            NoteScrollEventInput(deltaX: -140, deltaY: 0, hasPreciseDeltas: true, phase: [], momentumPhase: .began, timestamp: 10.12),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        let m2 = sm.handle(
            NoteScrollEventInput(deltaX: -120, deltaY: 0, hasPreciseDeltas: true, phase: [], momentumPhase: .changed, timestamp: 10.14),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        let m3 = sm.handle(
            NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: [], momentumPhase: .ended, timestamp: 10.18),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false }
        )
        #expect(m1 == .consumeNoOp)
        #expect(m2 == .consumeNoOp)
        #expect(m3 == .consumeNoOp)
        #expect(sm.lockState == .idle)
    }

    @Test func rapidConsecutiveSwipesWorkEvenBeforeMomentumEnds() {
        var sm = NoteSwipeStateMachine()
        // Swipe 1 -> commit next
        _ = sm.handle(NoteScrollEventInput(deltaX: -15, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -85, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.04), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let c1 = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.08), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        if case let .commit(dir, off, _) = c1 {
            #expect(dir == 1 && off == -100)
        } else {
            Issue.record("Expected first commit, got \(c1)")
        }

        // Momentum starts, then user immediately puts two fingers down for Swipe 2!
        _ = sm.handle(NoteScrollEventInput(deltaX: -60, deltaY: 0, hasPreciseDeltas: true, phase: [], momentumPhase: .began, timestamp: 1.10), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -16, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.14), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -84, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.18), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let c2 = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.22), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        if case let .commit(dir, off, _) = c2 {
            #expect(dir == 1 && off == -100)
        } else {
            Issue.record("Expected second commit, got \(c2)")
        }
    }

    @Test func belowThresholdBouncesBackAndBoundariesRubberBandWithoutWrapping() {
        // Below threshold bounces back
        var sm = NoteSwipeStateMachine()
        _ = sm.handle(NoteScrollEventInput(deltaX: -12, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -18, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.2), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let release = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.4), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        if case .cancelToZero = release {} else {
            Issue.record("Expected cancelToZero, got \(release)")
        }

        // First page boundary (hasPrevious == false) dragging right -> gentle rubber band <= 32pt, cancels on release
        var edgeSM = NoteSwipeStateMachine()
        _ = edgeSM.handle(NoteScrollEventInput(deltaX: 14, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 2.0), pageWidth: 460, hasPrevious: false, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let drag = edgeSM.handle(NoteScrollEventInput(deltaX: 200, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 2.04), pageWidth: 460, hasPrevious: false, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        if case let .updateOffset(offset) = drag {
            #expect(offset > 0 && offset <= NoteSwipeStateMachine.boundaryRubberLimit)
        } else {
            Issue.record("Expected rubber-band updateOffset, got \(drag)")
        }
        let endEdge = edgeSM.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 2.08), pageWidth: 460, hasPrevious: false, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        if case .cancelToZero = endEdge {} else {
            Issue.record("Expected edge cancelToZero, got \(endEdge)")
        }
    }

    @Test func reduceMotionKeepsVisualOffsetZeroWhileStillSwitchingOnRelease() {
        var sm = NoteSwipeStateMachine()
        let a1 = sm.handle(NoteScrollEventInput(deltaX: 16, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let a2 = sm.handle(NoteScrollEventInput(deltaX: 90, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.04), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let end = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.08), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        #expect(a1 == .updateOffset(0))
        #expect(a2 == .updateOffset(0))
        if case let .commit(dir, off, _) = end {
            #expect(dir == -1 && off == 0)
        } else {
            Issue.record("Expected commit under reduceMotion, got \(end)")
        }
    }

    @Test func yieldsToHorizontallyScrollableChildUntilAtEdge() {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 100))
        scrollView.documentView = docView
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))

        // At left edge (x == 0): can scroll right (deltaX < 0), cannot scroll left (deltaX > 0)
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: -20) == true)
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: 20) == false)

        // In the middle (x == 150): can scroll in both directions
        scrollView.contentView.scroll(to: NSPoint(x: 150, y: 0))
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: -20) == true)
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: 20) == true)

        // At right edge (x == 300): cannot scroll further right (deltaX < 0), can scroll left (deltaX > 0)
        scrollView.contentView.scroll(to: NSPoint(x: 300, y: 0))
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: -20) == false)
        #expect(HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: 20) == true)

        // State machine yields whole gesture when child can scroll horizontally
        var sm = NoteSwipeStateMachine()
        let yielded = sm.handle(
            NoteScrollEventInput(deltaX: -24, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true,
            canChildScrollHorizontally: { dx in HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: dx) }
        )
        // At right edge with dx = -24, child CANNOT scroll further right -> page swipe locks!
        #expect(yielded == .updateOffset(-24))

        scrollView.contentView.scroll(to: NSPoint(x: 100, y: 0))
        let yieldedMid = sm.handle(
            NoteScrollEventInput(deltaX: -24, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 2.0),
            pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true,
            canChildScrollHorizontally: { dx in HorizontalScrollProbe.scrollViewCanScrollHorizontally(scrollView, deltaX: dx) }
        )
        #expect(yieldedMid == .passThrough)
        #expect(sm.lockState == .lockedVertical)
    }
}

// MARK: - Full Panel Integration Tests (All 3 Window Forms, Shortcuts, IME, Persistence, Today Page)

@MainActor
@Suite(.serialized)
struct NoteSwitchingIntegrationTests {
    enum PanelPlacement: CaseIterable {
        case notch
        case floating
        case rightEdge
    }

    private func makeScrollEvent(
        deltaX: Int32,
        deltaY: Int32,
        phase: Int64,
        momentumPhase: Int64 = 0,
        isContinuous: Bool = true
    ) throws -> NSEvent {
        let cg = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: isContinuous ? .pixel : .line,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: isContinuous ? 1 : 0)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return try #require(NSEvent(cgEvent: cg))
    }

    private func sendHorizontalSwipe(
        to panel: NotchPanel,
        deltas: [(Int32, Int32)],
        includeMomentumDeltaX: Int32 = 0
    ) throws {
        for (idx, (dx, dy)) in deltas.enumerated() {
            let phase: Int64 = idx == 0 ? 1 : 2 // .began, .changed
            let ev = try makeScrollEvent(deltaX: dx, deltaY: dy, phase: phase)
            panel.sendEvent(ev)
        }
        panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4)) // .ended
        if includeMomentumDeltaX != 0 {
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumDeltaX, deltaY: 0, phase: 0, momentumPhase: 1))
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumDeltaX, deltaY: 0, phase: 0, momentumPhase: 2))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 0, momentumPhase: 4))
        }
    }

    private func findTextView(in root: NSView?) -> NativeTextView? {
        guard let root else { return nil }
        if let tv = root as? NativeTextView { return tv }
        return root.subviews.lazy.compactMap(findTextView(in:)).first
    }

    private func findGoalAddRow(in root: NSView?) -> GoalRowNSTextView? {
        guard let root else { return nil }
        if let tv = root as? GoalRowNSTextView, tv.role == .addRow { return tv }
        return root.subviews.lazy.compactMap(findGoalAddRow(in:)).first
    }

    private func withController(
        placement: PanelPlacement,
        reduceMotion: Bool = false,
        pressedButtons: @escaping () -> Int = { 0 },
        body: (NotchPanelController, NoteStore, GoalStore, [UUID]) throws -> Void
    ) throws {
        let suite = "NoteSwitchingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoteSwitchingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        let longLines = (1...50).map { "第 \($0) 行测试长笔记正文内容，用于验证滚动途中与横滑切换" }.joined(separator: "\n")
        store.updateText("# 笔记一\n\(longLines)")
        let tab1 = store.activeTabID
        let tab2 = store.addTab(text: "# 笔记二\n第二篇自造测试内容", select: false).id
        let tab3 = store.addTab(text: "# 笔记三\n第三篇自造测试内容", select: false).id

        let goalStore = GoalStore(baseDirectoryURL: tempDir)
        _ = goalStore.appendTodo(text: "测试待办一")
        _ = goalStore.appendTodo(text: "测试待办二")
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: NoteSwitchLaunchAtLoginStub()
        )
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )

        let controller = NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pressedMouseButtonsProvider: pressedButtons,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { reduceMotion }
        )
        controller.goalStore.markOpenedTodayForTesting()
        defer {
            controller.drawerState.cancelTodayAnimationsIfNeeded()
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        controller.expand(animated: false, activate: false)
        switch placement {
        case .notch:
            break
        case .floating:
            controller.setPinned(true, animated: false)
        case .rightEdge:
            controller.setPinned(true, animated: false)
            controller.dockFloatingWindowToRightEdge(displayID: 1, verticalCenterRatio: 0.5, animated: false)
            controller.revealEdgeDockedPanel(animated: false, activate: false)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        try body(controller, store, goalStore, [tab1, tab2, tab3])
    }

    @Test func twoFingerSwipeWorksAcrossAllThreeWindowFormsWithoutMovingOrCollapsing() throws {
        for placement in PanelPlacement.allCases {
            try withController(placement: placement) { controller, store, _, tabs in
                let panel = controller.drawerPanel
                let initialOriginX = panel.frame.origin.x
                let initialRightEdgeRevealed = controller.isRightEdgeRevealed

                // Start on Note 1 (page index 1). Swipe left -> Note 2 (with momentum that must NOT flip to Note 3!)
                #expect(controller.currentNotebookPageIndex == 1)
                try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-90, 0)], includeMomentumDeltaX: -120)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                #expect(store.activeTabID == tabs[1], "Placement \(placement): expected Note 2 after one swipe + momentum")
                #expect(controller.currentNotebookPageIndex == 2)

                // Rapid second swipe left -> Note 3
                try sendHorizontalSwipe(to: panel, deltas: [(-25, 0), (-95, 0)], includeMomentumDeltaX: -80)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                #expect(store.activeTabID == tabs[2], "Placement \(placement): expected Note 3")
                #expect(controller.currentNotebookPageIndex == 3)

                // Swipe left at last note -> boundary bounce, does NOT wrap to Today page
                try sendHorizontalSwipe(to: panel, deltas: [(-25, 0), (-110, 0)])
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                #expect(store.activeTabID == tabs[2], "Placement \(placement): last note must not wrap")
                #expect(!controller.drawerState.isShowingGoalPage)

                // Diagonal swipe right must NOT flip
                try sendHorizontalSwipe(to: panel, deltas: [(20, 20), (80, 75)])
                #expect(store.activeTabID == tabs[2], "Placement \(placement): diagonal swipe must not flip")

                // Swipe right three times: Note 3 -> Note 2 -> Note 1 -> Today page (index 0)
                try sendHorizontalSwipe(to: panel, deltas: [(20, 0), (95, 0)])
                #expect(store.activeTabID == tabs[1])
                try sendHorizontalSwipe(to: panel, deltas: [(20, 0), (95, 0)])
                #expect(store.activeTabID == tabs[0])
                try sendHorizontalSwipe(to: panel, deltas: [(20, 0), (95, 0)])
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                #expect(controller.drawerState.isShowingGoalPage, "Placement \(placement): expected Today page at index 0")

                // Swipe right at Today page -> boundary bounce, stays on Today page
                try sendHorizontalSwipe(to: panel, deltas: [(20, 0), (110, 0)])
                #expect(controller.drawerState.isShowingGoalPage)

                // Floating must not drift horizontally; right-edge must stay revealed
                if placement == .floating {
                    #expect(abs(panel.frame.origin.x - initialOriginX) <= 0.5)
                } else if placement == .rightEdge {
                    #expect(controller.isRightEdgeRevealed == initialRightEdgeRevealed)
                    #expect(controller.isRightEdgeRevealed == true)
                }
            }
        }
    }

    @Test func optionCommandArrowsSwitchPagesKeepCommandArrowsFreeAndFocusNewPage() throws {
        for placement in PanelPlacement.allCases {
            try withController(placement: placement) { controller, store, _, tabs in
                let panel = controller.drawerPanel
                panel.allowsKeyActivation = true
                panel.makeKeyAndOrderFront(nil)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

                // ⌘← / ⌘→ must NOT be intercepted by handleNoteKey
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: [.command]) == false)
                #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: [.command]) == false)
                #expect(store.activeTabID == tabs[0])

                // ⌥⌘→ (including macOS arrow numericPad+function flags): Note 1 -> Note 2
                let arrowFlags: NSEvent.ModifierFlags = [.option, .command, .numericPad, .function]
                #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                #expect(store.activeTabID == tabs[1])

                // Verify cursor is inside Note 2 editor and can type immediately
                let editor2 = try #require(findTextView(in: panel.contentView))
                #expect(panel.firstResponder === editor2)

                // ⌥⌘← twice: Note 2 -> Note 1 -> Today page
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                #expect(store.activeTabID == tabs[0])
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
                #expect(controller.drawerState.isShowingGoalPage)
                #expect(panel.firstResponder is GoalRowNSTextView)

                // At Today page boundary, ⌥⌘← stays on Today page
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                #expect(controller.drawerState.isShowingGoalPage)

                // ⌥⌘→ from Today page -> Note 1 and lands focus back into Note 1 editor!
                #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
                #expect(!controller.drawerState.isShowingGoalPage)
                #expect(store.activeTabID == tabs[0])
                let editor1 = try #require(findTextView(in: panel.contentView))
                #expect(panel.firstResponder === editor1, "Placement \(placement): focus must land in Note 1 after leaving Today page")

                // ⌘1-3 still works as before
                #expect(controller.handleNoteKey(code: 20, characters: "3", modifiers: [.command]) == true)
                #expect(store.activeTabID == tabs[2])
            }
        }
    }

    @Test func unsavedEditsArePreservedWithoutLeakingOnImmediateSwitch() throws {
        try withController(placement: .notch) { controller, store, _, tabs in
            let panel = controller.drawerPanel
            panel.allowsKeyActivation = true
            panel.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

            let editor = try #require(findTextView(in: panel.contentView))
            panel.makeFirstResponder(editor)
            let originalNote2 = store.tabs[1].text

            // Type directly into Note 1 and IMMEDIATELY switch with ⌥⌘→ before async debounce/dispatch!
            editor.insertText("【刚打完未存盘的字】", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: [.option, .command]) == true)

            // Let all async main-queue callbacks drain
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

            #expect(store.activeTabID == tabs[1])
            #expect(store.tabs[0].text.contains("【刚打完未存盘的字】"), "Unsaved edit in Note 1 must not be lost")
            #expect(store.tabs[1].text == originalNote2, "Note 1 edit must NEVER leak into Note 2")
        }
    }

    @Test func imeCompositionProtectsAgainstLosingOrMisCommittingText() throws {
        try withController(placement: .notch) { controller, store, _, tabs in
            let panel = controller.drawerPanel
            panel.allowsKeyActivation = true
            panel.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

            // 1. IME composing in Note 1 editor
            let editor = try #require(findTextView(in: panel.contentView))
            panel.makeFirstResponder(editor)
            let endLoc = (editor.string as NSString).length
            editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: endLoc, length: 0))
            #expect(editor.hasMarkedText())
            let beforeString = editor.string

            // Press ⌥⌘→ during composition: must consume, stay on Note 1, keep marked text intact
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: [.option, .command]) == true)
            #expect(store.activeTabID == tabs[0])
            #expect(editor.hasMarkedText())
            #expect(editor.string == beforeString)

            // Two-finger horizontal swipe during composition must also NOT switch or drop marked text
            try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-110, 0)])
            #expect(store.activeTabID == tabs[0])
            #expect(editor.hasMarkedText())
            #expect(editor.string == beforeString)

            // Finish composition cleanly, then ⌥⌘← to Today page
            editor.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(!editor.hasMarkedText())
            #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: [.option, .command]) == true)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(controller.drawerState.isShowingGoalPage)
            #expect(store.tabs[0].text.contains("你好"))

            // 2. IME composing in Today page addRow
            let addRow = try #require(findGoalAddRow(in: panel.contentView))
            panel.makeFirstResponder(addRow)
            addRow.setMarkedText("daiban", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: 0, length: 0))
            #expect(addRow.hasMarkedText())
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: [.option, .command]) == true)
            #expect(controller.drawerState.isShowingGoalPage, "Must stay on Today page while composing")
            #expect(addRow.hasMarkedText(), "Today IME marked text must stay intact")
            #expect(addRow.string == "daiban")
        }
    }

    @Test func todayPageReorderAndTypingTodoAreNotStolenOrLostBySwipe() throws {
        try withController(placement: .notch) { controller, store, goalStore, tabs in
            let panel = controller.drawerPanel
            panel.allowsKeyActivation = true
            panel.makeKeyAndOrderFront(nil)

            // Move to Today page
            #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: [.option, .command]) == true)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(controller.drawerState.isShowingGoalPage)

            // 1. While reordering a todo, horizontal swipe must NOT steal or switch
            controller.drawerState.isReorderingTodayTodo = true
            try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-120, 0)])
            #expect(controller.drawerState.isShowingGoalPage)
            controller.drawerState.isReorderingTodayTodo = false

            // 2. Typing a new todo in addRow: sub-threshold swipe bounce-back keeps draft intact
            let addRow = try #require(findGoalAddRow(in: panel.contentView))
            panel.makeFirstResponder(addRow)
            addRow.insertText("买鲜牛奶", replacementRange: NSRange(location: 0, length: 0))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

            try sendHorizontalSwipe(to: panel, deltas: [(-12, 0), (-15, 0)]) // below threshold
            #expect(controller.drawerState.isShowingGoalPage)
            #expect(addRow.string == "买鲜牛奶")

            // 3. Full swipe past threshold commits the typed todo into goalStore before leaving Today page
            try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-100, 0)])
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            #expect(!controller.drawerState.isShowingGoalPage)
            #expect(store.activeTabID == tabs[0])
            #expect(goalStore.undoneTodos.contains(where: { $0.text == "买鲜牛奶" }), "Typed todo must be saved when swiping out of Today page")
        }
    }

    @Test func appMenuAndShortcutHintsCoverChineseEnglishAndKorean() throws {
        let appDelegate = AppDelegate()
        let prevKey = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let nextKey = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let expectedMask: NSEvent.ModifierFlags = [.command, .option]

        let expectedByLang: [(AppLanguage, prev: String, next: String)] = [
            (.chinese, "上一篇笔记", "下一篇笔记"),
            (.english, "Previous Note", "Next Note"),
            (.korean, "이전 노트", "다음 노트")
        ]

        let suite = "NoteSwitchMenuLocale.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(defaults: defaults, launchAtLoginController: NoteSwitchLaunchAtLoginStub())
        appDelegate.settingsStoreOverrideForTesting = settings
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }

        for (lang, expectedPrev, expectedNext) in expectedByLang {
            settings.language = lang
            appDelegate.refreshLocalizedUI(for: lang)
            let appSubmenu = try #require(NSApp.mainMenu?.items.first?.submenu)
            let prevItem = try #require(appSubmenu.items.first { $0.title == expectedPrev })
            let nextItem = try #require(appSubmenu.items.first { $0.title == expectedNext })
            #expect(prevItem.keyEquivalent == prevKey)
            #expect(prevItem.keyEquivalentModifierMask == expectedMask)
            #expect(nextItem.keyEquivalent == nextKey)
            #expect(nextItem.keyEquivalentModifierMask == expectedMask)

            let hint = AppStrings(language: lang).noteSwitchShortcutHint
            #expect(hint.contains("⌥⌘←"))
            #expect(hint.contains("⌥⌘→"))
        }
        let hints = Set(AppLanguage.allCases.map { AppStrings(language: $0).noteSwitchShortcutHint })
        #expect(hints.count == 3, "Chinese, English, and Korean shortcut hints must each be localized")
    }

    @Test func longNoteScrollThenHorizontalSwipeAndMouseWheelExclusion() throws {
        for placement in PanelPlacement.allCases {
            try withController(placement: placement) { controller, store, _, tabs in
                let panel = controller.drawerPanel
                let root = try #require(panel.contentView)
                let editor = try #require(findTextView(in: root))
                let scroll = try #require(editor.enclosingScrollView)

                // 1. Discrete mouse wheel (no gesture phases) never triggers note switch
                let discreteWheel = try makeScrollEvent(deltaX: -120, deltaY: 0, phase: 0, momentumPhase: 0, isContinuous: false)
                panel.sendEvent(discreteWheel)
                #expect(store.activeTabID == tabs[0])

                // 2. Scroll the long note halfway down vertically
                for step in 0..<15 {
                    let vEvent = try makeScrollEvent(deltaX: 0, deltaY: -12, phase: step == 0 ? 1 : 2)
                    if !controller.handleDrawerScrollWheel(vEvent) {
                        editor.scrollWheel(with: vEvent)
                    }
                }
                // Mid-scroll horizontal swerve without lifting fingers must NOT flip
                let swerve = try makeScrollEvent(deltaX: -120, deltaY: 0, phase: 2)
                #expect(controller.handleDrawerScrollWheel(swerve) == false)
                #expect(store.activeTabID == tabs[0])
                _ = controller.handleDrawerScrollWheel(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
                #expect(scroll.contentView.bounds.origin.y > 40, "Placement \(placement): long note must scroll vertically")

                // 3. After lifting fingers, a fresh horizontal swipe flips cleanly to Note 2
                try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-95, 0)], includeMomentumDeltaX: -80)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                #expect(store.activeTabID == tabs[1], "Placement \(placement): horizontal swipe after vertical scroll must flip")
            }
        }
    }

    @Test func pinnedNoteOrderAndTodayCompletionPersistAcrossSwitches() throws {
        try withController(placement: .notch) { controller, store, goalStore, tabs in
            let panel = controller.drawerPanel
            // Pin Note 3 -> top dots order becomes [Today, Note 3, Note 1, Note 2]
            store.setPinned(true, for: tabs[2])
            #expect(store.tabs.map(\.id) == [tabs[2], tabs[0], tabs[1]])

            // Currently on Note 1 (index 2). ⌥⌘← should go to pinned Note 3 (index 1), then Today (index 0)
            #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: [.option, .command]) == true)
            #expect(store.activeTabID == tabs[2])
            #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: [.option, .command]) == true)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            #expect(controller.drawerState.isShowingGoalPage)

            // Complete hero todo on Today page, then immediately swipe to Note 3 (index 1)
            let heroID = try #require(goalStore.heroTodo?.id)
            #expect(controller.drawerState.triggerTodayHeroCompleteForTesting?() == true)
            try sendHorizontalSwipe(to: panel, deltas: [(-20, 0), (-100, 0)])
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            #expect(!controller.drawerState.isShowingGoalPage)
            #expect(store.activeTabID == tabs[2])
            #expect(goalStore.doneTodos.contains(where: { $0.id == heroID }), "Completed todo must persist after immediate swipe away")
        }
    }

    // MARK: - Pixel-Exact Snapshot vs Live Page Verification

    private func bitmapFromNSImage(_ image: NSImage) -> NSBitmapImageRep? {
        if let existing = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
            return existing
        }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cg)
    }

    private func compareBitmaps(
        _ lhs: NSBitmapImageRep,
        _ rhs: NSBitmapImageRep,
        channelTolerance: Int = 14
    ) -> (meanAbsDiff: Double, mismatchFraction: Double, sameDimensions: Bool) {
        let sameDims = lhs.pixelsWide == rhs.pixelsWide && lhs.pixelsHigh == rhs.pixelsHigh
        guard sameDims,
              let lData = lhs.bitmapData,
              let rData = rhs.bitmapData else {
            return (255, 1, false)
        }
        let w = lhs.pixelsWide
        let h = lhs.pixelsHigh
        let lBpr = lhs.bytesPerRow
        let rBpr = rhs.bytesPerRow
        let lBpp = max(lhs.bitsPerPixel / 8, 4)
        let rBpp = max(rhs.bitsPerPixel / 8, 4)

        var totalAbsDiff: Int64 = 0
        var mismatchedPixels = 0
        let totalPixels = max(1, w * h)

            var minDiffX = w, maxDiffX = -1, minDiffY = h, maxDiffY = -1
            for y in 0..<h {
                let lRow = y * lBpr
                let rRow = y * rBpr
                for x in 0..<w {
                    let li = lRow + x * lBpp
                    let ri = rRow + x * rBpp
                    let dr = abs(Int(lData[li]) - Int(rData[ri]))
                    let dg = abs(Int(lData[li + 1]) - Int(rData[ri + 1]))
                    let db = abs(Int(lData[li + 2]) - Int(rData[ri + 2]))
                    let da = abs(Int(lData[li + 3]) - Int(rData[ri + 3]))
                    totalAbsDiff += Int64(dr + dg + db + da)
                    if max(max(dr, dg), max(db, da)) > channelTolerance {
                        mismatchedPixels += 1
                        if x < minDiffX { minDiffX = x }
                        if x > maxDiffX { maxDiffX = x }
                        if y < minDiffY { minDiffY = y }
                        if y > maxDiffY { maxDiffY = y }
                    }
                }
            }
            let mad = Double(totalAbsDiff) / Double(totalPixels * 4)
            let mismatchFrac = Double(mismatchedPixels) / Double(totalPixels)
            if mismatchFrac >= 0.003 {
                print("[DIFF-BBOX] w=\(w) h=\(h) mismatched=\(mismatchedPixels) bbox=(\(minDiffX)...\(maxDiffX), \(minDiffY)...\(maxDiffY)) MAD=\(String(format: "%.3f", mad)) frac=\(String(format: "%.4f", mismatchFrac))")
            }
            return (mad, mismatchFrac, true)
    }

    private func createSamplePNG(in directory: URL, name: String) throws -> String {
        let imagesDir = directory.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 160,
            pixelsHigh: 90,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.85, green: 0.52, blue: 0.22, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 160, height: 90).fill()
        NSColor(calibratedRed: 0.16, green: 0.36, blue: 0.56, alpha: 1).setFill()
        NSRect(x: 16, y: 16, width: 128, height: 58).fill()
        NSGraphicsContext.restoreGraphicsState()
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let filename = "\(name).png"
        try png.write(to: imagesDir.appendingPathComponent(filename))
        return filename
    }

    @Test func incomingSnapshotMatchesSettledRealPageWithinAntialiasingTolerance() throws {
        struct CaseSpec {
            let label: String
            let appearance: AppearanceMode
            let fontStyle: EditorFontStyle
        }

        let cases: [CaseSpec] = [
            CaseSpec(label: "dark-handwritten", appearance: .dark, fontStyle: .handwritten),
            CaseSpec(label: "light-handwritten", appearance: .light, fontStyle: .handwritten),
            CaseSpec(label: "dark-system", appearance: .dark, fontStyle: .system),
            CaseSpec(label: "light-system", appearance: .light, fontStyle: .system)
        ]

        let richMarkdown = """
        # 周末露营清单
        ## 装备与食材
        - [ ] 帐篷和防潮垫
        - [x] 手冲咖啡器具
        - 晚上的薄外套与头灯
        - **加粗重点** 与 *斜体强调*

        ```swift
        let pace = "steady"
        ```
        """

        let longMarkdown = (1...55).map { "第 \($0) 条 · 长笔记滚动到中间位置像素一致性校验内容" }.joined(separator: "\n")

        for spec in cases {
            let suite = "PixelDiff.\(spec.label).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PixelDiff-\(spec.label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: tempDir)
            }

            let imgName = try createSamplePNG(in: tempDir, name: "camp-card")
            let imageAndCodeMarkdown = """
            # 含图与代码块笔记
            ![[\(imgName)]]

            ```swift
            let items = [1, 2, 3]
            ```
            """

            let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
            store.updateText("# 起始页\n第一篇占位笔记")
            let richTab = store.addTab(text: richMarkdown, select: false).id
            let longTab = store.addTab(text: "# 长笔记\n\(longMarkdown)", select: false).id
            let imgTab = store.addTab(text: imageAndCodeMarkdown, select: false).id
            // Realistic resting cursor positions: rich/long/image notes at end (headings render without `#`),
            // while start-note keeps cursor at {0, 0} to verify even active-line cursor state matches pixel-for-pixel.
            store.updateSelection(for: richTab, range: NSRange(location: (richMarkdown as NSString).length, length: 0))
            store.updateSelection(for: longTab, range: NSRange(location: (("# 长笔记\n\(longMarkdown)") as NSString).length, length: 0))
            store.updateSelection(for: imgTab, range: NSRange(location: (imageAndCodeMarkdown as NSString).length, length: 0))

            let goalStore = GoalStore(baseDirectoryURL: tempDir)
            _ = goalStore.appendTodo(text: "验收像素级无跳变滑动")
            _ = goalStore.appendTodo(text: "检查深浅色与双字体")
            goalStore.flush()

            let settings = AppSettingsStore(
                defaults: defaults,
                launchAtLoginController: NoteSwitchLaunchAtLoginStub(),
                systemAppearanceIsDark: spec.appearance == .dark
            )
            settings.language = .chinese
            settings.appearanceMode = spec.appearance
            settings.editorFontStyle = spec.fontStyle

            let display = DisplayMetrics(
                displayID: 1,
                frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
                visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
                measuredNotchSize: NSSize(width: 185, height: 32),
                isBuiltIn: true,
                isMain: true,
                backingScaleFactor: 2
            )

            let controller = NotchPanelController(
                store: store,
                goalStore: goalStore,
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                startsIPCServer: false,
                startsEventMonitoring: false,
                pressedMouseButtonsProvider: { 0 },
                displaysProvider: { [display] },
                fullScreenChecker: { _ in false },
                reduceMotionProvider: { false }
            )
            controller.goalStore.markOpenedTodayForTesting()
            controller.usesManualSwipeClockForTesting = true
            defer {
                controller.drawerState.cancelTodayAnimationsIfNeeded()
                controller.collapse(animated: false)
                controller.drawerPanel.orderOut(nil)
                controller.flush()
            }

            controller.expand(animated: false, activate: false)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))

            func assertIncomingMatchesLive(direction: Int, targetDescription: String) throws {
                // Drag past threshold and commit so `incomingSnapshot` is frozen on the last glide frame
                let dx: Int32 = direction > 0 ? -95 : 95
                let panel = controller.drawerPanel
                panel.sendEvent(try makeScrollEvent(deltaX: direction > 0 ? -25 : 25, deltaY: 0, phase: 1))
                panel.sendEvent(try makeScrollEvent(deltaX: dx, deltaY: 0, phase: 2))
                panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))

                let incomingImg = try #require(
                    controller.drawerState.noteSwipe.incomingSnapshot,
                    "\(spec.label) [\(targetDescription)]: missing incoming snapshot"
                )
                let incomingDirectRep = try #require(bitmapFromNSImage(incomingImg))
                let expectedScale = controller.currentBackingScaleFactor()
                let viewportSize = controller.currentEditorViewportSize()
                #expect(incomingDirectRep.pixelsWide == Int((viewportSize.width * expectedScale).rounded()))
                #expect(incomingDirectRep.pixelsHigh == Int((viewportSize.height * expectedScale).rounded()))

                // Capture the ACTUAL composited last glide frame (incoming snapshot rendered inside
                // NotebookView right before landing at x=0) and compare against the real page after landing!
                controller.drawerState.noteSwipe.visualOffset = 0
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                let preLandingImg = try #require(controller.captureRenderedStageRegion())
                let preLandingRep = try #require(bitmapFromNSImage(preLandingImg))

                // Land at 0 so the real live page is revealed
                for _ in 0..<80 {
                    if controller.stepSwipeAnimation(dt: 1.0 / 60.0) { break }
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))

                // Hide any transient overlay scroller on the resting real view
                if let tv = findTextView(in: panel.contentView) {
                    tv.enclosingScrollView?.verticalScroller?.alphaValue = 0
                }
                let postLandingImg = try #require(controller.captureRenderedStageRegion())
                let postLandingRep = try #require(bitmapFromNSImage(postLandingImg))

                let diff = compareBitmaps(preLandingRep, postLandingRep, channelTolerance: 16)
                #expect(diff.sameDimensions, "\(spec.label) [\(targetDescription)]: dimension mismatch")
                #expect(
                    diff.meanAbsDiff < 0.8 && diff.mismatchFraction < 0.005,
                    "\(spec.label) [\(targetDescription)]: pixel diff too large (MAD=\(String(format: "%.3f", diff.meanAbsDiff)), mismatch=\(String(format: "%.4f", diff.mismatchFraction)))"
                )
            }

            // 1. Swipe right to Today page -> compare Today incoming snapshot vs live Today page
            try assertIncomingMatchesLive(direction: -1, targetDescription: "today-page")
            #expect(controller.drawerState.isShowingGoalPage)

            // 2. Swipe left to Start note -> swipe left to Rich Markdown note (headings/todos/lists/code)
            try assertIncomingMatchesLive(direction: 1, targetDescription: "start-note")
            try assertIncomingMatchesLive(direction: 1, targetDescription: "rich-markdown")
            #expect(store.activeTabID == richTab)

            // 3. Swipe left to Long note, scroll it to the middle (y = 180pt), swipe right to Rich, then swipe back left to Long note at y = 180pt!
            try assertIncomingMatchesLive(direction: 1, targetDescription: "long-note-top")
            #expect(store.activeTabID == longTab)
            if let longTV = findTextView(in: controller.drawerPanel.contentView),
               let scroll = longTV.enclosingScrollView {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
                scroll.reflectScrolledClipView(scroll.contentView)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
                #expect(scroll.contentView.bounds.origin.y >= 150)
            }
            try assertIncomingMatchesLive(direction: -1, targetDescription: "rich-return")
            try assertIncomingMatchesLive(direction: 1, targetDescription: "long-note-mid-scroll")
            #expect(store.activeTabID == longTab)
            if let longTV = findTextView(in: controller.drawerPanel.contentView),
               let scroll = longTV.enclosingScrollView {
                #expect(abs(scroll.contentView.bounds.origin.y - 180) <= 2, "\(spec.label): long note must stay at mid-scroll y=180")
            }

            // 4. Swipe left to Image + Code note
            try assertIncomingMatchesLive(direction: 1, targetDescription: "image-and-code")
            #expect(store.activeTabID == imgTab)
        }
    }

    // MARK: - CADisplayLink Spring Velocity, Mid-Flight Catch, & Smooth Height Transition

    @Test func springPreservesReleaseVelocityWithZeroOvershootAndSupportsMidFlightCatch() throws {
        // 1. Analytical spring velocity continuity & zero overshoot at 60Hz and 120Hz
        for fps in [60.0, 120.0] {
            var spring = NoteSwipeSpringMotion()
            spring.start(from: 360, initialVelocity: -920)
            #expect(spring.isAnimating)
            #expect(abs(spring.velocity - (-920)) <= 0.1)

            var prevPos = spring.position
            var settled = false
            for _ in 0..<Int(fps * 1.5) {
                if spring.step(dt: 1.0 / fps) {
                    settled = true
                    break
                }
                // Must advance smoothly toward 0 without hesitation or overshoot (< 0)
                #expect(spring.position >= -0.01, "Spring must not overshoot zero at \(fps)Hz")
                #expect(spring.position < prevPos, "Spring must move continuously toward zero at \(fps)Hz")
                prevPos = spring.position
            }
            #expect(settled)
            #expect(spring.position == 0)
        }

        // 2. Real panel mid-flight catch with zero position jump + live CADisplayLink check
        try withController(placement: .notch) { controller, store, _, tabs in
            let panel = controller.drawerPanel
            // First verify live release activates CADisplayLink
            panel.sendEvent(try makeScrollEvent(deltaX: -25, deltaY: 0, phase: 1))
            panel.sendEvent(try makeScrollEvent(deltaX: -95, deltaY: 0, phase: 2))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
            #expect(store.activeTabID == tabs[1])
            #expect(controller.isSwipeDisplayLinkActiveForTesting, "Release must start screen-synced CADisplayLink")
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.55))
            #expect(!controller.isSwipeDisplayLinkActiveForTesting)
            #expect(controller.drawerState.noteSwipe.visualOffset == 0)

            // Now test deterministic mid-flight catch without any position jump
            controller.usesManualSwipeClockForTesting = true
            panel.sendEvent(try makeScrollEvent(deltaX: -25, deltaY: 0, phase: 1))
            panel.sendEvent(try makeScrollEvent(deltaX: -95, deltaY: 0, phase: 2))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
            #expect(store.activeTabID == tabs[2])
            for _ in 0..<4 {
                _ = controller.stepSwipeAnimation(dt: 1.0 / 60.0)
            }
            let midFlightOffset = controller.drawerState.noteSwipe.visualOffset
            #expect(midFlightOffset > 60, "Expected mid-flight offset > 60, got \(midFlightOffset)")

            // Touch down mid-flight (CGEvent kCGScrollPhaseMayBegin == 128): must freeze at exact position with ZERO jump
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 128))
            let caughtOffset = controller.drawerState.noteSwipe.visualOffset
            #expect(abs(caughtOffset - midFlightOffset) <= 0.5, "Mid-flight catch must not jump position")

            // Pull right decisively to reverse seamlessly back to Note 2
            panel.sendEvent(try makeScrollEvent(deltaX: 35, deltaY: 0, phase: 2))
            panel.sendEvent(try makeScrollEvent(deltaX: 75, deltaY: 0, phase: 2))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
            #expect(store.activeTabID == tabs[1], "Pulling back during mid-flight catch must reverse smoothly to Note 2")
        }
    }

    @Test func floatingAndRightEdgeHeightTransitionsSmoothlyAfterSwipeWithoutMidSlideClipping() throws {
        for placement in [PanelPlacement.floating, PanelPlacement.rightEdge] {
            try withController(placement: placement) { controller, store, _, tabs in
                controller.usesManualSwipeClockForTesting = true
                controller.simulatesLiveHeightAnimationForTesting = true

                // Note 1 is a 50-line long note -> panel is tall; Note 2 is 2 lines -> target height is much shorter.
                controller.updateFloatingHeightToFitContent(animated: false)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                let tallHeight = controller.currentDrawerFrame.height
                let topY = controller.currentDrawerFrame.maxY
                #expect(tallHeight > 300, "Placement \(placement): expected tall initial height, got \(tallHeight)")

                let panel = controller.drawerPanel
                panel.sendEvent(try makeScrollEvent(deltaX: -25, deltaY: 0, phase: 1))
                panel.sendEvent(try makeScrollEvent(deltaX: -95, deltaY: 0, phase: 2))
                panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
                #expect(store.activeTabID == tabs[1])

                // While pages are STILL gliding horizontally, height MUST NOT shrink or clip the outgoing long note!
                _ = controller.stepSwipeAnimation(dt: 1.0 / 60.0)
                #expect(controller.drawerState.noteSwipe.isAnimatingSettle)
                #expect(abs(controller.currentDrawerFrame.height - tallHeight) <= 1.0, "Placement \(placement): height must not shrink mid-slide")

                // Land the horizontal swipe at 0 -> smooth CADisplayLink height transition starts!
                for _ in 0..<80 {
                    if controller.stepSwipeAnimation(dt: 1.0 / 60.0) { break }
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
                #expect(controller.isHeightAnimatingForTesting, "Placement \(placement): expected smooth height CADisplayLink after landing")

                // Sample intermediate heights over 0.30s to confirm smooth non-instant transition with top edge anchored
                var sampledHeights: [CGFloat] = [controller.currentDrawerFrame.height]
                for _ in 0..<15 {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
                    sampledHeights.append(controller.currentDrawerFrame.height)
                    #expect(abs(controller.currentDrawerFrame.maxY - topY) <= 1.5, "Placement \(placement): top edge must remain anchored during height transition")
                }
                let finalHeight = controller.currentDrawerFrame.height
                #expect(finalHeight < tallHeight - 60, "Placement \(placement): height must settle shorter for short note")
                let distinctHeights = Set(sampledHeights.map { Int($0.rounded()) })
                #expect(distinctHeights.count >= 3, "Placement \(placement): expected smooth multi-frame height transition, got \(sampledHeights)")
            }
        }
    }

    // MARK: - 200 Notes + Long Notes + Images Rapid Swipe Performance Benchmark

    @Test func benchmark200NotesWithLongNotesAndImagesRapidSwipes() throws {
        let suite = "Perf200.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Perf200-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let img1 = try createSamplePNG(in: tempDir, name: "bench-img-1")
        let img2 = try createSamplePNG(in: tempDir, name: "bench-img-2")
        let longBlock = (1...120).map { "- [ ] 第 \($0) 条长笔记测试条目，带 **强调** 与 `code_\($0)`" }.joined(separator: "\n")

        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        store.updateText("# 笔记 1（长文+图）\n![[\(img1)]]\n\n\(longBlock)")
        for idx in 2...200 {
            let text: String
            if idx % 5 == 0 {
                text = "# 笔记 \(idx)（长文）\n\(longBlock)"
            } else if idx % 3 == 0 {
                text = "# 笔记 \(idx)（含图）\n![[\(idx % 2 == 0 ? img1 : img2)]]\n\n- [ ] 图文待办\n```swift\nlet n = \(idx)\n```"
            } else {
                text = "# 笔记 \(idx)\n- 普通笔记第 \(idx) 篇\n- [ ] 待办事项"
            }
            _ = store.addTab(text: text, select: false)
        }
        #expect(store.tabs.count == 200)

        let settings = AppSettingsStore(defaults: defaults, launchAtLoginController: NoteSwitchLaunchAtLoginStub())
        settings.language = .chinese
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )

        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        controller.usesManualSwipeClockForTesting = true
        defer {
            controller.collapse(animated: false)
            controller.drawerPanel.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        // Wait briefly for idle pre-warm of immediate neighbors (O(1), NOT 200 notes!)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))

        let panel = controller.drawerPanel
        var dragFrameTimesMs: [Double] = []
        var commitFrameTimesMs: [Double] = []
        var glideStepTimesMs: [Double] = []
        var firstSwipeLockMs: Double = 0

        // Execute 12 rapid consecutive swipes across normal, image, and 120-line long notes
        for swipeIndex in 0..<12 {
            for step in 0..<8 {
                let phase: Int64 = step == 0 ? 1 : 2
                let ev = try makeScrollEvent(deltaX: -18, deltaY: 0, phase: phase)
                let t0 = ProcessInfo.processInfo.systemUptime
                panel.sendEvent(ev)
                let dtMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                if swipeIndex == 0 && step == 0 {
                    firstSwipeLockMs = dtMs
                }
                dragFrameTimesMs.append(dtMs)
            }
            let endEv = try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4)
            let commitStart = ProcessInfo.processInfo.systemUptime
            panel.sendEvent(endEv)
            let commitMs = (ProcessInfo.processInfo.systemUptime - commitStart) * 1000.0
            commitFrameTimesMs.append(commitMs)

            for _ in 0..<20 {
                let s0 = ProcessInfo.processInfo.systemUptime
                let done = controller.stepSwipeAnimation(dt: 1.0 / 120.0)
                let sMs = (ProcessInfo.processInfo.systemUptime - s0) * 1000.0
                glideStepTimesMs.append(sMs)
                if done { break }
            }
        }

        #expect(store.activeTabID == store.tabs[12].id, "All 12 rapid swipes must commit cleanly")
        let maxDragMs = dragFrameTimesMs.max() ?? 0
        let maxCommitMs = commitFrameTimesMs.max() ?? 0
        let maxGlideMs = glideStepTimesMs.max() ?? 0
        let sortedDrag = dragFrameTimesMs.sorted()
        let p95DragMs = sortedDrag[Int(Double(sortedDrag.count - 1) * 0.95)]
        let overallWorstMs = max(max(maxDragMs, maxCommitMs), maxGlideMs)
        print(String(
            format: "[BENCH-200] firstSwipeLock=%.2fms p95Drag=%.2fms maxDrag=%.2fms maxCommit=%.2fms maxGlideStep=%.2fms overallWorst=%.2fms",
            firstSwipeLockMs, p95DragMs, maxDragMs, maxCommitMs, maxGlideMs, overallWorstMs
        ))
        // Pre-warmed first swipe lock must not stutter (< 16ms)
        #expect(firstSwipeLockMs < 16.0, "Pre-warmed first swipe should be fast, got \(firstSwipeLockMs)ms")
        #expect(p95DragMs < 16.0, "p95 drag frame exceeded 16ms: \(p95DragMs)ms")
    }
}
