import AppKit
import SwiftUI

enum GoalPageConstants {
    static let dotID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
}

enum TodayTextRole: Equatable {
    case hero
    case secondary
    case addRow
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

/// All-done underline matching the prototype's `.clear svg` (`M3 7 C30 3 62 9 117 5` in 120×12).
struct TodayAllDoneUnderlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 1, rect.height > 0 else { return Path() }
        let sx = rect.width / 120.0
        let sy = rect.height / 12.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(3, 7))
        path.addCurve(to: pt(117, 5), control1: pt(30, 3), control2: pt(62, 9))
        return path
    }
}

struct TodayLayoutMetrics: Equatable {
    let isCompact: Bool
    let horizontalPadding: CGFloat
    let topPadding: CGFloat
    let heroFontSize: CGFloat
    let heroLineHeight: CGFloat
    let heroRingSize: CGFloat
    let heroRingTopOffset: CGFloat
    let heroGap: CGFloat
    let restTopMargin: CGFloat
    let restLeadingOffset: CGFloat
    let restRowSpacing: CGFloat
    let restFontSize: CGFloat
    let restLineHeight: CGFloat
    let restRingSize: CGFloat
    let restGap: CGFloat
    let footerReservedHeight: CGFloat

    init(size: CGSize, hasDoneItems: Bool) {
        let compact = size.width < 460
        self.isCompact = compact
        self.horizontalPadding = compact ? 20 : 26
        self.topPadding = compact ? 12 : 14
        self.heroFontSize = compact ? 27 : 33
        self.heroLineHeight = ceil((compact ? 27.0 : 33.0) * 1.36)
        self.heroRingSize = compact ? 23 : 26
        self.heroRingTopOffset = compact ? 7 : 10
        self.heroGap = compact ? 13 : 15
        self.restTopMargin = compact ? 18 : 22
        // Optical alignment: hero ring center = 13 (compact 11.5); small ring = 19 -> leading offset ~3pt
        self.restLeadingOffset = compact ? 2 : 3
        self.restRowSpacing = 11
        self.restFontSize = compact ? 16 : 17
        self.restLineHeight = ceil((compact ? 16.0 : 17.0) * 1.4)
        self.restRingSize = 19
        self.restGap = compact ? 15 : 18
        self.footerReservedHeight = hasDoneItems ? 36 : 12
    }

    func heroTextWidth(for containerWidth: CGFloat) -> CGFloat {
        max(120, containerWidth - horizontalPadding * 2 - heroRingSize - heroGap)
    }

    func restTextWidth(for containerWidth: CGFloat) -> CGFloat {
        max(120, containerWidth - horizontalPadding * 2 - restLeadingOffset - restRingSize - restGap)
    }
}

struct GoalPageView: View {
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var drawerState: DrawerState
    let size: CGSize

    @Environment(\.notchPalette) private var palette
    @StateObject private var editController = TodayPageEditController()
    @State private var addRowDraft: String = ""
    @State private var showingCompletedList = false
    @State private var lastHandledFocusRequestID = 0
    @State private var isFooterHovered = false
    @State private var heroMeasuredWidth: CGFloat = 0

    private var strings: AppStrings { settingsStore.strings }

    private var metrics: TodayLayoutMetrics {
        TodayLayoutMetrics(size: size, hasDoneItems: goalStore.hasDoneTodos)
    }

    private var heroFont: NSFont {
        EditorFontResolver.resolveGoalTitleNSFont(size: metrics.heroFontSize)
    }

    private var secondaryFont: NSFont {
        if settingsStore.editorFontStyle == .handwritten {
            return EditorFontResolver.resolveGoalTitleNSFont(size: metrics.restFontSize)
        }
        return NSFont.systemFont(ofSize: max(14.5, metrics.restFontSize - 1.5), weight: .regular)
    }

    private var addRowPlaceholder: String {
        goalStore.hasUndoneTodos ? strings.todayAddAnotherPlaceholder : strings.todayAddFirstPlaceholder
    }

    var body: some View {
        let undone = goalStore.undoneTodos
        let done = goalStore.doneTodos
        let currentMetrics = metrics

        ZStack(alignment: .bottomLeading) {
            if showingCompletedList {
                completedListContent(done: done, metrics: currentMetrics)
            } else {
                activeListContent(undone: undone, done: done, metrics: currentMetrics)
            }

            if !showingCompletedList && undone.isEmpty && !done.isEmpty {
                allDoneOverlay
                    .allowsHitTesting(false)
            }

            if !done.isEmpty {
                completedFooterButton(doneCount: done.count, metrics: currentMetrics)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear {
            drawerState.registerTodayEditHandlers(
                owner: editController,
                commit: { [editController] in editController.commitPendingEdits() },
                cancel: { [editController] in editController.cancelActiveEdit() },
                focusDefault: {
                    handlePendingFocusRequestIfNeeded()
                }
            )
            handlePendingFocusRequestIfNeeded()
        }
        .onDisappear {
            editController.commitPendingEdits()
            drawerState.unregisterTodayEditHandlers(owner: editController)
        }
        .onChange(of: drawerState.goalFocusRequestID) { _, _ in
            handlePendingFocusRequestIfNeeded()
        }
        .onChange(of: goalStore.doneTodos.count) { _, newCount in
            if newCount == 0 && showingCompletedList {
                showingCompletedList = false
            }
        }
    }

    // MARK: - Main Undone List

    @ViewBuilder
    private func activeListContent(
        undone: [GoalTodoItem],
        done: [GoalTodoItem],
        metrics: TodayLayoutMetrics
    ) -> some View {
        let hero = undone.first
        let secondary = Array(undone.dropFirst())
        let heroAvailWidth = metrics.heroTextWidth(for: size.width)
        let restAvailWidth = metrics.restTextWidth(for: size.width)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if let hero {
                    TodayHeroRowView(
                        item: hero,
                        font: heroFont,
                        lineHeight: metrics.heroLineHeight,
                        ringSize: metrics.heroRingSize,
                        ringTopOffset: metrics.heroRingTopOffset,
                        gap: metrics.heroGap,
                        availableWidth: heroAvailWidth,
                        strings: strings,
                        editController: editController,
                        onTextChange: { next in
                            goalStore.updateTodoText(next, for: hero.id, persistImmediately: false)
                        },
                        onCommitText: { committed in
                            goalStore.updateTodoText(committed, for: hero.id, persistImmediately: true)
                        },
                        onEnter: {
                            editController.focusAddRow(stealthCaret: false)
                        },
                        onComplete: {
                            editController.commitPendingEdits(excludingTodoID: hero.id)
                            goalStore.completeTodo(id: hero.id)
                        },
                        measuredTextWidth: $heroMeasuredWidth
                    )
                    .id(hero.id)
                }

                VStack(alignment: .leading, spacing: metrics.restRowSpacing) {
                    ForEach(secondary) { item in
                        TodaySecondaryRowView(
                            item: item,
                            font: secondaryFont,
                            lineHeight: metrics.restLineHeight,
                            ringSize: metrics.restRingSize,
                            gap: metrics.restGap,
                            availableWidth: restAvailWidth,
                            strings: strings,
                            editController: editController,
                            onTextChange: { next in
                                goalStore.updateTodoText(next, for: item.id, persistImmediately: false)
                            },
                            onCommitText: { committed in
                                goalStore.updateTodoText(committed, for: item.id, persistImmediately: true)
                            },
                            onEnter: {
                                editController.focusAddRow(stealthCaret: false)
                            },
                            onComplete: {
                                editController.commitPendingEdits(excludingTodoID: item.id)
                                goalStore.completeTodo(id: item.id)
                            }
                        )
                        .id(item.id)
                    }

                    TodayAddRowView(
                        draft: $addRowDraft,
                        placeholder: addRowPlaceholder,
                        font: secondaryFont,
                        lineHeight: metrics.restLineHeight,
                        iconSize: metrics.restRingSize,
                        gap: metrics.restGap,
                        availableWidth: restAvailWidth,
                        accessibilityLabel: strings.todayAddAnotherPlaceholder,
                        editController: editController,
                        onSubmit: { submitted in
                            let trimmed = GoalStore.normalizedTodoText(submitted)
                            guard !trimmed.isEmpty else { return }
                            _ = goalStore.appendTodo(text: trimmed)
                            addRowDraft = ""
                            editController.focusAddRow(stealthCaret: false)
                        }
                    )
                }
                .padding(.top, hero == nil ? 0 : metrics.restTopMargin)
                .padding(.leading, metrics.restLeadingOffset)

                // Clickable breathing area below the list so clicking empty space focuses the add row.
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: max(48, size.height - 170))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        editController.focusAddRow(stealthCaret: false)
                    }
            }
            .padding(.horizontal, metrics.horizontalPadding)
            .padding(.top, metrics.topPadding)
            .padding(.bottom, metrics.footerReservedHeight)
            .frame(width: size.width, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - All-Done Center State (Req 7)

    private var allDoneOverlay: some View {
        VStack(spacing: 4) {
            Text(strings.todayAllDoneTitle)
                .font(EditorFontResolver.resolveGoalTitleSwiftUIFont(size: 25))
                .foregroundStyle(palette.todaySecondaryText)

            TodayAllDoneUnderlineShape()
                .stroke(
                    palette.todayGold,
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                )
                .frame(width: 120, height: 12)
        }
        .frame(width: size.width, height: max(40, size.height - 40), alignment: .center)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Completed List View (Req 4)

    private func completedListContent(done: [GoalTodoItem], metrics: TodayLayoutMetrics) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: metrics.restRowSpacing) {
                ForEach(done) { item in
                    HStack(alignment: .top, spacing: metrics.restGap) {
                        Button {
                            goalStore.restoreTodo(id: item.id)
                            if goalStore.doneTodos.isEmpty {
                                showingCompletedList = false
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(palette.todayRingMuted)
                                TodayCheckmarkGlyph()
                                    .stroke(
                                        palette.todayCompletedCheckmark,
                                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                                    )
                                    .frame(width: 12, height: 12)
                            }
                            .frame(width: metrics.restRingSize, height: metrics.restRingSize)
                            .contentShape(Rectangle().inset(by: -6))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 3)
                        .accessibilityLabel(strings.todayRestoreAction(item.text))

                        Text(item.text)
                            .font(Font(secondaryFont))
                            .foregroundStyle(palette.todayFaintText)
                            .strikethrough(true, color: palette.todayFaintText)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(item.id)
                }
            }
            .padding(.top, metrics.topPadding + 4)
            .padding(.leading, metrics.horizontalPadding + metrics.restLeadingOffset)
            .padding(.trailing, metrics.horizontalPadding)
            .padding(.bottom, metrics.footerReservedHeight)
            .frame(width: size.width, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - Bottom-Left Completed Count Toggle (Req 4)

    private func completedFooterButton(doneCount: Int, metrics: TodayLayoutMetrics) -> some View {
        Button {
            editController.commitPendingEdits()
            showingCompletedList.toggle()
            if !showingCompletedList {
                DispatchQueue.main.async {
                    editController.focusAddRow(stealthCaret: true)
                }
            }
        } label: {
            Text(showingCompletedList ? strings.todayBackToTodos : strings.todayDoneCount(doneCount))
                .font(.system(size: 12.5))
                .foregroundStyle(isFooterHovered ? palette.todayHeroText : palette.todayFaintText)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isFooterHovered = hovering
        }
        .padding(.leading, metrics.horizontalPadding + metrics.restLeadingOffset)
        .padding(.bottom, 8)
    }

    private func handlePendingFocusRequestIfNeeded() {
        let requestID = drawerState.goalFocusRequestID
        guard requestID > 0, requestID != lastHandledFocusRequestID else { return }
        lastHandledFocusRequestID = requestID
        guard !showingCompletedList else { return }
        editController.focusAddRow(stealthCaret: true)
    }
}

// MARK: - Shared Shapes & Glyphs

struct TodayCheckmarkGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 7.0 * sx, y: rect.minY + 12.6 * sy))
        path.addLine(to: CGPoint(x: rect.minX + 10.4 * sx, y: rect.minY + 16.0 * sy))
        path.addLine(to: CGPoint(x: rect.minX + 17.0 * sx, y: rect.minY + 9.0 * sy))
        return path
    }
}

private struct TodayPlusGlyph: View {
    let size: CGFloat
    let color: Color

    var body: some View {
        ZStack {
            Capsule()
                .fill(color)
                .frame(width: max(8, size - 8), height: 1.6)
            Capsule()
                .fill(color)
                .frame(width: 1.6, height: max(8, size - 8))
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Hero Row View

private struct TodayHeroRowView: View {
    let item: GoalTodoItem
    let font: NSFont
    let lineHeight: CGFloat
    let ringSize: CGFloat
    let ringTopOffset: CGFloat
    let gap: CGFloat
    let availableWidth: CGFloat
    let strings: AppStrings
    let editController: TodayPageEditController
    let onTextChange: (String) -> Void
    let onCommitText: (String) -> Void
    let onEnter: () -> Void
    let onComplete: () -> Void
    @Binding var measuredTextWidth: CGFloat

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 48
    @State private var isRingHovered = false

    private var effectiveUnderlineWidth: CGFloat {
        let fallback = ceil(
            (item.text as NSString).boundingRect(
                with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            ).width
        )
        let raw = measuredTextWidth > 1 ? measuredTextWidth : fallback
        return min(max(raw + 2, 36), availableWidth)
    }

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            Button(action: onComplete) {
                ZStack {
                    Circle()
                        .fill(isRingHovered ? palette.todayGold.opacity(0.20) : .clear)
                    Circle()
                        .strokeBorder(palette.todayGold, lineWidth: 2.0)
                }
                .frame(width: ringSize, height: ringSize)
                .contentShape(Rectangle().inset(by: -9))
            }
            .buttonStyle(.plain)
            .padding(.top, ringTopOffset)
            .onHover { hovering in
                isRingHovered = hovering
            }
            .accessibilityLabel(strings.todayCompleteAction(item.text))

            VStack(alignment: .leading, spacing: 2) {
                TodayEditableTextView(
                    todoID: item.id,
                    role: .hero,
                    text: item.text,
                    font: font,
                    lineHeight: lineHeight,
                    textColor: NSColor(palette.todayHeroText),
                    caretColor: NSColor(palette.todayGold),
                    availableWidth: availableWidth,
                    accessibilityLabel: strings.todayTodoAccessibility,
                    editController: editController,
                    measuredHeight: $measuredHeight,
                    measuredWidth: $measuredTextWidth,
                    onLiveTextChange: onTextChange,
                    onCommit: onCommitText,
                    onSubmitEnter: onEnter
                )
                .frame(
                    width: availableWidth + TodayEditableTextView.horizontalPaddingTotal,
                    alignment: .topLeading
                )
                .padding(.leading, -TodayEditableTextView.leadingCompensation)

                GoalUnderlineShape()
                    .stroke(
                        palette.todayGold,
                        style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: effectiveUnderlineWidth, height: 11)
            }
            .frame(width: availableWidth, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Secondary Row View

private struct TodaySecondaryRowView: View {
    let item: GoalTodoItem
    let font: NSFont
    let lineHeight: CGFloat
    let ringSize: CGFloat
    let gap: CGFloat
    let availableWidth: CGFloat
    let strings: AppStrings
    let editController: TodayPageEditController
    let onTextChange: (String) -> Void
    let onCommitText: (String) -> Void
    let onEnter: () -> Void
    let onComplete: () -> Void

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 28
    @State private var measuredWidth: CGFloat = 0
    @State private var isRingHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            Button(action: onComplete) {
                Circle()
                    .strokeBorder(isRingHovered ? palette.todayGold : palette.todayRingMuted, lineWidth: 1.6)
                    .frame(width: ringSize, height: ringSize)
                    .contentShape(Rectangle().inset(by: -9))
            }
            .buttonStyle(.plain)
            .padding(.top, 5)
            .onHover { hovering in
                isRingHovered = hovering
            }
            .accessibilityLabel(strings.todayCompleteAction(item.text))

            TodayEditableTextView(
                todoID: item.id,
                role: .secondary,
                text: item.text,
                font: font,
                lineHeight: lineHeight,
                textColor: NSColor(palette.todaySecondaryText),
                caretColor: NSColor(palette.todayGold),
                availableWidth: availableWidth,
                accessibilityLabel: strings.todayTodoAccessibility,
                editController: editController,
                measuredHeight: $measuredHeight,
                measuredWidth: $measuredWidth,
                onLiveTextChange: onTextChange,
                onCommit: onCommitText,
                onSubmitEnter: onEnter
            )
            .frame(
                width: availableWidth + TodayEditableTextView.horizontalPaddingTotal,
                alignment: .topLeading
            )
            .padding(.leading, -TodayEditableTextView.leadingCompensation)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Add Row View ("再加一件" / "想到什么，写这儿")

private struct TodayAddRowView: View {
    @Binding var draft: String
    let placeholder: String
    let font: NSFont
    let lineHeight: CGFloat
    let iconSize: CGFloat
    let gap: CGFloat
    let availableWidth: CGFloat
    let accessibilityLabel: String
    let editController: TodayPageEditController
    let onSubmit: (String) -> Void

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 28
    @State private var measuredWidth: CGFloat = 0
    @State private var isComposingText = false

    private var showsPlaceholder: Bool {
        draft.isEmpty && !isComposingText
    }

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            TodayPlusGlyph(size: iconSize, color: palette.todayFaintText)
                .padding(.top, 5)
                .contentShape(Rectangle().inset(by: -6))
                .onTapGesture {
                    editController.focusAddRow(stealthCaret: false)
                }

            ZStack(alignment: .topLeading) {
                if showsPlaceholder {
                    Text(placeholder)
                        .font(Font(font))
                        .foregroundStyle(palette.todayFaintText)
                        .padding(.top, TodayEditableTextView.verticalInset + 1)
                        .allowsHitTesting(false)
                }

                TodayEditableTextView(
                    todoID: nil,
                    role: .addRow,
                    text: draft,
                    font: font,
                    lineHeight: lineHeight,
                    textColor: NSColor(palette.todayHeroText),
                    caretColor: NSColor(palette.todayGold),
                    availableWidth: availableWidth,
                    accessibilityLabel: accessibilityLabel,
                    editController: editController,
                    measuredHeight: $measuredHeight,
                    measuredWidth: $measuredWidth,
                    onLiveTextChange: { next in
                        draft = next
                    },
                    onCommit: { committed in
                        let trimmed = GoalStore.normalizedTodoText(committed)
                        if !trimmed.isEmpty {
                            onSubmit(trimmed)
                        } else {
                            draft = ""
                        }
                    },
                    onSubmitEnter: {
                        let trimmed = GoalStore.normalizedTodoText(draft)
                        guard !trimmed.isEmpty else { return }
                        onSubmit(trimmed)
                    },
                    onComposingChanged: { composing in
                        isComposingText = composing
                    }
                )
                .frame(
                    width: availableWidth + TodayEditableTextView.horizontalPaddingTotal,
                    alignment: .topLeading
                )
                .padding(.leading, -TodayEditableTextView.leadingCompensation)
            }
            .frame(width: availableWidth, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Edit Controller (Coordinates Focus, Stealth Caret, Commit, Escape)

@MainActor
final class TodayPageEditController: ObservableObject {
    weak var addRowCoordinator: TodayEditableTextView.Coordinator?
    weak var activeRowCoordinator: TodayEditableTextView.Coordinator?
    private var pendingAddFocusStealth: Bool?

    func registerAddRow(_ coordinator: TodayEditableTextView.Coordinator) {
        addRowCoordinator = coordinator
        if let stealth = pendingAddFocusStealth {
            pendingAddFocusStealth = nil
            focusAddRow(stealthCaret: stealth)
        }
    }

    func unregisterAddRow(_ coordinator: TodayEditableTextView.Coordinator) {
        if addRowCoordinator === coordinator {
            addRowCoordinator = nil
        }
    }

    func focusAddRow(stealthCaret: Bool) {
        guard let add = addRowCoordinator else {
            pendingAddFocusStealth = stealthCaret
            return
        }
        guard add.focus(stealthCaret: stealthCaret) else {
            pendingAddFocusStealth = stealthCaret
            return
        }
        pendingAddFocusStealth = nil
    }

    func commitPendingEdits(excludingTodoID: UUID? = nil) {
        if let active = activeRowCoordinator {
            if excludingTodoID == nil || active.parent.todoID != excludingTodoID {
                active.commitPendingEdit(endEditing: true)
            }
        }
        if let add = addRowCoordinator, add !== activeRowCoordinator {
            add.commitPendingEdit(endEditing: false)
        }
    }

    func cancelActiveEdit() -> Bool {
        if let active = activeRowCoordinator {
            return active.cancelEdit()
        }
        return false
    }
}

// MARK: - AppKit Multiline Self-Sizing TextView (Stealth Caret + WeChat IME Safe + Zero Clipping)

struct TodayEditableTextView: NSViewRepresentable {
    /// Extra internal inset protects Hannotate SC's negative left side bearings (收/一/人)
    /// and tall ascenders/descenders from clipping on any edge.
    static let horizontalInset: CGFloat = 4
    static let lineFragmentPadding: CGFloat = 2
    static let leadingCompensation: CGFloat = horizontalInset + lineFragmentPadding
    static let horizontalPaddingTotal: CGFloat = (horizontalInset + lineFragmentPadding) * 2
    static let verticalInset: CGFloat = 3
    static let verticalPaddingTotal: CGFloat = verticalInset * 2

    let todoID: UUID?
    let role: TodayTextRole
    let text: String
    let font: NSFont
    let lineHeight: CGFloat
    let textColor: NSColor
    let caretColor: NSColor
    let availableWidth: CGFloat
    let accessibilityLabel: String
    let editController: TodayPageEditController
    @Binding var measuredHeight: CGFloat
    @Binding var measuredWidth: CGFloat
    let onLiveTextChange: (String) -> Void
    let onCommit: (String) -> Void
    let onSubmitEnter: () -> Void
    var onComposingChanged: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> GoalRowNSTextView {
        let targetContainerWidth = availableWidth + Self.lineFragmentPadding * 2
        let tv = GoalRowNSTextView.makeTextKit1(
            frame: NSRect(
                x: 0,
                y: 0,
                width: availableWidth + Self.horizontalPaddingTotal,
                height: lineHeight + Self.verticalPaddingTotal
            ),
            containerWidth: targetContainerWidth,
            lineFragmentPadding: Self.lineFragmentPadding
        )
        tv.role = role
        tv.activeCaretColor = caretColor
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.textContainerInset = NSSize(width: Self.horizontalInset, height: Self.verticalInset)
        tv.setAccessibilityLabel(accessibilityLabel)
        tv.delegate = context.coordinator
        tv.onDidBecomeFirstResponder = { [weak coordinator = context.coordinator] _ in
            coordinator?.handleDidBecomeFirstResponder()
        }
        tv.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.handleDidMoveToWindow()
        }
        tv.onMarkedTextStateChanged = { [weak coordinator = context.coordinator] hasMarked in
            coordinator?.parent.onComposingChanged?(hasMarked)
            if let tv = coordinator?.textView {
                coordinator?.parent.updateMetrics(for: tv)
            }
        }

        context.coordinator.textView = tv
        context.coordinator.savedText = text
        applyStyling(to: tv, text: text)
        updateMetrics(for: tv)

        if role == .addRow {
            editController.registerAddRow(context.coordinator)
        }
        return tv
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GoalRowNSTextView, context: Context) -> CGSize? {
        let targetContainerWidth = availableWidth + Self.lineFragmentPadding * 2
        if let container = nsView.textContainer, abs(container.containerSize.width - targetContainerWidth) > 0.5 {
            container.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        let used = nsView.measureUsedSize()
        let minHeight = lineHeight + Self.verticalPaddingTotal
        let height = max(minHeight, ceil(used.height) + Self.verticalPaddingTotal)
        return CGSize(width: availableWidth + Self.horizontalPaddingTotal, height: height)
    }

    func updateNSView(_ nsView: GoalRowNSTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.textView = nsView
        nsView.role = role
        nsView.activeCaretColor = caretColor
        nsView.setAccessibilityLabel(accessibilityLabel)

        if role == .addRow {
            editController.registerAddRow(context.coordinator)
        }

        let targetContainerWidth = availableWidth + Self.lineFragmentPadding * 2
        if let container = nsView.textContainer, abs(container.containerSize.width - targetContainerWidth) > 0.5 {
            container.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        }

        let isFirstResponder = nsView.window?.firstResponder === nsView
        let isComposing = nsView.hasMarkedText()
        if !isFirstResponder {
            context.coordinator.savedText = text
        }

        if !isComposing {
            let needsTextUpdate = (!isFirstResponder || role == .addRow) && nsView.string != text
            let needsStyleUpdate = context.coordinator.lastAppliedFont != font
                || context.coordinator.lastAppliedLineHeight != lineHeight
                || context.coordinator.lastAppliedColor != textColor

            if needsTextUpdate || needsStyleUpdate {
                let savedSelection = nsView.selectedRange()
                context.coordinator.isProgrammaticUpdate = true
                let textToApply = needsTextUpdate ? text : nsView.string
                applyStyling(to: nsView, text: textToApply)
                let maxLen = (nsView.string as NSString).length
                let clampedLoc = min(savedSelection.location, maxLen)
                let clampedLen = min(savedSelection.length, maxLen - clampedLoc)
                nsView.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
                context.coordinator.isProgrammaticUpdate = false
                context.coordinator.lastAppliedFont = font
                context.coordinator.lastAppliedLineHeight = lineHeight
                context.coordinator.lastAppliedColor = textColor
            }
        }
        nsView.syncInsertionPointColor()
        updateMetrics(for: nsView)
    }

    static func dismantleNSView(_ nsView: GoalRowNSTextView, coordinator: Coordinator) {
        if coordinator.parent.role == .addRow {
            coordinator.parent.editController.unregisterAddRow(coordinator)
        }
        if coordinator.parent.editController.activeRowCoordinator === coordinator {
            coordinator.parent.editController.activeRowCoordinator = nil
        }
    }

    private func makeAttributes() -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph
        ]
    }

    private func applyStyling(to tv: GoalRowNSTextView, text: String) {
        let attrs = makeAttributes()
        let attributed = NSAttributedString(string: text, attributes: attrs)
        tv.textStorage?.setAttributedString(attributed)
        tv.typingAttributes = attrs
        tv.syncInsertionPointColor()
    }

    fileprivate func updateMetrics(for tv: GoalRowNSTextView) {
        let minHeight = lineHeight + Self.verticalPaddingTotal
        let used = tv.measureUsedSize()
        let contentHeight = max(minHeight, ceil(used.height) + Self.verticalPaddingTotal)
        let contentWidth = max(0, ceil(used.width - Self.lineFragmentPadding * 2))
        tv.measuredTextWidth = contentWidth
        let heightChanged = abs(measuredHeight - contentHeight) > 0.5
        let widthChanged = abs(measuredWidth - contentWidth) > 0.5
        if heightChanged {
            tv.invalidateIntrinsicContentSize()
        }
        if heightChanged || widthChanged {
            DispatchQueue.main.async {
                if heightChanged { measuredHeight = contentHeight }
                if widthChanged { measuredWidth = contentWidth }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TodayEditableTextView
        weak var textView: GoalRowNSTextView?
        var savedText: String = ""
        var isProgrammaticUpdate = false
        var suppressDidEndEditingCommit = false
        var lastAppliedFont: NSFont?
        var lastAppliedLineHeight: CGFloat?
        var lastAppliedColor: NSColor?

        init(parent: TodayEditableTextView) {
            self.parent = parent
            self.savedText = parent.text
        }

        @discardableResult
        func focus(stealthCaret: Bool) -> Bool {
            guard let tv = textView, let window = tv.window, window.canBecomeKey else {
                return false
            }
            tv.isProgrammaticFocus = true
            tv.isCaretHidden = stealthCaret
            let ok = window.makeFirstResponder(tv)
            tv.isProgrammaticFocus = false
            if ok {
                let len = (tv.string as NSString).length
                tv.setSelectedRange(NSRange(location: len, length: 0))
                tv.syncInsertionPointColor()
                if !stealthCaret {
                    tv.updateInsertionPointStateAndRestartTimer(true)
                }
            }
            return ok
        }

        func handleDidMoveToWindow() {
            if parent.role == .addRow {
                parent.editController.registerAddRow(self)
            }
        }

        func handleDidBecomeFirstResponder() {
            guard let tv = textView else { return }
            if !tv.isProgrammaticFocus {
                tv.isCaretHidden = false
            }
            savedText = parent.text
            parent.editController.activeRowCoordinator = self
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let tv = notification.object as? GoalRowNSTextView else { return }
            if tv.isCaretHidden {
                tv.isCaretHidden = false
            }
            parent.onComposingChanged?(tv.hasMarkedText())
            guard !tv.hasMarkedText() else {
                parent.updateMetrics(for: tv)
                return
            }
            let raw = tv.string
            if raw.contains("\n") || raw.contains("\r") {
                let cleaned = raw
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                isProgrammaticUpdate = true
                parent.applyStyling(to: tv, text: cleaned)
                tv.setSelectedRange(NSRange(location: (cleaned as NSString).length, length: 0))
                isProgrammaticUpdate = false
                parent.onLiveTextChange(cleaned)
            } else {
                if parent.role == .addRow {
                    parent.onLiveTextChange(raw)
                } else if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parent.onLiveTextChange(raw)
                }
            }
            parent.updateMetrics(for: tv)
        }

        func textDidEndEditing(_ notification: Notification) {
            guard let tv = notification.object as? GoalRowNSTextView else { return }
            if parent.editController.activeRowCoordinator === self {
                parent.editController.activeRowCoordinator = nil
            }
            parent.onComposingChanged?(false)
            if suppressDidEndEditingCommit {
                suppressDidEndEditingCommit = false
                return
            }
            if parent.role != .addRow {
                let hadMarked = tv.hasMarkedText()
                let committed = Self.resolveCommittedTodoText(
                    committed: committedString(from: tv),
                    hadMarkedText: hadMarked,
                    savedText: savedText
                )
                savedText = committed
                isProgrammaticUpdate = true
                parent.applyStyling(to: tv, text: committed)
                isProgrammaticUpdate = false
                parent.onCommit(committed)
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertLineBreak(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                if parent.role == .addRow {
                    parent.onSubmitEnter()
                    return true
                } else {
                    commitPendingEdit(endEditing: true)
                    parent.onSubmitEnter()
                    return true
                }
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                return cancelEdit()
            }
            return false
        }

        func commitPendingEdit(endEditing: Bool) {
            guard let tv = textView else { return }
            let isEditing = tv.window?.firstResponder === tv || tv.hasMarkedText() || (parent.role == .addRow && !tv.string.isEmpty)
            guard isEditing else { return }

            let hadMarked = tv.hasMarkedText()
            let committedRaw = committedString(from: tv)

            suppressDidEndEditingCommit = true
            defer { suppressDidEndEditingCommit = false }

            if tv.hasMarkedText() {
                tv.unmarkText()
            }
            parent.onComposingChanged?(false)

            if parent.role == .addRow {
                let trimmed = GoalStore.normalizedTodoText(committedRaw)
                isProgrammaticUpdate = true
                parent.applyStyling(to: tv, text: "")
                isProgrammaticUpdate = false
                parent.onLiveTextChange("")
                if !trimmed.isEmpty {
                    parent.onCommit(trimmed)
                }
            } else {
                let resolved = Self.resolveCommittedTodoText(
                    committed: committedRaw,
                    hadMarkedText: hadMarked,
                    savedText: savedText
                )
                savedText = resolved
                isProgrammaticUpdate = true
                parent.applyStyling(to: tv, text: resolved)
                isProgrammaticUpdate = false
                parent.onCommit(resolved)
            }

            if endEditing, tv.window?.firstResponder === tv {
                tv.window?.makeFirstResponder(nil)
            }
            if parent.editController.activeRowCoordinator === self {
                parent.editController.activeRowCoordinator = nil
            }
        }

        @discardableResult
        func cancelEdit() -> Bool {
            guard let tv = textView, tv.window?.firstResponder === tv else { return false }
            if tv.hasMarkedText() {
                return false
            }
            if parent.role == .addRow {
                // If add row is already empty, let Escape bubble up to collapse the panel.
                guard !tv.string.isEmpty else { return false }
                isProgrammaticUpdate = true
                parent.applyStyling(to: tv, text: "")
                isProgrammaticUpdate = false
                parent.onLiveTextChange("")
                tv.isCaretHidden = true
                return true
            }
            suppressDidEndEditingCommit = true
            defer { suppressDidEndEditingCommit = false }
            isProgrammaticUpdate = true
            parent.applyStyling(to: tv, text: savedText)
            isProgrammaticUpdate = false
            parent.onCommit(savedText)
            if parent.editController.activeRowCoordinator === self {
                parent.editController.activeRowCoordinator = nil
            }
            parent.editController.focusAddRow(stealthCaret: true)
            return true
        }

        static func resolveCommittedTodoText(
            committed: String,
            hadMarkedText: Bool,
            savedText: String
        ) -> String {
            if hadMarkedText,
               committed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return savedText
            }
            return committed
        }

        private func committedString(from tv: NSTextView) -> String {
            let raw = tv.string
            guard tv.hasMarkedText() else {
                return raw
            }
            let marked = tv.markedRange()
            let ns = raw as NSString
            guard marked.location != NSNotFound,
                  marked.length > 0,
                  marked.location >= 0,
                  NSMaxRange(marked) <= ns.length else {
                return raw
            }
            let prefix = ns.substring(to: marked.location)
            let suffix = ns.substring(from: NSMaxRange(marked))
            return prefix + suffix
        }
    }
}

final class GoalRowNSTextView: NSTextView {
    var role: TodayTextRole = .secondary
    var onDidBecomeFirstResponder: ((_ isProgrammatic: Bool) -> Void)?
    var onDidMoveToWindow: (() -> Void)?
    var onMarkedTextStateChanged: ((_ hasMarkedText: Bool) -> Void)?
    var isProgrammaticFocus = false
    var activeCaretColor: NSColor = NSColor(hex: 0xD9A24F)
    var measuredTextWidth: CGFloat = 0

    static func makeTextKit1(
        frame: NSRect,
        containerWidth: CGFloat,
        lineFragmentPadding: CGFloat
    ) -> GoalRowNSTextView {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(
            size: NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        textContainer.lineFragmentPadding = lineFragmentPadding
        layoutManager.addTextContainer(textContainer)
        return GoalRowNSTextView(frame: frame, textContainer: textContainer)
    }

    func measureUsedSize() -> CGSize {
        guard let layoutManager, let textContainer else { return .zero }
        layoutManager.ensureLayout(for: textContainer)
        return layoutManager.usedRect(for: textContainer).size
    }

    var isCaretHidden: Bool = false {
        didSet {
            syncInsertionPointColor()
            needsDisplay = true
        }
    }

    override var shouldDrawInsertionPoint: Bool {
        !isCaretHidden && super.shouldDrawInsertionPoint
    }

    func syncInsertionPointColor() {
        insertionPointColor = isCaretHidden ? .clear : activeCaretColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            syncInsertionPointColor()
            onDidBecomeFirstResponder?(isProgrammaticFocus)
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        if isCaretHidden {
            isCaretHidden = false
            updateInsertionPointStateAndRestartTimer(true)
        }
        super.mouseDown(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if isCaretHidden {
            isCaretHidden = false
        }
        super.insertText(string, replacementRange: replacementRange)
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if isCaretHidden {
            isCaretHidden = false
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextStateChanged?(false)
    }
}
