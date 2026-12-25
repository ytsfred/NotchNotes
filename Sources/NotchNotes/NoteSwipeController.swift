import AppKit
import Foundation
import SwiftUI

/// Ordered page identity matching the top dots bar: page 0 is the Today to-do page,
/// followed by every note tab in `NoteStore.tabs` order (pinned notes first).
enum NotebookPage: Equatable, Hashable, Sendable {
    case goal
    case note(UUID)

    static func orderedPages(tabs: [NoteTab]) -> [NotebookPage] {
        [.goal] + tabs.map { .note($0.id) }
    }

    static func currentIndex(isShowingGoalPage: Bool, activeTabID: UUID, tabs: [NoteTab]) -> Int {
        if isShowingGoalPage {
            return 0
        }
        guard let tabIndex = tabs.firstIndex(where: { $0.id == activeTabID }) else {
            return tabs.isEmpty ? 0 : 1
        }
        return tabIndex + 1
    }

    static func neighbor(
        from currentIndex: Int,
        delta: Int,
        tabs: [NoteTab]
    ) -> NotebookPage? {
        let pages = orderedPages(tabs: tabs)
        let targetIndex = currentIndex + delta
        guard pages.indices.contains(targetIndex) else { return nil }
        return pages[targetIndex]
    }
}

/// Snapshot of a scroll-wheel event consumed by `NoteSwipeStateMachine` so both
/// real AppKit events and deterministic unit tests exercise the exact same code path.
struct NoteScrollEventInput: Equatable, Sendable {
    let deltaX: CGFloat
    let deltaY: CGFloat
    let hasPreciseDeltas: Bool
    let phase: NSEvent.Phase
    let momentumPhase: NSEvent.Phase
    let timestamp: TimeInterval

    init(
        deltaX: CGFloat,
        deltaY: CGFloat,
        hasPreciseDeltas: Bool,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        timestamp: TimeInterval
    ) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.hasPreciseDeltas = hasPreciseDeltas
        self.phase = phase
        self.momentumPhase = momentumPhase
        self.timestamp = timestamp
    }

    init(event: NSEvent) {
        self.deltaX = event.scrollingDeltaX
        self.deltaY = event.scrollingDeltaY
        self.hasPreciseDeltas = event.hasPreciseScrollingDeltas
        self.phase = event.phase
        self.momentumPhase = event.momentumPhase
        self.timestamp = event.timestamp
    }

    var hasGesturePhase: Bool {
        !phase.isEmpty || !momentumPhase.isEmpty
    }
}

/// Pure, deterministic state machine for trackpad two-finger horizontal page swiping.
///
/// Sign convention follows macOS AppKit `NSEvent.scrollingDeltaX` (which already honors
/// the user's system Natural Scrolling preference):
/// - `deltaX < 0`: content shifts left, revealing the next page (`delta = +1`).
/// - `deltaX > 0`: content shifts right, revealing the previous page (`delta = -1`).
struct NoteSwipeStateMachine: Equatable, Sendable {
    enum LockState: Equatable, Sendable {
        case idle
        case undecided(accumX: CGFloat, accumY: CGFloat)
        case lockedHorizontal
        case lockedVertical
        case cooldownMomentum
    }

    enum Action: Equatable, Sendable {
        /// Do not consume the scroll event; let normal scrolling handle it.
        case passThrough
        /// Consume the event without changing the visual offset (e.g. momentum cooldown or tiny horizontal start).
        case consumeNoOp
        /// Consume the event and update the live follow-finger offset (in points).
        case updateOffset(CGFloat)
        /// Gesture ended past threshold: switch by `direction` (`-1` previous, `+1` next).
        case commit(direction: Int, releaseOffset: CGFloat)
        /// Gesture ended below threshold or at boundary: spring back to 0.
        case cancelToZero
    }

    static let horizontalLockThreshold: CGFloat = 8.0
    static let verticalLockThreshold: CGFloat = 5.0
    static let diagonalLockDistance: CGFloat = 8.0
    /// Require |dx| >= 1.75 * |dy| (~29.7 deg from horizontal) so diagonal swipes never mis-flip.
    static let horizontalSlopeRatio: CGFloat = 1.75
    static let flickMinDistance: CGFloat = 32.0
    static let flickMinVelocity: CGFloat = 350.0
    static let boundaryRubberLimit: CGFloat = 32.0
    static let boundaryRubberScale: CGFloat = 68.0

    private(set) var lockState: LockState = .idle
    private(set) var rawOffset: CGFloat = 0
    private(set) var visualOffset: CGFloat = 0
    private(set) var velocityX: CGFloat = 0
    private var lastSampleTimestamp: TimeInterval?

    var isHorizontallyLocked: Bool {
        lockState == .lockedHorizontal
    }

    static func commitDistanceThreshold(for pageWidth: CGFloat) -> CGFloat {
        min(max(pageWidth * 0.18, 56), 90)
    }

    static func dampedOffset(
        rawOffset: CGFloat,
        pageWidth: CGFloat,
        hasPrevious: Bool,
        hasNext: Bool
    ) -> CGFloat {
        guard rawOffset != 0 else { return 0 }
        let canMove = rawOffset > 0 ? hasPrevious : hasNext
        let magnitude = abs(rawOffset)
        let sign: CGFloat = rawOffset >= 0 ? 1 : -1
        if !canMove {
            // Soft rubber-band bounce at first/last page without wrapping.
            return sign * boundaryRubberLimit * (1 - exp(-magnitude / boundaryRubberScale))
        }
        let linearCap = max(pageWidth * 0.55, 160)
        let maxTravel = max(pageWidth * 0.85, linearCap + 40)
        if magnitude <= linearCap {
            return rawOffset
        }
        let extra = magnitude - linearCap
        let range = max(maxTravel - linearCap, 1)
        return sign * (linearCap + range * (1 - exp(-extra / range)))
    }

    mutating func reset() {
        lockState = .idle
        rawOffset = 0
        visualOffset = 0
        velocityX = 0
        lastSampleTimestamp = nil
    }

    mutating func handle(
        _ input: NoteScrollEventInput,
        pageWidth: CGFloat,
        hasPrevious: Bool,
        hasNext: Bool,
        reduceMotion: Bool,
        canStartNewGesture: Bool,
        canChildScrollHorizontally: (CGFloat) -> Bool
    ) -> Action {
        // Non-precise or non-phase events (e.g. discrete mouse wheel) never trigger swipe.
        guard input.hasPreciseDeltas, input.hasGesturePhase else {
            return .passThrough
        }

        let isNewPhysicalTouch = input.phase.contains(.mayBegin) || input.phase.contains(.began)
        if isNewPhysicalTouch {
            if !canStartNewGesture {
                reset()
                return .passThrough
            }
            lockState = .undecided(accumX: 0, accumY: 0)
            rawOffset = 0
            visualOffset = 0
            velocityX = 0
            lastSampleTimestamp = input.timestamp
            if input.phase.contains(.mayBegin) && input.deltaX == 0 && input.deltaY == 0 {
                return .passThrough
            }
        }

        switch lockState {
        case .idle:
            // Ignore stray momentum or mid-gesture events without a fresh began/mayBegin.
            return .passThrough

        case .lockedVertical:
            if input.phase.contains(.ended) || input.phase.contains(.cancelled) {
                if input.momentumPhase.isEmpty {
                    // Keep lockedVertical until momentum finishes or a fresh began arrives.
                }
            }
            if input.momentumPhase.contains(.ended) || input.momentumPhase.contains(.cancelled) {
                reset()
            }
            return .passThrough

        case .cooldownMomentum:
            // Consume all momentum tail from a completed horizontal swipe so it can never
            // double-flip or scroll the newly switched note.
            if !input.momentumPhase.isEmpty {
                if input.momentumPhase.contains(.ended) || input.momentumPhase.contains(.cancelled) {
                    reset()
                }
                return .consumeNoOp
            }
            if input.phase.contains(.ended) || input.phase.contains(.cancelled) || input.phase.isEmpty {
                reset()
                return .consumeNoOp
            }
            return .consumeNoOp

        case let .undecided(accumX, accumY):
            if !input.momentumPhase.isEmpty {
                reset()
                return .passThrough
            }
            if input.phase.contains(.ended) || input.phase.contains(.cancelled) {
                reset()
                return .passThrough
            }
            let nextX = accumX + input.deltaX
            let nextY = accumY + input.deltaY
            let absX = abs(nextX)
            let absY = abs(nextY)
            let totalDistance = hypot(nextX, nextY)

            // Fast-path vertical lock when clearly scrolling vertically.
            if absY >= Self.verticalLockThreshold && absX < absY * Self.horizontalSlopeRatio {
                lockState = .lockedVertical
                return .passThrough
            }

            if totalDistance >= Self.diagonalLockDistance || absX >= Self.horizontalLockThreshold {
                if absX >= Self.horizontalLockThreshold && absX >= absY * Self.horizontalSlopeRatio {
                    if canChildScrollHorizontally(nextX) {
                        lockState = .lockedVertical
                        return .passThrough
                    }
                    lockState = .lockedHorizontal
                    rawOffset = nextX
                    updateVelocity(deltaX: input.deltaX, timestamp: input.timestamp)
                    let nextVisual = reduceMotion
                        ? 0
                        : Self.dampedOffset(
                            rawOffset: rawOffset,
                            pageWidth: pageWidth,
                            hasPrevious: hasPrevious,
                            hasNext: hasNext
                        )
                    visualOffset = nextVisual
                    return .updateOffset(nextVisual)
                } else {
                    lockState = .lockedVertical
                    return .passThrough
                }
            }

            lockState = .undecided(accumX: nextX, accumY: nextY)
            // Keep tiny pure-horizontal starts from jiggling subviews while deciding;
            // pass through vertical-leaning starts so vertical scroll has zero lag.
            if absY > 0 && absX < absY * Self.horizontalSlopeRatio {
                return .passThrough
            }
            return absX > 0 ? .consumeNoOp : .passThrough

        case .lockedHorizontal:
            if !input.momentumPhase.isEmpty {
                // Defensive: if momentum arrived without an explicit `.ended` phase,
                // finalize the swipe once and enter cooldown.
                return finishHorizontalGesture(
                    cancelled: false,
                    pageWidth: pageWidth,
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
            }
            if input.phase.contains(.cancelled) {
                return finishHorizontalGesture(
                    cancelled: true,
                    pageWidth: pageWidth,
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
            }
            if input.phase.contains(.ended) {
                if input.deltaX != 0 {
                    rawOffset += input.deltaX
                    updateVelocity(deltaX: input.deltaX, timestamp: input.timestamp)
                }
                return finishHorizontalGesture(
                    cancelled: false,
                    pageWidth: pageWidth,
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
            }

            rawOffset += input.deltaX
            updateVelocity(deltaX: input.deltaX, timestamp: input.timestamp)
            let nextVisual = reduceMotion
                ? 0
                : Self.dampedOffset(
                    rawOffset: rawOffset,
                    pageWidth: pageWidth,
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
            visualOffset = nextVisual
            return .updateOffset(nextVisual)
        }
    }

    private mutating func updateVelocity(deltaX: CGFloat, timestamp: TimeInterval) {
        defer { lastSampleTimestamp = timestamp }
        guard let previousTimestamp = lastSampleTimestamp else { return }
        let dt = timestamp - previousTimestamp
        guard dt > 0.0005, dt < 0.25 else { return }
        let instantVelocity = deltaX / CGFloat(dt)
        velocityX = velocityX * 0.35 + instantVelocity * 0.65
    }

    private mutating func finishHorizontalGesture(
        cancelled: Bool,
        pageWidth: CGFloat,
        hasPrevious: Bool,
        hasNext: Bool
    ) -> Action {
        let finalRaw = rawOffset
        let finalVisual = visualOffset
        let finalVelocity = velocityX

        lockState = .cooldownMomentum
        rawOffset = 0
        visualOffset = 0
        velocityX = 0
        lastSampleTimestamp = nil

        guard !cancelled, finalRaw != 0 else {
            return .cancelToZero
        }

        let direction = finalRaw < 0 ? 1 : -1
        let canMove = direction > 0 ? hasNext : hasPrevious
        guard canMove else {
            return .cancelToZero
        }

        let distance = abs(finalRaw)
        let threshold = Self.commitDistanceThreshold(for: pageWidth)
        let sameVelocityDirection = (finalVelocity > 0 && finalRaw > 0) || (finalVelocity < 0 && finalRaw < 0)
        let meetsFlick = distance >= Self.flickMinDistance
            && sameVelocityDirection
            && abs(finalVelocity) >= Self.flickMinVelocity

        if distance >= threshold || meetsFlick {
            return .commit(direction: direction, releaseOffset: finalVisual)
        }
        return .cancelToZero
    }
}

/// Visual state published to `NotebookView` during interactive horizontal page swipes.
///
/// Animations are driven explicitly on a 60Hz RunLoop timer rather than SwiftUI's
/// `withAnimation`, because `NativeTextViewWrapper` (`NSViewRepresentable`) jumps
/// immediately on implicit SwiftUI animations while pure SwiftUI neighbor previews
/// interpolate — explicit per-frame offsets keep both pages locked side-by-side
/// with zero overlap.
@MainActor
final class NoteSwipePresentationState: ObservableObject {
    static let pageGap: CGFloat = 12
    static let settleDuration: TimeInterval = 0.22
    static let cancelDuration: TimeInterval = 0.20

    @Published var visualOffset: CGFloat = 0
    @Published var isInteracting: Bool = false
    /// Non-nil only during the brief post-commit settle glide so the outgoing page
    /// finishes sliding offscreen smoothly while the incoming real page glides to 0.
    @Published var outgoingPageForSettle: NotebookPage? = nil
    /// +1 when swiping to next page (outgoing leaves left), -1 when swiping to previous page (outgoing leaves right).
    @Published var settleDirection: Int = 0

    nonisolated(unsafe) private var animationTimer: Timer?
    private var animationStartTime: TimeInterval = 0
    private var animationDuration: TimeInterval = 0
    private var animationStartOffset: CGFloat = 0

    deinit {
        animationTimer?.invalidate()
    }

    func updateInteractiveOffset(_ offset: CGFloat) {
        stopAnimationTimer()
        if outgoingPageForSettle != nil {
            outgoingPageForSettle = nil
            settleDirection = 0
        }
        isInteracting = true
        visualOffset = offset
    }

    func animateCancelToZero(reduceMotion: Bool) {
        stopAnimationTimer()
        isInteracting = false
        outgoingPageForSettle = nil
        settleDirection = 0
        if reduceMotion || abs(visualOffset) <= 0.5 {
            visualOffset = 0
            return
        }
        startEaseOutToZero(from: visualOffset, duration: Self.cancelDuration)
    }

    func animateCommitTransition(
        outgoingPage: NotebookPage,
        direction: Int,
        releaseOffset: CGFloat,
        pageWidth: CGFloat,
        reduceMotion: Bool
    ) {
        stopAnimationTimer()
        isInteracting = false
        guard !reduceMotion else {
            outgoingPageForSettle = nil
            settleDirection = 0
            visualOffset = 0
            return
        }

        let stride = max(pageWidth, 1) + Self.pageGap
        // Place the newly active page at the exact x where its neighbor preview sat at release.
        let startOffset = releaseOffset + CGFloat(direction) * stride
        outgoingPageForSettle = outgoingPage
        settleDirection = direction
        visualOffset = startOffset
        startEaseOutToZero(from: startOffset, duration: Self.settleDuration)
    }

    func resetImmediately() {
        stopAnimationTimer()
        isInteracting = false
        outgoingPageForSettle = nil
        settleDirection = 0
        visualOffset = 0
    }

    private func startEaseOutToZero(from startOffset: CGFloat, duration: TimeInterval) {
        guard duration > 0, abs(startOffset) > 0.5 else {
            visualOffset = 0
            outgoingPageForSettle = nil
            settleDirection = 0
            return
        }
        animationStartTime = ProcessInfo.processInfo.systemUptime
        animationDuration = duration
        animationStartOffset = startOffset

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepAnimation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stepAnimation() {
        let elapsed = ProcessInfo.processInfo.systemUptime - animationStartTime
        let progress = min(max(elapsed / animationDuration, 0), 1)
        if progress >= 1 {
            stopAnimationTimer()
            visualOffset = 0
            outgoingPageForSettle = nil
            settleDirection = 0
            return
        }
        // Cubic ease-out: 1 - (1 - t)^3
        let inv = 1 - progress
        let eased = 1 - inv * inv * inv
        visualOffset = animationStartOffset * CGFloat(1 - eased)
    }

    private func stopAnimationTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }
}

/// Helper to detect whether a view under a window point belongs to a horizontally scrollable
/// `NSScrollView` that can still scroll in the swipe's horizontal direction.
@MainActor
enum HorizontalScrollProbe {
    static func canScrollHorizontally(
        at locationInWindow: NSPoint,
        in rootView: NSView?,
        deltaX: CGFloat
    ) -> Bool {
        guard let rootView, abs(deltaX) > 0.001 else { return false }
        let localPoint = rootView.convert(locationInWindow, from: nil)
        guard var current = rootView.hitTest(localPoint) else { return false }

        while true {
            if let scrollView = current as? NSScrollView,
               scrollViewCanScrollHorizontally(scrollView, deltaX: deltaX) {
                return true
            }
            if current === rootView {
                break
            }
            guard let parent = current.superview else { break }
            current = parent
        }
        return false
    }

    static func scrollViewCanScrollHorizontally(
        _ scrollView: NSScrollView,
        deltaX: CGFloat
    ) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let clipBounds = scrollView.contentView.bounds
        let insets = scrollView.contentInsets
        let docWidth = documentView.frame.width
        let minX = -insets.left
        let maxX = max(minX, docWidth - clipBounds.width + insets.right)
        guard maxX - minX > 1.0 else { return false }

        let currentX = clipBounds.origin.x
        // AppKit scrolling: negative deltaX scrolls viewport right (toward maxX);
        // positive deltaX scrolls viewport left (toward minX).
        if deltaX < 0 {
            return currentX < maxX - 1.0
        } else {
            return currentX > minX + 1.0
        }
    }
}
