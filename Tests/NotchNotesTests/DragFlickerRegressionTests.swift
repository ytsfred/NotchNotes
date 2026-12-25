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
            startsEventMonitoring: false,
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

    // MARK: - 1. Cross-Display Drag: Zero Double-Delta Oscillation & No False Interior-Seam Dock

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
        // Cross 4pt TopBarPressTracker threshold
        let initialMove = NSPoint(x: grabStart.x - 10, y: grabStart.y)
        pointer = initialMove
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: initialMove)

        // Drag right -> left across interior seam x = 0, then back left -> right across x = 0.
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
            #expect(
                abs(afterEventOrigin.x - expectedOriginX) <= 1.0,
                "Event origin \(afterEventOrigin.x) overshot expected \(expectedOriginX)"
            )
            #expect(c.rightEdgeDockTargetDisplayID == nil, "Interior seam must never trigger right-edge dock")
            #expect(!c.drawerState.isRightEdgeDockTargeted)

            // 60Hz poll tick must agree with event origin (zero snap-back oscillation).
            c.mousePollingTick(Timer())
            let afterPollOrigin = panel.frame.origin
            #expect(
                abs(afterPollOrigin.x - afterEventOrigin.x) <= 1.0,
                "Poll tick jumped from \(afterEventOrigin.x) to \(afterPollOrigin.x)"
            )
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

        // Approach outer right edge, cross into dock zone (overhang >= 16pt), wiggle within hysteresis band,
        // then pull clearly left past hysteresis exit.
        let offsets: [(dx: CGFloat, dy: CGFloat, expectTargeted: Bool)] = [
            (50, 0, false),
            (100, 0, false),
            (135, 0, false),
            (150, 0, true),   // enters target (overhang +20pt)
            (158, 12, true),  // stays inside target
            (144, 24, true),  // wiggle left (+14pt > -4pt hysteresis floor) -> stays true
            (162, 36, true),
            (136, 20, true),  // +6pt > -4pt hysteresis floor -> stays true
            (156, 5, true),
            (134, -10, true), // +4pt > -4pt hysteresis floor -> stays true
            (110, -20, false) // -20pt < -4pt & pointer > 44pt -> cleanly exits target once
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
            #expect(abs(pollX - evX) <= 1.0, "Poll tick oscillated from \(evX) to \(pollX)")
            #expect(pollTargeted == step.expectTargeted)
        }

        // Exactly 2 transitions total: false -> true once, true -> false once.
        #expect(transitionCount == 2)

        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
        #expect(c.isPinned && !c.isRightEdgeDocked)
    }

    // MARK: - 3. Floating Window Native performDrag(with:) Path (Cross-Display, Right-Edge Dock, Notch Snap)

    @Test func nativeFloatingPerformDragUpdatesHintsAcrossDisplaysDocksRightAndSnapsToNotch() throws {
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
        panel.setFrameOrigin(NSPoint(x: 200, y: 340))

        var performDragCalls = 0
        var sawDraggingFlagInsidePerformDrag = false
        var sawInteriorSeamTargeted = false
        var sawOuterRightTargeted = false

        c.nativeWindowDragHandlerForTesting = { window, event in
            performDragCalls += 1
            #expect(event.type == .leftMouseDown)
            sawDraggingFlagInsidePerformDrag = c.drawerPanel.isDraggingFloatingWindow && c.drawerState.isWindowDragging

            // Move across interior seam x = 0 into externalLeft: must NOT target right-edge dock.
            pointer = NSPoint(x: -8, y: 500)
            window.setFrameOrigin(NSPoint(x: -180, y: 340))
            if c.rightEdgeDockTargetDisplayID != nil {
                sawInteriorSeamTargeted = true
            }

            // Move back to builtInRight outer right edge -> must target display 9102.
            pointer = NSPoint(x: Self.builtInRight.frame.maxX - 10, y: 500)
            window.setFrameOrigin(NSPoint(x: Self.builtInRight.frame.maxX - window.frame.width + 24, y: 340))
            if c.rightEdgeDockTargetDisplayID == Self.builtInRight.displayID {
                sawOuterRightTargeted = true
            }
        }

        let grab = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
        leftDown = true
        pointer = grab
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab)
        // Cross 4pt threshold -> invokes native performDrag handler and completes drag synchronously.
        let moved = NSPoint(x: grab.x - 10, y: grab.y)
        pointer = moved
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: moved)
        leftDown = false

        #expect(performDragCalls == 1)
        #expect(sawDraggingFlagInsidePerformDrag)
        #expect(!sawInteriorSeamTargeted)
        #expect(sawOuterRightTargeted)
        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(!c.drawerState.isWindowDragging)
        // Released in outer right target zone -> docked to right edge!
        #expect(c.isRightEdgeDocked)
        #expect(c.dockedEdgeDisplayID == Self.builtInRight.displayID)

        // Undock to floating and test native performDrag snapping back to notch.
        c.setPinned(false, animated: false)
        c.setPinned(true, animated: false)
        panel.setFrameOrigin(NSPoint(x: 400, y: 340))

        c.nativeWindowDragHandlerForTesting = { window, _ in
            pointer = NSPoint(x: Self.builtInRight.frame.midX, y: Self.builtInRight.frame.maxY - 18)
            window.setFrameOrigin(NSPoint(
                x: Self.builtInRight.frame.midX - window.frame.width / 2,
                y: Self.builtInRight.frame.maxY - window.frame.height
            ))
        }

        let grab2 = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
        leftDown = true
        pointer = grab2
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: grab2)
        sendMouse(to: panel, type: .leftMouseDragged, screenPoint: NSPoint(x: grab2.x + 12, y: grab2.y))
        leftDown = false

        #expect(!c.isPinned)
        #expect(!c.isExpanded)
        #expect(c.notchSnapTargetDisplayID == nil)
    }

    // MARK: - 4. Right-Edge Docked Vertical Drag + Smooth Undock (Zero Oscillation / Jump)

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
            #expect(abs(afterPoll.x - afterEv.x) <= 1.0, "X jumped on poll: \(afterEv.x) -> \(afterPoll.x)")
            #expect(abs(afterPoll.y - afterEv.y) <= 1.0, "Y jumped on poll: \(afterEv.y) -> \(afterPoll.y)")
        }

        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned)
        leftDown = false
        sendMouse(to: panel, type: .leftMouseUp, screenPoint: pointer)
    }

    // MARK: - 5. Pinned Paper Native performDrag, Persistence, Rollback, Click-Through, Focus & Reclamp Guard

    @Test func pinnedPaperUsesPerformDragPreservesFocusClickThroughAndPersistsOrRollsBack() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PinnedPaperDragTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.PinnedPaperDrag.\(UUID().uuidString)"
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
            snapshot: PaperSnapshot(markdown: "# 钉纸拖动\n测试跨屏与保存", style: .receipt),
            on: Self.builtInRight,
            suggestedScreenOrigin: CGPoint(x: 240, y: 300),
            allDisplays: displays
        )
        defer { manager.dismiss(id: paper.id, animated: false) }

        let panel = try #require(manager.panelForTesting(id: paper.id))
        #expect(panel.isMovable)
        #expect(!panel.isMovableByWindowBackground)
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(manager.hasShadowPathForTesting(id: paper.id))

        // Transparent shadow padding must remain click-through (hitTest == nil).
        let canvas = try #require(panel.contentView)
        #expect(canvas.hitTest(NSPoint(x: 4, y: 4)) == nil)
        #expect(canvas.hitTest(NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)) != nil)

        // Simulate cross-display performDrag from builtInRight into externalLeft, AND verify reclampAllWindows
        // called mid-drag does not yank the window back.
        var dragCalls = 0
        let targetOriginOnExternal = NSPoint(x: -520, y: 310)
        manager.setPerformDragHandlerForTesting(id: paper.id) { window, event in
            dragCalls += 1
            #expect(event.type == .leftMouseDown)
            // Move transiently far offscreen and trigger reclamp mid-drag: must be ignored while dragging!
            window.setFrameOrigin(NSPoint(x: 9999, y: 9999))
            manager.reclampAllWindows(in: displays)
            #expect(window.frame.origin == NSPoint(x: 9999, y: 9999))
            // Land on external display
            window.setFrameOrigin(targetOriginOnExternal)
        }

        let centerScreen = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: centerScreen)
        #expect(dragCalls == 1)
        #expect(!panel.isKeyWindow)
        #expect(panel.frame.origin == targetOriginOnExternal)
        #expect(store.papers.first(where: { $0.id == paper.id })?.origin == targetOriginOnExternal)

        // Disk failure during save after drag -> must roll back origin and record error notice!
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let failedTarget = NSPoint(x: 420, y: 330)
        manager.setPerformDragHandlerForTesting(id: paper.id) { window, _ in
            window.setFrameOrigin(failedTarget)
        }
        sendMouse(to: panel, type: .leftMouseDown, screenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(panel.frame.origin == targetOriginOnExternal, "Failed persistence must roll back window origin")
        #expect(store.papers.first(where: { $0.id == paper.id })?.origin == targetOriginOnExternal)
        #expect(manager.lastErrorMessageForTesting != nil)
    }

    // MARK: - 6. Double-Click Top Bar Still Resets Floating Height Without Starting Drag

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
