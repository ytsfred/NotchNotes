import AppKit
import Testing
@testable import NotchNotes

@MainActor
struct FocusTimerTests {
    private func makeStore() throws -> (NoteStore, () -> Void) {
        let suite = "NotchNotesTests.FocusTask.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = NoteStore(defaults: defaults, archiveURL: directory.appendingPathComponent("notes.json"))
        return (store, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        })
    }

    @Test func focusIsAlwaysTwentyFiveMinutesAndPausesWithoutLosingTime() {
        var now = Date(timeIntervalSince1970: 100)
        let timer = FocusTimer(now: { now }, chime: {})
        timer.start(title: "写文章")
        #expect(timer.clock == "25:00" && timer.active && !timer.resting)
        now += 72.3
        timer.togglePause()
        #expect(timer.paused)
        now += 900
        timer.refresh()
        #expect(timer.clock == "23:48")
        timer.togglePause()
        now += 48
        timer.refresh()
        #expect(timer.clock == "23:00")
        timer.stop()
        #expect(!timer.active)
    }

    @Test func finishedFocusChimesAndGoesStraightIntoFiveMinuteRest() {
        var now = Date()
        var alerts = 0
        let timer = FocusTimer(now: { now }, chime: { alerts += 1 })
        timer.start(title: "写文章")
        now += 25 * 60 + 3
        timer.refresh()
        timer.refresh()
        #expect(alerts == 1)
        #expect(timer.resting && !timer.finished && timer.clock == "05:00")
        #expect(timer.rounds == 1)
        // Rest cannot be paused.
        timer.togglePause()
        #expect(!timer.paused)

        now += 300
        timer.refresh()
        #expect(alerts == 2 && timer.resting && timer.finished && timer.clock == "00:00")

        timer.repeatFocus()
        #expect(!timer.resting && !timer.finished && timer.clock == "25:00" && timer.title == "写文章")
        now += 25 * 60
        timer.refresh()
        #expect(timer.rounds == 2)
        timer.stop()
        #expect(!timer.active && timer.rounds == 0)
    }

    @Test func eachStartedFocusRoundIsAnnouncedOnce() {
        let timer = FocusTimer(now: Date.init, chime: {})
        timer.start(title: "写文章")
        #expect(timer.focusStarts == 1)
        timer.togglePause()
        timer.togglePause()
        #expect(timer.focusStarts == 1)
        timer.repeatFocus()
        #expect(timer.focusStarts == 2)
        timer.stop()
    }

    @Test func runLoopUpdatesCountdownWithoutManualRefresh() async throws {
        let timer = FocusTimer(chime: {})
        timer.start(title: "写文章")
        defer { timer.stop() }
        // Other AppKit tests share the main actor and can delay the first tick.
        let deadline = ContinuousClock.now + .seconds(6)
        while timer.seconds == 1500 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(timer.seconds < 1500)
    }

    @Test func taskUnderCursorIgnoresCompletedTasksAndTomatoes() {
        let text = "🍵\n- [ ] 写文章 🍅🍅\n- [x] 已完成"
        #expect(FocusTimer.task(in: text, at: 7) == "写文章")
        #expect(FocusTimer.task(in: text, at: 20) == nil)
        #expect(FocusTimer.task(in: text, at: NSNotFound) == nil)
        #expect(FocusTimer.task(in: "- [ ] 🍅", at: 0) == nil)
    }

    @Test func addingTomatoMarksTheFirstMatchingOpenTask() {
        let text = "  - [ ] 写文章\n- [x] 写文章\n- [ ] 写文章大纲"
        let once = FocusTimer.addingTomato(task: "写文章", in: text)
        #expect(once == "  - [ ] 写文章 🍅\n- [x] 写文章\n- [ ] 写文章大纲")
        #expect(FocusTimer.addingTomato(task: "写文章", in: once ?? "")
            == "  - [ ] 写文章 🍅🍅\n- [x] 写文章\n- [ ] 写文章大纲")
        #expect(FocusTimer.addingTomato(task: "写文章 ", in: "- [ ] 写文章  ") == "- [ ] 写文章 🍅")
        #expect(FocusTimer.addingTomato(task: "不存在", in: text) == nil)
    }

    @Test func checkingOffMarksOnlyTheFirstMatchingOpenTask() {
        let text = "# 今天\n  - [ ] 写文章 🍅\n- [x] 写文章\n* [ ] 写文章\n- [ ] 写文章大纲"
        #expect(FocusTimer.checkingOff(task: "写文章", in: text)
            == "# 今天\n  - [x] 写文章 🍅\n- [x] 写文章\n* [ ] 写文章\n- [ ] 写文章大纲")
        #expect(FocusTimer.checkingOff(task: "写文章大纲", in: text)
            == "# 今天\n  - [ ] 写文章 🍅\n- [x] 写文章\n* [ ] 写文章\n- [x] 写文章大纲")
        #expect(FocusTimer.checkingOff(task: "不存在", in: text) == nil)
        #expect(FocusTimer.checkingOff(task: "已完成", in: "- [x] 已完成") == nil)
    }

    @Test func finishedFocusAddsTomatoToItsTaskEvenInAnotherNote() throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        store.updateText("- [ ] 写文章\n- [ ] 回邮件")
        let taskNote = store.activeTabID
        var now = Date()
        let timer = FocusTimer(now: { now }, chime: {})
        timer.store = store
        timer.start(title: "写文章", noteID: taskNote)
        store.addTab()
        now += 25 * 60
        timer.refresh()
        #expect(store.tabs.first { $0.id == taskNote }?.text == "- [ ] 写文章 🍅\n- [ ] 回邮件")

        // The marked task is still recognised for the next round and for completing it.
        timer.repeatFocus()
        now += 25 * 60
        timer.refresh()
        #expect(store.tabs.first { $0.id == taskNote }?.text == "- [ ] 写文章 🍅🍅\n- [ ] 回邮件")
        timer.stop()

        // A plain note-title focus leaves the note alone.
        timer.start(title: "随便写写", noteID: taskNote)
        now += 25 * 60
        timer.refresh()
        #expect(store.tabs.first { $0.id == taskNote }?.text == "- [ ] 写文章 🍅🍅\n- [ ] 回邮件")
        timer.stop()
    }

    @Test func completingTaskChecksItInItsOwnNoteAndEndsTheTimer() throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        store.updateText("- [ ] 写文章 🍅\n- [ ] 回邮件")
        let taskNote = store.activeTabID
        let timer = FocusTimer(chime: {})
        timer.store = store
        timer.start(title: "写文章", noteID: taskNote)
        store.addTab()
        #expect(timer.canCompleteTask)

        #expect(timer.completeTask())
        #expect(store.tabs.first { $0.id == taskNote }?.text == "- [x] 写文章 🍅\n- [ ] 回邮件")
        #expect(!timer.active)
        #expect(!timer.canCompleteTask)

        // A plain note-title focus has no task to complete.
        timer.start(title: "随便写写", noteID: taskNote)
        #expect(!timer.canCompleteTask)
        #expect(!timer.completeTask())
        #expect(timer.active)
        timer.stop()
    }
}
