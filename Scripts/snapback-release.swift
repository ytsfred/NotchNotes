// Installed as main.swift only in the temporary package created by snapback-release.sh.
import AppKit

final class NoLogin: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

func check(_ ok: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !ok() {
        fputs("PROBE CHECK FAILED: \(message())\n", stderr)
        exit(2)
    }
}

func approxEqual(_ a: NSRect, _ b: NSRect, tol: CGFloat = 2.0) -> Bool {
    abs(a.origin.x - b.origin.x) <= tol
        && abs(a.origin.y - b.origin.y) <= tol
        && abs(a.size.width - b.size.width) <= tol
        && abs(a.size.height - b.size.height) <= tol
}

@MainActor
func runProbe() throws {
    let startTime = Date()
    check(Bundle.main.bundleIdentifier?.hasPrefix("local.snapprobe.") == true, "bad bundle id")
    NSApplication.shared.setActivationPolicy(.prohibited)

    // Keep even nonactivating panels off screen and out of keyboard focus.
    let ignore1: @convention(block) (NSWindow, Any?) -> Void = { _, _ in }
    let ignore0: @convention(block) (NSWindow) -> Void = { _ in }
    for selector in [#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.orderFront(_:))] {
        method_setImplementation(class_getInstanceMethod(NSWindow.self, selector)!, imp_implementationWithBlock(ignore1))
    }
    for selector in [#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.makeKey)] {
        method_setImplementation(class_getInstanceMethod(NSWindow.self, selector)!, imp_implementationWithBlock(ignore0))
    }

    let suite = Bundle.main.bundleIdentifier! + ".prefs"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = NoteStore(
        defaults: defaults,
        archiveURL: FileManager.default.temporaryDirectory.appendingPathComponent("notes.json")
    )
    store.updateText("Release drag probe")

    var screens = NSScreen.screens.compactMap(\.displayMetrics)
    check(!screens.isEmpty, "no screens")
    if screens.count < 2, let primary = screens.first {
        let syntheticLeft = DisplayMetrics(
            displayID: 990_001,
            frame: NSRect(x: primary.frame.minX - 1680, y: primary.frame.minY, width: 1680, height: 1050),
            visibleFrame: NSRect(x: primary.frame.minX - 1680, y: primary.frame.minY, width: 1680, height: 1020),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false,
            backingScaleFactor: 1.0
        )
        screens.append(syntheticLeft)
    }
    let edge = screens.first { NotchGeometry.hasOuterRightEdge($0, in: screens) }!

    var point = NSPoint(x: screens[0].frame.midX, y: screens[0].frame.midY)
    var buttons = 0
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let settings = AppSettingsStore(defaults: defaults, launchAtLoginController: NoLogin())
    let c = NotchPanelController(
        store: store,
        settingsStore: settings,
        fileShelfStore: FileShelfStore(defaults: defaults),
        startsIPCServer: false,
        startsEventMonitoring: true,
        pointerLocationProvider: { point },
        pressedMouseButtonsProvider: { buttons },
        dragPasteboardProvider: { board },
        displaysProvider: { screens },
        fullScreenChecker: { _ in false }
    )
    defer {
        c.focusTimer.stop()
        c.drawerPanel.orderOut(nil)
        c.edgeHandlePanelForTesting.orderOut(nil)
        c.hotPanelForTesting.orderOut(nil)
        c.flush()
    }
    c.nativeWindowDragHandlerForTesting = { _, _ in }

    var panel: NotchPanel { c.drawerPanel }

    func makeEvent(_ type: NSEvent.EventType) -> NSEvent {
        let p = panel
        return NSEvent.mouseEvent(
            with: type,
            location: p.convertPoint(fromScreen: point),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: p.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: buttons == 0 ? 0 : 1
        )!
    }

    func waitFor(_ label: String, stepEdge: Bool = false, timeout: TimeInterval = 2.0, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            if stepEdge && !panel.isVisible {
                c.stepRightEdgeMotion(dt: 1.0 / 60.0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            } else {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        check(condition(), "timeout waiting for \(label)")
    }

    func layout(for screen: DisplayMetrics) -> NotchLayout {
        NotchGeometry.layout(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            measuredNotchSize: screen.measuredNotchSize,
            sizePreference: settings.drawerSizePreference
        )
    }

    let count = Int(CommandLine.arguments[1])!
    print("screens", screens.map { $0.frame }, "count", count)

    // MARK: Phase 1 — Drag snap-back (line 3226) + right-edge dock + right-edge undock
    for i in 0..<count {
        if i % 4 == 2 { c.focusTimer.start() }
        if i % 4 == 0 { c.focusTimer.stop() }
        let screen = screens[(i / 4) % screens.count]
        point = NSPoint(x: screen.frame.midX, y: screen.frame.midY)
        c.expand(animated: false, activate: false, routingToGoalIfFirstOpenToday: false)
        c.setPinned(true, animated: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        panel.contentView?.layoutSubtreeIfNeeded()

        for snap in [true, false] {
            let targetScreen = snap ? screen : edge
            let frame = targetScreen.frame
            panel.setFrameOrigin(NSPoint(x: frame.midX - 200, y: frame.midY - 160))
            let before = c.floatingDragFinalizeCountForTesting
            buttons = 1
            point = NSPoint(x: panel.frame.minX + 50, y: panel.frame.maxY - 12)
            let hit = panel.contentView?.hitTest(panel.convertPoint(fromScreen: point))
            let downEvent = makeEvent(.leftMouseDown)
            panel.sendEvent(downEvent)
            if !panel.isVisible { hit?.mouseDown(with: downEvent) }
            point.x += 12
            let dragEvent = makeEvent(.leftMouseDragged)
            panel.sendEvent(dragEvent)
            if !panel.isVisible { hit?.mouseDragged(with: dragEvent) }
            check(panel.isDraggingFloatingWindow, "phase1 iter \(i) snap=\(snap): drag did not start")

            if snap {
                point = NSPoint(x: frame.midX, y: frame.maxY - 18)
                panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - panel.frame.height))
                check(c.notchSnapTargetDisplayID == screen.displayID, "phase1 iter \(i): missing snap hint")
            } else {
                point = NSPoint(x: frame.maxX - 10, y: frame.midY)
                panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width + 24, y: frame.midY - 160))
                check(c.rightEdgeDockTargetDisplayID == edge.displayID, "phase1 iter \(i): missing dock hint")
            }

            buttons = 0
            if i.isMultiple(of: 2) {
                panel.sendEvent(makeEvent(.leftMouseUp))
            } else {
                c.handleGlobalMouseUpForTesting(at: point, timestamp: ProcessInfo.processInfo.systemUptime)
            }
            check(c.floatingDragFinalizeCountForTesting == before + 1, "phase1 iter \(i) snap=\(snap): finalize count mismatch")
            waitFor("phase1 iter \(i) snap=\(snap) !isExpanded", stepEdge: !snap) { !c.isExpanded }
            check(c.isRightEdgeDocked == !snap && c.isPinned == !snap, "phase1 iter \(i) snap=\(snap): state mismatch")

            if snap {
                check(abs(panel.alphaValue - 1.0) < 0.01, "phase1 iter \(i) snap: alpha not restored (\(panel.alphaValue))")
                check(c.activeHotDisplayIDForTesting == screen.displayID, "phase1 iter \(i) snap: wrong hot display")
                let targetLayout = layout(for: screen)
                let baseHot = NotchGeometry.activationFrame(for: targetLayout, in: screen.frame)
                let expectedHot = c.focusTimer.active ? baseHot.insetBy(dx: -FocusTimer.wingWidth, dy: 0) : baseHot
                check(
                    approxEqual(c.hotPanelForTesting.frame, expectedHot),
                    "phase1 iter \(i) snap: hot frame mismatch got=\(c.hotPanelForTesting.frame) want=\(expectedHot)"
                )
                c.expand(animated: false, activate: false, routingToGoalIfFirstOpenToday: false)
                c.setPinned(true, animated: false)
                panel.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                panel.contentView?.layoutSubtreeIfNeeded()
            } else {
                check(c.dockedEdgeDisplayID == edge.displayID, "phase1 iter \(i) dock: wrong docked display")
                check(
                    abs(panel.frame.maxX - edge.frame.maxX) <= 2.0,
                    "phase1 iter \(i) dock: not flush with outer right edge panel=\(panel.frame) edge=\(edge.frame)"
                )
                check(
                    panel.frame.width >= NotchPanelController.floatingMinWidth - 1
                        && panel.frame.height >= NotchPanelController.floatingMinHeight - 1,
                    "phase1 iter \(i) dock: invalid docked size \(panel.frame)"
                )

                // Undock by dragging left out of right edge
                c.revealEdgeDockedPanel(animated: false, activate: false)
                let content = c.currentDrawerFrame
                point = NSPoint(x: content.midX, y: content.maxY - 12)
                buttons = 1
                c.beginWindowDrag(at: point)
                point.x -= 160
                c.updateWindowDrag(to: point)
                buttons = 0
                c.endWindowDrag(at: point)
                check(!c.isRightEdgeDocked && c.isPinned && c.isExpanded, "phase1 iter \(i): undock state mismatch")
                check(
                    panel.frame.maxX < edge.frame.maxX - 80,
                    "phase1 iter \(i): undocked panel did not move off right edge \(panel.frame)"
                )
                check(
                    panel.frame.width >= NotchPanelController.floatingMinWidth - 1
                        && panel.frame.height >= NotchPanelController.floatingMinHeight - 1,
                    "phase1 iter \(i): invalid undocked size \(panel.frame)"
                )
            }
        }
        if (i + 1) % 50 == 0 || i + 1 == count {
            print("phase1 snap/dock/undock \(i + 1)/\(count)")
        }
    }

    // MARK: Phase 2 — ⇧⌘P toggle (line 3576 floating frame animation + line 1584 unpin animation)
    c.focusTimer.stop()
    c.setPinned(false, animated: false)
    c.collapse(animated: false)
    var currentPhase2ScreenID: CGDirectDisplayID?
    for i in 0..<count {
        if i % 4 == 2 { c.focusTimer.start() }
        if i % 4 == 0 { c.focusTimer.stop() }
        let screen = screens[(i / 4) % screens.count]
        point = NSPoint(x: screen.frame.midX, y: screen.frame.midY)
        if !c.isExpanded || currentPhase2ScreenID != screen.displayID {
            if c.isPinned { c.setPinned(false, animated: false) }
            if c.isExpanded { c.collapse(animated: false) }
            c.expand(animated: false, activate: false, routingToGoalIfFirstOpenToday: false)
            currentPhase2ScreenID = screen.displayID
        }
        let targetLayout = layout(for: screen)
        let expectedNotch = NotchGeometry.topCenteredFrame(
            for: targetLayout.expandedSize,
            topY: screen.frame.maxY,
            in: screen.frame
        )

        // Pin -> enters floating mode with animated applyProgrammaticFloatingFrame (line 3576)
        c.togglePinned(animated: true)
        waitFor("phase2 iter \(i) pin (3576)") { !panel.isProgrammaticResize }
        check(c.isPinned && c.isExpanded && !c.isRightEdgeDocked, "phase2 iter \(i): pin state mismatch")
        check(
            panel.frame.width >= NotchPanelController.floatingMinWidth - 1
                && panel.frame.height >= NotchPanelController.floatingMinHeight - 1,
            "phase2 iter \(i): pin floating frame invalid \(panel.frame)"
        )

        // Unpin (⇧⌘P) -> animated setFrame back to notch (line 1584)
        c.togglePinned(animated: true)
        waitFor("phase2 iter \(i) unpin (1584)") { !c.isPinned && approxEqual(panel.frame, expectedNotch) }
        check(!c.isPinned && c.isExpanded && !c.isRightEdgeDocked, "phase2 iter \(i): unpin state mismatch")
        check(
            approxEqual(panel.frame, expectedNotch),
            "phase2 iter \(i): unpin frame mismatch got=\(panel.frame) want=\(expectedNotch)"
        )

        if (i + 1) % 50 == 0 || i + 1 == count {
            print("phase2 pin(3576)/unpin(1584) \(i + 1)/\(count)")
        }
    }

    // MARK: Phase 3 — NotchPanel.placeAtNotch animation (line 131)
    c.focusTimer.stop()
    if c.isPinned { c.setPinned(false, animated: false) }
    if !c.isExpanded {
        point = NSPoint(x: screens[0].frame.midX, y: screens[0].frame.midY)
        c.expand(animated: false, activate: false, routingToGoalIfFirstOpenToday: false)
    }
    for i in 0..<count {
        let screen = screens[(i / 4) % screens.count]
        let targetLayout = layout(for: screen)
        let height = targetLayout.expandedSize.height + (i.isMultiple(of: 2) ? 64 : 0)
        let targetFrame = NotchGeometry.topCenteredFrame(
            for: NSSize(width: targetLayout.expandedSize.width, height: height),
            topY: screen.frame.maxY,
            in: screen.frame
        )
        panel.placeAtNotch(targetFrame, animated: true, duration: 0.04)
        waitFor("phase3 iter \(i) placeAtNotch (131)") {
            !panel.isProgrammaticResize && approxEqual(panel.frame, targetFrame)
        }
        check(
            approxEqual(panel.frame, targetFrame),
            "phase3 iter \(i): placeAtNotch frame mismatch got=\(panel.frame) want=\(targetFrame)"
        )
        if (i + 1) % 50 == 0 || i + 1 == count {
            print("phase3 placeAtNotch(131) \(i + 1)/\(count)")
        }
    }

    let elapsed = Date().timeIntervalSince(startTime)
    print(String(
        format: "PASS: snap=%d dock=%d undock=%d pin3576=%d unpin1584=%d placeAtNotch131=%d elapsed=%.1fs",
        count, count, count, count, count, count, elapsed
    ))
}

setbuf(stdout, nil)
try runProbe()
