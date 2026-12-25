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
        #expect(end == .commit(direction: 1, releaseOffset: -102))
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
        #expect(c1 == .commit(direction: 1, releaseOffset: -100))

        // Momentum starts, then user immediately puts two fingers down for Swipe 2!
        _ = sm.handle(NoteScrollEventInput(deltaX: -60, deltaY: 0, hasPreciseDeltas: true, phase: [], momentumPhase: .began, timestamp: 1.10), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -16, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.14), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -84, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.18), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let c2 = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.22), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        #expect(c2 == .commit(direction: 1, releaseOffset: -100))
    }

    @Test func belowThresholdBouncesBackAndBoundariesRubberBandWithoutWrapping() {
        // Below threshold bounces back
        var sm = NoteSwipeStateMachine()
        _ = sm.handle(NoteScrollEventInput(deltaX: -12, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        _ = sm.handle(NoteScrollEventInput(deltaX: -18, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.2), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let release = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.4), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: false, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        #expect(release == .cancelToZero)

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
        #expect(endEdge == .cancelToZero)
    }

    @Test func reduceMotionKeepsVisualOffsetZeroWhileStillSwitchingOnRelease() {
        var sm = NoteSwipeStateMachine()
        let a1 = sm.handle(NoteScrollEventInput(deltaX: 16, deltaY: 0, hasPreciseDeltas: true, phase: .began, momentumPhase: [], timestamp: 1.0), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let a2 = sm.handle(NoteScrollEventInput(deltaX: 90, deltaY: 0, hasPreciseDeltas: true, phase: .changed, momentumPhase: [], timestamp: 1.04), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        let end = sm.handle(NoteScrollEventInput(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, phase: .ended, momentumPhase: [], timestamp: 1.08), pageWidth: 460, hasPrevious: true, hasNext: true, reduceMotion: true, canStartNewGesture: true, canChildScrollHorizontally: { _ in false })
        #expect(a1 == .updateOffset(0))
        #expect(a2 == .updateOffset(0))
        #expect(end == .commit(direction: -1, releaseOffset: 0))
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
}
