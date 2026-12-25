import CoreGraphics
import Foundation

enum RightEdgeDockPhase: Equatable, Sendable {
    case collapsed
    case revealing
    case revealed
    case collapsing
}

enum RightEdgeCollapseReason: Equatable, Sendable {
    case hoverLeave
    case explicit
}

struct RightEdgeSpringParameters: Equatable, Sendable {
    let mass: Double
    let dampingRatio: Double
    let naturalFrequency: Double

    /// Near-critically damped reveal spring (~0.32s perceived settle, virtually zero overshoot).
    static let reveal = RightEdgeSpringParameters(
        mass: 1.0,
        dampingRatio: 0.96,
        naturalFrequency: 19.0
    )

    /// Critically damped collapse spring (~0.26s perceived settle, strictly zero undershoot).
    static let collapse = RightEdgeSpringParameters(
        mass: 1.0,
        dampingRatio: 1.0,
        naturalFrequency: 23.0
    )
}

/// Deterministic, interruptible 4-state spring motion model for right-edge docking.
///
/// `progress == 0` means fully collapsed (panel and left shadow completely clipped off
/// the right edge); `progress == 1` means fully revealed (`CATransform3DIdentity`).
struct RightEdgeDockMotion: Equatable, Sendable {
    static let hoverEnterDelay: TimeInterval = 0.14
    static let leaveGraceDelay: TimeInterval = 0.35
    static let handleFadeEndProgress: CGFloat = 0.25
    static let handleRetractOffset: CGFloat = 5.0
    static let maxStepDt: TimeInterval = 1.0 / 30.0
    static let positionEpsilon: Double = 0.0015
    static let velocityEpsilon: Double = 0.008

    private(set) var phase: RightEdgeDockPhase = .collapsed
    private(set) var progress: Double = 0.0
    private(set) var velocity: Double = 0.0

    var targetProgress: Double {
        switch phase {
        case .collapsed, .collapsing:
            return 0.0
        case .revealing, .revealed:
            return 1.0
        }
    }

    var isAnimating: Bool {
        phase == .revealing || phase == .collapsing
    }

    var isVisibleOnScreen: Bool {
        phase != .collapsed
    }

    /// Continuous alpha for the edge handle linked to `progress ∈ [0, 0.25]`.
    var handleAlpha: CGFloat {
        let clamped = min(max(CGFloat(progress), 0), 1)
        if clamped >= Self.handleFadeEndProgress {
            return 0
        }
        return 1 - (clamped / Self.handleFadeEndProgress)
    }

    /// True whenever the handle window should be ordered in (alpha > 0).
    var shouldShowHandleWindow: Bool {
        handleAlpha > 0.001
    }

    /// Subtle rightward tuck (0 -> `handleRetractOffset`) as the handle yields to the panel.
    var handleHorizontalShift: CGFloat {
        let clamped = min(max(CGFloat(progress), 0), 1)
        let ratio = min(clamped / Self.handleFadeEndProgress, 1)
        return ratio * Self.handleRetractOffset
    }

    /// Horizontal translation (`tx >= 0`) applied to the panel's GPU content layer inside
    /// the right-clipped fixed host window.
    func drawerTranslationX(travelDistance: CGFloat) -> CGFloat {
        if phase == .revealed {
            return 0
        }
        let clamped = min(max(CGFloat(progress), 0), 1)
        return (1 - clamped) * max(travelDistance, 0)
    }

    mutating func beginReveal() {
        switch phase {
        case .revealed:
            progress = 1.0
            velocity = 0.0
        case .revealing:
            break
        case .collapsed, .collapsing:
            // Preserve exact current `progress` and `velocity` for seamless mid-flight reversal.
            phase = .revealing
        }
    }

    mutating func beginCollapse() {
        switch phase {
        case .collapsed:
            progress = 0.0
            velocity = 0.0
        case .collapsing:
            break
        case .revealed, .revealing:
            // Preserve exact current `progress` and `velocity` for seamless mid-flight reversal.
            phase = .collapsing
        }
    }

    mutating func beginCollapse(fromProgress initialProgress: Double) {
        let clamped = min(max(initialProgress, 0.0), 1.0)
        if clamped <= Self.positionEpsilon {
            snapCollapsed()
            return
        }
        progress = clamped
        velocity = 0.0
        phase = .collapsing
    }

    mutating func snapRevealed() {
        phase = .revealed
        progress = 1.0
        velocity = 0.0
    }

    mutating func snapCollapsed() {
        phase = .collapsed
        progress = 0.0
        velocity = 0.0
    }

    mutating func setProgressForTesting(_ newProgress: Double, phase newPhase: RightEdgeDockPhase) {
        progress = newProgress
        phase = newPhase
        if newPhase == .collapsed || newPhase == .revealed {
            velocity = 0
        }
    }

    /// Advances the spring analytically by `dt` seconds (clamped to `maxStepDt`).
    /// Returns `true` when the phase transitions to `.revealed` or `.collapsed` on this step.
    @discardableResult
    mutating func step(dt rawDt: TimeInterval) -> Bool {
        guard isAnimating else { return false }
        let dt = min(max(rawDt, 0), Self.maxStepDt)
        guard dt > 0 else { return false }

        let target = targetProgress
        let params: RightEdgeSpringParameters = (phase == .revealing) ? .reveal : .collapse
        let omega = params.naturalFrequency / sqrt(max(params.mass, 0.0001))
        let zeta = params.dampingRatio

        let x0 = progress - target
        let v0 = velocity

        let nextX: Double
        let nextV: Double

        if abs(zeta - 1.0) < 1e-6 {
            // Critically damped analytical solution:
            // x(t) = (x0 + (v0 + omega*x0)*t) * e^(-omega*t)
            let decay = exp(-omega * dt)
            let c1 = x0
            let c2 = v0 + omega * x0
            nextX = (c1 + c2 * dt) * decay
            nextV = (c2 - omega * (c1 + c2 * dt)) * decay
        } else if zeta < 1.0 {
            // Underdamped analytical solution:
            // x(t) = e^(-zeta*omega*t) * (A*cos(wd*t) + B*sin(wd*t))
            let wd = omega * sqrt(1.0 - zeta * zeta)
            let decay = exp(-zeta * omega * dt)
            let cosTerm = cos(wd * dt)
            let sinTerm = sin(wd * dt)
            let a = x0
            let b = (v0 + zeta * omega * x0) / wd
            nextX = decay * (a * cosTerm + b * sinTerm)
            nextV = decay * ((b * wd - a * zeta * omega) * cosTerm - (a * wd + b * zeta * omega) * sinTerm)
        } else {
            // Overdamped analytical solution.
            let root = sqrt(zeta * zeta - 1.0)
            let r1 = -omega * (zeta - root)
            let r2 = -omega * (zeta + root)
            let c1 = (v0 - r2 * x0) / (r1 - r2)
            let c2 = x0 - c1
            let e1 = exp(r1 * dt)
            let e2 = exp(r2 * dt)
            nextX = c1 * e1 + c2 * e2
            nextV = c1 * r1 * e1 + c2 * r2 * e2
        }

        progress = target + nextX
        velocity = nextV

        if abs(progress - target) <= Self.positionEpsilon && abs(velocity) <= Self.velocityEpsilon {
            progress = target
            velocity = 0.0
            phase = (phase == .revealing) ? .revealed : .collapsed
            return true
        }

        return false
    }
}
