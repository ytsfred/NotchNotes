import AppKit
import SwiftUI

enum GoalPageConstants {
    static let dotID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
}

/// Hand-drawn gold brush underline matching the approved prototype's SVG curve:
/// `M2 7 C52 3 120 7 170 6 S260 3 298 5` in a 300×11 coordinate space.
struct GoalUnderlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 1, rect.height > 0 else { return Path() }
        let sx = rect.width / 300.0
        let sy = rect.height / 11.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(2, 7))
        path.addCurve(to: pt(170, 6), control1: pt(52, 3), control2: pt(120, 7))
        // Smooth cubic reflection of (120, 7) across (170, 6) is (220, 5)
        path.addCurve(to: pt(298, 5), control1: pt(220, 5), control2: pt(260, 3))
        return path
    }
}

/// Temporary Commit 1 shell of GoalPageView with all Goal-title & write-animation code removed.
/// Commit 2 replaces this with the full Today page layout, inline editing, stealth caret & IME handling.
struct GoalPageView: View {
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var drawerState: DrawerState
    let size: CGSize

    @Environment(\.notchPalette) private var palette
    @State private var editBridge = TodayPageEditBridge()

    private var strings: AppStrings { settingsStore.strings }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(goalStore.undoneTodos) { item in
                    HStack(spacing: 12) {
                        Button {
                            goalStore.completeTodo(id: item.id)
                        } label: {
                            Circle()
                                .strokeBorder(palette.goalUnderlineStroke, lineWidth: 1.8)
                                .frame(width: 19, height: 19)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(strings.todayCompleteAction(item.text))

                        Text(item.text)
                            .foregroundStyle(palette.goalTodoText)
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 18)
            .frame(width: size.width, alignment: .leading)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear {
            drawerState.registerTodayEditHandlers(
                owner: editBridge,
                commit: {},
                cancel: { false },
                focusDefault: {}
            )
        }
        .onDisappear {
            drawerState.unregisterTodayEditHandlers(owner: editBridge)
        }
    }
}

@MainActor
private final class TodayPageEditBridge {}

final class GoalRowNSTextView: NSTextView {
    var onDidBecomeFirstResponder: ((_ isProgrammatic: Bool) -> Void)?
    var onDidMoveToWindow: (() -> Void)?
    var isProgrammaticFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onDidBecomeFirstResponder?(isProgrammaticFocus)
        }
        return ok
    }
}
