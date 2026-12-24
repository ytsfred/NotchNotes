import AppKit
import Foundation
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct NotchIdlePowerV2Tests {
    private final class StubSleepGuard: SystemSleepGuardControlling {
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

    private final class StubLaunchAtLogin: LaunchAtLoginControlling {
        var canConfigure = false
        var status: LaunchAtLoginStatus = .notRegistered
        func register() throws {}
        func unregister() throws {}
        func openApprovalSettings() {}
    }

    /// Minimal `NSDraggingInfo` test double backed by an isolated `NSPasteboard`,
    /// letting tests invoke `CompactFileDropHostingView`'s REAL AppKit
    /// `draggingEntered` / `draggingExited` / `draggingEnded` / `performDragOperation` callbacks.
    @MainActor
    private final class StubDraggingInfo: NSObject, @preconcurrency NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingDestinationWindow: NSWindow?
        var draggingSourceOperationMask: NSDragOperation = .copy
        var draggingLocation: NSPoint = .zero
        var draggedImageLocation: NSPoint = .zero
        var draggedImage: NSImage? = nil
        var draggingSource: Any? = nil
        var draggingSequenceNumber: Int = 1
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination: Bool = false
        var numberOfValidItemsForDrop: Int = 1
        var springLoadingHighlight: NSSpringLoadingHighlight = .none

        init(pasteboard: NSPasteboard, window: NSWindow?) {
            self.draggingPasteboard = pasteboard
            self.draggingDestinationWindow = window
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions,
            for view: NSView?,
            classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }

    @MainActor
    private struct Env {
        let controller: NotchPanelController
        let settings: AppSettingsStore
        let fileShelfStore: FileShelfStore
        let builtIn: DisplayMetrics
        let external: DisplayMetrics
        let pasteboard: NSPasteboard
        let setPointer: (NSPoint) -> Void
        let setPressedButtons: (Int) -> Void
        let setUptime: (TimeInterval) -> Void
        let advanceUptime: (TimeInterval) -> Void
        let currentUptime: () -> TimeInterval
        let setDisplays: ([DisplayMetrics]) -> Void
        let cleanup: () -> Void

        func hotCenter(on display: DisplayMetrics) -> NSPoint {
            let layout = NotchGeometry.layout(
                screenFrame: display.frame,
                visibleFrame: display.visibleFrame,
                measuredNotchSize: display.measuredNotchSize,
                sizePreference: settings.drawerSizePreference
            )
            let frame = NotchGeometry.activationFrame(for: layout, in: display.frame)
            return NSPoint(x: frame.midX, y: frame.midY)
        }

        func fileDropCenter(on display: DisplayMetrics) -> NSPoint {
            let layout = NotchGeometry.layout(
                screenFrame: display.frame,
                visibleFrame: display.visibleFrame,
                measuredNotchSize: display.measuredNotchSize,
                sizePreference: settings.drawerSizePreference
            )
            let frame = NotchGeometry.fileDropFrame(for: layout, in: display.frame)
            return NSPoint(x: frame.midX, y: frame.midY)
        }

        /// Moves the simulated pointer and delivers a real mouseMoved callback.
        func movePointer(to point: NSPoint, advanceBy dt: TimeInterval = 0.02) {
            setPointer(point)
            advanceUptime(dt)
            controller.handleNotchMouseMovedCallback()
        }
    }

    private func makeEnv(
        triggerMode: TriggerMode = .hover,
        displaySelection: DisplaySelection = .followPointer,
        startInHotZone: Bool = false,
        includeExternal: Bool = true,
        focusTimer: FocusTimer? = nil
    ) throws -> Env {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        let builtIn = DisplayMetrics(
            displayID: 8201,
            frame: NSRect(x: -24000, y: -24000, width: 1512, height: 982),
            visibleFrame: NSRect(x: -24000, y: -23960, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let external = DisplayMetrics(
            displayID: 8202,
            frame: NSRect(x: -22488, y: -24000, width: 2560, height: 1440),
            visibleFrame: NSRect(x: -22488, y: -23960, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )

        var currentPointer = NSPoint(x: builtIn.frame.midX, y: builtIn.frame.midY)
        var currentButtons = 0
        // Offset above real systemUptime so real host mouse clicks during parallel test runs
        // cannot satisfy `recoverTriggerPress`'s `timestamp > lastTriggerEvent` guard.
        var simulatedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime + 100_000
        var currentDisplays = includeExternal ? [builtIn, external] : [builtIn]
        let pb = NSPasteboard.withUniqueName()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchIdlePowerV2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "NotchIdlePowerV2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))

        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        store.updateText("# V2 省电测试")
        let shelfStore = FileShelfStore(defaults: defaults)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        settings.triggerMode = triggerMode
        settings.appearanceMode = .dark
        settings.displaySelection = displaySelection

        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: shelfStore,
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { currentPointer },
            pressedMouseButtonsProvider: { currentButtons },
            uptimeProvider: { simulatedUptime },
            dragPasteboardProvider: { pb },
            displaysProvider: { currentDisplays },
            fullScreenChecker: { _ in false },
            focusTimer: focusTimer
        )
        if startInHotZone { currentPointer.y = builtIn.frame.maxY - 10 }
        controller.showDocked()

        return Env(
            controller: controller,
            settings: settings,
            fileShelfStore: shelfStore,
            builtIn: builtIn,
            external: external,
            pasteboard: pb,
            setPointer: { currentPointer = $0 },
            setPressedButtons: { currentButtons = $0 },
            setUptime: { simulatedUptime = $0 },
            advanceUptime: { simulatedUptime += $0 },
            currentUptime: { simulatedUptime },
            setDisplays: { currentDisplays = $0 },
            cleanup: {
                controller.flush()
                pb.releaseGlobally()
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: tempDir)
            }
        )
    }

    private func waitUntil(maxAttempts: Int = 100, stepMs: Int = 20, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<maxAttempts {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    // (a) External display ordinary mouseUp -> return to built-in display -> hover opens on built-in;
    //     at all times there is only ONE hot panel, with verified display ID & actual frame.
    @Test func a_externalMouseUpThenReturnToBuiltInOpensOnBuiltInWithSingleHotPanel() throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        #expect(!c.isMousePollingTimerActive)
        #expect(c.activeHotDisplayIDForTesting == env.builtIn.displayID)
        #expect(env.builtIn.frame.contains(NSPoint(x: c.currentHotFrame.midX, y: c.currentHotFrame.midY)))

        // Move to external display middle and simulate an ordinary external click (down + up).
        let extMid = NSPoint(x: env.external.frame.midX, y: env.external.frame.midY)
        env.movePointer(to: extMid)
        #expect(c.activeHotDisplayIDForTesting == env.external.displayID)
        #expect(env.external.frame.contains(NSPoint(x: c.currentHotFrame.midX, y: c.currentHotFrame.midY)))

        env.setPressedButtons(1)
        c.handleGlobalMouseDownForTesting(at: extMid, timestamp: env.currentUptime())
        #expect(c.isMousePollingTimerActive)
        env.advanceUptime(0.05)
        env.setPressedButtons(0)
        c.handleGlobalMouseUpForTesting(at: extMid, timestamp: env.currentUptime())
        #expect(!c.isMousePollingTimerActive)
        #expect(c.activeHotDisplayIDForTesting == env.external.displayID)
        #expect(env.external.frame.contains(NSPoint(x: c.currentHotFrame.midX, y: c.currentHotFrame.midY)))

        // Move straight back to built-in notch without clicking -> hotPanel follows and opens on built-in.
        let builtInHot = env.hotCenter(on: env.builtIn)
        env.movePointer(to: builtInHot)
        #expect(c.isExpanded, "Hovering back on built-in display after external click must open")
        #expect(env.builtIn.frame.contains(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 20)))
        #expect(!c.isMousePollingTimerActive)
    }

    // (b) Move pointer back into hot zone during collapse animation and STOP -> opens once animation finishes,
    //     WITHOUT manually calling mouseEntered or handleMouseLocation.
    @Test func b_returningToHotZoneDuringCollapseAnimationReopensAutomaticallyWithoutManualEnter() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        let hotPt = env.hotCenter(on: env.builtIn)
        let awayPt = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)

        // Hover open passively via real mouseMoved callback.
        env.movePointer(to: hotPt)
        #expect(c.isExpanded)
        #expect(!c.isMousePollingTimerActive)

        // Move away -> triggers 220ms grace -> starts 130ms collapse animation.
        env.movePointer(to: awayPt)
        for _ in 0..<40 where c.isExpanded {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(!c.isExpanded)

        // Immediately (while the 130ms collapse animation is still running), ONLY change
        // pointerLocationProvider back to hotPt and STOP.
        // Do NOT call handleNotchMouseMovedCallback, handleNotchPointerTrackingCallback, or handleMouseLocation!
        env.setPointer(hotPt)
        for _ in 0..<40 where !c.isExpanded {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(c.isExpanded, "Collapse completion must re-evaluate pointer and reopen automatically")
        #expect(!c.isMousePollingTimerActive)
    }

    // (5) Esc close while pointer stays in hot zone must NOT immediately reopen;
    //     leaving and returning during collapse animation MUST reopen.
    @Test func escCloseSuppressesStationaryReopenButLeavingAndReturningDuringAnimationReopens() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        let hotPt = env.hotCenter(on: env.builtIn)
        let awayPt = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)

        // Case 1: Esc close while pointer remains stationary inside hot zone -> must stay collapsed.
        env.movePointer(to: hotPt)
        #expect(c.isExpanded)
        c.collapse(animated: true, returnFocus: true)
        #expect(!c.isExpanded)
        await waitUntil { c.isHotPanelVisibleForTesting }
        #expect(c.isHotPanelVisibleForTesting)
        #expect(!c.isExpanded, "Esc close with stationary pointer in hot zone must NOT reopen")
        #expect(!c.isMousePollingTimerActive)

        // Move out and back in -> now opens cleanly.
        env.movePointer(to: awayPt)
        env.movePointer(to: hotPt)
        #expect(c.isExpanded)

        // Case 2: Esc close, then during 130ms collapse animation leave hot zone and return -> MUST open.
        c.collapse(animated: true, returnFocus: true)
        #expect(!c.isExpanded)
        env.movePointer(to: awayPt) // leave during animation (clears suppressHoverUntilExit)
        env.setPointer(hotPt)       // return to hot zone during animation and stop (no manual enter)
        for _ in 0..<40 where !c.isExpanded {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(c.isExpanded, "Leaving and returning during collapse animation must reopen")
    }

    // (c) Wake, Space change, screen change, and settings change while pointer is already resting in hot zone open automatically.
    @Test func c_wakeSpaceScreenAndSettingsChangesReevaluateStationaryPointerInHotZone() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        let hotPt = env.hotCenter(on: env.builtIn)
        let awayPt = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)

        // 1. Sleep/Wake with pointer already resting in hot zone.
        env.setPointer(hotPt)
        c.systemDidWake(Notification(name: NSWorkspace.didWakeNotification))
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Wake with pointer already in hot zone must open")
        #expect(!c.isMousePollingTimerActive)

        // 2. Space change with pointer already resting in hot zone.
        c.activeSpaceChanged()
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Space change with pointer already in hot zone must open")

        // 3. Mode switch (.menuBar -> .hover) with pointer already resting in hot zone.
        env.movePointer(to: awayPt)
        c.collapse(animated: false)
        await waitUntil { !c.isExpanded }
        env.settings.triggerMode = .menuBar
        await waitUntil { !c.isNotchGlobalMouseMovedMonitorActive && !c.isNotchLocalMouseMovedMonitorActive }
        #expect(!c.isExpanded)
        #expect(!c.isNotchGlobalMouseMovedMonitorActive)
        #expect(!c.isNotchLocalMouseMovedMonitorActive)

        env.setPointer(hotPt) // stationary inside notch BEFORE switching back to .hover
        env.settings.triggerMode = .hover
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Switching from .menuBar to .hover while pointer rests in hot zone must open after setting takes effect")

        // 4. Display selection switch (.fixed(external) -> .followPointer) with pointer resting on builtIn hot zone.
        env.setPointer(awayPt)
        c.collapse(animated: false)
        #expect(!c.isExpanded)
        env.settings.displaySelection = .fixed(env.external.displayID)
        #expect(c.activeHotDisplayIDForTesting == env.external.displayID)
        env.setPointer(hotPt)
        env.settings.displaySelection = .followPointer
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Switching display selection while pointer rests in target hot zone must open")

    }

    @Test func screenChangeRechecksPassivePreview() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        let c = env.controller
        env.movePointer(to: env.hotCenter(on: env.builtIn))
        try #require(c.isExpanded)
        let awayPt = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)
        // 5. Screen parameters change during passive hover preview with pointer outside -> still schedules collapse (Review #5).
        env.setPointer(awayPt)
        c.handleScreenParametersChangedForTesting()
        await waitUntil { !c.isExpanded }
        #expect(!c.isExpanded, "Screen change while passive preview pointer is outside must re-evaluate and collapse")
        #expect(!c.isMousePollingTimerActive)
    }

    @Test func stationaryAtStartup() async throws {
        let env = try makeEnv(startInHotZone: true)
        defer { env.cleanup() }
        await waitUntil { env.controller.isExpanded }
        #expect(env.controller.isExpanded)
    }

    @Test func suppressedOutside() throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        let c = env.controller
        let hot = env.hotCenter(on: env.builtIn)
        let away = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)
        env.movePointer(to: hot)
        env.setPointer(away)
        c.collapse(animated: true)
        env.movePointer(to: hot)
        #expect(c.isExpanded)
        c.collapse(animated: true)
        env.movePointer(to: away, advanceBy: 0.002)
        env.movePointer(to: hot, advanceBy: 0.002)
        #expect(c.isExpanded)
    }

    private enum Presentation { case activated, pinned, edge, passive }

    private func present(_ mode: Presentation, in env: Env) {
        let c = env.controller
        c.expand(animated: false, activate: false)
        switch mode {
        case .activated: c.drawerPanel.allowsKeyActivation = true
        case .pinned: c.setPinned(true, animated: false)
        case .edge:
            c.dockFloatingWindowToRightEdge(displayID: env.external.displayID, animated: false)
            c.revealEdgeDockedPanel(animated: false, activate: false)
        case .passive: break
        }
    }

    @Test func lateTarget() throws {
        for mode in [Presentation.activated, .pinned, .edge] {
            let env = try makeEnv()
            defer { env.cleanup() }
            let c = env.controller
            present(mode, in: env)
            let inside = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
            env.setPointer(inside)
            env.setPressedButtons(1)
            c.handleGlobalMouseDownForTesting(at: inside, timestamp: 1000)
            env.setPressedButtons(0)
            c.handleGlobalMouseUpForTesting(at: inside, timestamp: 1001)
            #expect(!c.isMousePollingTimerActive)
            c.workspaceState.isShelfDropTargeted = true
            c.handleScreenParametersChangedForTesting()
            #expect(!c.isMousePollingTimerActive)
        }
    }

    @Test func outside() throws {
        for mode in [Presentation.activated, .edge, .passive] {
            let env = try makeEnv()
            defer { env.cleanup() }
            let c = env.controller
            present(mode, in: env)
            let away = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)
            env.setPressedButtons(1)
            c.handleGlobalMouseDownForTesting(at: away, timestamp: 1000)
            c.workspaceState.isShelfDropTargeted = true
            env.setPressedButtons(0)
            c.handleGlobalMouseUpForTesting(at: away, timestamp: 1001)
            if mode == .edge {
                #expect(c.rightEdgeMotionPhase == .collapsing || c.rightEdgeMotionPhase == .collapsed)
            } else {
                #expect(!c.isExpanded)
            }
            #expect(!c.workspaceState.isShelfDropTargeted)
            #expect(!c.isMousePollingTimerActive)
        }
    }

    @Test func nativeOnly() throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        let c = env.controller
        let host = try #require(c.hotHostingViewForTesting)
        env.setPointer(env.hotCenter(on: env.builtIn))
        env.setPressedButtons(1)
        env.pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/example") as NSURL])
        let info = StubDraggingInfo(pasteboard: env.pasteboard, window: host.window)
        #expect(host.draggingEntered(info) == .copy)
        #expect(c.isMousePollingTimerActive)
        env.setPressedButtons(0)
        let timer = Timer(timeInterval: 1, repeats: false) { _ in }
        for _ in 0..<60 where c.isMousePollingTimerActive {
            env.advanceUptime(0.02)
            c.mousePollingTick(timer)
        }
        #expect(!c.isMousePollingTimerActive)
        #expect(!c.workspaceState.isShelfDropTargeted)
        #expect(env.fileShelfStore.items.isEmpty)
    }

    @Test func lostMouseUpAndNormalDrop() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        let tempFile1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("v2-drop-1-\(UUID().uuidString).txt")
        let tempFile2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("v2-drop-2-\(UUID().uuidString).txt")
        try "file1".write(to: tempFile1, atomically: true, encoding: .utf8)
        try "file2".write(to: tempFile2, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: tempFile1)
            try? FileManager.default.removeItem(at: tempFile2)
        }

        let startPt = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)
        let dropPt = env.fileDropCenter(on: env.builtIn)
        let hotHost = try #require(c.hotHostingViewForTesting)
        let dummyTimer = Timer(timeInterval: 1, repeats: false) { _ in }

        // Simulate a file drag with no global mouseUp or destination callbacks.
        env.setPointer(startPt)
        env.setPressedButtons(1)
        c.handleGlobalMouseDownForTesting(at: startPt, timestamp: env.currentUptime())
        #expect(c.isMousePollingTimerActive)

        env.pasteboard.clearContents()
        env.pasteboard.writeObjects([tempFile1 as NSURL])
        env.setPointer(dropPt)
        c.handleGlobalMouseDragged(at: dropPt)
        c.mousePollingTick(dummyTimer)
        #expect(c.isExpanded)
        #expect(c.workspaceState.isShelfDropTargeted)
        #expect(c.isHotPanelVisibleForTesting, "Drop receiver hotPanel must stay alive during drag")

        // User physically releases left button, but globalMouseUp is NEVER delivered.
        env.setPressedButtons(0)
        c.mousePollingTick(dummyTimer)
        // Immediately after release (during 150ms grace window), hotPanel stays alive so performDragOperation can still arrive.
        #expect(c.isHotPanelVisibleForTesting)
        // After grace window expires with no drop -> cleans up completely, 0 files added, timer stops.
        env.advanceUptime(0.20)
        c.mousePollingTick(dummyTimer)
        #expect(!c.isMousePollingTimerActive, "Timer must stop after lost mouseUp grace expires")
        #expect(!c.workspaceState.isShelfDropTargeted)
        #expect(env.fileShelfStore.items.isEmpty, "Canceled/abandoned drag must add 0 files")

        // A subsequent native drop must still be accepted.
        env.pasteboard.clearContents()
        env.pasteboard.writeObjects([tempFile2 as NSURL])
        let info = StubDraggingInfo(pasteboard: env.pasteboard, window: hotHost.window)
        env.setPressedButtons(1)
        #expect(hotHost.draggingEntered(info) == .copy)
        env.setPressedButtons(0)
        #expect(hotHost.prepareForDragOperation(info))
        #expect(hotHost.performDragOperation(info))
        hotHost.draggingEnded(info)
        await waitUntil { !c.isMousePollingTimerActive }
        #expect(env.fileShelfStore.items.map(\.fallbackPath) == [tempFile2.standardizedFileURL.path])
        #expect(!c.isMousePollingTimerActive, "Timer must stop cleanly after drop completes")
    }

    // (e) Pomodoro active -> move pointer to external display middle -> pill follows;
    //     after Pomodoro stops -> both displays can hover-open cleanly.
    @Test func e_pomodoroFollowsToExternalDisplayMiddleAndBothDisplaysHoverAfterStop() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        c.focusTimer.start()
        await waitUntil { c.currentHotFrame.width > 300 }
        #expect(!c.isMousePollingTimerActive)

        // Move pointer to middle of external display -> fast-path sees display switch and moves Pomodoro pill there!
        let extMid = NSPoint(x: env.external.frame.midX, y: env.external.frame.midY)
        env.movePointer(to: extMid)
        #expect(c.activeHotDisplayIDForTesting == env.external.displayID)
        #expect(env.external.frame.contains(NSPoint(x: c.currentHotFrame.midX, y: c.currentHotFrame.midY)))
        #expect(c.currentHotFrame.width > 300, "Pomodoro pill must keep timer wing width on external display")
        #expect(!c.isMousePollingTimerActive)

        // Stop Pomodoro -> hover on external display opens, then hover on built-in opens.
        c.focusTimer.stop()
        await waitUntil { c.currentHotFrame.width < 250 }
        #expect(c.currentHotFrame.width < 250)

        env.movePointer(to: env.hotCenter(on: env.external))
        #expect(c.isExpanded)
        #expect(env.external.frame.contains(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 20)))

        env.movePointer(to: NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY))
        c.collapse(animated: false)
        await waitUntil { c.isHotPanelVisibleForTesting }

        env.movePointer(to: env.hotCenter(on: env.builtIn))
        #expect(c.isExpanded)
        #expect(env.builtIn.frame.contains(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 20)))
        #expect(!c.isMousePollingTimerActive)
    }

    // (f) Global and local mouseMoved monitors asserted SEPARATELY across all modes and states (never using `||`),
    //     plus coalescing never drops the final resting position.
    @Test func f_globalAndLocalMonitorsAssertedSeparatelyAndCoalescingPreservesFinalPosition() async throws {
        // 1. Hover mode: both global & local active while collapsed; both active while passive preview;
        //    both removed once activated; both restored on collapse.
        let hoverEnv = try makeEnv(triggerMode: .hover)
        defer { hoverEnv.cleanup() }
        let hc = hoverEnv.controller
        #expect(!hc.isMousePollingTimerActive)
        #expect(hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(hc.isNotchLocalMouseMovedMonitorActive)

        hoverEnv.movePointer(to: hoverEnv.hotCenter(on: hoverEnv.builtIn))
        #expect(hc.isExpanded)
        #expect(!hc.drawerPanel.allowsKeyActivation)
        #expect(hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(hc.isNotchLocalMouseMovedMonitorActive)
        #expect(!hc.isMousePollingTimerActive)

        hc.expand(animated: false, activate: true)
        #expect(hc.drawerPanel.allowsKeyActivation)
        #expect(hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(hc.isNotchLocalMouseMovedMonitorActive)
        #expect(!hc.isMousePollingTimerActive)

        hc.setPinned(true, animated: false)
        #expect(!hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(!hc.isNotchLocalMouseMovedMonitorActive)
        #expect(!hc.isMousePollingTimerActive)
        hc.setPinned(false, animated: false)

        hc.collapse(animated: false)
        #expect(hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(hc.isNotchLocalMouseMovedMonitorActive)
        #expect(!hc.isMousePollingTimerActive)

        // 2. Click mode: both global & local active while collapsed (follow-pointer hot zone);
        //    both removed once expanded; timer off in both idle states.
        let clickEnv = try makeEnv(triggerMode: .click)
        defer { clickEnv.cleanup() }
        let cc = clickEnv.controller
        #expect(!cc.isMousePollingTimerActive)
        #expect(cc.isNotchGlobalMouseMovedMonitorActive)
        #expect(cc.isNotchLocalMouseMovedMonitorActive)
        cc.expand(animated: false, activate: true)
        #expect(!cc.isNotchGlobalMouseMovedMonitorActive)
        #expect(!cc.isNotchLocalMouseMovedMonitorActive)
        #expect(!cc.isMousePollingTimerActive)

        // 3. MenuBar mode: NEITHER global NOR local monitor, NOR polling timer while collapsed.
        let menuEnv = try makeEnv(triggerMode: .menuBar)
        defer { menuEnv.cleanup() }
        let mc = menuEnv.controller
        #expect(!mc.isMousePollingTimerActive)
        #expect(!mc.isNotchGlobalMouseMovedMonitorActive)
        #expect(!mc.isNotchLocalMouseMovedMonitorActive)

        // 4. Coalescing under dense 120Hz moves NEVER drops the final resting position.
        let awayPt = NSPoint(x: hoverEnv.builtIn.frame.midX, y: hoverEnv.builtIn.frame.midY)
        hoverEnv.movePointer(to: awayPt)
        hoverEnv.movePointer(to: hoverEnv.hotCenter(on: hoverEnv.builtIn))
        #expect(hc.isExpanded)
        // Fire dense 120Hz moves inside passive preview, ending OUTSIDE stay region within 8ms (< 16.6ms coalesce interval).
        let insidePt = NSPoint(x: hc.currentDrawerFrame.midX, y: hc.currentDrawerFrame.midY)
        hoverEnv.movePointer(to: insidePt, advanceBy: 0.02) // processed immediately
        hoverEnv.setPointer(awayPt)
        hoverEnv.advanceUptime(0.004) // 4ms later -> coalesced into trailing task
        hc.handleNotchMouseMovedCallback()
        // Wait past coalesce (16.6ms) + leave grace (220ms) -> final outside position MUST have triggered collapse!
        await waitUntil { !hc.isExpanded }
        #expect(!hc.isExpanded, "Coalesced trailing mouseMoved must deliver the final resting position")
    }

    @Test func switchingToMenuBarWhileMouseDownStopsPollingTimerImmediately() throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        let mid = NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY)
        env.setPointer(mid)
        env.setPressedButtons(1)
        c.handleGlobalMouseDownForTesting(at: mid, timestamp: env.currentUptime())
        #expect(c.isMousePollingTimerActive)

        // Switching to .menuBar while collapsed must stop polling synchronously during the setting change.
        env.settings.triggerMode = .menuBar
        #expect(!c.isMousePollingTimerActive, "Switching to .menuBar while collapsed must stop mousePollingTimer immediately")
        #expect(!c.isNotchGlobalMouseMovedMonitorActive)
        #expect(!c.isNotchLocalMouseMovedMonitorActive)
    }

    @Test func resignActiveUsesInjectedPointerInsteadOfRealMouse() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        // Open passive hover preview on the virtual off-screen display at (-24000, -24000).
        env.movePointer(to: env.hotCenter(on: env.builtIn))
        #expect(c.isExpanded)
        #expect(!c.drawerPanel.allowsKeyActivation)

        // Place injected pointer INSIDE the expanded drawer (real physical cursor is far away at >= 0).
        let insideDrawer = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY)
        env.setPointer(insideDrawer)
        c.handleApplicationDidResignActiveForTesting()

        // Wait past the 220ms leave grace: if resignActive read real NSEvent.mouseLocation (outside),
        // it would wrongly schedule and trigger collapse; using pointerLocationProvider keeps it open.
        try await Task.sleep(for: .milliseconds(300))
        #expect(c.isExpanded, "applicationDidResignActive must evaluate injected pointerLocationProvider, not real NSEvent.mouseLocation")

        // Moving injected pointer outside and resigning active schedules collapse cleanly.
        env.setPointer(NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY))
        c.handleApplicationDidResignActiveForTesting()
        await waitUntil { !c.isExpanded }
        #expect(!c.isExpanded)
    }

    @Test func openingClickPollingTimerStopsAfterConfirmationOrTimeout() throws {
        let env = try makeEnv(triggerMode: .click)
        defer { env.cleanup() }
        let c = env.controller
        let hot = env.hotCenter(on: env.builtIn)
        let dummyTimer = Timer(timeInterval: 1, repeats: false) { _ in }

        // 1. Timeout path (> 0.90s without confirmation) clears pendingOpeningClick and stops timer.
        env.setPointer(hot)
        env.setPressedButtons(0)
        #expect(c.handleTriggerClick(at: hot, timestamp: env.currentUptime()))
        #expect(c.isExpanded)
        #expect(c.isMousePollingTimerActive)
        env.advanceUptime(0.95)
        c.mousePollingTick(dummyTimer)
        #expect(!c.isMousePollingTimerActive, "Unconfirmed opening click must stop polling after 0.90s timeout")

        // 2. Confirmed-at-notch path stops timer immediately on next tick.
        c.collapse(animated: false)
        env.advanceUptime(1.0)
        let t2 = env.currentUptime()
        #expect(c.handleTriggerClick(at: hot, timestamp: t2))
        #expect(c.isMousePollingTimerActive)
        c.recordOpeningPresentation(atNotch: true, timestamp: t2, sampledAt: t2 + 0.15)
        env.advanceUptime(0.15)
        c.mousePollingTick(dummyTimer)
        #expect(!c.isMousePollingTimerActive, "Confirmed opening click must stop polling")
    }

    // Fix A (review-v3 A): Click mode opening click during full-screen exit transition
    // must survive temporary drawer orderOut and count 0.90s from (lastDisplacedAt ?? time),
    // while still stopping the polling timer if the window stays invisible past 0.90s.
    @Test func clickModeOpeningClickSurvivesFullScreenOrderOutAndStopsTimerWhenInvisiblePastGrace() throws {
        let env = try makeEnv(triggerMode: .click)
        defer { env.cleanup() }
        let c = env.controller
        let hot = env.hotCenter(on: env.builtIn)
        let dummyTimer = Timer(timeInterval: 1, repeats: false) { _ in }

        // 1. Mid-transition full-screen exit: click at t=1000.0, displaced at 1000.5,
        //    checkFullScreenSource orders out the old snapshot window, and landing arrives at 1001.0
        //    (>0.90s after click.time, but only 0.50s after lastDisplacedAt).
        env.setPointer(hot)
        env.setPressedButtons(0)
        let t0 = env.currentUptime()
        #expect(c.handleTriggerClick(at: hot, timestamp: t0))
        #expect(c.isExpanded)
        #expect(c.isMousePollingTimerActive)

        c.recordOpeningPresentation(atNotch: false, timestamp: t0, sampledAt: t0 + 0.50)
        c.drawerPanel.orderOut(nil)
        #expect(!c.drawerPanel.isVisible)

        env.advanceUptime(0.60)
        c.mousePollingTick(dummyTimer)
        env.advanceUptime(0.40) // now = t0 + 1.00 (> 0.90s from t0, 0.50s from lastDisplacedAt)
        c.mousePollingTick(dummyTimer)
        #expect(c.isMousePollingTimerActive, "Pending opening click must remain alive while within 0.90s of lastDisplacedAt")

        c.activeSpaceChanged(leftButtonDown: false, now: env.currentUptime())
        #expect(c.isExpanded, "Landing after temporary full-screen orderOut must reopen drawer on destination Space")

        // 2. If drawer stays invisible forever with no landing, timer must still stop after 0.90s.
        c.collapse(animated: false)
        env.advanceUptime(1.0)
        let t1 = env.currentUptime()
        #expect(c.handleTriggerClick(at: hot, timestamp: t1))
        #expect(c.isMousePollingTimerActive)
        c.recordOpeningPresentation(atNotch: false, timestamp: t1, sampledAt: t1 + 0.25)
        c.drawerPanel.orderOut(nil)
        #expect(!c.drawerPanel.isVisible)

        env.advanceUptime(1.20) // 0.95s after lastDisplacedAt (t1 + 0.25)
        c.mousePollingTick(dummyTimer)
        #expect(!c.isMousePollingTimerActive, "Polling timer must stop when window stays invisible past 0.90s from lastDisplacedAt")
    }

    // Fix B (review-v3 B): Hover mode activated drawer (typing) must keep mouseMoved monitors
    // so Show Desktop displacement still recovers when moving to the notch, without auto-collapsing
    // while typing when pointer moves away.
    @Test func hoverActivatedDrawerRecoversAfterShowDesktopAndNeverAutoCollapsesWhileTyping() async throws {
        let screen = try #require(NotchGeometry.targetScreen())
        let realDisplay = try #require(screen.displayMetrics)
        var currentPointer = NSPoint(x: realDisplay.frame.midX, y: realDisplay.frame.midY)
        let currentButtons = 0
        var simulatedUptime: TimeInterval = 2000.0
        let pb = NSPasteboard.withUniqueName()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchIdlePowerShowDesktop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "NotchIdlePowerShowDesktop.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))

        let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        store.updateText("# Show Desktop 恢复测试")
        let shelfStore = FileShelfStore(defaults: defaults)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        settings.triggerMode = .hover
        settings.appearanceMode = .dark
        settings.displaySelection = .followPointer

        let c = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: shelfStore,
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { currentPointer },
            pressedMouseButtonsProvider: { currentButtons },
            uptimeProvider: { simulatedUptime },
            dragPasteboardProvider: { pb },
            displaysProvider: { [realDisplay] },
            fullScreenChecker: { _ in false }
        )
        defer {
            c.flush()
            pb.releaseGlobally()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        c.showDocked()

        // Activate drawer in hover mode (simulating user clicked inside to type).
        c.expand(animated: false, activate: true)
        c.drawerPanel.alphaValue = 0 // keep invisible on host screen
        #expect(c.isExpanded)
        #expect(c.drawerPanel.allowsKeyActivation)
        #expect(!c.isPinned)
        #expect(!c.isMousePollingTimerActive)
        #expect(c.isNotchGlobalMouseMovedMonitorActive, "Hover activated unpinned drawer must keep global mouseMoved monitor")
        #expect(c.isNotchLocalMouseMovedMonitorActive, "Hover activated unpinned drawer must keep local mouseMoved monitor")

        // Moving pointer far away while typing must NOT auto-collapse the activated drawer.
        let awayPt = NSPoint(x: realDisplay.frame.minX + 40, y: realDisplay.frame.minY + 40)
        currentPointer = awayPt
        simulatedUptime += 0.2
        c.handleNotchMouseMovedCallback()
        try await Task.sleep(for: .milliseconds(320))
        #expect(c.isExpanded, "Activated drawer in hover mode must NEVER auto-collapse when pointer moves away")

        // Pinning into floating mode must turn off mouseMoved monitors; unpinning restores them.
        c.setPinned(true, animated: false)
        c.drawerPanel.alphaValue = 0
        #expect(!c.isNotchGlobalMouseMovedMonitorActive)
        #expect(!c.isNotchLocalMouseMovedMonitorActive)
        c.setPinned(false, animated: false)
        c.drawerPanel.alphaValue = 0
        #expect(c.isNotchGlobalMouseMovedMonitorActive)
        #expect(c.isNotchLocalMouseMovedMonitorActive)

        // Simulate Show Desktop translating the live window off-notch while drawerPanel.isVisible stays true.
        let displacedPanel = c.drawerPanel
        let displacedOrigin = NSPoint(x: displacedPanel.frame.minX, y: realDisplay.frame.minY)
        displacedPanel.isPinnedFloating = true
        displacedPanel.isDraggingFloatingWindow = true
        displacedPanel.setFrameOrigin(displacedOrigin)
        displacedPanel.isDraggingFloatingWindow = false
        displacedPanel.isPinnedFloating = false
        try await Task.sleep(for: .milliseconds(40))
        #expect(displacedPanel.isVisible)
        let bounds = try #require(c.presentedDrawerBounds())
        #expect(abs(bounds.minY - CGDisplayBounds(realDisplay.displayID).minY) > 20, "Panel must be displaced for Show Desktop simulation")

        // Moving pointer into the notch via mouseMoved must retire the displaced panel and reopen a fresh one.
        let layout = NotchGeometry.layout(
            screenFrame: realDisplay.frame,
            visibleFrame: realDisplay.visibleFrame,
            measuredNotchSize: realDisplay.measuredNotchSize,
            sizePreference: settings.drawerSizePreference
        )
        let hotFrame = NotchGeometry.activationFrame(for: layout, in: realDisplay.frame)
        currentPointer = NSPoint(x: hotFrame.midX, y: hotFrame.midY)
        simulatedUptime += 0.2
        c.handleNotchMouseMovedCallback()
        c.drawerPanel.alphaValue = 0

        #expect(c.isExpanded, "Hovering notch after Show Desktop must reopen drawer")
        #expect(c.drawerPanel !== displacedPanel, "Show Desktop recovery must replace the displaced physical window")
    }

    // Verify integration with independent Pomodoro (daf7e18):
    // 1. Starting Pomodoro while collapsed with stationary pointer in the new wing opens via schedulePointerReevaluation;
    // 2. Starting Pomodoro while expanded keeps panel open with exact monitor/timer states in hover & click modes;
    // 3. When focus round ends and auto-dismisses PrintShare preview, no polling timer leaks.
    @Test func pomodoroStartWhileExpandedAndRestDismissingPrintPreviewKeepCleanMonitorAndTimerState() async throws {
        // 1. Hover mode: stationary pointer in the Pomodoro wing opens via schedulePointerReevaluation when started.
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let hoverTimer = FocusTimer(focusMinutes: 15, now: { clock }, chime: {})
        let env = try makeEnv(triggerMode: .hover, focusTimer: hoverTimer)
        defer { env.cleanup() }
        let c = env.controller
        c.goalStore.markOpenedTodayForTesting()

        let baseHot = c.currentHotFrame
        let wingPoint = NSPoint(x: baseHot.minX - 40, y: baseHot.midY)
        env.setPointer(wingPoint)
        c.focusTimer.start()
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Starting Pomodoro with stationary pointer in new wing must re-evaluate and expand")
        #expect(!c.isMousePollingTimerActive)
        c.focusTimer.stop()
        env.setPointer(NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY))
        c.collapse(animated: false)
        await waitUntil { !c.isExpanded && c.isHotPanelVisibleForTesting }

        // 2. Hover mode expanded (activated): starting Pomodoro keeps panel open, preserves mouseMoved monitors, timer stays off.
        c.expand(animated: false, activate: true)
        #expect(c.isExpanded && c.drawerPanel.allowsKeyActivation)
        c.focusTimer.start()
        try await Task.sleep(for: .milliseconds(60))
        #expect(c.isExpanded, "Starting Pomodoro must keep expanded drawer open (daf7e18)")
        #expect(c.isNotchGlobalMouseMovedMonitorActive)
        #expect(c.isNotchLocalMouseMovedMonitorActive)
        #expect(!c.isMousePollingTimerActive)

        // 3. PrintShare presented while Pomodoro running -> focus round ends -> preview auto-dismissed with zero lingering timer.
        c.noteStore.updateText("# 番茄钟结束收吐纸测试\n正文内容")
        c.shareCurrentNote(createdAt: clock)
        #expect(c.printPreviewController.isPresenting)
        await waitUntil { !c.isExpanded }
        #expect(!c.isMousePollingTimerActive)

        clock = clock.addingTimeInterval(Double(c.focusTimer.focusMinutes * 60) + 1)
        c.focusTimer.refresh()
        await waitUntil { c.focusTimer.resting && !c.printPreviewController.isPresenting }
        #expect(c.focusTimer.resting)
        #expect(!c.printPreviewController.isPresenting, "Entering rest must dismiss PrintShare preview")
        #expect(!c.isMousePollingTimerActive, "Dismissing PrintShare preview on rest must leave no polling timer")
        #expect(c.isNotchGlobalMouseMovedMonitorActive)
        #expect(c.isNotchLocalMouseMovedMonitorActive)
        c.focusTimer.stop()
        #expect(!c.isMousePollingTimerActive)

        // 4. Click mode expanded (activated): starting Pomodoro keeps panel open with monitors & timer all off.
        let clickEnv = try makeEnv(triggerMode: .click)
        defer { clickEnv.cleanup() }
        let cc = clickEnv.controller
        cc.goalStore.markOpenedTodayForTesting()
        cc.expand(animated: false, activate: true)
        cc.focusTimer.start()
        try await Task.sleep(for: .milliseconds(60))
        #expect(cc.isExpanded)
        #expect(!cc.isNotchGlobalMouseMovedMonitorActive)
        #expect(!cc.isNotchLocalMouseMovedMonitorActive)
        #expect(!cc.isMousePollingTimerActive)
        cc.focusTimer.stop()
        #expect(!cc.isMousePollingTimerActive)
    }
}
