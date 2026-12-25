import AppKit
import Combine

/// An independent Pomodoro timer: 25-minute focus followed by a 5-minute rest.
@MainActor
final class FocusTimer: NSObject, ObservableObject {
    static let wingWidth: CGFloat = 96
    static let focusMinutes = 25
    static let restMinutes = 5
    static let defaultConfirmStopTimeout: TimeInterval = 3.5
    static let tomato = "🍅"

    private let now: () -> Date
    private let chime: () -> Void
    private let confirmStopTimeout: TimeInterval
    private var ticker: AnyCancellable?
    private var isSystemAsleep = false
    private var confirmResetWorkItem: DispatchWorkItem?
    private var startedAt: Date?
    private var accumulated: TimeInterval = 0
    private var duration: TimeInterval = 0

    /// True from the first focus round until the timer is stopped, rest included.
    @Published private(set) var active = false
    @Published private(set) var resting = false
    @Published private(set) var paused = false
    /// The rest is over and the timer waits for the next round or a stop.
    @Published private(set) var finished = false
    @Published private(set) var seconds = 0
    /// Focus rounds finished since the timer was started.
    @Published private(set) var rounds = 0
    /// True after the first click on the bottom-bar × button, awaiting a second confirming click.
    @Published private(set) var isConfirmingStop = false

    var progress: Double {
        guard duration > 0 else { return 0 }
        return max(0, min(1, 1 - Double(seconds) / duration))
    }

    var clock: String { String(format: "%02d:%02d", seconds / 60, seconds % 60) }

    init(
        now: @escaping () -> Date = Date.init,
        chime: @escaping () -> Void = { NSSound(named: "Glass")?.play() },
        confirmStopTimeout: TimeInterval = defaultConfirmStopTimeout
    ) {
        self.now = now
        self.chime = chime
        self.confirmStopTimeout = max(0.05, confirmStopTimeout)
    }

    func start() {
        rounds = 0
        repeatFocus()
    }

    func repeatFocus() {
        begin(rest: false)
    }

    private func begin(rest: Bool) {
        cancelStopConfirmation()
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
        cancelStopConfirmation()
        ticker = nil
        startedAt = nil
        accumulated = 0
        duration = 0
        active = false
        finished = false
        paused = false
        resting = false
        seconds = 0
        rounds = 0
    }

    /// Two-step stop confirmation for the bottom bar: first click arms confirmation,
    /// second click stops the timer; automatically recovers after `confirmStopTimeout`.
    func requestStop() {
        guard active, !resting else { return }
        if isConfirmingStop {
            stop()
            return
        }
        isConfirmingStop = true
        confirmResetWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.isConfirmingStop = false
            self?.confirmResetWorkItem = nil
        }
        confirmResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + confirmStopTimeout, execute: workItem)
    }

    func cancelStopConfirmation() {
        confirmResetWorkItem?.cancel()
        confirmResetWorkItem = nil
        if isConfirmingStop {
            isConfirmingStop = false
        }
    }

    /// Focus can be paused; rest cannot.
    func togglePause() {
        guard active, !resting else { return }
        cancelStopConfirmation()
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

    func setSystemAsleep(_ asleep: Bool) {
        guard isSystemAsleep != asleep else { return }
        isSystemAsleep = asleep
        if asleep {
            ticker = nil
        } else if active && !finished && !paused {
            refresh()
            if active && !finished && !paused {
                schedule()
            }
        }
    }

    private func schedule() {
        guard !isSystemAsleep else { return }
        ticker = Timer.publish(every: 0.5, tolerance: 0.1, on: .main, in: .common).autoconnect()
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
            begin(rest: true)
        }
    }
}
