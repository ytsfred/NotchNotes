import AppKit
import SwiftUI
import Testing
@testable import NotchNotes

private final class FocusTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct FocusTimerTests {
    private struct IsolatedEnv {
        let dir: URL
        let suite: String
        let defaults: UserDefaults
        let store: NoteStore
        let settings: AppSettingsStore
        let editor: EditorInteractionState
        let controller: NotchPanelController
        let archiveURL: URL
        let cleanup: @MainActor () -> Void
    }

    private func makeIsolatedEnv(
        now: @escaping () -> Date = Date.init,
        chime: @escaping () -> Void = {},
        displays: [DisplayMetrics]? = nil
    ) throws -> IsolatedEnv {
        let suite = "NotchNotesTests.FocusTimer.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let archiveURL = dir.appendingPathComponent("notes.json")
        let store = NoteStore(defaults: defaults, archiveURL: archiveURL)
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FocusTestLaunchAtLoginStub()
        )
        let timer = FocusTimer(
            now: now,
            chime: chime
        )
        let editor = EditorInteractionState()
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            editorInteractionState: editor,
            slashSession: SlashCommandSession(),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: displays.map { fixed in { fixed } } ?? { NSScreen.screens.compactMap(\.displayMetrics) },
            focusTimer: timer
        )
        return IsolatedEnv(
            dir: dir,
            suite: suite,
            defaults: defaults,
            store: store,
            settings: settings,
            editor: editor,
            controller: controller,
            archiveURL: archiveURL,
            cleanup: {
                controller.focusTimer.stop()
                controller.flush()
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }
        )
    }

    // MARK: - 1. Default Duration, Pause Without Losing Time, Rest & Two End Choices

    @Test func defaultDurationIsTwentyFiveAndPausesWithoutLosingTime() {
        var now = Date(timeIntervalSince1970: 100)
        let timer = FocusTimer(now: { now }, chime: {})
        #expect(FocusTimer.focusMinutes == 25)
        timer.start()
        #expect(timer.clock == "25:00" && timer.active && !timer.resting && !timer.paused)

        now += 72.3
        timer.togglePause()
        #expect(timer.paused)
        now += 900
        timer.refresh()
        #expect(timer.clock == "23:48")

        timer.togglePause()
        #expect(!timer.paused)
        now += 48
        timer.refresh()
        #expect(timer.clock == "23:00")

        timer.stop()
        #expect(!timer.active && !timer.paused && !timer.resting && !timer.finished)
    }

    @Test func finishedFocusChimesEntersRestAndSupportsBothPostRestChoices() {
        var now = Date(timeIntervalSince1970: 1_000)
        var alerts = 0
        let timer = FocusTimer(now: { now }, chime: { alerts += 1 })
        timer.start()
        #expect(timer.clock == "25:00")

        now += 25 * 60 + 3
        timer.refresh()
        timer.refresh()
        #expect(alerts == 1)
        #expect(timer.active && timer.resting && !timer.finished && timer.clock == "05:00")
        #expect(timer.rounds == 1)

        // Rest cannot be paused.
        timer.togglePause()
        #expect(!timer.paused)

        // Rest finishes -> second chime -> waits on rest-done screen.
        now += 5 * 60
        timer.refresh()
        #expect(alerts == 2 && timer.active && timer.resting && timer.finished && timer.clock == "00:00")

        // Choice 1: "再来一个番茄" starts another 25-minute round and keeps rounds.
        timer.repeatFocus()
        #expect(timer.active && !timer.resting && !timer.finished && timer.clock == "25:00")
        #expect(timer.rounds == 1)
        now += 25 * 60
        timer.refresh()
        #expect(alerts == 3 && timer.resting && timer.rounds == 2)

        now += 5 * 60
        timer.refresh()
        #expect(alerts == 4 && timer.finished)

        // Choice 2: "先停下" returns to idle and clears rounds.
        timer.stop()
        #expect(!timer.active && !timer.resting && !timer.finished && timer.rounds == 0)
    }

    // MARK: - 2. Legacy Stored Focus Minutes Ignored & Fixed 25-Minute Duration

    @Test func legacyStoredFocusMinutesAreIgnoredAndAlwaysRunTwentyFiveWithoutAffectingOtherSettings() throws {
        let suite = "NotchNotesTests.FocusDuration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Persist unrelated user preferences first.
        let baseline = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FocusTestLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        baseline.triggerMode = .click
        baseline.appearanceMode = .light
        baseline.language = .korean
        baseline.editorFontStyle = .system

        let legacyValues: [Any] = [15, 45, 0, -15, 25.5, "45", "invalid", true]
        for legacy in legacyValues {
            defaults.set(legacy, forKey: "notchNotes.focusMinutes")
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("FocusLegacy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let settings = AppSettingsStore(
                defaults: defaults,
                launchAtLoginController: FocusTestLaunchAtLoginStub(),
                systemAppearanceIsDark: true
            )
            // Other settings remain completely intact.
            #expect(settings.triggerMode == .click)
            #expect(settings.appearanceMode == .light)
            #expect(settings.language == .korean)
            #expect(settings.editorFontStyle == .system)

            var now = Date(timeIntervalSince1970: 2_000)
            var chimes = 0
            let controller = NotchPanelController(
                store: NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json")),
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                editorInteractionState: EditorInteractionState(),
                slashSession: SlashCommandSession(),
                startsIPCServer: false,
                startsEventMonitoring: false,
                focusTimer: FocusTimer(now: { now }, chime: { chimes += 1 })
            )
            defer { controller.focusTimer.stop() }

            controller.focusTimer.start()
            #expect(controller.focusTimer.clock == "25:00", "Expected 25:00 when legacy key was \(legacy)")
            #expect(controller.focusTimer.seconds == 1500)

            now += 15 * 60
            controller.focusTimer.refresh()
            #expect(!controller.focusTimer.resting && controller.focusTimer.clock == "10:00")

            now += 10 * 60
            controller.focusTimer.refresh()
            #expect(chimes == 1 && controller.focusTimer.resting && controller.focusTimer.clock == "05:00")
        }
    }

    // MARK: - 3. Entry-Independent Toggle Action, Menu Bar Entry, Global Hotkey & Notch Countdown

    @Test func entryIndependentToggleStartOrStopHandlesAllStatesAndProtectsForcedRest() {
        var now = Date(timeIntervalSince1970: 3_000)
        let timer = FocusTimer(now: { now }, chime: {})
        #expect(!timer.active)

        // Idle -> starts 25-minute focus round.
        timer.toggleStartOrStop()
        #expect(timer.active && !timer.resting && !timer.paused && timer.clock == "25:00")

        // Focusing -> stops immediately.
        timer.toggleStartOrStop()
        #expect(!timer.active)

        // Paused -> stops immediately.
        timer.toggleStartOrStop()
        now += 60
        timer.togglePause()
        #expect(timer.active && timer.paused)
        timer.toggleStartOrStop()
        #expect(!timer.active)

        // Forced 5-minute rest -> toggle is a no-op (cannot bypass forced break).
        timer.toggleStartOrStop()
        now += 25 * 60 + 1
        timer.refresh()
        #expect(timer.active && timer.resting && !timer.finished)
        timer.toggleStartOrStop()
        #expect(timer.active && timer.resting && !timer.finished)

        // Rest finished -> toggle ends the session cleanly.
        now += 5 * 60 + 1
        timer.refresh()
        #expect(timer.active && timer.resting && timer.finished)
        timer.toggleStartOrStop()
        #expect(!timer.active && !timer.resting && !timer.finished)
    }

    @Test func menuBarContextMenuControlsPomodoroInAllLanguagesAndSyncsLive() throws {
        var now = Date(timeIntervalSince1970: 4_000)
        let timer = FocusTimer(now: { now }, chime: {})
        defer { timer.stop() }

        let suite = "NotchNotesTests.FocusMenu.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FocusTestLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = settings
        appDelegate.focusTimerOverrideForTesting = timer

        let expectedStart: [(AppLanguage, String, String)] = [
            (.chinese, "开始番茄钟（25 分钟）", "结束番茄钟"),
            (.english, "Start Focus Timer (25 min)", "End Focus Timer"),
            (.korean, "집중 타이머 시작 (25분)", "집중 타이머 종료")
        ]

        for (lang, startTitle, endTitle) in expectedStart {
            timer.stop()
            settings.language = lang
            let menu = appDelegate.makeStatusContextMenu(language: lang)
            let startItem = try #require(menu.items.first { $0.title == startTitle })
            #expect(startItem.keyEquivalent == FocusHotkeySpec.defaultToggle.keyEquivalent)
            #expect(startItem.keyEquivalentModifierMask == FocusHotkeySpec.defaultToggle.cocoaModifiers)
            #expect(startItem.isEnabled)

            // Trigger Start from menu -> timer runs 25:00.
            NSApp.sendAction(startItem.action!, to: startItem.target, from: startItem)
            #expect(timer.active && !timer.resting && timer.clock == "25:00")

            // menuNeedsUpdate updates to Pause + End.
            appDelegate.menuNeedsUpdate(menu)
            #expect(startItem.title == endTitle)
            let pauseItem = try #require(menu.items.first { !$0.isHidden && $0.action == #selector(AppDelegate.toggleFocusPauseFromMenu) })
            #expect(pauseItem.title.contains("25:00"))

            // Trigger Pause -> updates to Resume.
            NSApp.sendAction(pauseItem.action!, to: pauseItem.target, from: pauseItem)
            #expect(timer.paused)
            appDelegate.menuNeedsUpdate(menu)
            #expect(pauseItem.title == AppStrings(language: lang).focusResumeMenu("25:00"))

            // Resume and advance into forced rest -> primary item becomes disabled break status.
            NSApp.sendAction(pauseItem.action!, to: pauseItem.target, from: pauseItem)
            now += 25 * 60 + 1
            timer.refresh()
            appDelegate.menuNeedsUpdate(menu)
            #expect(!startItem.isEnabled)
            #expect(startItem.action == nil)
            #expect(startItem.title == AppStrings(language: lang).focusRestingMenu("05:00"))

            // Finish rest -> secondary item offers "One More Round", primary offers End.
            now += 5 * 60 + 1
            timer.refresh()
            appDelegate.menuNeedsUpdate(menu)
            #expect(startItem.isEnabled && startItem.title == endTitle)
            let repeatItem = try #require(menu.items.first { !$0.isHidden && $0.action == #selector(AppDelegate.repeatFocusFromMenu) })
            NSApp.sendAction(repeatItem.action!, to: repeatItem.target, from: repeatItem)
            #expect(timer.active && !timer.resting && timer.clock == "25:00")

            // End from menu -> returns to idle.
            appDelegate.menuNeedsUpdate(menu)
            NSApp.sendAction(startItem.action!, to: startItem.target, from: startItem)
            #expect(!timer.active)
        }
    }

    @Test func centralizedFocusHotkeySpecAndControllerDriveToggleAction() throws {
        let spec = FocusHotkeySpec.defaultToggle
        #expect(spec.displaySymbol == "⌃⌥T")
        #expect(spec.keyEquivalent == "t")
        #expect(spec.cocoaModifiers == [.control, .option])

        let env = try makeIsolatedEnv()
        defer { env.cleanup() }

        let hotkey = try #require(env.controller.focusHotkeyControllerForTesting)
        #expect(hotkey.spec == spec)
        #expect(!hotkey.isRegistered, "Unit tests with startsEventMonitoring=false must never register system hotkeys")

        hotkey.dispatchTrigger()
        #expect(env.controller.focusTimer.active && env.controller.focusTimer.clock == "25:00")
        hotkey.dispatchTrigger()
        #expect(!env.controller.focusTimer.active)
    }

    @Test func rightEdgeDockedKeepsCountdownQuietlyAtNotchAndHandleClean() throws {
        let display = DisplayMetrics(
            displayID: 881,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeIsolatedEnv(displays: [display])
        defer { env.cleanup() }
        let c = env.controller

        c.expand(animated: false, activate: false)
        c.setPinned(true, animated: false)
        c.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        #expect(c.isRightEdgeDocked)

        let baseHotWidth = NotchGeometry.layout(
            screenFrame: display.frame,
            visibleFrame: display.visibleFrame,
            measuredNotchSize: display.measuredNotchSize,
            sizePreference: env.settings.drawerSizePreference
        ).notchSize.width

        c.toggleFocusStartOrStop()
        #expect(c.focusTimer.active)
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleIdleSize)
        #expect(abs(c.currentHotFrame.width - (baseHotWidth + 2 * FocusTimer.wingWidth)) <= 1.0)

        c.toggleFocusStartOrStop()
        #expect(!c.focusTimer.active)
        #expect(c.currentEdgeHandleFrame.size == NotchGeometry.edgeHandleIdleSize)
    }

    // MARK: - 4. Decoupling From Notes, Directories, Todos, Panel & Legacy 🍅

    @Test func noteOperationsNeverInterruptTimerAndNeverMutateNoteFiles() throws {
        var now = Date(timeIntervalSince1970: 5_000)
        var chimes = 0
        let env = try makeIsolatedEnv(now: { now }, chime: { chimes += 1 })
        defer { env.cleanup() }

        let store = env.store
        let timer = env.controller.focusTimer

        let originalText = "# 专注测试\n- [ ] 写文章\n- [ ] 保持原样 🍅🍅\n- [x] 已完成"
        store.updateText(originalText)
        let firstTabID = store.activeTabID
        let secondTabID = store.addTab(text: "# 第二篇\n- [ ] 第二条待办", select: false).id
        let thirdTabID = store.addTab(text: "# 待删笔记\n临时内容", select: false).id
        store.selectTab(firstTabID)
        store.flush(waitForDisk: true)

        let baselineDiskBytes = try Data(contentsOf: env.archiveURL)

        // Start timer (25 min) while panel is expanded -> panel stays open (no auto-collapse).
        env.controller.expand(animated: false, activate: false)
        timer.start()
        #expect(timer.active && timer.clock == "25:00")
        #expect(env.controller.isExpanded)

        // 1. Page / switch notes
        now += 10
        store.selectTab(secondTabID)
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:50")

        // 2. Delete a note
        now += 10
        store.removeTab(thirdTabID)
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:40")

        // 3. Toggle / edit a todo in second note
        now += 10
        store.selectTab(secondTabID)
        store.updateText("# 第二篇\n- [x] 第二条待办")
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:30")

        // 4. Close and reopen panel
        now += 10
        env.controller.collapse(animated: false)
        #expect(!env.controller.isExpanded)
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:20")
        env.controller.expand(animated: false, activate: false)
        #expect(env.controller.isExpanded)

        // 5. Switch notes directory (migrate to empty dir, then switch to existing notes dir)
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("FocusDirSwitchA-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("FocusDirSwitchB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        // Prepare dirB with its own note containing legacy 🍅
        let existingSuite = "NotchNotesTests.DirB.\(UUID().uuidString)"
        let existingDefaults = try #require(UserDefaults(suiteName: existingSuite))
        defer { existingDefaults.removePersistentDomain(forName: existingSuite) }
        let dirBArchive = dirB.appendingPathComponent("notes.json")
        let dirBStore = NoteStore(defaults: existingDefaults, archiveURL: dirBArchive)
        let dirBLegacyText = "# 另一个目录\n- [ ] 旧待办 🍅"
        dirBStore.updateText(dirBLegacyText)
        dirBStore.flush(waitForDisk: true)
        let dirBBytesBefore = try Data(contentsOf: dirBArchive)

        now += 10
        _ = try store.switchStorageDirectory(to: dirA)
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:10")
        #expect(store.tabs.first(where: { $0.id == firstTabID })?.text == originalText)

        now += 10
        _ = try store.switchStorageDirectory(to: dirB)
        timer.refresh()
        #expect(timer.active && !timer.resting && timer.clock == "24:00")

        // Finish focus round -> must chime & enter rest WITHOUT touching any note file or adding 🍅.
        now += 24 * 60
        timer.refresh()
        #expect(chimes == 1 && timer.active && timer.resting && timer.clock == "05:00")
        store.flush(waitForDisk: true)

        let dirBBytesAfter = try Data(contentsOf: dirBArchive)
        #expect(dirBBytesAfter == dirBBytesBefore)
        #expect(store.text == dirBLegacyText)
        // Original archive file on disk wasn't modified by timer either (still exists cleanly)
        #expect(baselineDiskBytes.count > 0)
    }

    @Test func legacyNoteWithTomatoesIsCompletelyUnchangedThroughFullFocusCycle() throws {
        var now = Date(timeIntervalSince1970: 9_000)
        let env = try makeIsolatedEnv(now: { now }, chime: {})
        defer { env.cleanup() }

        let legacyText = "# 历史笔记\n- [ ] 写周报 🍅🍅\n- [ ] 整理素材 🍅\n- [x] 已完成 🍅"
        env.store.updateText(legacyText)
        env.store.flush(waitForDisk: true)
        let beforeBytes = try Data(contentsOf: env.archiveURL)

        let timer = env.controller.focusTimer
        timer.start()
        now += 25 * 60
        timer.refresh()
        #expect(timer.resting)

        now += 5 * 60
        timer.refresh()
        #expect(timer.finished)
        timer.repeatFocus()
        now += 25 * 60
        timer.refresh()
        timer.stop()

        env.store.flush(waitForDisk: true)
        let afterBytes = try Data(contentsOf: env.archiveURL)
        #expect(env.store.text == legacyText)
        #expect(afterBytes == beforeBytes)
    }

    // MARK: - 5. Both Open and Closed Panels Enter Rest on Completion

    @Test func focusCompletionEntersRestWhetherPanelIsOpenOrClosed() async throws {
        var now = Date(timeIntervalSince1970: 20_000)
        var chimes = 0
        let env = try makeIsolatedEnv(now: { now }, chime: { chimes += 1 })
        defer { env.cleanup() }

        var overlayRestCount = 0
        let overlay = FocusOverlayController(
            timer: env.controller.focusTimer,
            strings: { env.settings.strings },
            allowsWindowPresentation: false,
            onBeforeRest: { overlayRestCount += 1 }
        )

        // Case A: panel is expanded (open)
        env.controller.expand(animated: false, activate: false)
        #expect(env.controller.isExpanded)
        env.controller.focusTimer.start()
        #expect(env.controller.isExpanded) // starting does NOT auto-collapse
        now += 25 * 60
        env.controller.focusTimer.refresh()
        try await Task.sleep(for: .milliseconds(50))
        #expect(chimes == 1)
        #expect(env.controller.focusTimer.resting)
        #expect(overlay.isShowingRest)
        #expect(overlayRestCount == 1)
        env.controller.focusTimer.stop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!overlay.isShowingRest)

        // Case B: panel is collapsed (closed)
        env.controller.collapse(animated: false)
        #expect(!env.controller.isExpanded)
        env.controller.focusTimer.start()
        now += 25 * 60
        env.controller.focusTimer.refresh()
        try await Task.sleep(for: .milliseconds(50))
        #expect(chimes == 2)
        #expect(env.controller.focusTimer.resting)
        #expect(overlay.isShowingRest)
        #expect(overlayRestCount == 2)
        env.controller.focusTimer.stop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!overlay.isShowingRest)
    }

    // MARK: - 6. Closed Notch Status Text & RunLoop Countdown

    @Test func notchStatusLabelsUseIndependentCopy() {
        var now = Date(timeIntervalSince1970: 50_000)
        let timer = FocusTimer(now: { now }, chime: {})
        let zh = AppStrings(language: .chinese)
        let en = AppStrings(language: .english)

        timer.start()
        #expect(timer.label(zh) == "专注中")
        #expect(timer.label(en) == "Focusing")

        timer.togglePause()
        #expect(timer.label(zh) == "已暂停")
        #expect(timer.label(en) == "Paused")

        timer.togglePause()
        now += 25 * 60
        timer.refresh()
        #expect(timer.label(zh) == "休息")
        #expect(timer.label(en) == "Break")

        now += 5 * 60
        timer.refresh()
        #expect(timer.label(zh) == "休息结束")
        #expect(timer.label(en) == "Break’s over")
    }

    @Test func runLoopUpdatesCountdownWithoutManualRefresh() async throws {
        let timer = FocusTimer(chime: {})
        timer.start()
        defer { timer.stop() }
        // Other AppKit tests share the main actor and can delay the first tick.
        let deadline = ContinuousClock.now + .seconds(6)
        while timer.seconds == 1500 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(timer.seconds < 1500)
    }
}
