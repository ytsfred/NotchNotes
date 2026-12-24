import AppKit
import Foundation
import SleepGuardCore
import Testing
@testable import NotchNotes
@testable import MarkdownEngine

private final class StubPanelLaunchAtLoginController: LaunchAtLoginControlling {
    var canConfigure = true
    var status: LaunchAtLoginStatus = .notRegistered

    func register() throws {
        status = .enabled
    }

    func unregister() throws {
        status = .notRegistered
    }

    func openApprovalSettings() {}
}

@MainActor
private final class StubPanelSystemSleepGuard: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    private(set) var requestStopCallCount = 0
    private(set) var resetCallCount = 0

    func start() throws {
        isRunning = true
    }

    func waitUntilReady() async throws {}

    func requestStop() {
        requestStopCallCount += 1
        isRunning = false
    }

    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool {
        resetCallCount += 1
        isRunning = false
        return true
    }
}

@MainActor
struct NotchPanelActivationTests {
    @Test
    func panelIsPassiveByDefault() {
        let panel = makePanel()

        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
    }

    @Test
    func panelBecomesFocusableOnlyAfterExplicitActivation() {
        let panel = makePanel()

        panel.allowsKeyActivation = true
        #expect(panel.canBecomeKey)
        #expect(panel.canBecomeMain)

        panel.allowsKeyActivation = false
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
    }

    @Test
    func drawerEscapeDismissesSlashMenuBeforeCollapsingDrawer() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }

        context.controller.expand(animated: false, activate: false)
        #expect(context.controller.isExpanded)

        context.slashSession.update(
            text: "/h",
            selectedRange: NSRange(location: 2, length: 0),
            hasMarkedText: false
        )
        #expect(context.slashSession.isPresented)

        context.controller.handleDrawerEscape()
        #expect(!context.slashSession.isPresented)
        #expect(context.controller.isExpanded)

        context.controller.handleDrawerEscape()
        #expect(!context.controller.isExpanded)
    }

    @Test
    func statusItemTogglesActiveDrawerAndPromotesPassivePreview() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }

        context.controller.toggle(animated: false)
        #expect(context.controller.isExpanded)
        context.controller.toggle(animated: false)
        #expect(!context.controller.isExpanded)

        context.controller.expand(animated: false, activate: false)
        context.controller.toggle(animated: false)
        #expect(context.controller.isExpanded)
        context.controller.toggle(animated: false)
        #expect(!context.controller.isExpanded)
    }

    @Test
    func panelCommandsToggleAndCollapseResetsSlashSession() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }

        #expect(context.controller.handlePanelCommand(.open))
        #expect(context.controller.isExpanded)

        context.slashSession.update(
            text: "/",
            selectedRange: NSRange(location: 1, length: 0),
            hasMarkedText: false
        )
        #expect(context.slashSession.isPresented)

        #expect(!context.controller.handlePanelCommand(.toggle))
        #expect(!context.controller.isExpanded)
        #expect(!context.slashSession.isPresented)
    }

    @Test
    func statusContextMenuRefreshesLaunchAtLoginState() {
        let suiteName = "NotchNotesTests.StatusMenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removeTestSuiteAndPlist(named: suiteName) }

        let launchController = StubPanelLaunchAtLoginController()
        let settingsStore = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubPanelSystemSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: launchController
        )
        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = settingsStore

        let menu = appDelegate.makeStatusContextMenu()
        let launchItem = menu.items.first { $0.title == "Launch at Login" }
        #expect(launchItem != nil)
        #expect(launchItem?.state == .off)

        launchController.status = .enabled
        appDelegate.menuNeedsUpdate(menu)
        #expect(launchItem?.state == .on)
        #expect(launchItem?.target as? AppDelegate === appDelegate)
        #expect(launchItem?.action == #selector(AppDelegate.toggleLaunchAtLogin))

        appDelegate.toggleLaunchAtLogin()
        #expect(launchController.status == .notRegistered)
        #expect(launchItem?.state == .off)
    }

    @Test
    func drawerEscapeRespectsMarkedTextAndDismissesFindBarBeforeCollapse() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        textView.usesFindBar = true
        scrollView.documentView = textView
        context.editorInteractionState.bind(containerView: scrollView, textView: textView)

        context.controller.expand(animated: false, activate: false)
        #expect(context.controller.isExpanded)

        // While IME marked text is active, Esc must pass through to IME instead of dismissing drawer/menus.
        textView.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )
        #expect(textView.hasMarkedText())
        #expect(!context.controller.handleDrawerEscape())
        #expect(context.controller.isExpanded)

        textView.unmarkText()
        #expect(!textView.hasMarkedText())

        // With Find bar visible, first Esc dismisses the Find bar without collapsing the drawer.
        let findBarView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        scrollView.findBarView = findBarView
        scrollView.isFindBarVisible = true
        #expect(scrollView.isFindBarVisible)
        #expect(context.controller.handleDrawerEscape())
        #expect(!scrollView.isFindBarVisible)
        #expect(context.controller.isExpanded)

        // Second Esc collapses the drawer.
        #expect(context.controller.handleDrawerEscape())
        #expect(!context.controller.isExpanded)
    }

    @Test
    func changingWindowSizeResizesOpenDrawerImmediately() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }

        context.controller.expand(animated: false, activate: false)
        #expect(context.controller.isExpanded)

        let mediumSize = context.controller.currentDrawerFrame.size
        context.controller.appSettingsStore.drawerSizePreset = .small
        let smallSize = context.controller.currentDrawerFrame.size
        #expect(smallSize.width < mediumSize.width)
        #expect(smallSize.height < mediumSize.height)
        #expect(smallSize.width == 420)
        #expect(smallSize.height == 340)

        context.controller.appSettingsStore.drawerSizePreset = .large
        let largeSize = context.controller.currentDrawerFrame.size
        #expect(largeSize.width >= mediumSize.width)
        #expect(largeSize.height >= mediumSize.height)

        context.controller.appSettingsStore.setCustomDrawerSize(width: 560, height: 450)
        let customSize = context.controller.currentDrawerFrame.size
        #expect(customSize.width <= 560)
        #expect(customSize.height <= 450)
        #expect(customSize.width > smallSize.width)
        #expect(customSize.height > smallSize.height)
    }

    @Test
    func customDrawerSizeSurvivesSpaceChange() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let controller = context.controller
        controller.expand(animated: false, activate: false)
        controller.appSettingsStore.setCustomDrawerSize(width: 560, height: 450)
        let expected = controller.currentDrawerFrame
        let source = controller.drawerPanel

        controller.activeSpaceChanged()
        controller.toggle(animated: false)

        #expect(controller.drawerPanel !== source)
        #expect(controller.currentDrawerFrame == expected)
        #expect(controller.drawerPanel.frame == expected)
    }

    @Test
    func statusContextMenuReflectsWindowSizeDisplayAndStorageLocation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchStatusMenuTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "NotchNotesTests.StatusMenuExtra.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removeTestSuiteAndPlist(named: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let noteStore = NoteStore(
            defaults: defaults,
            archiveURL: tempDir.appendingPathComponent("notes.json")
        )
        let settingsStore = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubPanelSystemSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: StubPanelLaunchAtLoginController()
        )
        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = settingsStore
        appDelegate.noteStoreOverrideForTesting = noteStore

        let menu = appDelegate.makeStatusContextMenu()

        let sizeSubmenu = try #require(menu.items.first { $0.title == "Window Size" }?.submenu)
        let smallItem = try #require(sizeSubmenu.items.first { $0.title.hasPrefix("Small") })
        let mediumItem = try #require(sizeSubmenu.items.first { $0.title.hasPrefix("Medium") })
        #expect(mediumItem.state == .on)
        #expect(smallItem.state == .off)

        appDelegate.selectDrawerSizePresetFromMenu(smallItem)
        appDelegate.menuNeedsUpdate(menu)
        #expect(settingsStore.drawerSizePreset == .small)
        #expect(smallItem.state == .on)
        #expect(mediumItem.state == .off)

        let displaySubmenu = try #require(menu.items.first { $0.title == "Display" }?.submenu)
        let autoDisplayItem = try #require(displaySubmenu.items.first { $0.title == "Automatic (Follow Pointer)" })
        #expect(autoDisplayItem.state == .on)

        let storageSubmenu = try #require(menu.items.first { $0.title == "Storage Location" }?.submenu)
        #expect(!storageSubmenu.autoenablesItems)
        appDelegate.menuNeedsUpdate(storageSubmenu)
        storageSubmenu.update()
        #expect(storageSubmenu.items.first?.title.contains(tempDir.lastPathComponent) == true)
        let resetItem = try #require(storageSubmenu.items.first { $0.title == "Reset to Default" })
        #expect(!resetItem.isEnabled)

        // Switching to a custom directory enables Reset to Default even after AppKit's menu.update().
        let customDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchStatusMenuCustom-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: customDir) }
        _ = try noteStore.switchStorageDirectory(to: customDir)
        appDelegate.menuNeedsUpdate(storageSubmenu)
        storageSubmenu.update()
        #expect(resetItem.isEnabled)
        #expect(storageSubmenu.items.first?.title.contains(customDir.lastPathComponent) == true)

        // Pinning a disconnected display ID surfaces a clear Disconnected Display entry.
        settingsStore.displaySelection = .fixed(999_999)
        appDelegate.menuNeedsUpdate(displaySubmenu)
        displaySubmenu.update()
        let disconnectedItem = displaySubmenu.items.first { $0.title == "Disconnected Display" }
        #expect(disconnectedItem != nil)
        #expect(disconnectedItem?.state == .on)
    }

    @Test
    func reopeningAfterSpaceChangeKeepsTheEditorAndUndoHistory() async throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }
        let controller = context.controller
        for _ in 0..<5 {
            controller.expand(animated: false)
            let source = controller.drawerPanel
            let editor = source.contentView
            let undo = source.undoManager
            #expect(source.styleMask.contains(.nonactivatingPanel))
            #expect(source.collectionBehavior.contains(.moveToActiveSpace))
            #expect(!source.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(!source.canBecomeMain)
            controller.collapse(animated: true)
            controller.activeSpaceChanged()
            #expect(!controller.isExpanded)
            #expect(!source.isVisible)
            controller.toggle(animated: false)
            let destination = controller.drawerPanel
            #expect(destination !== source)
            #expect(editor != nil && destination.contentView === editor)
            #expect(undo != nil && destination.undoManager === undo)
            try await Task.sleep(for: .milliseconds(220))
            #expect(controller.isExpanded && destination.allowsKeyActivation)
            controller.activeSpaceChanged()
            #expect(!controller.isExpanded)
        }
    }

    @Test
    func firstHoverAfterSpaceChangeOpensWhetherEnteringOrAlreadyInside() throws {
        let screen = try #require(NotchGeometry.targetScreen())
        let inside = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        let outside = NSPoint(x: screen.frame.minX, y: screen.frame.midY)
        var pointer = outside
        let context = try makeIsolatedController(pointerLocationProvider: { pointer })
        defer { context.cleanup() }
        let controller = context.controller

        pointer = outside
        controller.handleMouseLocation(outside, pressedMouseButtons: 0)
        controller.activeSpaceChanged()
        pointer = inside
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        #expect(controller.isExpanded)
        #expect(!controller.drawerPanel.allowsKeyActivation)

        controller.activeSpaceChanged()
        #expect(!controller.isExpanded)
        pointer = inside
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        #expect(controller.isExpanded)
        #expect(!controller.drawerPanel.allowsKeyActivation)
    }

    @Test
    func explicitDismissalStillRequiresExitingBeforeAnotherHover() throws {
        let screen = try #require(NotchGeometry.targetScreen())
        let inside = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        let outside = NSPoint(x: screen.frame.minX, y: screen.frame.midY)
        var pointer = inside
        let context = try makeIsolatedController(pointerLocationProvider: { pointer })
        defer { context.cleanup() }
        let controller = context.controller

        pointer = inside
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        controller.collapse(animated: false)
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        #expect(!controller.isExpanded)
        pointer = outside
        controller.handleMouseLocation(outside, pressedMouseButtons: 0)
        pointer = inside
        controller.handleMouseLocation(inside, pressedMouseButtons: 1)
        #expect(!controller.isExpanded)
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        #expect(controller.isExpanded)
    }

    @Test
    func clickModeAfterSpaceChangeStillWaitsForAnExplicitClick() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let controller = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        let inside = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)

        controller.activeSpaceChanged()
        controller.handleMouseLocation(inside, pressedMouseButtons: 0)
        #expect(!controller.isExpanded)
        let time = ProcessInfo.processInfo.systemUptime
        #expect(controller.handleTriggerClick(at: inside, timestamp: time))
        #expect(controller.isExpanded)
        #expect(controller.handleTriggerClick(at: inside, timestamp: time + 1))
        #expect(!controller.isExpanded)
    }

    @Test
    func notchClicksToggleOnEachSpaceAndRejectOldEvents() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }
        let c = context.controller
        c.appSettingsStore.triggerMode = .click
        let screen = try #require(NotchGeometry.targetScreen(preferredDisplayID: c.appSettingsStore.selectedDisplayID))
        let point = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        var t = ProcessInfo.processInfo.systemUptime - 0.2
        #expect(c.handleTriggerClick(at: point, timestamp: t))
        #expect(c.isExpanded)
        #expect(c.handleTriggerClick(at: point, timestamp: t))
        #expect(c.isExpanded)
        c.recordOpeningPresentation(atNotch: true, timestamp: t, sampledAt: t + 0.15)
        c.activeSpaceChanged()
        #expect(c.handleTriggerClick(at: point, timestamp: t))
        #expect(!c.isExpanded)
        t = ProcessInfo.processInfo.systemUptime + 1
        #expect(c.handleTriggerClick(at: point, timestamp: t))
        #expect(c.isExpanded)
        #expect(c.handleTriggerClick(at: point, timestamp: t + 1))
        #expect(!c.isExpanded)
    }

    @Test
    func delayedSpaceNotificationKeepsUnprocessedNotchClick() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }
        let controller = context.controller
        controller.appSettingsStore.triggerMode = .click
        let screen = try #require(NotchGeometry.targetScreen())
        let point = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        let clickTime = ProcessInfo.processInfo.systemUptime - 0.1
        controller.activeSpaceChanged()
        #expect(controller.handleTriggerClick(at: point, timestamp: clickTime))
        #expect(controller.isExpanded)
        #expect(controller.handleTriggerClick(at: point, timestamp: clickTime))
        #expect(controller.isExpanded)
    }

    @Test
    func openingClickAcrossLandingIsHonoredOnce() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let c = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        for (time, held) in [(10.0, false), (20.0, true)] {
            #expect(c.handleTriggerClick(at: point, timestamp: time))
            c.activeSpaceChanged(leftButtonDown: held, now: time + 0.1)
            #expect(c.isExpanded)
            #expect(c.handleTriggerClick(at: point, timestamp: time))
            #expect(c.isExpanded)
            c.activeSpaceChanged(now: time + 0.2)
            #expect(!c.isExpanded)
        }
    }

    @Test
    func completedClickStaysOnItsSourceAndDisplacedClickReachesDestination() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let c = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        #expect(c.handleTriggerClick(at: point, timestamp: 10))
        c.recordOpeningPresentation(atNotch: true, timestamp: 10, sampledAt: 10.15)
        c.activeSpaceChanged(now: 10.2)
        #expect(!c.isExpanded)
        #expect(c.handleTriggerClick(at: point, timestamp: 11))
        c.recordOpeningPresentation(atNotch: false, timestamp: 11, sampledAt: 11.1)
        c.recordOpeningPresentation(atNotch: true, timestamp: 10, sampledAt: 10.15)
        c.activeSpaceChanged(now: 11.2)
        #expect(c.isExpanded)
    }

    @Test
    func prolongedTransitionAndCanceledTransitionKeepDifferentClickOutcomes() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let c = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        for canceled in [false, true] {
            let t = canceled ? 20.0 : 10.0
            #expect(c.handleTriggerClick(at: point, timestamp: t))
            for sample in 1...30 {
                c.recordOpeningPresentation(atNotch: false, timestamp: t, sampledAt: t + Double(sample) / 10)
            }
            if canceled { c.recordOpeningPresentation(atNotch: true, timestamp: t, sampledAt: t + 3.2) }
            c.activeSpaceChanged(now: t + 3.3)
            #expect(c.isExpanded == !canceled)
            c.collapse(animated: false)
        }
    }

    @Test
    func landingDiscardsExpiredAndDismissedOpeningClicks() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let c = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        let point = CGPoint(x: screen.frame.midX, y: screen.frame.maxY - 1)
        #expect(c.handleTriggerClick(at: point, timestamp: 10))
        c.activeSpaceChanged(now: 12)
        #expect(!c.isExpanded)
        #expect(c.handleTriggerClick(at: point, timestamp: 13))
        #expect(c.handleTriggerClick(at: point, timestamp: 13.2))
        c.activeSpaceChanged(leftButtonDown: true, now: 13.3)
        #expect(!c.isExpanded)
    }

    @Test
    func revealGrowsFromTopCenterAtEveryProgressValue() {
        let compact = CGSize(width: 190, height: 32)
        let canvas = CGRect(x: 45, y: 18, width: 480, height: 408)
        for percent in 0...100 {
            let t = CGFloat(percent) / 100
            let bounds = NotchRevealShape(compact: compact, progress: t).path(in: canvas).boundingRect
            #expect(abs(bounds.minY - canvas.minY) < 0.001)
            #expect(abs(bounds.midX - canvas.midX) < 0.001)
            #expect(abs(bounds.height - (compact.height + (canvas.height - compact.height) * t)) < 0.001)
        }
    }

    @Test
    func queuedClickFromRetiredDrawerDoesNotToggleNewDrawer() throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }
        let controller = context.controller
        controller.appSettingsStore.triggerMode = .click
        controller.expand(animated: false)
        let outgoing = controller.drawerPanel
        let click = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: outgoing.frame.width / 2, y: outgoing.frame.height - 1),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: outgoing.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        )!
        controller.activeSpaceChanged()
        #expect(outgoing.onTriggerClick?(click) == true)
        #expect(!controller.isExpanded)
        controller.expand(animated: false)
        #expect(controller.drawerPanel !== outgoing)
        #expect(outgoing.onTriggerClick?(click) == true)
        #expect(controller.isExpanded)
    }

    @Test
    func fractionalNotchEdgesAgreeWithCompactWindowBounds() {
        let layout = NotchLayout(
            notchSize: NSSize(width: 185, height: 27.5), compactSize: .zero,
            expandedSize: .zero, compactTopOffset: 0, expandedTopOffset: 0
        )
        for origin in [NSPoint.zero, NSPoint(x: -1512, y: -982)] {
            let screen = NSRect(origin: origin, size: NSSize(width: 1512, height: 982))
            let trigger = NotchGeometry.activationFrame(for: layout, in: screen)
            #expect(trigger.minX == screen.minX + 663)
            #expect(trigger.maxX == screen.minX + 849)
            #expect(trigger.minY == screen.maxY - 28)
            #expect(trigger.maxY == screen.maxY && trigger.height == 28)
            #expect(NotchGeometry.fileDropFrame(for: layout, in: screen).width == trigger.width)
        }
    }

    @Test
    func displacedDrawerReturnsToNotchWithoutReopening() async throws {
        let context = try makeIsolatedController()
        defer { context.cleanup() }
        let controller = context.controller
        let screen = try #require(NotchGeometry.targetScreen())
        for _ in 0..<2 {
            controller.expand(animated: false, activate: false)
            let panel = controller.drawerPanel
            defer { panel.orderOut(nil) }
            panel.orderFrontRegardless()
            let expected = panel.frame
            #expect(abs(expected.maxY - screen.frame.maxY) <= 0.5)
            panel.setFrameOrigin(NSPoint(x: expected.minX, y: screen.frame.minY))
            for _ in 0..<20 where panel.frame != expected {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(panel.frame == expected)
            #expect(panel.isVisible && controller.isExpanded)
            controller.activeSpaceChanged()
        }
    }

    @Test
    func queuedCorrectionUsesLatestPlacementAndKeepsHiddenPanelHidden() async throws {
        let screen = try #require(NotchGeometry.targetScreen())
        let layout = NotchGeometry.layout(for: screen)
        let compact = NotchGeometry.activationFrame(for: layout, in: screen.frame)
        let drop = NotchGeometry.fileDropFrame(for: layout, in: screen.frame)
        let panel = NotchPanel(previous: nil)
        defer { panel.orderOut(nil) }

        panel.placeAtNotch(compact)
        panel.orderFrontRegardless()
        panel.setFrameOrigin(screen.frame.origin)
        panel.placeAtNotch(drop)
        panel.setFrame(NSRect(origin: screen.frame.origin, size: compact.size), display: true)
        try await Task.sleep(for: .milliseconds(75))
        #expect(abs(panel.frame.midX - drop.midX) <= 0.5)
        #expect(panel.frame.maxY == drop.maxY && panel.frame.size == drop.size)

        panel.setFrameOrigin(screen.frame.origin)
        panel.orderOut(nil)
        panel.placeAtNotch(compact)
        try await Task.sleep(for: .milliseconds(75))
        #expect(!panel.isVisible)
        #expect(abs(panel.frame.midX - compact.midX) <= 0.5)
        #expect(panel.frame.maxY == compact.maxY && panel.frame.size == compact.size)
    }

    @Test
    func retiredDrawerClearsCallbacksAndHandlesUnorderedWindowNumberSafely() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let controller = context.controller

        // Before ordering on screen, windowNumber may be <= 0; presentedDrawerBounds must never trap.
        _ = controller.presentedDrawerBounds()

        controller.expand(animated: false, activate: false)
        let retired = controller.drawerPanel
        #expect(retired.onEscape != nil)
        #expect(retired.onMouseEvent != nil)

        controller.activeSpaceChanged()
        controller.expand(animated: false, activate: false)
        #expect(controller.drawerPanel !== retired)
        #expect(retired.onEscape == nil)
        #expect(retired.onMouseEvent == nil)
        #expect(controller.isExpanded)

        // Closing the active panel drops its window device (windowNumber == -1); must still return nil safely.
        controller.drawerPanel.close()
        #expect(controller.presentedDrawerBounds() == nil)
    }

    @Test
    func activeSpaceChangedRespectsModalPanelAndSeparateDisplayActiveSpace() throws {
        let context = try makeIsolatedController(triggerMode: .click)
        defer { context.cleanup() }
        let controller = context.controller

        controller.expand(animated: false, activate: false)
        let originalPanel = controller.drawerPanel

        // Modal dialog active (e.g. Custom Window Size or Choose Storage Folder): Space change must not dismiss.
        controller.workspaceState.isPresentingModalPanel = true
        controller.activeSpaceChanged()
        #expect(controller.isExpanded)
        #expect(controller.drawerPanel === originalPanel)
        controller.workspaceState.isPresentingModalPanel = false

        // Separate display Space switch while drawer remains on its own active Space must not dismiss.
        controller.activeSpaceChanged(drawerStillOnActiveSpace: true)
        #expect(controller.isExpanded)
        #expect(controller.drawerPanel === originalPanel)

        // When drawer is no longer on the active Space, normal retirement occurs.
        controller.activeSpaceChanged(drawerStillOnActiveSpace: false)
        #expect(!controller.isExpanded)
    }

    @Test
    func placementCorrectionStopsAfterRetryCapUntilNextPlacement() async throws {
        let screen = try #require(NotchGeometry.targetScreen())
        let layout = NotchGeometry.layout(for: screen)
        let target = NotchGeometry.activationFrame(for: layout, in: screen.frame)
        let displacedOrigin = NSPoint(x: target.minX, y: screen.frame.minY)
        let panel = NotchPanel(previous: nil)
        defer { panel.orderOut(nil) }

        panel.placeAtNotch(target)
        // Trigger 3 allowed corrections.
        for _ in 0..<3 {
            panel.setFrameOrigin(displacedOrigin)
            for _ in 0..<20 where panel.frame != target {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(panel.frame == target)
        }

        // 4th displacement without a new placeAtNotch(_:) stops retrying to avoid unbounded loops.
        panel.setFrameOrigin(displacedOrigin)
        try await Task.sleep(for: .milliseconds(50))
        #expect(panel.frame.origin == displacedOrigin)

        // A fresh placeAtNotch(_:) resets the retry budget.
        panel.placeAtNotch(target)
        #expect(panel.frame == target)
    }

    @Test func pinnedDrawerDetachesAsDraggableFloatingWindowAndResistsAutoCollapse() async throws {
        let display = DisplayMetrics(
            displayID: 1001,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeIsolatedController(triggerMode: .hover, displays: [display])
        defer { env.cleanup() }
        let controller = env.controller

        controller.noteStore.updateText("Short note")
        controller.expand(animated: false, activate: true)
        let dockedFrame = controller.currentDrawerFrame

        controller.setPinned(true, animated: false)
        #expect(controller.isPinned)
        #expect(controller.isExpanded)
        #expect(controller.drawerPanel.isPinnedFloating)
        #expect(controller.drawerPanel.styleMask.contains(.resizable))
        #expect(controller.drawerPanel.minSize.width == NotchPanelController.floatingMinWidth)
        #expect(controller.drawerPanel.isMovable)
        #expect(controller.drawerPanel.isMovableByWindowBackground)
        #expect(controller.drawerPanel.level == .floating)
        #expect(abs(controller.currentDrawerFrame.width - NotchPanelController.floatingDefaultWidth) <= 1)
        let shortFloatingHeight = controller.currentDrawerFrame.height
        #expect(shortFloatingHeight < dockedFrame.height)

        // Adding lines to the note grows the floating panel height automatically to fit content.
        let longText = (1...12).map { "Line \($0) 内容自适应高度测试" }.joined(separator: "\n")
        controller.noteStore.updateText(longText)
        try await Task.sleep(for: .milliseconds(80))
        let grownFloatingHeight = controller.currentDrawerFrame.height
        #expect(grownFloatingHeight > shortFloatingHeight + 60)

        // Manual user resize updates size and locks manual height until reset.
        let manualFrame = NSRect(x: 180, y: 240, width: 480, height: 290)
        controller.drawerPanel.layoutIfNeeded()
        controller.drawerPanel.setFrame(manualFrame, display: true)
        controller.drawerPanel.layoutIfNeeded()
        controller.drawerPanel.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: controller.drawerPanel))
        controller.drawerPanel.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: controller.drawerPanel))
        try await Task.sleep(for: .milliseconds(80))
        controller.drawerPanel.layoutIfNeeded()
        #expect(abs(controller.currentDrawerFrame.origin.x - 180) <= 1)
        #expect(abs(controller.currentDrawerFrame.width - 480) <= 1)
        #expect(abs(controller.currentDrawerFrame.height - 290) <= 1)

        // Typing after manual height resize must not override the user's manual height.
        controller.noteStore.updateText("Tiny")
        try await Task.sleep(for: .milliseconds(80))
        #expect(abs(controller.currentDrawerFrame.height - 290) <= 1)

        // Resetting back to auto-fit shrinks to the comfortable minimum height for the tiny note.
        controller.resetFloatingHeightToAutoFit(animated: false)
        #expect(abs(controller.currentDrawerFrame.height - NotchPanelController.floatingMinHeight) <= 1)

        // Pointer leaving, Space change, and Escape must keep the pinned floating window open.
        controller.handleMouseLocation(NSPoint(x: -500, y: -500), pressedMouseButtons: 0)
        controller.activeSpaceChanged()
        #expect(controller.handleDrawerEscape())
        try await Task.sleep(for: .milliseconds(260))
        #expect(controller.isExpanded)
        #expect(controller.isPinned)

        // Unpinning restores notch-docked attributes and returns to the notch.
        controller.setPinned(false, animated: false)
        #expect(!controller.isPinned)
        #expect(!controller.drawerPanel.isPinnedFloating)
        #expect(!controller.drawerPanel.styleMask.contains(.resizable))
        #expect(!controller.drawerPanel.isMovable)
        #expect(controller.drawerPanel.level == .statusBar)
        #expect(abs(controller.currentDrawerFrame.midX - dockedFrame.midX) <= 1)
    }

    @Test func borderlessFloatingPanelEnforcesMinimumWidthOnlyGrowAndMaxBounds() {
        let minSize = NSSize(width: NotchPanelController.floatingMinWidth, height: NotchPanelController.floatingMinHeight)
        let maxSize = NSSize(width: NotchPanelController.floatingMaxWidth, height: NotchPanelController.floatingMaxManualHeight)

        #expect(NotchPanelController.floatingMinWidth == NotchPanelController.floatingDefaultWidth)
        #expect(NotchPanelController.floatingMinWidth == 420)

        // Attempting to shrink narrower than 420pt or shorter than 228pt clamps strictly at 420x228.
        let narrowed = NotchPanel.clampedFloatingSize(
            NSSize(width: 210, height: 90),
            minSize: minSize,
            maxSize: maxSize
        )
        #expect(narrowed == NSSize(width: 420, height: 228))

        // Growing wider & taller within bounds passes through smoothly.
        let widened = NotchPanel.clampedFloatingSize(
            NSSize(width: 520, height: 400),
            minSize: minSize,
            maxSize: maxSize
        )
        #expect(widened == NSSize(width: 520, height: 400))
    }

    @Test func pinnedFloatingPanelHardClampsSetFrameAndProtectsMinSizeAgainstResets() throws {
        let env = try makeIsolatedController(triggerMode: .hover)
        defer { env.cleanup() }
        let controller = env.controller

        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)

        // Even if AppKit/NSHostingView attempts to reset minSize/contentMinSize to .zero,
        // NotchPanel must preserve the 360pt minimum width while pinned.
        controller.drawerPanel.minSize = .zero
        controller.drawerPanel.contentMinSize = .zero
        #expect(controller.drawerPanel.minSize.width == NotchPanelController.floatingMinWidth)
        #expect(controller.drawerPanel.contentMinSize.width == NotchPanelController.floatingMinWidth)

        // Direct setFrame / setContentSize / windowWillResize attempts below minWidth must clamp strictly to 360x132.
        controller.drawerPanel.setFrame(NSRect(x: 200, y: 200, width: 80, height: 60), display: true)
        #expect(controller.drawerPanel.frame.width == NotchPanelController.floatingMinWidth)
        #expect(controller.drawerPanel.frame.height == NotchPanelController.floatingMinHeight)

        controller.drawerPanel.setContentSize(NSSize(width: 120, height: 70))
        #expect(controller.drawerPanel.frame.width == NotchPanelController.floatingMinWidth)
        #expect(controller.drawerPanel.frame.height == NotchPanelController.floatingMinHeight)

        let proposed = controller.drawerPanel.windowWillResize(
            controller.drawerPanel,
            to: NSSize(width: 64, height: 50)
        )
        #expect(proposed.width == NotchPanelController.floatingMinWidth)
        #expect(proposed.height == NotchPanelController.floatingMinHeight)
    }

    @Test func timerExpandsOnlyTheCompactNotchAndKeepsTheNoteUnchanged() throws {
        let env = try makeIsolatedController()
        defer { env.cleanup() }
        let c = env.controller
        c.showDocked()
        let original = c.currentHotFrame
        let text = c.noteStore.text
        c.focusTimer.start(title: "写作")
        #expect(c.currentHotFrame.width > original.width)
        #expect(c.currentHotFrame.midX == original.midX)
        c.focusTimer.stop()
        #expect(c.currentHotFrame == original)
        #expect(c.noteStore.text == text)
    }

    @Test func sevenNotesFitBothCompactLayoutsWithoutScrolling() {
        for space in [CGFloat(263), CGFloat(270)] {
            let height = NotebookContentLayoutMetrics.noteListLayout(space: space, count: 7, grouped: true).row
            #expect(height >= 28)
            #expect(height * 7 + 21 <= space - 41)
        }
        #expect(NotebookContentLayoutMetrics.noteListLayout(space: 270, count: 6, grouped: true).row == 34)
        #expect(NotebookContentLayoutMetrics.noteListLayout(space: 270, count: 100, grouped: true).row >= 28)
    }

    @Test func switcherHandlesPinnedOrderKeyboardAndDismissal() throws {
        let env = try makeIsolatedController()
        defer { env.cleanup() }
        let c = env.controller
        let store = c.noteStore
        let original = store.activeTabID
        for i in 1...5 { _ = store.addTab(text: "笔记 \(i)", select: false) }
        let pinned = try #require(store.tabs.last?.id)
        store.togglePinned(pinned)
        c.expand(animated: false)
        c.drawerState.showNotes(store)
        #expect(c.drawerState.highlightedNoteID == original)
        #expect(c.handleNoteKey(code: 126, characters: "", modifiers: []))
        #expect(c.drawerState.highlightedNoteID == pinned && store.activeTabID == original)
        #expect(c.handleDrawerEscape())
        #expect(c.drawerState.highlightedNoteID == nil && c.isExpanded)
        c.drawerState.showNotes(store)
        #expect(c.handleNoteKey(code: 125, characters: "", modifiers: []))
        #expect(c.handleNoteKey(code: 36, characters: "", modifiers: []))
        #expect(store.activeTabID == store.tabs[2].id && c.drawerState.highlightedNoteID == nil)
        #expect(c.handleNoteKey(code: 18, characters: "1", modifiers: .command))
        #expect(store.activeTabID == pinned)
        #expect(!c.handleNoteKey(code: 18, characters: "1", modifiers: [.command, .option]))
        #expect(!c.handleNoteKey(code: 25, characters: "9", modifiers: .command))
        #expect(store.activeTabID == pinned && store.tabs.count == 6)
        c.drawerState.showNotes(store)
        c.collapse(animated: false)
        #expect(c.drawerState.highlightedNoteID == nil)
    }

    @Test func floatingEditorOffersFocusActionOnTask() async throws {
        let env = try makeIsolatedController()
        defer { env.cleanup() }
        let c = env.controller
        c.noteStore.updateText("- [ ] 写文章")
        c.expand(animated: false)
        c.setPinned(true, animated: false)
        c.handleMouseLocation(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY), pressedMouseButtons: 0)
        c.drawerPanel.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(90))
        let root = try #require(c.drawerPanel.contentView)
        let editor = try #require(findEditor(root))
        #expect(editor.isEditable)
        let glyph = try #require(env.editorInteractionState.viewportRect(forCharacterRange: NSRange(location: 6, length: 1)))
        let task = env.editorInteractionState.hoveredTask(at: NSPoint(x: glyph.midX, y: glyph.midY))
        #expect(task?.title == "写文章")
        #expect(env.editorInteractionState.hoveredTask(at: NSPoint(x: glyph.midX, y: glyph.maxY + 60)) == nil)
        c.focusTimer.start(title: try #require(task?.title), noteID: c.noteStore.activeTabID)
        #expect(c.focusTimer.title == "写文章" && c.focusTimer.active)
        #expect(c.focusTimer.noteID == c.noteStore.activeTabID)
        c.focusTimer.stop()
        #expect(editor.string == "- [ ] 写文章")
    }

    @Test func sixNoteSwitcherPreservesFloatingEditorPosition() async throws {
        let env = try makeIsolatedController()
        defer { env.cleanup() }
        let c = env.controller
        let store = c.noteStore
        store.updateText("# 写作提纲")
        for i in 1...5 { _ = store.addTab(text: "笔记 \(i)", select: false) }
        store.togglePinned(try #require(store.tabs.last?.id))
        c.expand(animated: false)
        c.setPinned(true, animated: false)
        try await Task.sleep(for: .milliseconds(120))
        let view = try #require(c.drawerPanel.contentView)
        func position() throws -> NSPoint {
            view.layoutSubtreeIfNeeded()
            let editor = try #require(findEditor(view))
            let glyph = try #require(editor.viewportRect(forCharacterRange: NSRange(location: 2, length: 1)))
            return c.drawerPanel.convertPoint(toScreen: editor.convert(glyph.origin, to: nil))
        }
        let start = try position()
        c.handleMouseLocation(NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.midY), pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(280))
        let hover = try position()
        #expect(start == hover)
        c.drawerState.showNotes(store)
        c.handleMouseLocation(.zero, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(300))
        let listed = try position()
        #expect(listed == start)
    }

    @Test func dragDownFromNotchDetachesFollowsPointerAndSurvivesSpaceChange() throws {
        let env = try makeIsolatedController(triggerMode: .hover)
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        #expect(c.isExpanded && !c.isPinned)
        let docked = c.currentDrawerFrame

        let start = NSPoint(x: docked.midX, y: docked.maxY - 24)
        c.beginWindowDrag(at: start)

        // Small pull below threshold stays docked at notch.
        c.updateWindowDrag(to: NSPoint(x: start.x, y: start.y - 5))
        #expect(!c.isPinned)

        // Pull past threshold detaches into floating window.
        let detachedPointer = NSPoint(x: start.x + 12, y: start.y - 24)
        c.updateWindowDrag(to: detachedPointer)
        #expect(c.isPinned)
        #expect(c.drawerPanel.isDraggingFloatingWindow)
        let frameAtDetach = c.currentDrawerFrame

        // Continuing drag moves the window 1:1 with pointer.
        let movedPointer = NSPoint(x: detachedPointer.x + 110, y: detachedPointer.y - 140)
        c.updateWindowDrag(to: movedPointer)
        #expect(abs((c.currentDrawerFrame.origin.x - frameAtDetach.origin.x) - 110) <= 1)
        #expect(abs((c.currentDrawerFrame.origin.y - frameAtDetach.origin.y) - (-140)) <= 1)

        // Release settles floating window and clears drag flag.
        c.endWindowDrag(at: movedPointer, animated: false)
        #expect(c.isPinned && c.isExpanded)
        #expect(!c.drawerPanel.isDraggingFloatingWindow)
        #expect(c.drawerPanel.collectionBehavior.contains(.canJoinAllSpaces))

        // Switching Spaces preserves the dragged-out floating window.
        c.activeSpaceChanged()
        #expect(c.isPinned && c.isExpanded)
    }

    @Test func dragFloatingWindowToEitherDisplayNotchShowsHintAndCollapsesOnRelease() throws {
        let display1 = DisplayMetrics(
            displayID: 101,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let display2 = DisplayMetrics(
            displayID: 202,
            frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let env = try makeIsolatedController(triggerMode: .hover, displays: [display1, display2])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        #expect(c.isPinned)

        // Start dragging floating window near Display 2's notch.
        let grabStart = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 12)
        c.beginWindowDrag(at: grabStart)
        let nearDisplay2Notch = NSPoint(x: display2.frame.midX, y: display2.frame.maxY - 22)
        c.updateWindowDrag(to: nearDisplay2Notch)

        #expect(c.drawerState.isNotchSnapTargeted)
        #expect(c.notchSnapTargetDisplayID == 202)
        #expect(c.currentHotDisplayID == 202)
        let display2Layout = NotchGeometry.layout(
            screenFrame: display2.frame,
            visibleFrame: display2.visibleFrame,
            measuredNotchSize: display2.measuredNotchSize
        )
        let expectedHint = NotchGeometry.snapHintFrame(for: display2Layout, in: display2.frame)
        #expect(c.currentHotFrame == expectedHint)

        // Move away from notch -> hint clears.
        let away = NSPoint(x: display2.frame.midX, y: display2.frame.midY)
        c.updateWindowDrag(to: away)
        #expect(!c.drawerState.isNotchSnapTargeted)
        #expect(c.notchSnapTargetDisplayID == nil)

        // Drag back near Display 2 notch and release -> collapses into Display 2's notch.
        c.updateWindowDrag(to: nearDisplay2Notch)
        #expect(c.drawerState.isNotchSnapTargeted)
        c.endWindowDrag(at: nearDisplay2Notch, animated: false)

        #expect(!c.isPinned)
        #expect(!c.isExpanded)
        #expect(!c.drawerState.isNotchSnapTargeted)
        #expect(c.notchSnapTargetDisplayID == nil)
        #expect(c.currentHotDisplayID == 202)
        #expect(c.currentHotFrame == NotchGeometry.activationFrame(for: display2Layout, in: display2.frame))
    }

    @Test func clickNotchStripWithoutDragStillTogglesInClickMode() throws {
        let display = DisplayMetrics(
            displayID: 1002,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeIsolatedController(triggerMode: .click, displays: [display])
        defer { env.cleanup() }
        let c = env.controller
        let notchPoint = NSPoint(x: display.frame.midX, y: display.frame.maxY - 10)
        let t = ProcessInfo.processInfo.systemUptime

        #expect(c.handleTriggerClick(at: notchPoint, timestamp: t))
        #expect(c.isExpanded)

        // Press and release on notch strip without pulling down -> toggles closed.
        c.beginWindowDrag(at: notchPoint, pendingNotchToggle: (point: notchPoint, timestamp: t + 0.5))
        c.endWindowDrag(at: notchPoint, animated: false)
        #expect(!c.isExpanded)
    }

    @Test func dualDisplayInteriorRightEdgePassesThroughWhileOuterRightEdgeDocksToHandle() throws {
        let externalLeft = DisplayMetrics(
            displayID: 301,
            frame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            visibleFrame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let builtInRight = DisplayMetrics(
            displayID: 302,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeIsolatedController(triggerMode: .hover, displays: [externalLeft, builtInRight])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)

        // Drag floating window across the left display's right edge (interior seam x = 0).
        let grab = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: grab)
        let atInteriorSeam = NSPoint(x: -5, y: 500)
        c.updateWindowDrag(to: atInteriorSeam)
        #expect(c.rightEdgeDockTargetDisplayID == nil)
        #expect(!c.drawerState.isRightEdgeDockTargeted)

        // Releasing at the interior seam keeps it as a normal floating window.
        c.endWindowDrag(at: atInteriorSeam, animated: false)
        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned && c.isExpanded)

        // Now drag to the outer right edge of builtInRight (x = 1512).
        let grab2 = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: grab2)
        let atOuterRight = NSPoint(x: 1506, y: 520)
        c.updateWindowDrag(to: atOuterRight)
        #expect(c.rightEdgeDockTargetDisplayID == 302)
        #expect(c.drawerState.isRightEdgeDockTargeted)

        // Release -> collapses into right-edge handle on display 302.
        c.endWindowDrag(at: atOuterRight, animated: false)
        #expect(c.isRightEdgeDocked)
        #expect(!c.isRightEdgeRevealed)
        #expect(c.isEdgeHandleVisible)
        #expect(c.dockedEdgeDisplayID == 302)
        #expect(!c.drawerState.isRightEdgeDockTargeted)
        #expect(c.currentEdgeHandleFrame.maxX == builtInRight.frame.maxX)
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleIdleSize)
    }

    @Test func rightEdgeHandleAutoRevealsAutoHidesAndDragLeftUndocksToFloating() async throws {
        let display = DisplayMetrics(
            displayID: 401,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        var simulatedPointer = NSPoint(x: 700, y: 500)
        let env = try makeIsolatedController(
            triggerMode: .hover,
            pointerLocationProvider: { simulatedPointer },
            displays: [display]
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: 401, verticalCenterRatio: 0.5, animated: false)
        #expect(c.isRightEdgeDocked && !c.isRightEdgeRevealed && c.isEdgeHandleVisible)

        // Hover near right-edge handle -> automatically slides out after 140ms anti-accidental dwell.
        let handleCenter = NSPoint(x: c.currentEdgeHandleFrame.midX, y: c.currentEdgeHandleFrame.midY)
        simulatedPointer = handleCenter
        c.handleMouseLocation(handleCenter, pressedMouseButtons: 0)
        #expect(!c.isRightEdgeRevealed)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.isRightEdgeRevealed)
        #expect(c.isExpanded)
        #expect(!c.isEdgeHandleVisible)
        #expect(abs(c.currentDrawerFrame.maxX - display.frame.maxX) <= 1)

        // Move pointer far away -> automatically slides back after 350ms grace delay.
        simulatedPointer = NSPoint(x: 400, y: 500)
        c.handleMouseLocation(simulatedPointer, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(420))
        #expect(c.isRightEdgeDocked)
        #expect(!c.isRightEdgeRevealed)
        #expect(!c.isExpanded)
        #expect(c.isEdgeHandleVisible)

        // Hover again to slide out after 140ms dwell.
        simulatedPointer = handleCenter
        c.handleMouseLocation(handleCenter, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.isRightEdgeRevealed)

        // Drag vertically along the right edge -> repositions vertical ratio without undocking.
        let ratioBefore = c.dockedEdgeVerticalCenterRatio
        let dragStart = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 10)
        c.beginWindowDrag(at: dragStart)
        c.updateWindowDrag(to: NSPoint(x: dragStart.x - 6, y: dragStart.y - 90))
        #expect(c.isRightEdgeDocked)
        #expect(c.dockedEdgeVerticalCenterRatio < ratioBefore)

        // Pull further leftward away from right edge -> undocks into a free floating window.
        let pulledOut = NSPoint(x: dragStart.x - 80, y: dragStart.y - 90)
        c.updateWindowDrag(to: pulledOut)
        #expect(!c.isRightEdgeDocked)
        #expect(c.isPinned && c.isExpanded)
        #expect(c.drawerPanel.collectionBehavior.contains(.fullScreenAuxiliary))
        c.endWindowDrag(at: pulledOut, animated: false)
        #expect(!c.isRightEdgeDocked && c.isPinned && c.isExpanded)
    }

    @Test func rightEdgeHandleShowsPomodoroCountdownSurvivesSpacesAndHidesInFullScreen() async throws {
        let display = DisplayMetrics(
            displayID: 501,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        var simulatedFullScreen = false
        var simulatedPointer = NSPoint(x: 700, y: 500)
        let env = try makeIsolatedController(
            triggerMode: .hover,
            pointerLocationProvider: { simulatedPointer },
            displays: [display],
            fullScreenChecker: { _ in simulatedFullScreen }
        )
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: 501, verticalCenterRatio: 0.5, animated: false)

        // Edge handle joins all Desktop Spaces but omits fullScreenAuxiliary for native full-screen Spaces.
        #expect(c.edgeHandlePanelForTesting.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(!c.edgeHandlePanelForTesting.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleIdleSize)

        // Pomodoro running expands edge handle to countdown pill; stopping returns to clean hairline.
        c.focusTimer.start(title: "写方案")
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleTimingSize)
        c.focusTimer.stop()
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleIdleSize)

        // Switching normal Desktop Spaces keeps the docked edge handle intact.
        c.activeSpaceChanged()
        #expect(c.isRightEdgeDocked && c.isEdgeHandleVisible)

        // Entering full-screen app automatically hides the handle and suppresses hover reveal.
        simulatedFullScreen = true
        c.refreshFullScreenStateForEdgeDock()
        #expect(c.isEdgeHandleHiddenForFullScreen)
        #expect(!c.isEdgeHandleVisible)
        let handlePoint = NSPoint(x: c.currentEdgeHandleFrame.midX, y: c.currentEdgeHandleFrame.midY)
        simulatedPointer = handlePoint
        c.handleMouseLocation(handlePoint, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(!c.isRightEdgeRevealed)

        // Exiting full-screen automatically restores the handle and hover reveal.
        simulatedFullScreen = false
        c.refreshFullScreenStateForEdgeDock()
        #expect(!c.isEdgeHandleHiddenForFullScreen)
        #expect(c.isEdgeHandleVisible)
        c.handleMouseLocation(handlePoint, pressedMouseButtons: 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(c.isRightEdgeRevealed)

        // ⇧⌘P (togglePinned) cleanly undocks back to the notch.
        c.togglePinned(animated: false)
        #expect(!c.isRightEdgeDocked)
        #expect(!c.isPinned)
        #expect(c.isExpanded)
    }

    @Test func floatingWidth420StaysInBoundsAcrossEdgeDockCrossDisplaySnapAndNearEdgeDetach() throws {
        let leftDisplay = DisplayMetrics(
            displayID: 601,
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800),
            visibleFrame: NSRect(x: 0, y: 40, width: 1280, height: 730),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let rightDisplay = DisplayMetrics(
            displayID: 602,
            frame: NSRect(x: 1280, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 1280, y: 0, width: 1440, height: 875),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let env = try makeIsolatedController(triggerMode: .hover, displays: [leftDisplay, rightDisplay])
        defer { env.cleanup() }
        let c = env.controller

        // 1. Detach via setPinned: width is 420 and clamped inside visible bounds.
        c.expand(animated: false, activate: true)
        c.setPinned(true, animated: false)
        #expect(abs(c.currentDrawerFrame.width - 420) <= 1)

        // 2. Right-edge dock -> collapse -> reveal keeps width 420 without horizontal overflow.
        c.dockFloatingWindowToRightEdge(displayID: 602, verticalCenterRatio: 0.5, animated: false)
        #expect(c.isRightEdgeDocked && !c.isRightEdgeRevealed)
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(c.isRightEdgeRevealed)
        #expect(abs(c.currentDrawerFrame.width - 420) <= 1)
        #expect(abs(c.currentDrawerFrame.maxX - rightDisplay.frame.maxX) <= 1)
        #expect(c.currentDrawerFrame.minX >= rightDisplay.frame.minX)
        c.hideEdgeDockedPanel(animated: false)
        #expect(!c.isRightEdgeRevealed)
        c.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(abs(c.currentDrawerFrame.width - 420) <= 1)
        #expect(abs(c.currentDrawerFrame.maxX - rightDisplay.frame.maxX) <= 1)

        // 3. Undock from right edge and drag across displays to near left edge of leftDisplay; settling keeps window reachable.
        let edgeGrab = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 12)
        c.beginWindowDrag(at: edgeGrab)
        let pulledLeft = NSPoint(x: edgeGrab.x - 100, y: edgeGrab.y)
        c.updateWindowDrag(to: pulledLeft)
        #expect(!c.isRightEdgeDocked && c.isPinned)
        // Move far left across display boundary near left edge of leftDisplay.
        let nearLeftEdge = NSPoint(x: 10, y: 420)
        c.updateWindowDrag(to: nearLeftEdge)
        c.endWindowDrag(at: nearLeftEdge, animated: false)
        #expect(c.isPinned && c.isExpanded)
        #expect(abs(c.currentDrawerFrame.width - 420) <= 1)
        #expect(c.currentDrawerFrame.maxX >= leftDisplay.visibleFrame.minX + 80 - 1)
        #expect(c.currentDrawerFrame.maxY <= leftDisplay.visibleFrame.maxY - 4 + 1)
        #expect(c.currentDrawerFrame.maxY >= leftDisplay.visibleFrame.minY + 44 - 1)

        // 4. Drag 420pt floating window back to rightDisplay notch -> snaps cleanly back to notch.
        let snapGrab = NSPoint(x: c.currentDrawerFrame.midX, y: c.currentDrawerFrame.maxY - 12)
        c.beginWindowDrag(at: snapGrab)
        let nearRightNotch = NSPoint(x: rightDisplay.frame.midX, y: rightDisplay.frame.maxY - 20)
        c.updateWindowDrag(to: nearRightNotch)
        #expect(c.notchSnapTargetDisplayID == 602)
        c.endWindowDrag(at: nearRightNotch, animated: false)
        #expect(!c.isPinned && !c.isExpanded)

        // 5. Detach from notch while pulling close to screen right edge -> settles within bounds.
        c.expand(animated: false, activate: true)
        let docked = c.currentDrawerFrame
        let detachStart = NSPoint(x: docked.maxX - 8, y: docked.maxY - 20)
        c.beginWindowDrag(at: detachStart)
        let nearRightBorder = NSPoint(x: leftDisplay.frame.maxX - 8, y: detachStart.y - 30)
        c.updateWindowDrag(to: nearRightBorder)
        #expect(c.isPinned)
        #expect(abs(c.currentDrawerFrame.width - 420) <= 1)
        c.endWindowDrag(at: nearRightBorder, animated: false)
        #expect(c.isPinned && c.isExpanded)
        #expect(c.currentDrawerFrame.minX <= leftDisplay.visibleFrame.maxX - 80 + 1)
    }

    private func findEditor(_ view: NSView) -> NativeTextView? {
        if let editor = view as? NativeTextView { return editor }
        for child in view.subviews {
            if let editor = findEditor(child) { return editor }
        }
        return nil
    }

    private func makePanel() -> NotchPanel {
        NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
    }

    private func makeIsolatedController(
        triggerMode: TriggerMode = .hover,
        pointerLocationProvider: (() -> NSPoint)? = nil,
        pressedMouseButtonsProvider: @escaping () -> Int = { 0 },
        displays: [DisplayMetrics]? = nil,
        fullScreenChecker: ((CGDirectDisplayID) -> Bool)? = nil
    ) throws -> (
        controller: NotchPanelController,
        slashSession: SlashCommandSession,
        editorInteractionState: EditorInteractionState,
        cleanup: @MainActor () -> Void
    ) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchPanelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let suiteName = "NotchNotesTests.Panel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NoteStore(
            defaults: defaults,
            archiveURL: tempDir.appendingPathComponent("notes.json")
        )
        let settingsStore = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: StubPanelSystemSleepGuard(),
            sleepDisabledState: { false },
            launchAtLoginController: StubPanelLaunchAtLoginController()
        )
        settingsStore.triggerMode = triggerMode
        let fileShelfStore = FileShelfStore(defaults: defaults)
        let editorInteractionState = EditorInteractionState()
        let slashSession = SlashCommandSession()
        let resolvedPointerLocationProvider: () -> NSPoint = pointerLocationProvider ?? {
            if let frame = displays?.first?.frame ?? NotchGeometry.targetScreen()?.frame {
                return NSPoint(x: frame.midX, y: frame.midY)
            }
            return .zero
        }
        let controller = NotchPanelController(
            store: store,
            settingsStore: settingsStore,
            fileShelfStore: fileShelfStore,
            editorInteractionState: editorInteractionState,
            slashSession: slashSession,
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: resolvedPointerLocationProvider,
            pressedMouseButtonsProvider: pressedMouseButtonsProvider,
            displaysProvider: displays.map { fixed in { fixed } } ?? { NSScreen.screens.compactMap(\.displayMetrics) },
            fullScreenChecker: fullScreenChecker
        )
        controller.goalStore.markOpenedTodayForTesting()

        let cleanup: @MainActor () -> Void = {
            controller.flush()
            defaults.removeTestSuiteAndPlist(named: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        return (controller, slashSession, editorInteractionState, cleanup)
    }
}
