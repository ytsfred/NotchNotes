import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import NotchNotes

private final class DragRegressionLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct DragFlickerRegressionTests {
    private static let externalLeft = DisplayMetrics(
        displayID: 9101,
        frame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
        visibleFrame: NSRect(x: -1680, y: -68, width: 1680, height: 1020),
        measuredNotchSize: .zero,
        isBuiltIn: false,
        isMain: false,
        backingScaleFactor: 1.0
    )

    private static let builtInRight = DisplayMetrics(
        displayID: 9102,
        frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
        measuredNotchSize: NSSize(width: 210, height: 32),
        isBuiltIn: true,
        isMain: true,
        backingScaleFactor: 2.0
    )

    private struct IsolatedEnv {
        let controller: NotchPanelController
        let settings: AppSettingsStore
        let tempDir: URL
        let cleanup: () -> Void
    }

    private func makeEnv(
        displays: [DisplayMetrics] = [externalLeft, builtInRight],
        startsEventMonitoring: Bool = false,
        pointerProvider: @escaping () -> NSPoint,
        pressedButtonsProvider: @escaping () -> Int
    ) throws -> IsolatedEnv {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DragRegression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.DragRegression.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: DragRegressionLaunchAtLoginStub()
        )
        let noteStore = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        noteStore.updateText("# 拖动回归测试\n正文内容")

        let controller = NotchPanelController(
            store: noteStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: startsEventMonitoring,
            pointerLocationProvider: pointerProvider,
            pressedMouseButtonsProvider: pressedButtonsProvider,
            displaysProvider: { displays },
            fullScreenChecker: { _ in false }
        )

        return IsolatedEnv(controller: controller, settings: settings, tempDir: tempDir) {
            controller.drawerPanel.orderOut(nil)
            controller.edgeHandlePanelForTesting.orderOut(nil)
            controller.hotPanelForTesting.orderOut(nil)
            controller.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func sendMouse(
        to window: NSWindow,
        type: NSEvent.EventType,
        screenPoint: NSPoint,
        clickCount: Int = 1
    ) {
        let winPoint = window.convertPoint(fromScreen: screenPoint)
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: winPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: type == .leftMouseUp ? 0 : 1
        ) else { return }
        window.sendEvent(event)
    }

    // MARK: - 1. Cross-Display Manual Drag: Zero Double-Delta Oscillation & No False Interior-Seam Dock

    @Test func floatingCrossDisplayDragHasZeroOscillationAndNeverFalseDocksAtInteriorSeam() throws {
        var pointer = NSPoint(x: 300, y: 500)
        var leftDown = false
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        panel.setFrameOrigin(NSPoint(x: 80, y: 340))

        let grabOffsetX: CGFloat = 52
        let grabOffsetY: CGFloat = panel.frame.height - 12
        let grabStart = NSPoint(x: 80 + grabOffsetX, y: 340 + grabOffsetY)

        leftDown = true
        pointer = grabStart
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grabStart)
        let initialMove = NSPoint(x: grabStart.x - 10, y: grabStart.y)
        pointer = initialMove
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: initialMove)

        let pathXOffsets: [CGFloat] = [
            -50, -100, -150, -210, -270, -340, -420, -520,
            -440, -350, -260, -170, -80, 10, 100
        ]

        for dx in pathXOffsets {
            let targetPointer = NSPoint(x: grabStart.x + dx, y: grabStart.y)
            let expectedOriginX = round(targetPointer.x - grabOffsetX)
            pointer = targetPointer

            sendMouse(to: panel, type: .leftMouseDragged, screenPoint: targetPointer)
            let afterEventOrigin = panel.frame.origin
            #expect(abs(afterEventOrigin.x - expectedOriginX) <= 1.0)
            #expect(c.rightEdgeDockTargetDisplayID == nil)
            #expect(!c.drawerState.isRightEdgeDockTargeted)

            c.mousePollingTick(Timer())
            let afterPollOrigin = panel.frame.origin
            #expect(abs(afterPollOrigin.x - afterEventOrigin.x) <= 1.0)
            #expect(c.rightEdgeDockTargetDisplayID == nil)
        }

        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
        #expect(c.isPinned && !c.isRightEdgeDocked)
    }

    // MARK: - 2. Right-Edge Back-and-Forth Wiggle: Zero Oscillation & Hysteresis Stability

    @Test func floatingRightEdgeWiggleHasZeroOscillationAndStableHysteresis() throws {
        var pointer = NSPoint(x: 1100, y: 500)
        var leftDown = false
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        let startOrigin = NSPoint(x: Self.builtInRight.frame.maxX - panel.frame.width - 130, y: 340)
        panel.setFrameOrigin(startOrigin)

        let grabOffsetX: CGFloat = 260
        let grabOffsetY: CGFloat = panel.frame.height - 12
        let grabStart = NSPoint(x: startOrigin.x + grabOffsetX, y: startOrigin.y + grabOffsetY)

        leftDown = true
        pointer = grabStart
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grabStart)
        let wakePt = NSPoint(x: grabStart.x + 10, y: grabStart.y)
        pointer = wakePt
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: wakePt)

        let offsets: [(dx: CGFloat, dy: CGFloat, expectTargeted: Bool)] = [
            (50, 0, false),
            (100, 0, false),
            (135, 0, false),
            (150, 0, true),
            (158, 12, true),
            (144, 24, true),
            (162, 36, true),
            (136, 20, true),
            (156, 5, true),
            (134, -10, true),
            (110, -20, false)
        ]

        var transitionCount = 0
        var lastTargeted = c.drawerState.isRightEdgeDockTargeted

        for step in offsets {
            let pt = NSPoint(x: grabStart.x + step.dx, y: grabStart.y + step.dy)
            let expectedX = round(pt.x - grabOffsetX)
            pointer = pt

            sendMouse(to: panel, type: .leftMouseDragged, screenPoint: pt)
            let evX = panel.frame.origin.x
            let evTargeted = c.drawerState.isRightEdgeDockTargeted
            if evTargeted != lastTargeted {
                transitionCount += 1
                lastTargeted = evTargeted
            }
            #expect(abs(evX - expectedX) <= 1.0)
            #expect(evTargeted == step.expectTargeted)

            c.mousePollingTick(Timer())
            let pollX = panel.frame.origin.x
            let pollTargeted = c.drawerState.isRightEdgeDockTargeted
            if pollTargeted != lastTargeted {
                transitionCount += 1
                lastTargeted = pollTargeted
            }
            #expect(abs(pollX - evX) <= 1.0)
            #expect(pollTargeted == step.expectTargeted)
        }

        #expect(transitionCount == 2)

        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
        #expect(c.isPinned && !c.isRightEdgeDocked)
    }

    // MARK: - 3. Async System performDrag(with:) on Floating Window — NO mouseUp Sent (pressedMouseButtons finishes once)

    @Test func asyncFloatingPerformDragWithoutMouseUpTracksWindowDidMoveAndDocksOnlyOnRelease() throws {
        var pointer = NSPoint(x: 400, y: 500)
        var leftDown = false
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        let initialOrigin = NSPoint(x: 200, y: 340)
        panel.setFrameOrigin(initialOrigin)

        var performDragCalls = 0
        var ourSetFrameCallsDuringDrag = 0
        var isSimulatedWindowServerMove = false
        panel.onSetFrameForTesting = { _ in
            if !isSimulatedWindowServerMove {
                ourSetFrameCallsDuringDrag += 1
            }
        }
        // Realistic async stub: returns IMMEDIATELY while left button is still held and origin has NOT changed!
        c.nativeWindowDragHandlerForTesting = { _, event in
            performDragCalls += 1
            #expect(event.type == .leftMouseDown)
        }

        let grab = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)

        // Cross 4pt threshold -> calls async performDrag and returns immediately while drag is IN PROGRESS.
        let triggerPt = NSPoint(x: grab.x - 10, y: grab.y)
        pointer = triggerPt
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: triggerPt)

        #expect(performDragCalls == 1)
        #expect(c.floatingDragFinalizeCountForTesting == 0, "Must NOT finalize when async performDrag returns")
        #expect(c.drawerPanel.isDraggingFloatingWindow, "Must remain in native drag state after async performDrag returns")
        #expect(c.drawerState.isWindowDragging)
        #expect(!c.isRightEdgeDocked)

        // Stray mouseDragged while WindowServer owns drag must NOT call setFrame from our manual path.
        let originBeforeStray = panel.frame.origin
        pointer = NSPoint(x: triggerPt.x - 40, y: triggerPt.y - 20)
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: pointer)
        #expect(panel.frame.origin == originBeforeStray, "Our code must NOT move window during active system drag")

        // Step 1: WindowServer moves window across interior seam x = 0 -> must NOT target right-edge dock.
        pointer = NSPoint(x: -8, y: 500)
        isSimulatedWindowServerMove = true
        panel.setFrameOrigin(NSPoint(x: -180, y: 340))
        isSimulatedWindowServerMove = false
        #expect(c.rightEdgeDockTargetDisplayID == nil)
        #expect(!c.isRightEdgeDocked)

        // Step 2: WindowServer moves window to outer right edge -> hint activates, MUST NOT dock while button still down!
        pointer = NSPoint(x: Self.builtInRight.frame.maxX - 10, y: 500)
        isSimulatedWindowServerMove = true
        panel.setFrameOrigin(NSPoint(x: Self.builtInRight.frame.maxX - panel.frame.width + 24, y: 340))
        isSimulatedWindowServerMove = false
        #expect(c.rightEdgeDockTargetDisplayID == Self.builtInRight.displayID)
        #expect(c.drawerState.isRightEdgeDockTargeted)
        #expect(!c.isRightEdgeDocked, "Must NOT dock before mouse button is released")

        // Poll while still holding mouse button -> still dragging, still not docked, ZERO our-side setFrame!
        c.mousePollingTick(Timer())
        #expect(c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.isRightEdgeDocked)
        #expect(ourSetFrameCallsDuringDrag == 0, "Zero our-side setFrame calls allowed during active system drag")
        #expect(c.floatingDragFinalizeCountForTesting == 0)

        // Release mouse button WITHOUT sending mouseUp -> polling detects button up and finishes ONCE!
        panel.onSetFrameForTesting = nil
        leftDown = false
        c.mousePollingTick(Timer())
        #expect(c.floatingDragFinalizeCountForTesting == 1)
        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.drawerState.isWindowDragging)
        #expect(c.isRightEdgeDocked)
        #expect(c.dockedEdgeDisplayID == Self.builtInRight.displayID)

        // Extra poll ticks & late mouseUp must be no-ops (idempotent single finalization).
        let dockedFrameAfterFinish = panel.frame
        c.mousePollingTick(Timer())
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
        #expect(c.floatingDragFinalizeCountForTesting == 1)
        #expect(c.isRightEdgeDocked)
        #expect(panel.frame == dockedFrameAfterFinish)
    }

    // MARK: - 4. Async System performDrag(with:) on Floating Window — WITH mouseUp Sent (Notch Snap)

    @Test func asyncFloatingPerformDragWithMouseUpSnapsToNotchOnlyAfterReleaseAndFinalizesOnce() throws {
        var pointer = NSPoint(x: 400, y: 500)
        var leftDown = false
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        panel.setFrameOrigin(NSPoint(x: 400, y: 340))

        // Realistic async stub: returns immediately with button still down and origin unchanged.
        c.nativeWindowDragHandlerForTesting = { _, _ in }

        let grab = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))

        #expect(c.drawerPanel.isDraggingFloatingWindow)
        #expect(c.isPinned && c.isExpanded)

        // WindowServer moves window up to builtInRight notch -> hint shows, MUST NOT collapse yet!
        pointer = NSPoint(x: Self.builtInRight.frame.midX, y: Self.builtInRight.frame.maxY - 18)
        panel.setFrameOrigin(NSPoint(
            x: Self.builtInRight.frame.midX - panel.frame.width / 2,
            y: Self.builtInRight.frame.maxY - panel.frame.height
        ))
        #expect(c.notchSnapTargetDisplayID == Self.builtInRight.displayID)
        #expect(c.drawerState.isNotchSnapTargeted)
        #expect(c.isPinned && c.isExpanded, "Must NOT collapse into notch while mouse button is still held")

        // MouseUp arrives early -> finishes immediately and snaps back to notch ONCE.
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
        #expect(c.floatingDragFinalizeCountForTesting == 1)
        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.drawerState.isWindowDragging)
        #expect(!c.isPinned)
        #expect(!c.isExpanded)
        #expect(c.notchSnapTargetDisplayID == nil)

        // Subsequent poll tick must not double-finalize or disturb collapsed state.
        c.mousePollingTick(Timer())
        #expect(c.floatingDragFinalizeCountForTesting == 1)
        #expect(!c.isPinned && !c.isExpanded)
    }

    // MARK: - 5. Floating Window Interruptions During Active Async System Drag Never Stick

    @Test func floatingAsyncDragInterruptionsClearStateCleanly() throws {
        // Test A: Esc during native drag
        do {
            var pointer = NSPoint(x: 400, y: 500)
            var leftDown = false
            let env = try makeEnv(pointerProvider: { pointer }, pressedButtonsProvider: { leftDown ? 1 : 0 })
            defer { env.cleanup() }
            let c = env.controller
            c.expand(animated: false, activate: false)
            c.setPinned(true, animated: false)
            c.drawerPanel.setFrameOrigin(NSPoint(x: 300, y: 340))
            c.nativeWindowDragHandlerForTesting = { _, _ in }

            let grab = NSPoint(x: 350, y: c.drawerPanel.frame.maxY - 12)
            leftDown = true
            pointer = grab
            sendMouse(to: c.drawerPanel, type: .leftMouseDown, screenPoint: grab)
            sendMouse(to: c.drawerPanel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))
            #expect(c.drawerPanel.isDraggingFloatingWindow)

            #expect(c.handleDrawerEscape())
            #expect(!c.drawerPanel.isDraggingFloatingWindow, "Esc must clear native drag state")
            #expect(!c.drawerState.isWindowDragging)
        }

        // Test B: ⇧⌘P (togglePinned) during native drag
        do {
            var pointer = NSPoint(x: 400, y: 500)
            var leftDown = false
            let env = try makeEnv(pointerProvider: { pointer }, pressedButtonsProvider: { leftDown ? 1 : 0 })
            defer { env.cleanup() }
            let c = env.controller
            c.expand(animated: false, activate: false)
            c.setPinned(true, animated: false)
            c.drawerPanel.setFrameOrigin(NSPoint(x: 300, y: 340))
            c.nativeWindowDragHandlerForTesting = { _, _ in }

            let grab = NSPoint(x: 350, y: c.drawerPanel.frame.maxY - 12)
            leftDown = true
            pointer = grab
            sendMouse(to: c.drawerPanel, type: .leftMouseDown, screenPoint: grab)
            sendMouse(to: c.drawerPanel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))
            #expect(c.drawerPanel.isDraggingFloatingWindow)

            c.togglePinned(animated: false)
            #expect(!c.isPinned)
            #expect(!c.drawerPanel.isDraggingFloatingWindow, "⇧⌘P must clear native drag state")
            #expect(!c.drawerState.isWindowDragging)
        }

        // Test C: Panel collapse during native drag
        do {
            var pointer = NSPoint(x: 400, y: 500)
            var leftDown = false
            let env = try makeEnv(pointerProvider: { pointer }, pressedButtonsProvider: { leftDown ? 1 : 0 })
            defer { env.cleanup() }
            let c = env.controller
            c.expand(animated: false, activate: false)
            c.setPinned(true, animated: false)
            c.drawerPanel.setFrameOrigin(NSPoint(x: 300, y: 340))
            c.nativeWindowDragHandlerForTesting = { _, _ in }

            let grab = NSPoint(x: 350, y: c.drawerPanel.frame.maxY - 12)
            leftDown = true
            pointer = grab
            sendMouse(to: c.drawerPanel, type: .leftMouseDown, screenPoint: grab)
            sendMouse(to: c.drawerPanel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))
            #expect(c.drawerPanel.isDraggingFloatingWindow)

            c.collapse(animated: false)
            #expect(!c.isExpanded)
            #expect(!c.drawerPanel.isDraggingFloatingWindow, "Collapse must clear native drag state")
            #expect(!c.drawerState.isWindowDragging)
        }

        // Test D: Screen unplug during native drag (button released during topology change)
        do {
            var pointer = NSPoint(x: 400, y: 500)
            var leftDown = false
            var currentDisplays = [Self.externalLeft, Self.builtInRight]
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("DragRegScreen-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let suite = "NotchNotesTests.DragRegScreen.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: tempDir)
            }
            let settings = AppSettingsStore(defaults: defaults, launchAtLoginController: DragRegressionLaunchAtLoginStub())
            let noteStore = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
            let c = NotchPanelController(
                store: noteStore,
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                startsIPCServer: false,
                startsEventMonitoring: false,
                pointerLocationProvider: { pointer },
                pressedMouseButtonsProvider: { leftDown ? 1 : 0 },
                displaysProvider: { currentDisplays },
                fullScreenChecker: { _ in false }
            )
            defer {
                c.drawerPanel.orderOut(nil)
                c.flush()
            }

            c.expand(animated: false, activate: false)
            c.setPinned(true, animated: false)
            c.drawerPanel.setFrameOrigin(NSPoint(x: 300, y: 340))
            c.nativeWindowDragHandlerForTesting = { _, _ in }

            let grab = NSPoint(x: 350, y: c.drawerPanel.frame.maxY - 12)
            leftDown = true
            pointer = grab
            sendMouse(to: c.drawerPanel, type: .leftMouseDown, screenPoint: grab)
            sendMouse(to: c.drawerPanel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))
            #expect(c.drawerPanel.isDraggingFloatingWindow)

            // Unplug external display while button still held -> must NOT move drawerPanel mid-drag.
            let midDragOrigin = c.drawerPanel.frame.origin
            currentDisplays = [Self.builtInRight]
            c.handleScreenParametersChangedForTesting()
            #expect(c.drawerPanel.frame.origin == midDragOrigin)

            // Once button is up, drag finishes cleanly without getting stuck.
            leftDown = false
            c.mousePollingTick(Timer())
            #expect(!c.drawerPanel.isDraggingFloatingWindow)
            #expect(!c.drawerState.isWindowDragging)
        }
    }

    // MARK: - 6. Right-Edge Docked Vertical Drag + Smooth Undock (Zero Oscillation / Jump)

    @Test func rightEdgeDockedVerticalDragAndUndockHasZeroOscillation() throws {
        var pointer = NSPoint(x: 1300, y: 500)
        var leftDown = false
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: Self.builtInRight.displayID, verticalCenterRatio: 0.5, animated: false)
        c.revealEdgeDockedPanel(animated: false, activate: false)

        let panel = c.drawerPanel
        let contentBefore = c.currentDrawerFrame
        let grab = NSPoint(x: contentBefore.midX, y: contentBefore.maxY - 12)

        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)
        let initDrag = NSPoint(x: grab.x, y: grab.y - 10)
        pointer = initDrag
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: initDrag)

        let steps: [(dx: CGFloat, dy: CGFloat)] = [
            (0, -35), (-10, -65), (-20, -90), (-30, -90), (-70, -90)
        ]

        for step in steps {
            let pt = NSPoint(x: grab.x + step.dx, y: grab.y + step.dy)
            pointer = pt
            sendMouse(to: panel, type: .leftMouseDragged, screenPoint: pt)
            let afterEv = panel.frame.origin
            c.mousePollingTick(Timer())
            let afterPoll = panel.frame.origin
            #expect(abs(afterPoll.x - afterEv.x) <= 1.0)
            #expect(abs(afterPoll.y - afterEv.y) <= 1.0)
        }

        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned)
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
    }

    // MARK: - 7. Pinned Paper Async System performDrag: No mouseUp, With mouseUp, Persistence Reload, Rollback & Interruptions

    @Test func pinnedPaperAsyncPerformDragPersistsAcrossReloadHandlesBothMouseUpAndMissingMouseUpAndInterruptions() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PinnedPaperAsyncDrag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.PinnedPaperAsyncDrag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: DragRegressionLaunchAtLoginStub()
        )
        let store = PinnedPaperStore(baseDirectoryURL: dir)
        let manager = PinnedPaperManager(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir),
            allowsWindowPresentation: true
        )

        let displays = [Self.externalLeft, Self.builtInRight]
        let paper = try manager.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 钉纸异步拖动\n测试跨屏落盘与中断保护", style: .receipt),
            on: Self.builtInRight,
            suggestedScreenOrigin: CGPoint(x: 240, y: 300),
            allDisplays: displays
        )
        defer { manager.dismiss(id: paper.id, animated: false) }

        let panel = try #require(manager.panelForTesting(id: paper.id))
        let initialOrigin = panel.frame.origin
        #expect(panel.isMovable)
        #expect(!panel.isMovableByWindowBackground)
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(manager.hasShadowPathForTesting(id: paper.id))

        // Transparent shadow padding must remain click-through.
        let canvas = try #require(panel.contentView)
        #expect(canvas.hitTest(NSPoint(x: 4, y: 4)) == nil)
        #expect(canvas.hitTest(NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)) != nil)

        var leftDown = false
        var dragCalls = 0
        // Async stub: returns IMMEDIATELY with leftDown == true and origin unchanged!
        manager.setPerformDragHandlerForTesting(id: paper.id) { _, event in
            dragCalls += 1
            #expect(event.type == .leftMouseDown)
        }
        manager.setPressedMouseButtonsProviderForTesting(id: paper.id) {
            leftDown ? 1 : 0
        }

        // --- Subcase A: NO mouseUp sent (real .common RunLoop timer finishes once when left button releases) ---
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(dragCalls == 1)
        #expect(manager.isDraggingPaperForTesting(id: paper.id), "Must remain dragging after async performDrag returns")
        #expect(manager.isDragMonitorActiveForTesting(id: paper.id))
        #expect(manager.hasPushedDragCursorForTesting(id: paper.id))
        #expect(manager.dragFinalizeCountForTesting == 0)
        #expect(!panel.isKeyWindow)

        // WindowServer moves paper across x = 0 in multiple steps.
        let step1 = NSPoint(x: -40, y: 305)
        let step2 = NSPoint(x: -520, y: 310)
        panel.setFrameOrigin(step1)
        // Mid-drag reclampAllWindows must NOT yank window while system drag is active.
        manager.reclampAllWindows(in: displays)
        #expect(panel.frame.origin == step1)
        #expect(store.papers.first(where: { $0.id == paper.id })?.origin == initialOrigin, "Must not persist before mouse release")

        panel.setFrameOrigin(step2)
        // Release left button WITHOUT delivering mouseUp -> .common RunLoop timer must finalize automatically!
        leftDown = false
        try await Task.sleep(for: .milliseconds(80))

        #expect(!manager.isDraggingPaperForTesting(id: paper.id), "Timer must finish drag after left button release")
        #expect(!manager.isDragMonitorActiveForTesting(id: paper.id), "Timer must stop immediately once idle")
        #expect(!manager.hasPushedDragCursorForTesting(id: paper.id), "Drag cursor must be popped on finish")
        #expect(manager.dragFinalizeCountForTesting == 1)
        // Late mouseUp must NOT double-finalize.
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(manager.dragFinalizeCountForTesting == 1)
        #expect(panel.frame.origin == step2)
        #expect(store.papers.first(where: { $0.id == paper.id })?.origin == step2)
        // Reload fresh store from disk to prove new origin actually persisted!
        let reloadedA = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(reloadedA.papers.first(where: { $0.id == paper.id })?.origin == step2)

        // --- Subcase A2: Click without moving must NOT write/persist ---
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(!manager.isDraggingPaperForTesting(id: paper.id))
        #expect(!manager.hasPushedDragCursorForTesting(id: paper.id))
        #expect(manager.dragFinalizeCountForTesting == 1, "Unmoved tap must not persist to disk")

        // --- Subcase B: mouseUp IS sent -> finishes immediately and extra timer ticks do not double-finalize ---
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(manager.isDraggingPaperForTesting(id: paper.id))
        let step3 = NSPoint(x: 180, y: 260)
        panel.setFrameOrigin(step3)
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(!manager.isDraggingPaperForTesting(id: paper.id))
        #expect(!manager.isDragMonitorActiveForTesting(id: paper.id))
        #expect(!manager.hasPushedDragCursorForTesting(id: paper.id))
        #expect(manager.dragFinalizeCountForTesting == 2)
        let reloadedB = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(reloadedB.papers.first(where: { $0.id == paper.id })?.origin == step3)

        // --- Subcase C: Disk write failure on release rolls back origin ---
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        panel.setFrameOrigin(NSPoint(x: 420, y: 330))
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(panel.frame.origin == step3, "Failed persistence must roll back window origin")
        #expect(store.papers.first(where: { $0.id == paper.id })?.origin == step3)
        #expect(manager.lastErrorMessageForTesting != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        // --- Subcase D: Interruptions during active drag (screen unplug reclamp deferred + closeAllWindows cleanup) ---
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(manager.isDraggingPaperForTesting(id: paper.id))
        // Move to external display then unplug external display mid-drag: must NOT move mid-drag, MUST clamp once released!
        panel.setFrameOrigin(NSPoint(x: -900, y: 300))
        manager.reclampAllWindows(in: [Self.builtInRight])
        #expect(panel.frame.origin == NSPoint(x: -900, y: 300), "Must not setFrame during active system drag")
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(!manager.isDraggingPaperForTesting(id: paper.id))
        #expect(panel.frame.origin.x >= Self.builtInRight.visibleFrame.minX, "Deferred reclamp must run after drag ends")

        // Dismissing paper mid-drag must cleanly stop timer and pop cursor without persisting.
        leftDown = true
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(manager.isDraggingPaperForTesting(id: paper.id))
        #expect(manager.hasPushedDragCursorForTesting(id: paper.id))
        let countBeforeDismiss = manager.dragFinalizeCountForTesting
        manager.dismiss(id: paper.id, animated: false)
        #expect(manager.activeWindowCount == 0)
        #expect(manager.dragFinalizeCountForTesting == countBeforeDismiss)
    }

    // MARK: - 8. Live .common RunLoop Timer Lifecycle for Floating Async System Drag (Zero Idle Polling)

    @Test func floatingAsyncDragStartsCommonModePollingTimerAndStopsImmediatelyOnRelease() async throws {
        var pointer = NSPoint(x: 400, y: 500)
        var leftDown = false
        let env = try makeEnv(
            startsEventMonitoring: true,
            pointerProvider: { pointer },
            pressedButtonsProvider: { leftDown ? 1 : 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        panel.setFrameOrigin(NSPoint(x: 300, y: 340))
        #expect(!c.isMousePollingTimerActive, "Idle floating window must have zero polling")

        c.nativeWindowDragHandlerForTesting = { _, _ in }

        let grab = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))

        #expect(c.drawerPanel.isDraggingFloatingWindow)
        #expect(c.isMousePollingTimerActive, "Must run .common RunLoop polling timer during active async system drag")

        // Release mouse WITHOUT sending mouseUp -> real .common RunLoop timer finishes drag and stops immediately!
        leftDown = false
        try await Task.sleep(for: .milliseconds(80))

        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.drawerState.isWindowDragging)
        #expect(c.floatingDragFinalizeCountForTesting == 1)
        #expect(!c.isMousePollingTimerActive, "Polling timer must stop immediately once drag completes (zero idle polling)")

        // Closing panel mid-drag must also clear state and stop timer cleanly.
        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab.x + 12, y: grab.y))
        #expect(c.drawerPanel.isDraggingFloatingWindow)
        #expect(c.isMousePollingTimerActive)
        panel.close()
        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.drawerState.isWindowDragging)
        leftDown = false
        c.mousePollingTick(Timer())
        #expect(!c.isMousePollingTimerActive)
    }

    // MARK: - 9. Double-Click Top Bar Still Resets Floating Height Without Starting Drag

    @Test func doubleClickFloatingTopBarStillResetsHeightWithoutTriggeringNativeDrag() throws {
        var pointer = NSPoint(x: 400, y: 500)
        let env = try makeEnv(
            pointerProvider: { pointer },
            pressedButtonsProvider: { 0 }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        let panel = c.drawerPanel
        panel.setFrame(NSRect(x: 300, y: 200, width: 420, height: 640), display: false)
        c.drawerPanel.onUserResize?(NSSize(width: 420, height: 640))
        #expect(c.drawerState.hasManualFloatingHeight)

        var nativeDragCalls = 0
        c.nativeWindowDragHandlerForTesting = { _, _ in
            nativeDragCalls += 1
        }

        let blankTopBar = NSPoint(x: panel.frame.minX + 44, y: panel.frame.maxY - 12)
        pointer = blankTopBar
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: blankTopBar, clickCount: 2)

        #expect(nativeDragCalls == 0)
        #expect(!c.drawerState.hasManualFloatingHeight)
    }
}
