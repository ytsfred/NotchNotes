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
        includeExternal: Bool = true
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
        var simulatedUptime: TimeInterval = 1000.0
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
            fullScreenChecker: { _ in false }
        )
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
        try await Task.sleep(for: .milliseconds(220))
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
        env.movePointer(to: awayPt)
        c.collapse(animated: false)
        await waitUntil { !c.isExpanded }
        env.settings.displaySelection = .fixed(env.external.displayID)
        try await Task.sleep(for: .milliseconds(40))
        env.setPointer(hotPt)
        env.settings.displaySelection = .followPointer
        await waitUntil { c.isExpanded }
        #expect(c.isExpanded, "Switching display selection while pointer rests in target hot zone must open")

        // 5. Screen parameters change during passive hover preview with pointer outside -> still schedules collapse (Review #5).
        env.setPointer(awayPt)
        c.handleScreenParametersChangedForTesting()
        await waitUntil { !c.isExpanded }
        #expect(!c.isExpanded, "Screen change while passive preview pointer is outside must re-evaluate and collapse")
        #expect(!c.isMousePollingTimerActive)
    }

    // (d) File drag edge cases: lost mouseUp, Esc cancel, fast release before perform, drag-out-and-back-in.
    //     Timer ALWAYS stops; dropped file enters shelf EXACTLY ONCE on drop and ZERO times on cancel.
    @Test func d_fileDragLostMouseUpEscCancelFastReleaseAndReentryAllCleanUpCorrectly() async throws {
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

        // --- Subcase 1: Drag into notch via global drag + polling, then mouseUp is LOST (never delivered) ---
        env.setPointer(startPt)
        env.setPressedButtons(1)
        c.handleGlobalMouseDownForTesting(at: startPt, timestamp: env.currentUptime())
        #expect(c.isMousePollingTimerActive)

        env.pasteboard.clearContents()
        env.pasteboard.writeObjects([tempFile1 as NSURL])
        env.setPointer(dropPt)
        c.handleGlobalMouseDraggedForTesting(at: dropPt)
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
        try await Task.sleep(for: .milliseconds(200))
        #expect(!c.isMousePollingTimerActive, "Timer must stop after lost mouseUp grace expires")
        #expect(!c.workspaceState.isShelfDropTargeted)
        #expect(env.fileShelfStore.items.isEmpty, "Canceled/abandoned drag must add 0 files")

        // --- Subcase 2: Esc cancel via native draggingEntered -> draggingExited -> draggingEnded (even while button still held) ---
        env.pasteboard.clearContents()
        env.pasteboard.writeObjects([tempFile1 as NSURL])
        let dragInfoEsc = StubDraggingInfo(pasteboard: env.pasteboard, window: hotHost.window)
        env.setPressedButtons(1)
        #expect(hotHost.draggingEntered(dragInfoEsc) == .copy)
        #expect(c.isExpanded)
        #expect(c.workspaceState.isShelfDropTargeted)
        #expect(c.isMousePollingTimerActive)
        hotHost.draggingExited(dragInfoEsc)
        hotHost.draggingEnded(dragInfoEsc)
        try await Task.sleep(for: .milliseconds(200))
        env.setPressedButtons(0)
        #expect(!c.isMousePollingTimerActive, "Esc cancel via draggingEnded must stop timer")
        #expect(!c.workspaceState.isShelfDropTargeted)
        #expect(env.fileShelfStore.items.isEmpty, "Esc-canceled drag must add 0 files")

        // --- Subcase 3: Drag IN -> Drag OUT -> Drag BACK IN -> Fast release (globalMouseUp BEFORE performDragOperation) ---
        env.pasteboard.clearContents()
        env.pasteboard.writeObjects([tempFile2 as NSURL])
        let dragInfoDrop = StubDraggingInfo(pasteboard: env.pasteboard, window: hotHost.window)
        env.setPressedButtons(1)
        c.handleGlobalMouseDownForTesting(at: startPt, timestamp: env.currentUptime())
        #expect(hotHost.draggingEntered(dragInfoDrop) == .copy)
        #expect(c.isExpanded)
        #expect(c.isHotPanelVisibleForTesting)

        // Drag OUT briefly, then drag BACK IN before exit grace expires.
        hotHost.draggingExited(dragInfoDrop)
        try await Task.sleep(for: .milliseconds(40))
        #expect(hotHost.draggingEntered(dragInfoDrop) == .copy)
        try await Task.sleep(for: .milliseconds(120))
        #expect(c.workspaceState.isShelfDropTargeted, "Stale exit task must NOT tear down re-entered drag")
        #expect(c.isHotPanelVisibleForTesting, "Drop receiver window must remain alive after re-entry")

        // Fast release: globalMouseUp arrives BEFORE AppKit calls performDragOperation!
        env.setPressedButtons(0)
        env.advanceUptime(0.05)
        c.handleGlobalMouseUpForTesting(at: dropPt, timestamp: env.currentUptime())
        #expect(c.isHotPanelVisibleForTesting, "hotPanel must remain alive across release grace until performDragOperation")

        // AppKit now delivers performDragOperation + draggingEnded -> file accepted EXACTLY ONCE and timer stops.
        #expect(hotHost.prepareForDragOperation(dragInfoDrop))
        #expect(hotHost.performDragOperation(dragInfoDrop))
        hotHost.draggingEnded(dragInfoDrop)
        try await Task.sleep(for: .milliseconds(80))

        let matches = env.fileShelfStore.items.filter { $0.fallbackPath == tempFile2.standardizedFileURL.path }
        #expect(matches.count == 1, "Successful drop must add file to shelf EXACTLY ONCE (got \(matches.count))")
        #expect(!c.isMousePollingTimerActive, "Timer must stop cleanly after drop completes")
    }

    // (e) Pomodoro active -> move pointer to external display middle -> pill follows;
    //     after Pomodoro stops -> both displays can hover-open cleanly.
    @Test func e_pomodoroFollowsToExternalDisplayMiddleAndBothDisplaysHoverAfterStop() async throws {
        let env = try makeEnv(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        c.focusTimer.start(title: "番茄专注")
        try await Task.sleep(for: .milliseconds(30))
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
        try await Task.sleep(for: .milliseconds(30))
        #expect(c.currentHotFrame.width < 250)

        env.movePointer(to: env.hotCenter(on: env.external))
        #expect(c.isExpanded)
        #expect(env.external.frame.contains(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 20)))

        env.movePointer(to: NSPoint(x: env.builtIn.frame.midX, y: env.builtIn.frame.midY))
        c.collapse(animated: false)
        try await Task.sleep(for: .milliseconds(30))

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
        #expect(!hc.isNotchGlobalMouseMovedMonitorActive)
        #expect(!hc.isNotchLocalMouseMovedMonitorActive)
        #expect(!hc.isMousePollingTimerActive)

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
}
