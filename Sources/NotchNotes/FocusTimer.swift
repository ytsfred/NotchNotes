import AppKit
import Combine

@MainActor
final class FocusTimer: NSObject, ObservableObject {
    static let wingWidth: CGFloat = 96
    private let now: () -> Date
    private let chime: () -> Void
    private var ticker: AnyCancellable?
    private var startedAt: Date?
    private var accumulated: TimeInterval = 0
    private var originalMinutes: Int?
    private var duration: TimeInterval?
    /// The note the timer was started from; its matching open todo can be checked off.
    private(set) var noteID: UUID?
    private var fullTitle = ""
    @Published private(set) var title = ""
    @Published private(set) var active = false
    @Published private(set) var resting = false
    @Published private(set) var paused = false
    @Published private(set) var finished = false
    @Published private(set) var seconds = 0
    var stopwatch: Bool { duration == nil }
    var progress: Double {
        guard let duration else { return Double(seconds % 60) / 60 }
        return max(0, min(1, 1 - Double(seconds) / duration))
    }
    var clock: String {
        let tail = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds >= 3600 ? "\(seconds / 3600):" + tail : tail
    }

    init(now: @escaping () -> Date = Date.init, chime: @escaping () -> Void = {
        NSSound(named: "Glass")?.play()
    }) {
        self.now = now
        self.chime = chime
    }

    func start(title: String, minutes: Int?, noteID: UUID? = nil) {
        if let minutes, !(1...180).contains(minutes) { return }
        self.title = String(title.prefix(80))
        self.noteID = noteID
        fullTitle = title
        originalMinutes = minutes
        repeatFocus()
    }

    func repeatFocus() { begin(rest: false) }
    func startBreak() { begin(rest: true) }

    private func begin(rest: Bool) {
        resting = rest
        duration = rest ? 300 : originalMinutes.map { Double($0 * 60) }
        accumulated = 0
        finished = false
        paused = false
        startedAt = now()
        seconds = Int(duration ?? 0)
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
        title = ""
        noteID = nil
    }

    func canCompleteTask(in store: NoteStore) -> Bool {
        checkedOffText(in: store) != nil
    }

    /// Checks off the todo this focus was about and ends the timer.
    @discardableResult
    func completeTask(in store: NoteStore) -> Bool {
        guard let (id, text) = checkedOffText(in: store) else { return false }
        store.updateText(text, for: id)
        stop()
        return true
    }

    private func checkedOffText(in store: NoteStore) -> (UUID, String)? {
        guard active, !resting, let noteID,
              let tab = store.tabs.first(where: { $0.id == noteID }),
              let text = Self.checkingOff(task: fullTitle, in: tab.text) else { return nil }
        return (noteID, text)
    }

    func togglePause() {
        guard active, !finished else { return }
        if let startedAt {
            refresh()
            guard !finished else { return }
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

    func extend() {
        guard active, let duration else { return }
        self.duration = duration + 300
        if finished {
            finished = false
            startedAt = now()
            schedule()
        }
        refresh()
    }

    private func schedule() {
        ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
    }

    // Derive the display from elapsed time, including time asleep or tracking menus.
    func refresh() {
        guard active, !finished else { return }
        let elapsed = accumulated + (startedAt.map { max(0, now().timeIntervalSince($0)) } ?? 0)
        let value = duration.map { Int(ceil(max(0, $0 - elapsed))) } ?? Int(elapsed)
        if value != seconds { seconds = value }
        if let duration, elapsed >= duration {
            ticker = nil
            accumulated = duration
            startedAt = nil
            finished = true
            chime()
        }
    }

    func addMenuItem(to menu: NSMenu, editor: NSTextView, index: Int, noteID: UUID, strings: AppStrings) {
        guard !active else { return }
        let selected = editor.selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: index, length: 0)
        guard let subject = Self.subject(in: editor.string, selection: range) else { return }
        let item = NSMenuItem(title: strings.startFocus + " · " + strings.minutes(25),
                              action: #selector(startSelection(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = (subject, noteID)
        item.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
    }

    @objc private func startSelection(_ sender: NSMenuItem) {
        guard !active, let (subject, noteID) = sender.representedObject as? (String, UUID) else { return }
        start(title: subject, minutes: 25, noteID: noteID)
    }

    static func task(in text: String, at index: Int) -> String? {
        let source = text as NSString
        guard index >= 0, index <= source.length else { return nil }
        let range = source.lineRange(for: NSRange(location: index, length: 0))
        let line = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["- [ ] ", "* [ ] ", "+ [ ] "].contains(where: line.hasPrefix) else { return nil }
        let label = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }

    /// Returns `text` with the first open todo labelled `task` checked, or nil if none.
    static func checkingOff(task: String, in text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
            let body = line.dropFirst(indent.count)
            guard ["- [ ] ", "* [ ] ", "+ [ ] "].contains(where: body.hasPrefix),
                  body.dropFirst(6).trimmingCharacters(in: .whitespaces) == task else { continue }
            lines[i] = indent + body.prefix(3) + "x" + body.dropFirst(4)
            return lines.joined(separator: "\n")
        }
        return nil
    }

    static func subject(in text: String, selection: NSRange) -> String? {
        let source = text as NSString
        guard selection.location >= 0, selection.location <= source.length,
              selection.length <= source.length - selection.location else { return nil }
        if selection.length == 0 { return task(in: text, at: selection.location) }
        let excerpt = source.substring(with: selection).split(whereSeparator: { $0.isNewline }).first
        let label = excerpt?.trimmingCharacters(in: .whitespaces) ?? ""
        return label.isEmpty ? nil : label
    }
}
