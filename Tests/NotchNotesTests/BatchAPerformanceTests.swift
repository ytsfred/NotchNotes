import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct BatchAPerformanceTests {
    private final class StubLaunchAtLogin: LaunchAtLoginControlling {
        var canConfigure = false
        var status: LaunchAtLoginStatus = .notRegistered
        func register() throws {}
        func unregister() throws {}
        func openApprovalSettings() {}
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Module 1: SwiftUI Over-Invalidation, Cursor Persistence & Offscreen GoalPage Detach

    @Test func slashCommandSessionDoesNotEmitRedundantChangesOnPlainTyping() {
        let session = SlashCommandSession()
        var changeCount = 0
        let cancellable = session.objectWillChange.sink { _ in changeCount += 1 }
        defer { cancellable.cancel() }

        for i in 1...10 {
            let text = String(repeating: "a", count: i)
            session.update(text: text, selectedRange: NSRange(location: i, length: 0), hasMarkedText: false)
        }
        session.reset()
        #expect(changeCount == 0, "Plain typing without '/' and resetting an already-idle session must not emit objectWillChange (got \(changeCount))")

        // Opening '/' menu emits once, then repeating identical update emits 0 extra times.
        session.update(text: "/h", selectedRange: NSRange(location: 2, length: 0), hasMarkedText: false)
        #expect(session.isPresented)
        let afterOpenCount = changeCount
        #expect(afterOpenCount > 0)

        session.update(text: "/h", selectedRange: NSRange(location: 2, length: 0), hasMarkedText: false)
        #expect(changeCount == afterOpenCount, "Identical slash update must not emit redundant objectWillChange")
    }

    @Test func noteStoreUpdateSelectionDoesNotPublishTabsAndPersistsOnFlush() throws {
        let dir = try makeTempDir("BatchANoteStoreSelection")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchASelection.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let archiveURL = dir.appendingPathComponent("notes.json")
        let store = NoteStore(defaults: defaults, archiveURL: archiveURL)
        store.updateText("# Heading\nSome body text for cursor movement")
        store.flush(waitForDisk: true)

        let tabID = store.activeTabID
        var objectChangeCount = 0
        var tabsPublishCount = 0
        let c1 = store.objectWillChange.sink { _ in objectChangeCount += 1 }
        let c2 = store.$tabs.dropFirst().sink { _ in tabsPublishCount += 1 }
        defer {
            c1.cancel()
            c2.cancel()
        }

        store.updateSelection(for: tabID, range: NSRange(location: 5, length: 0))
        store.updateSelection(for: tabID, range: NSRange(location: 12, length: 4))

        #expect(objectChangeCount == 0, "Moving cursor must not trigger NoteStore.objectWillChange (got \(objectChangeCount))")
        #expect(tabsPublishCount == 0, "Moving cursor must not mutate @Published tabs (got \(tabsPublishCount))")
        #expect(store.selectionRange(for: tabID) == NSRange(location: 12, length: 4))

        // Selection is still durably persisted on flush (collapse/quit/switch).
        store.flush(waitForDisk: true)
        let restored = NoteStore(defaults: defaults, archiveURL: archiveURL)
        #expect(restored.selectionRange(for: tabID) == NSRange(location: 12, length: 4))
    }

    @Test func editorInteractionStateDragSelectionDoesNotPublishObjectWillChange() {
        let state = EditorInteractionState()
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 320, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        textView.string = "Hello drag selection"
        window.contentView = textView
        state.bind(containerView: textView, textView: textView)

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { _ in changeCount += 1 }
        defer { cancellable.cancel() }

        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ) {
            state.handleMouseEvent(down, searchingIn: textView)
        }
        state.noteGlobalMouseDragged()
        #expect(state.isDraggingSelection == true)
        state.noteGlobalMouseUp()
        #expect(state.isDraggingSelection == false)
        #expect(changeCount == 0, "isDraggingSelection has no SwiftUI consumers and must not emit objectWillChange (got \(changeCount))")
    }

    @Test func notePageSnapshotCacheDetachesGoalOffscreenViewAfterCapture() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchAGoalOffscreen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchAGoalOffscreen.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.appendTodo(text: "测试待办项")
        goalStore.flush()
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let drawerState = DrawerState()
        let editorState = EditorInteractionState()
        let cache = NotePageSnapshotCache()

        let image = cache.snapshot(
            for: .goal,
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            imageStore: imageStore,
            drawerState: drawerState,
            editorInteractionState: editorState,
            size: CGSize(width: 480, height: 340),
            scale: 2
        )
        #expect(image != nil)

        // After snapshot capture completes, the offscreen GoalPageView must be detached so
        // editing live todos does not trigger double SwiftUI + TextKit layout offscreen.
        let host = Mirror(reflecting: cache).children.first(where: { $0.label == "goalOffscreenHost" })?.value as? NSView
        let liveHost = try #require(host)
        liveHost.layoutSubtreeIfNeeded()
        #expect(
            NotePageSnapshotCache.firstScrollView(in: liveHost) == nil,
            "Offscreen goalOffscreenHost kept GoalPageView mounted after snapshot capture"
        )
    }

    @Test func fileShelfRefreshAvailabilityDoesNotEmitRedundantPublishWhenAlreadyAvailable() async throws {
        let dir = try makeTempDir("BatchAShelfAvail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchAShelfAvail.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fileURL = dir.appendingPathComponent("sample.txt")
        try "hello".write(to: fileURL, atomically: true, encoding: .utf8)

        let shelf = FileShelfStore(defaults: defaults)
        _ = shelf.add([fileURL])
        let item = try #require(shelf.items.first)

        var changeCount = 0
        let cancellable = shelf.objectWillChange.sink { _ in changeCount += 1 }
        defer { cancellable.cancel() }

        await shelf.refreshAvailability(item)
        await shelf.refreshAvailability(item)
        #expect(shelf.isAvailable(item) == true)
        #expect(changeCount == 0, "Refreshing an already-available shelf item must not emit objectWillChange (got \(changeCount))")
    }

    @Test func globalMouseUpWhenIdleDoesNotEmitWorkspaceOrEditorChanges() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchAIdleGlobalUp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchAIdleGlobalUp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = DisplayMetrics(
            displayID: 9101,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: 756, y: 491) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }
        controller.showDocked()

        var workspaceChanges = 0
        var editorChanges = 0
        let c1 = controller.workspaceState.objectWillChange.sink { _ in workspaceChanges += 1 }
        defer { c1.cancel() }
        if let editor = Mirror(reflecting: controller).children.first(where: { $0.label == "editorInteractionState" })?.value as? EditorInteractionState {
            let c2 = editor.objectWillChange.sink { _ in editorChanges += 1 }
            defer { c2.cancel() }
            controller.handleGlobalMouseUpForTesting(at: NSPoint(x: 756, y: 491), timestamp: ProcessInfo.processInfo.systemUptime)
            #expect(workspaceChanges == 0, "Idle global mouseUp must not emit workspaceState.objectWillChange (got \(workspaceChanges))")
            #expect(editorChanges == 0, "Idle global mouseUp must not emit editorInteractionState.objectWillChange (got \(editorChanges))")
        }
    }

    // MARK: - Module 2: TextKit 2 Full Layout Storm & Background Wakeup Reduction

    @Test func clampedScrollViewAvoidsFullDocumentLayoutDuringRepeatedScrollWheelEvents() throws {
        _ = NSApplication.shared
        let text = (1...80).map { "- [ ] Line \($0) with enough text to wrap and scroll cleanly" }.joined(separator: "\n")
        let host = NSHostingView(
            rootView: NativeTextViewWrapper(
                text: .constant(text),
                configuration: MarkdownEditorConfiguration(
                    overscroll: OverscrollPolicy(percent: 0, maxPoints: 0, minPoints: 0),
                    scrollers: .vertical,
                    textInsets: TextInsets(horizontal: 12, vertical: 12)
                )
            )
        )
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 240)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        func findScroll(_ view: NSView) -> ClampedScrollView? {
            if let s = view as? ClampedScrollView { return s }
            return view.subviews.lazy.compactMap(findScroll).first
        }
        let scroll = try #require(findScroll(host))
        // Prime first scroll to let initial layout settle if needed.
        let primeWheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try #require(NSEvent(cgEvent: primeWheel)))
        let baselineCount = scroll.fullDocumentLayoutCount

        // 20 consecutive scroll wheel ticks on unchanged text & width must NOT run full-document layout again.
        for _ in 0..<20 {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
        }
        #expect(scroll.contentView.bounds.origin.y > 200)
        #expect(
            scroll.fullDocumentLayoutCount == baselineCount,
            "Consecutive scrollWheel events ran \(scroll.fullDocumentLayoutCount - baselineCount) redundant full-document layouts"
        )
    }

    @Test func codeBlockSelectionSkipsWorkWhenNoCallbackInstalled() async throws {
        _ = NSApplication.shared
        let text = "```swift\nlet x = 1\n```\n"
        let wrapper = NativeTextViewWrapper(text: .constant(text))
        let host = NSHostingView(rootView: wrapper)
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()

        func findTV(_ view: NSView) -> NativeTextView? {
            if let tv = view as? NativeTextView { return tv }
            return view.subviews.lazy.compactMap(findTV).first
        }
        let tv = try #require(findTV(host))
        let coord = try #require(tv.delegate as? NativeTextViewCoordinator)
        #expect(coord.onCodeBlockSelectionChange == nil)

        coord.didEnsureLayoutForCurrentDocument = false
        coord.updateCodeBlockSelection(textView: tv, tokens: MarkdownTokenizer.parseTokens(in: text))
        #expect(
            coord.didEnsureLayoutForCurrentDocument == false,
            "updateCodeBlockSelection must short-circuit when onCodeBlockSelectionChange is nil"
        )
    }

    @Test func externalMidScreenDragDoesNotStartPollingOrReadDragPasteboardUntilNearTop() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchAExternalDrag")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchAExternalDrag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let builtIn = DisplayMetrics(
            displayID: 9201,
            frame: NSRect(x: -24000, y: -24000, width: 1512, height: 982),
            visibleFrame: NSRect(x: -24000, y: -23960, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        var pointer = NSPoint(x: builtIn.frame.midX, y: builtIn.frame.midY)
        var buttons = 0
        var uptime: TimeInterval = ProcessInfo.processInfo.systemUptime + 100_000
        var pasteboardLookups = 0

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        settings.triggerMode = .hover

        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { pointer },
            pressedMouseButtonsProvider: { buttons },
            uptimeProvider: { uptime },
            dragPasteboardProvider: {
                pasteboardLookups += 1
                return pb
            },
            displaysProvider: { [builtIn] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }
        controller.showDocked()

        // Pressing and dragging in the middle of an external app must NOT start 60Hz polling
        // or query the drag pasteboard during mid-screen motion.
        buttons = 1
        controller.handleGlobalMouseDownForTesting(at: pointer, timestamp: uptime)
        #expect(!controller.isMousePollingTimerActive, "External mid-screen mouseDown must not start 60Hz polling timer")
        let lookupsAfterDown = pasteboardLookups

        for step in 1...10 {
            uptime += 0.016
            pointer = NSPoint(x: builtIn.frame.midX + CGFloat(step * 15), y: builtIn.frame.midY)
            controller.handleGlobalMouseDragged(at: pointer)
        }
        #expect(!controller.isMousePollingTimerActive, "External mid-screen dragging must not start 60Hz polling timer")
        #expect(pasteboardLookups == lookupsAfterDown, "Mid-screen external drag must not read NSPasteboard(name: .drag)")

        // Dragging a file up into the notch drop target still reveals the drawer cleanly!
        let tempFile = dir.appendingPathComponent("dragged.txt")
        try "drag".write(to: tempFile, atomically: true, encoding: .utf8)
        pb.clearContents()
        pb.writeObjects([tempFile as NSURL])
        let layout = NotchGeometry.layout(
            screenFrame: builtIn.frame,
            visibleFrame: builtIn.visibleFrame,
            measuredNotchSize: builtIn.measuredNotchSize,
            sizePreference: settings.drawerSizePreference
        )
        let dropFrame = NotchGeometry.fileDropFrame(for: layout, in: builtIn.frame)
        pointer = NSPoint(x: dropFrame.midX, y: dropFrame.midY)
        uptime += 0.016
        controller.handleGlobalMouseDragged(at: pointer)
        #expect(controller.isExpanded, "Dragging a file into the top drop zone must still expand the drawer")
        #expect(controller.workspaceState.isShelfDropTargeted)
        #expect(controller.isMousePollingTimerActive, "Once revealed for file drag, safety polling must activate for lost mouseUp")

        buttons = 0
        uptime += 0.05
        controller.handleGlobalMouseUpForTesting(at: pointer, timestamp: uptime)
        #expect(!controller.isMousePollingTimerActive)
    }

    @Test func clickModeFixedDisplayDisablesGlobalMouseMovedMonitorsWhenCollapsed() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchAClickFixed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchAClickFixed.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let builtIn = DisplayMetrics(
            displayID: 9301,
            frame: NSRect(x: -24000, y: -24000, width: 1512, height: 982),
            visibleFrame: NSRect(x: -24000, y: -23960, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        settings.triggerMode = .click
        settings.displaySelection = .fixed(builtIn.displayID)

        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { NSPoint(x: builtIn.frame.midX, y: builtIn.frame.midY) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [builtIn] },
            fullScreenChecker: { _ in false }
        )
        defer { controller.flush() }
        controller.showDocked()

        #expect(!controller.isNotchGlobalMouseMovedMonitorActive, "Click mode on fixed display must not install global mouseMoved monitor")
        #expect(!controller.isNotchLocalMouseMovedMonitorActive, "Click mode on fixed display must not install local mouseMoved monitor")
    }

    @Test func systemSleepPausesTimersAndWakeRestoresThem() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchASleep")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchASleep.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let builtIn = DisplayMetrics(
            displayID: 9401,
            frame: NSRect(x: -24000, y: -24000, width: 1512, height: 982),
            visibleFrame: NSRect(x: -24000, y: -23960, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: true
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: true,
            pointerLocationProvider: { NSPoint(x: builtIn.frame.midX, y: builtIn.frame.midY) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [builtIn] },
            fullScreenChecker: { _ in true }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: false)
        controller.setPinned(true, animated: false)
        controller.dockFloatingWindowToRightEdge(displayID: builtIn.displayID, animated: false)
        #expect(controller.isEdgeHandleHiddenForFullScreen)
        #expect(controller.isFullScreenRecoveryTimerActive)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!controller.isFullScreenRecoveryTimerActive, "willSleep must pause fullScreenRecoveryTimer")

        controller.systemDidWake(Notification(name: NSWorkspace.didWakeNotification))
        #expect(controller.isFullScreenRecoveryTimerActive, "didWake must restore fullScreenRecoveryTimer when still in full screen")
    }

    // MARK: - Module 3: No-Notch Outer Dots Bug, Lazy Pasteboard Validation, Image Cache & IME Protection

    @Test func noNotchClickModeOuterDotsDoNotCollapseDrawer() async throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchANoNotchDots")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchANoNotchDots.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let noNotch = DisplayMetrics(
            displayID: 9501,
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 40, width: 1440, height: 836),
            measuredNotchSize: .zero,
            isBuiltIn: true,
            isMain: true
        )
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 笔记 1")
        for i in 2...5 {
            _ = store.addTab(text: "# 笔记 \(i)", select: false)
        }
        store.selectTab(store.tabs[0].id)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: StubLaunchAtLogin(),
            systemAppearanceIsDark: false
        )
        settings.triggerMode = .click
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: 720, y: 450) },
            pressedMouseButtonsProvider: { 0 },
            displaysProvider: { [noNotch] },
            fullScreenChecker: { _ in false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        defer {
            controller.collapse(animated: false)
            controller.flush()
        }

        controller.expand(animated: false, activate: true)
        #expect(controller.isExpanded)

        let frame = controller.currentDrawerFrame
        // Real rendered bar has 1 (Today) + 5 (notes) = 6 dots, currentIndex = 1.
        let realDotsLayout = NoteDotsLayout(
            count: 1 + store.tabs.count,
            current: 1,
            barWidth: frame.width,
            centerY: NoteDotsStyle.floatingTopInset + NoteDotsStyle.barHeight / 2
        )
        let todayOuterLeftScreen = NSPoint(
            x: frame.minX + realDotsLayout.trackFrame.minX + 1,
            y: frame.maxY - realDotsLayout.centerY
        )
        let lastNoteOuterRightScreen = NSPoint(
            x: frame.minX + realDotsLayout.trackFrame.maxX - 1,
            y: frame.maxY - realDotsLayout.centerY
        )
        let t = ProcessInfo.processInfo.systemUptime + 10

        #expect(
            controller.handleTriggerClick(at: todayOuterLeftScreen, timestamp: t) == false,
            "Clicking outer left edge of Today gold dot on no-notch display must not close drawer"
        )
        #expect(controller.isExpanded)

        #expect(
            controller.handleTriggerClick(at: lastNoteOuterRightScreen, timestamp: t + 0.1) == false,
            "Clicking outer right edge of last note dot on no-notch display must not close drawer"
        )
        #expect(controller.isExpanded)
    }

    private final class LazyImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider {
        var provideDataCallCount = 0

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            provideDataCallCount += 1
            let img = NSImage(size: NSSize(width: 2, height: 2))
            img.lockFocus()
            NSColor.red.setFill()
            NSRect(x: 0, y: 0, width: 2, height: 2).fill()
            img.unlockFocus()
            if let tiff = img.tiffRepresentation {
                item.setData(tiff, forType: type)
            }
        }
    }

    @Test func canPasteImageChecksTypesWithoutMaterializingLazyImageData() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let provider = LazyImagePasteboardProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.tiff])
        pb.clearContents()
        #expect(pb.writeObjects([item]))

        let canPaste = PasteboardImageReader.canPasteImage(from: pb)
        #expect(canPaste == true)
        #expect(
            provider.provideDataCallCount == 0,
            "canPasteImage must not decode or materialize pasteboard TIFF/PNG bytes during menu validation (called \(provider.provideDataCallCount) times)"
        )
    }

    private final class CountingImageProvider: EmbeddedImageProvider, @unchecked Sendable {
        let inner: LocalImageStore
        var loadCounts: [String: Int] = [:]

        init(inner: LocalImageStore) {
            self.inner = inner
        }

        func image(for reference: EmbeddedImageRequest) -> NSImage? {
            let key = reference.id ?? reference.name
            loadCounts[key, default: 0] += 1
            return inner.image(for: reference)
        }

        func fingerprint() -> AnyHashable {
            inner.fingerprint()
        }
    }

    @Test func embeddedImageCacheRetainsExistingImagesOnNewSaveAndNegativeCachesMissing() throws {
        let dir = try makeTempDir("BatchAImageCache")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try #require(rep.representation(using: .png, properties: [:]))

        let store = LocalImageStore(baseDirectoryURL: dir)
        let counting = CountingImageProvider(inner: store)
        let services = MarkdownEditorServices(images: counting)

        let embedA = try #require(store.saveImageData(pngData, name: "img-a"))
        let refA = try #require(ImageEmbedReference.parse(markdown: embedA))
        let keyA = try #require(refA.nodeID?.uuidString)

        #expect(EmbeddedImageCache.shared.image(for: refA, services: services) != nil)
        #expect(counting.loadCounts[keyA] == 1)

        // Saving a brand-new image B must NOT evict already-cached image A.
        _ = try #require(store.saveImageData(pngData, name: "img-b"))
        #expect(EmbeddedImageCache.shared.image(for: refA, services: services) != nil)
        #expect(
            counting.loadCounts[keyA] == 1,
            "Saving a new image cleared EmbeddedImageCache and forced re-reading image A from disk (loads=\(counting.loadCounts[keyA] ?? 0))"
        )

        // Missing image lookup must be negative-cached so repeated keystrokes don't stat disk every time.
        let missingRef = ImageEmbedReference(name: "missing-\(UUID().uuidString)")
        #expect(EmbeddedImageCache.shared.image(for: missingRef, services: services) == nil)
        #expect(EmbeddedImageCache.shared.image(for: missingRef, services: services) == nil)
        #expect(
            counting.loadCounts[missingRef.name] == 1,
            "Missing image lookup hit disk \(counting.loadCounts[missingRef.name] ?? 0) times instead of 1"
        )
    }

    @Test func imeHeadingMarkedTextAppliesHeadingFontWithoutDestructiveRestyleAndEnterUnmarkSyncsBinding() async throws {
        _ = NSApplication.shared
        var syncedText = "# 标题 **bold** "
        let binding = Binding<String>(get: { syncedText }, set: { syncedText = $0 })
        let wrapper = NativeTextViewWrapper(text: binding, fontSize: 15, documentId: UUID().uuidString)
        let host = NSHostingView(rootView: wrapper)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()

        func findTV(_ view: NSView) -> NativeTextView? {
            if let tv = view as? NativeTextView { return tv }
            return view.subviews.lazy.compactMap(findTV).first
        }
        let tv = try #require(findTV(host))
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))

        // Start IME composition on a heading line -> heading font must apply to markedRange
        // without wiping attributes on the paragraph.
        tv.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(tv.hasMarkedText())
        let marked = tv.markedRange()
        let markedFont = tv.textStorage?.attribute(.font, at: marked.location, effectiveRange: nil) as? NSFont
        #expect((markedFont?.pointSize ?? 0) > 18, "Heading markedText must keep heading font size, got \(markedFont?.pointSize ?? 0)")

        // Attach a sentinel attribute simulating IME storage styling, then fire selection change
        // adjacent to **bold** while composing -> must NOT destructively restyle & wipe it.
        let sentinelKey = NSAttributedString.Key("NotchNotesTestIMESentinel")
        tv.textStorage?.addAttribute(sentinelKey, value: true, range: marked)
        tv.setSelectedRange(NSRange(location: marked.location, length: 0))
        NotificationCenter.default.post(name: NSTextView.didChangeSelectionNotification, object: tv)
        #expect(tv.hasMarkedText())
        #expect(
            tv.textStorage?.attribute(sentinelKey, at: marked.location, effectiveRange: nil) as? Bool == true,
            "textViewDidChangeSelection must not restyle & wipe markedRange while composing"
        )

        // Pressing Enter via doCommand(by: insertNewline:) while composing commits via unmarkText()
        // and MUST sync the committed text back to the SwiftUI binding!
        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!tv.hasMarkedText())
        #expect(tv.string == "# 标题 **bold** nihao")
        try await Task.sleep(for: .milliseconds(50))
        #expect(
            syncedText == "# 标题 **bold** nihao",
            "Committing markedText via insertNewline unmarkText() failed to sync text binding (got '\(syncedText)')"
        )
    }
}
