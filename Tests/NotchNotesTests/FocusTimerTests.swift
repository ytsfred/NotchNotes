import AppKit
import Testing
@testable import NotchNotes

@MainActor
struct FocusTimerTests {
    @Test func countdownPausesAndExtendsWithoutLosingTime() {
        var now = Date(timeIntervalSince1970: 100)
        let timer = FocusTimer(now: { now }, chime: {})
        timer.start(title: "写文章", minutes: 25)
        #expect(timer.clock == "25:00")
        now += 72.3
        timer.togglePause()
        now += 900
        timer.refresh()
        #expect(timer.clock == "23:48")
        timer.extend()
        #expect(timer.paused && timer.clock == "28:48")
        timer.togglePause()
        now += 48
        timer.refresh()
        #expect(timer.clock == "28:00")
        timer.stop()
        #expect(!timer.active)
    }

    @Test func delayedTickChimesOnceAndBreakIsExplicit() {
        var now = Date()
        var alerts = 0
        let timer = FocusTimer(now: { now }, chime: { alerts += 1 })
        timer.start(title: "写文章", minutes: 1)
        now += 180
        timer.refresh()
        timer.refresh()
        #expect(alerts == 1 && timer.finished && timer.clock == "00:00")
        timer.extend()
        #expect(!timer.finished && timer.clock == "05:00")
        timer.startBreak()
        #expect(timer.resting && timer.clock == "05:00")
        now += 300
        timer.refresh()
        #expect(alerts == 2 && timer.finished)
        timer.repeatFocus()
        #expect(timer.clock == "01:00" && timer.title == "写文章")
        timer.stop()
    }

    @Test func runLoopUpdatesCountdownWithoutManualRefresh() async throws {
        let timer = FocusTimer(chime: {})
        timer.start(title: "写文章", minutes: 1)
        defer { timer.stop() }
        // Other AppKit tests share the main actor and can delay the first tick.
        let deadline = ContinuousClock.now + .seconds(6)
        while timer.seconds == 60 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(timer.seconds < 60)
    }

    @Test func stopwatchAndInvalidDurations() {
        var now = Date()
        let timer = FocusTimer(now: { now }, chime: {})
        timer.start(title: "test", minutes: 0)
        #expect(!timer.active)
        timer.start(title: "test", minutes: nil)
        now += 3650
        timer.refresh()
        #expect(timer.clock == "1:00:50")
        timer.togglePause()
        now += 300
        timer.togglePause()
        now += 1
        timer.refresh()
        #expect(timer.clock == "1:00:51")
        timer.stop()
    }

    @Test func selectionOrTaskUsesUTF16AndIgnoresCompletedTasks() {
        let text = "🍵\n- [ ] 写文章\n- [x] 已完成"
        #expect(FocusTimer.task(in: text, at: 7) == "写文章")
        #expect(FocusTimer.task(in: text, at: 16) == nil)
        #expect(FocusTimer.task(in: text, at: NSNotFound) == nil)
        #expect(FocusTimer.subject(in: text, selection: NSRange(location: 9, length: 2)) == "写文")
        #expect(FocusTimer.subject(in: text, selection: NSRange(location: 11, length: 0)) == "写文章")
    }

    @Test func checkingOffMarksOnlyTheFirstMatchingOpenTask() {
        let text = "# 今天\n  - [ ] 写文章\n- [x] 写文章\n* [ ] 写文章\n- [ ] 写文章大纲"
        #expect(FocusTimer.checkingOff(task: "写文章", in: text)
            == "# 今天\n  - [x] 写文章\n- [x] 写文章\n* [ ] 写文章\n- [ ] 写文章大纲")
        #expect(FocusTimer.checkingOff(task: "写文章大纲", in: text)
            == "# 今天\n  - [ ] 写文章\n- [x] 写文章\n* [ ] 写文章\n- [x] 写文章大纲")
        #expect(FocusTimer.checkingOff(task: "不存在", in: text) == nil)
        #expect(FocusTimer.checkingOff(task: "已完成", in: "- [x] 已完成") == nil)
    }

    @Test func completingTaskChecksItInItsOwnNoteAndEndsTheTimer() throws {
        let suite = "NotchNotesTests.FocusTask.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = NoteStore(defaults: defaults, archiveURL: directory.appendingPathComponent("notes.json"))
        store.updateText("- [ ] 写文章\n- [ ] 回邮件")
        let taskNote = store.activeTabID
        let timer = FocusTimer(chime: {})
        timer.start(title: "写文章", minutes: 25, noteID: taskNote)
        store.addTab()
        #expect(timer.canCompleteTask(in: store))

        #expect(timer.completeTask(in: store))
        #expect(store.tabs.first { $0.id == taskNote }?.text == "- [x] 写文章\n- [ ] 回邮件")
        #expect(!timer.active)
        #expect(!timer.canCompleteTask(in: store))

        // A plain note-title focus has no task to complete.
        timer.start(title: "随便写写", minutes: 25, noteID: taskNote)
        #expect(!timer.canCompleteTask(in: store))
        #expect(!timer.completeTask(in: store))
        #expect(timer.active)
        timer.stop()
    }
}
