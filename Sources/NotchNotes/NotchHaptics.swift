import AppKit

/// Restraint-first Force Touch trackpad haptic feedback helper.
/// Automatically no-ops on non-Force Touch hardware and external mice.
@MainActor
enum NotchHaptics {
    enum Event: Equatable, Sendable {
        case snapTargetHit
        case edgeDockTargetHit
        case detachToFloating
        case swipeCommit
        case swipeBoundary
        case heroTodoTear
        case printTearOff
        case restSkipCompleted

        var feedbackPattern: NSHapticFeedbackManager.FeedbackPattern {
            switch self {
            case .snapTargetHit, .edgeDockTargetHit, .swipeCommit, .printTearOff:
                return .alignment
            case .detachToFloating, .heroTodoTear, .restSkipCompleted:
                return .levelChange
            case .swipeBoundary:
                return .generic
            }
        }
    }

    static var observerForTesting: ((Event) -> Void)?

    static func perform(_ event: Event) {
        observerForTesting?(event)
        NSHapticFeedbackManager.defaultPerformer.perform(
            event.feedbackPattern,
            performanceTime: .default
        )
    }
}
