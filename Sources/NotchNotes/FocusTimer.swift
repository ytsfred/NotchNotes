import AppKit
import Combine

/// A fixed pomodoro: 25 minutes of focus, then a 5-minute rest that starts by itself.
@MainActor
final class FocusTimer: NSObject, ObservableObject {
    static let wingWidth: CGFloat = 96
    static let focusMinutes = 25
    static let restMinutes = 5
    static let tomato = "🍅"
    private static let openTodoPrefixes = ["- [ ] ", "* [ ] ", "+ [ ] "]

    private let now: () -> Date
    private let chime: () -> Void
    private var ticker: AnyCancellable?
    private var startedAt: Date?
    private var accumulated: TimeInterval = 0
    private var duration: TimeInterval = 0
    /// Where finished rounds put their 🍅 and where "Complete Task" checks the todo off.
    weak var store: NoteStore?
    /// The note the timer was started from; its matching open todo gets the tomatoes.
    private(set) var noteID: UUID?
    @Published private(set) var title = ""
    /// True from the first focus round until the timer is stopped, rest included.
    @Published private(set) var active = false
    @Published private(set) var resting = false
    @Published private(set) var paused = false
    /// The rest is over and the timer waits for the next round or a stop.
    @Published private(set) var finished = false
    @Published private(set) var seconds = 0
    /// Focus rounds finished since the timer was started.
    @Published private(set) var rounds = 0
    /// Bumped each time a focus round begins, so the start can be announced once.
    @Published private(set) var focusStarts = 0

    var progress: Double { max(0, min(1, 1 - Double(seconds) / duration)) }
    var clock: String { String(format: "%02d:%02d", seconds / 60, seconds % 60) }

    init(now: @escaping () -> Date = Date.init, chime: @escaping () -> Void = {
        NSSound(named: "Glass")?.play()
    }) {
        self.now = now
        self.chime = chime
    }

    func start(title: String, noteID: UUID? = nil) {
        self.title = Self.label(title)
        self.noteID = noteID
        rounds = 0
        repeatFocus()
    }

    func repeatFocus() {
        focusStarts += 1
        begin(rest: false)
    }

    private func begin(rest: Bool) {
        resting = rest
        duration = Double((rest ? Self.restMinutes : Self.focusMinutes) * 60)
        accumulated = 0
        finished = false
        paused = false
        startedAt = now()
        seconds = Int(duration)
        active = true
        schedule()
    }

    func stop() {
        ticker = nil
        startedAt = nil
        active = false
        finished = false
        paused = false
        resting = false
        seconds = 0
        rounds = 0
        title = ""
        noteID = nil
    }

    var canCompleteTask: Bool { checkedOffText() != nil }

    /// Checks off the todo this focus was about and ends the timer.
    @discardableResult
    func completeTask() -> Bool {
        guard let store, let (id, text) = checkedOffText() else { return false }
        store.updateText(text, for: id)
        stop()
        return true
    }

    private func checkedOffText() -> (UUID, String)? {
        guard active, !resting, let text = taskNoteText(),
              let checked = Self.checkingOff(task: title, in: text.1) else { return nil }
        return (text.0, checked)
    }

    private func taskNoteText() -> (UUID, String)? {
        guard let noteID, let tab = store?.tabs.first(where: { $0.id == noteID }) else { return nil }
        return (noteID, tab.text)
    }

    /// Focus can be paused; rest cannot.
    func togglePause() {
        guard active, !resting else { return }
        if let startedAt {
            refresh()
            guard active, !resting else { return }
            accumulated += max(0, now().timeIntervalSince(startedAt))
            self.startedAt = nil
            ticker = nil
            paused = true
        } else {
            startedAt = now()
            paused = false
            schedule()
        }
    }

    private func schedule() {
        ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
    }

    // Derive the display from elapsed time, including time asleep or tracking menus.
    func refresh() {
        guard active, !finished, !paused else { return }
        let elapsed = accumulated + (startedAt.map { max(0, now().timeIntervalSince($0)) } ?? 0)
        let value = Int(ceil(max(0, duration - elapsed)))
        if value != seconds { seconds = value }
        guard elapsed >= duration else { return }
        chime()
        if resting {
            ticker = nil
            accumulated = duration
            startedAt = nil
            finished = true
        } else {
            rounds += 1
            if let (id, text) = taskNoteText(), let marked = Self.addingTomato(task: title, in: text) {
                store?.updateText(marked, for: id)
            }
            begin(rest: true)
        }
    }

    /// The open todo label on the line at `index`, without its tomatoes.
    static func task(in text: String, at index: Int) -> String? {
        let source = text as NSString
        guard index >= 0, index <= source.length else { return nil }
        let range = source.lineRange(for: NSRange(location: index, length: 0))
        let line = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard openTodoPrefixes.contains(where: line.hasPrefix) else { return nil }
        let name = label(line.dropFirst(6))
        return name.isEmpty ? nil : name
    }

    /// Returns `text` with the first open todo labelled `task` checked, or nil if none.
    static func checkingOff(task: String, in text: String) -> String? {
        editingFirstOpenTodo(task, in: text) { indent, body in
            indent + body.prefix(3) + "x" + body.dropFirst(4)
        }
    }

    /// Returns `text` with one more 🍅 after the first open todo labelled `task`, or nil if none.
    static func addingTomato(task: String, in text: String) -> String? {
        editingFirstOpenTodo(task, in: text) { indent, body in
            var line = String(indent + body)
            while line.last?.isWhitespace == true { line.removeLast() }
            return line + (line.hasSuffix(tomato) ? "" : " ") + tomato
        }
    }

    private static func editingFirstOpenTodo(
        _ task: String, in text: String, edit: (Substring, Substring) -> String
    ) -> String? {
        let task = label(task)
        var lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
            let body = line.dropFirst(indent.count)
            guard openTodoPrefixes.contains(where: body.hasPrefix),
                  label(body.dropFirst(6)) == task else { continue }
            lines[i] = edit(indent, body)
            return lines.joined(separator: "\n")
        }
        return nil
    }

    /// A todo label without surrounding spaces or the tomatoes earned so far.
    private static func label<S: StringProtocol>(_ raw: S) -> String {
        var label = raw.trimmingCharacters(in: .whitespaces)
        while label.hasSuffix(tomato) {
            label = String(label.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return label
    }
}
