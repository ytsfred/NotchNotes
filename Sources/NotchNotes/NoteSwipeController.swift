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

/// Deterministic, velocity-preserving, critically-damped analytical spring targeting `0`.
///
/// Mirrors `RightEdgeDockMotion`'s closed-form spring solver so `CADisplayLink` ticks at any
/// refresh rate (60Hz / 120Hz ProMotion / external displays) continue seamlessly from finger
/// release velocity with zero hesitation and zero overshoot.
struct NoteSwipeSpringMotion: Equatable, Sendable {
    static let baseOmega: Double = 25.0
    static let maxOmega: Double = 46.0
    static let maxStepDt: TimeInterval = 1.0 / 30.0
    static let positionEpsilon: CGFloat = 0.25
    static let velocityEpsilon: CGFloat = 4.0

    private(set) var isAnimating: Bool = false
    private(set) var position: CGFloat = 0
    private(set) var velocity: CGFloat = 0
    private var omega: Double = baseOmega

    mutating func start(from startPosition: CGFloat, initialVelocity: CGFloat) {
        let x0 = Double(startPosition)
        guard abs(x0) > Double(Self.positionEpsilon) else {
            stopAndSnapZero()
            return
        }
        var v0 = Double(initialVelocity.isFinite ? initialVelocity : 0)
        // Pick omega >= |v0| / |x0| when moving toward 0 so the critically-damped curve
        // preserves exact finger release velocity x'(0) == v0 with strictly zero overshoot.
        var resolvedOmega = Self.baseOmega
        if v0 * x0 < 0 {
            let needed = abs(v0) / max(abs(x0), 20.0)
            resolvedOmega = min(max(Self.baseOmega, needed), Self.maxOmega)
            let maxZeroOvershootSpeed = resolvedOmega * abs(x0)
            if abs(v0) > maxZeroOvershootSpeed {
                v0 = (v0 >= 0 ? 1 : -1) * maxZeroOvershootSpeed
            }
        } else {
            v0 = min(max(v0, -2400), 2400)
        }

        isAnimating = true
        position = CGFloat(x0)
        velocity = CGFloat(v0)
        omega = resolvedOmega
    }

    mutating func stopKeepingPosition() -> (position: CGFloat, velocity: CGFloat) {
        let snapshot = (position, velocity)
        isAnimating = false
        velocity = 0
        return snapshot
    }

    mutating func stopAndSnapZero() {
        isAnimating = false
        position = 0
        velocity = 0
        omega = Self.baseOmega
    }

    /// Advances the spring analytically by `dt` seconds. Returns `true` when settled at `0`.
    @discardableResult
    mutating func step(dt rawDt: TimeInterval) -> Bool {
        guard isAnimating else { return false }
        let dt = min(max(rawDt, 0), Self.maxStepDt)
        guard dt > 0 else { return false }

        let x0 = Double(position)
        let v0 = Double(velocity)
        let decay = exp(-omega * dt)
        let c1 = x0
        let c2 = v0 + omega * x0
        let nextX = (c1 + c2 * dt) * decay
        let nextV = (c2 - omega * (c1 + c2 * dt)) * decay

        position = CGFloat(nextX)
        velocity = CGFloat(nextV)

        if abs(position) <= Self.positionEpsilon && abs(velocity) <= Self.velocityEpsilon {
            stopAndSnapZero()
            return true
        }
        return false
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
        case undecided(accumX: CGFloat, accumY: CGFloat, caughtOrigin: CGFloat?)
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
        case commit(direction: Int, releaseOffset: CGFloat, releaseVelocityX: CGFloat)
        /// Gesture ended below threshold or at boundary: spring back to 0 continuing from `releaseVelocityX`.
        case cancelToZero(releaseVelocityX: CGFloat)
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
    /// Non-nil when the current horizontal gesture caught a mid-flight settle animation.
    private var caughtOriginOffset: CGFloat?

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
        caughtOriginOffset = nil
    }

    mutating func handle(
        _ input: NoteScrollEventInput,
        pageWidth: CGFloat,
        hasPrevious: Bool,
        hasNext: Bool,
        reduceMotion: Bool,
        canStartNewGesture: Bool,
        activeSettleOffset: CGFloat? = nil,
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
            let caught: CGFloat? = {
                guard let activeSettleOffset, !reduceMotion, abs(activeSettleOffset) > 0.5 else {
                    return nil
                }
                return activeSettleOffset
            }()
            lockState = .undecided(accumX: 0, accumY: 0, caughtOrigin: caught)
            caughtOriginOffset = caught
            rawOffset = caught ?? 0
            visualOffset = caught ?? 0
            velocityX = 0
            lastSampleTimestamp = input.timestamp
            if input.phase.contains(.mayBegin) && input.deltaX == 0 && input.deltaY == 0 {
                if let caught {
                    // Freeze the mid-flight glide right under the fingers with zero jump.
                    return .updateOffset(caught)
                }
                return .passThrough
            }
        }

        switch lockState {
        case .idle:
            return .passThrough

        case .lockedVertical:
            if input.momentumPhase.contains(.ended) || input.momentumPhase.contains(.cancelled) {
                reset()
            }
            return .passThrough

        case .cooldownMomentum:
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

        case let .undecided(accumX, accumY, caughtOrigin):
            if !input.momentumPhase.isEmpty {
                reset()
                return .passThrough
            }
            if input.phase.contains(.ended) || input.phase.contains(.cancelled) {
                reset()
                if caughtOrigin != nil {
                    return .cancelToZero(releaseVelocityX: 0)
                }
                return .passThrough
            }
            let nextX = accumX + input.deltaX
            let nextY = accumY + input.deltaY
            let absX = abs(nextX)
            let absY = abs(nextY)
            let totalDistance = hypot(nextX, nextY)

            if absY >= Self.verticalLockThreshold && absX < absY * Self.horizontalSlopeRatio {
                lockState = .lockedVertical
                caughtOriginOffset = nil
                return .passThrough
            }

            if totalDistance >= Self.diagonalLockDistance || absX >= Self.horizontalLockThreshold {
                if absX >= Self.horizontalLockThreshold && absX >= absY * Self.horizontalSlopeRatio {
                    if caughtOrigin == nil && canChildScrollHorizontally(nextX) {
                        lockState = .lockedVertical
                        return .passThrough
                    }
                    lockState = .lockedHorizontal
                    caughtOriginOffset = caughtOrigin
                    rawOffset = (caughtOrigin ?? 0) + nextX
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
                    caughtOriginOffset = nil
                    return .passThrough
                }
            }

            lockState = .undecided(accumX: nextX, accumY: nextY, caughtOrigin: caughtOrigin)
            if absY > 0 && absX < absY * Self.horizontalSlopeRatio {
                return .passThrough
            }
            if let caughtOrigin {
                // Keep page smoothly tracking tiny horizontal movement while deciding.
                let liveVisual = Self.dampedOffset(
                    rawOffset: caughtOrigin + nextX,
                    pageWidth: pageWidth,
                    hasPrevious: hasPrevious,
                    hasNext: hasNext
                )
                visualOffset = liveVisual
                return .updateOffset(liveVisual)
            }
            return absX > 0 ? .consumeNoOp : .passThrough

        case .lockedHorizontal:
            if !input.momentumPhase.isEmpty {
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
        let caughtOriginOffset = self.caughtOriginOffset

        lockState = .cooldownMomentum
        rawOffset = 0
        visualOffset = 0
        velocityX = 0
        lastSampleTimestamp = nil
        self.caughtOriginOffset = nil

        guard !cancelled, finalRaw != 0 else {
            return .cancelToZero(releaseVelocityX: finalVelocity)
        }

        if let origin = caughtOriginOffset {
            let gestureDelta = finalRaw - origin
            let gestureDistance = abs(gestureDelta)
            let threshold = Self.commitDistanceThreshold(for: pageWidth)
            let sameVelocityAsDelta = (finalVelocity > 0 && gestureDelta > 0) || (finalVelocity < 0 && gestureDelta < 0)
            let meetsGestureFlick = gestureDistance >= Self.flickMinDistance
                && sameVelocityAsDelta
                && abs(finalVelocity) >= Self.flickMinVelocity

            // 1. Deliberate rapid consecutive swipe or decisive reversal during mid-flight catch.
            if gestureDelta != 0 && (gestureDistance >= threshold || meetsGestureFlick) {
                let direction = gestureDelta < 0 ? 1 : -1
                let canMove = direction > 0 ? hasNext : hasPrevious
                if canMove {
                    return .commit(direction: direction, releaseOffset: finalVisual, releaseVelocityX: finalVelocity)
                }
                return .cancelToZero(releaseVelocityX: finalVelocity)
            }

            // 2. Gentle catch / hold / nudge: settle to whichever page is closer after 80ms lookahead.
            let projected = finalRaw + finalVelocity * 0.08
            let direction = projected < 0 ? 1 : -1
            let canMove = direction > 0 ? hasNext : hasPrevious
            if canMove && abs(projected) >= max(pageWidth * 0.48, 160) {
                return .commit(direction: direction, releaseOffset: finalVisual, releaseVelocityX: finalVelocity)
            }
            return .cancelToZero(releaseVelocityX: finalVelocity)
        }

        let direction = finalRaw < 0 ? 1 : -1
        let canMove = direction > 0 ? hasNext : hasPrevious
        guard canMove else {
            return .cancelToZero(releaseVelocityX: finalVelocity)
        }

        let distance = abs(finalRaw)
        let threshold = Self.commitDistanceThreshold(for: pageWidth)
        let sameVelocityDirection = (finalVelocity > 0 && finalRaw > 0) || (finalVelocity < 0 && finalRaw < 0)
        let meetsFlick = distance >= Self.flickMinDistance
            && sameVelocityDirection
            && abs(finalVelocity) >= Self.flickMinVelocity

        if distance >= threshold || meetsFlick {
            return .commit(direction: direction, releaseOffset: finalVisual, releaseVelocityX: finalVelocity)
        }
        return .cancelToZero(releaseVelocityX: finalVelocity)
    }
}

/// Visual state published to `NotebookView` during interactive horizontal page swipes.
///
/// Driven by `NotchPanelController`'s screen-refresh-synced `CADisplayLink` via
/// `NoteSwipeSpringMotion` so interactive drag, velocity-preserving release glide,
/// and mid-flight catch share one continuous pixel coordinate with zero overlap or jump.
@MainActor
final class NoteSwipePresentationState: ObservableObject {
    static let pageGap: CGFloat = 12

    @Published var visualOffset: CGFloat = 0
    @Published var isInteracting: Bool = false
    @Published var isAnimatingSettle: Bool = false
    /// High-DPI Retina snapshot rendered by the real offscreen editor / GoalPageView.
    /// During interactive drag: holds the incoming neighbor page on `incomingSide`.
    /// During commit settle: holds the incoming page gliding smoothly into `0` while
    /// the real view finishes laying out underneath.
    @Published var incomingSnapshot: NSImage? = nil
    /// `+1` = peeking on the right (next page), `-1` = peeking on the left (previous page), `0` = none.
    @Published var incomingSide: Int = 0
    /// High-DPI live capture of the outgoing page taken right before commit (exact scroll position).
    @Published var outgoingSnapshot: NSImage? = nil
    /// `+1` when swiping to next page (outgoing leaves left), `-1` when swiping to previous page.
    @Published var settleDirection: Int = 0

    /// Weak anchor to the live active page container NSView for pixel-exact outgoing capture.
    weak var livePageContainerView: NSView?

    private(set) var spring = NoteSwipeSpringMotion()
    var onSettleCompleted: (() -> Void)?

    var isActive: Bool {
        isInteracting || isAnimatingSettle || abs(visualOffset) > 0.5
    }

    var isShowingSettleSnapshots: Bool {
        outgoingSnapshot != nil && incomingSnapshot != nil && settleDirection != 0 && (isAnimatingSettle || abs(visualOffset) > 0.5)
    }

    func catchMidFlight() -> CGFloat? {
        guard isAnimatingSettle, abs(visualOffset) > 0.5 else { return nil }
        let (caughtPos, _) = spring.stopKeepingPosition()
        isAnimatingSettle = false
        isInteracting = true
        visualOffset = caughtPos
        return caughtPos
    }

    func updateInteractiveOffset(
        _ offset: CGFloat,
        incomingSnapshotProvider: (_ side: Int) -> NSImage?
    ) {
        _ = spring.stopKeepingPosition()
        isAnimatingSettle = false
        isInteracting = true
        visualOffset = offset

        // If the user caught a post-commit settle glide and dragged all the way across 0
        // onto the opposite side, drop the old settle snapshots so we smoothly transition
        // into live-page + opposite-neighbor drag mode without any jump.
        if outgoingSnapshot != nil && settleDirection != 0 {
            let sameSideAsSettle = (settleDirection > 0 && offset > 0) || (settleDirection < 0 && offset < 0)
            if !sameSideAsSettle {
                outgoingSnapshot = nil
                settleDirection = 0
                incomingSnapshot = nil
                incomingSide = 0
            }
        }

        // In normal interactive drag mode, ensure the neighbor snapshot for the exposed side is loaded.
        if outgoingSnapshot == nil {
            let neededSide: Int = offset < -0.5 ? 1 : (offset > 0.5 ? -1 : 0)
            if neededSide == 0 {
                if incomingSide != 0 {
                    incomingSide = 0
                    incomingSnapshot = nil
                }
            } else if incomingSide != neededSide || incomingSnapshot == nil {
                incomingSide = neededSide
                incomingSnapshot = incomingSnapshotProvider(neededSide)
            }
        }
    }

    /// Starts the critically-damped bounce-back / settle-to-0 spring continuing from `releaseVelocityX`.
    /// Returns `true` if a `CADisplayLink` should run to animate to 0.
    @discardableResult
    func beginSpringToZero(
        initialVelocityX: CGFloat,
        reduceMotion: Bool
    ) -> Bool {
        isInteracting = false
        if reduceMotion || abs(visualOffset) <= NoteSwipeSpringMotion.positionEpsilon {
            finishAtZero(notify: true)
            return false
        }
        spring.start(from: visualOffset, initialVelocity: initialVelocityX)
        isAnimatingSettle = spring.isAnimating
        if !isAnimatingSettle {
            finishAtZero(notify: true)
        }
        return isAnimatingSettle
    }

    /// Starts the post-commit glide continuing seamlessly from finger release position & velocity.
    /// Returns `true` if a `CADisplayLink` should run to animate to 0.
    @discardableResult
    func beginCommitGlide(
        outgoingSnapshot: NSImage?,
        incomingSnapshot: NSImage?,
        direction: Int,
        releaseOffset: CGFloat,
        releaseVelocityX: CGFloat,
        pageWidth: CGFloat,
        reduceMotion: Bool
    ) -> Bool {
        isInteracting = false
        guard !reduceMotion else {
            finishAtZero(notify: true)
            return false
        }

        let stride = max(pageWidth, 1) + Self.pageGap
        // Place the newly active page at the exact x where its neighbor preview sat at release.
        let startOffset = releaseOffset + CGFloat(direction) * stride
        self.outgoingSnapshot = outgoingSnapshot
        self.incomingSnapshot = incomingSnapshot
        self.incomingSide = 0
        self.settleDirection = direction
        self.visualOffset = startOffset

        spring.start(from: startOffset, initialVelocity: releaseVelocityX)
        isAnimatingSettle = spring.isAnimating
        if !isAnimatingSettle {
            finishAtZero(notify: true)
        }
        return isAnimatingSettle
    }

    /// Advances the spring by `dt`. Returns `true` when settled and the display link can stop.
    @discardableResult
    func stepSpring(dt: TimeInterval) -> Bool {
        guard isAnimatingSettle else { return true }
        let settled = spring.step(dt: dt)
        if settled {
            finishAtZero(notify: true)
            return true
        }
        visualOffset = spring.position
        return false
    }

    func resetImmediately() {
        spring.stopAndSnapZero()
        isInteracting = false
        isAnimatingSettle = false
        outgoingSnapshot = nil
        incomingSnapshot = nil
        incomingSide = 0
        settleDirection = 0
        visualOffset = 0
    }

    private func finishAtZero(notify: Bool) {
        spring.stopAndSnapZero()
        isInteracting = false
        isAnimatingSettle = false
        outgoingSnapshot = nil
        incomingSnapshot = nil
        incomingSide = 0
        settleDirection = 0
        visualOffset = 0
        if notify {
            onSettleCompleted?()
        }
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
