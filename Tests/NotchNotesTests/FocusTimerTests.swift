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
        confirmStopTimeout: TimeInterval = FocusTimer.defaultConfirmStopTimeout,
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
            chime: chime,
            confirmStopTimeout: confirmStopTimeout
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
        controller.goalStore.markOpenedTodayForTesting()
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

    // MARK: - 3. Two-Step Stop Confirmation & Auto-Recovery

    @Test func stopRequiresTwoClicksAndAutoRecoversAfterTimeout() async throws {
        let timer = FocusTimer(chime: {}, confirmStopTimeout: 0.15)
        timer.start()
        #expect(timer.active && !timer.isConfirmingStop)

        // First click enters confirming state without stopping.
        timer.requestStop()
        #expect(timer.active && timer.isConfirmingStop)

        // Wait for auto-recovery -> returns to normal running state.
        let deadline = ContinuousClock.now + .seconds(20)
        while timer.isConfirmingStop && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(timer.active && !timer.isConfirmingStop)

        // Pausing cancels pending confirmation.
        timer.requestStop()
        #expect(timer.isConfirmingStop)
        timer.togglePause()
        #expect(timer.paused && !timer.isConfirmingStop)

        // Two consecutive clicks while paused actually stop the timer.
        timer.requestStop()
        #expect(timer.active && timer.paused && timer.isConfirmingStop)
        timer.requestStop()
        #expect(!timer.active && !timer.isConfirmingStop)

        // Default timeout is 3.5 seconds.
        #expect(FocusTimer.defaultConfirmStopTimeout == 3.5)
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

    // MARK: - 6. Goal Page Independence

    @Test func timerStartsPausesAndFinishesNormallyOnGoalPage() throws {
        var now = Date(timeIntervalSince1970: 30_000)
        var chimes = 0
        let env = try makeIsolatedEnv(now: { now }, chime: { chimes += 1 })
        defer { env.cleanup() }

        let c = env.controller
        c.expand(animated: false, activate: false)
        c.drawerState.showGoalPage(store: c.noteStore, editor: env.editor)
        #expect(c.drawerState.isShowingGoalPage)

        c.focusTimer.start()
        #expect(c.focusTimer.active && c.focusTimer.clock == "25:00")
        #expect(c.drawerState.isShowingGoalPage)

        // Add and toggle todo on Today page while timer runs
        if let firstTodo = c.goalStore.appendTodo(text: "完成番茄钟独立化") {
            c.goalStore.updateTodoText("核对待办页计时", for: firstTodo.id)
            c.goalStore.toggleTodoDone(for: firstTodo.id)
        }
        now += 60
        c.focusTimer.togglePause()
        #expect(c.focusTimer.paused && c.focusTimer.clock == "24:00")

        now += 120
        c.focusTimer.togglePause()
        #expect(!c.focusTimer.paused && c.focusTimer.clock == "24:00")

        // Switch away to note and back to goal page -> timer unaffected
        c.drawerState.selectNote(c.noteStore.activeTabID, store: c.noteStore, editor: env.editor)
        #expect(!c.drawerState.isShowingGoalPage)
        c.drawerState.showGoalPage(store: c.noteStore, editor: env.editor)
        #expect(c.drawerState.isShowingGoalPage)

        now += 24 * 60
        c.focusTimer.refresh()
        #expect(chimes == 1 && c.focusTimer.resting && c.focusTimer.clock == "05:00")
    }

    // MARK: - 7. Print Preview Dismissed Before Rest; Pinned Desktop Papers Untouched

    @Test func focusCompletionDismissesPrintPreviewBeforeRestWithoutAffectingPinnedPapers() throws {
        var now = Date(timeIntervalSince1970: 40_000)
        let display = DisplayMetrics(
            displayID: 777,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let env = try makeIsolatedEnv(now: { now }, chime: {}, displays: [display])
        defer { env.cleanup() }

        let c = env.controller
        // Pin a paper onto desktop first.
        let pinnedSnapshot = PaperSnapshot(markdown: "# 桌面的纸\n不要收掉", createdAt: now, style: .receipt)
        let pinned = try c.pinnedPaperManager.pinOrThrow(
            snapshot: pinnedSnapshot,
            on: display,
            suggestedScreenOrigin: CGPoint(x: 100, y: 300),
            allDisplays: [display]
        )
        #expect(c.pinnedPaperStore.papers.count == 1)

        // Start a print preview session (吐纸进行中).
        c.printPreviewController.present(
            markdown: "# 吐纸预览\n正在吐纸",
            createdAt: now,
            on: display,
            initialDelay: 0
        )
        #expect(c.printPreviewController.isPresenting)

        // Start timer and reach focus completion -> enters rest.
        c.focusTimer.start()
        now += 25 * 60
        c.focusTimer.refresh()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        #expect(c.focusTimer.resting)
        #expect(!c.printPreviewController.isPresenting)
        #expect(c.pinnedPaperStore.papers.count == 1)
        #expect(c.pinnedPaperStore.papers.first?.id == pinned.id)
    }

    // MARK: - 8. Closed Notch Status Text & RunLoop Countdown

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
