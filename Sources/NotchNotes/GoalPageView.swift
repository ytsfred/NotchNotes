import AppKit
import SwiftUI

enum GoalPageConstants {
    static let dotID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
}

enum GoalWriteAnimationPhase: Equatable {
    case idle
    case pending(generation: Int)
    case writing(generation: Int)

    var isAnimatingOrPending: Bool {
        self != .idle
    }
}

/// Hand-drawn amber brush underline matching the approved prototype's SVG curve:
/// `M0 3.6 C14 1.8 27 2.4 41 3 C58 3.8 76 3.6 100 1.6` in a 100×6 coordinate space.
struct GoalUnderlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 1, rect.height > 0 else { return Path() }
        let sx = rect.width / 100.0
        let sy = rect.height / 6.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(0, 3.6))
        path.addCurve(to: pt(41, 3.0), control1: pt(14, 1.8), control2: pt(27, 2.4))
        path.addCurve(to: pt(100, 1.6), control1: pt(58, 3.8), control2: pt(76, 3.6))
        return path
    }
}

struct GoalPageView: View {
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var drawerState: DrawerState
    let size: CGSize

    @Environment(\.notchPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draftGoal: String = ""
    @State private var isEditingGoal = false
    @State private var goalFocusNonce = 0
    @State private var editBridge = GoalHeadlineEditBridge()
    @State private var focusedTodoID: UUID?
    @State private var todoFocusNonce = 0
    @State private var lastHandledGoalFocusRequestID = 0

    // Pen-writing reveal progress (kept at 0 during .pending to prevent any flash)
    @State private var textReveal: CGFloat = 1
    @State private var lineReveal: CGFloat = 1
    @State private var trailingBlankOpacity: Double = 1
    @State private var animationTask: Task<Void, Never>?

    private var strings: AppStrings { settingsStore.strings }
    private var resolvedBodyFont: ResolvedEditorFont { settingsStore.resolvedEditorFont }
    private var contentWidth: CGFloat { max(160, size.width - 40) }

    private var effectiveGoalText: String {
        isEditingGoal ? draftGoal : goalStore.goal
    }

    private var hasVisibleUnderline: Bool {
        !effectiveGoalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var underlineWidth: CGFloat {
        let text = effectiveGoalText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
        let font = EditorFontResolver.resolveGoalTitleNSFont()
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        return min(max(measured + 4, 42), contentWidth)
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    goalHeadlineRow
                        .padding(.bottom, 6)

                    if goalStore.hasGoal {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(goalStore.todos.enumerated()), id: \.element.id) { index, item in
                                let isTrailingBlank = index == goalStore.todos.count - 1
                                    && item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                let showPlaceholder = isTrailingBlank
                                GoalTodoRowView(
                                    item: item,
                                    placeholder: showPlaceholder ? strings.goalTodoPlaceholder : nil,
                                    resolvedFont: resolvedBodyFont,
                                    availableWidth: max(120, contentWidth - 24),
                                    isFocused: focusedTodoID == item.id,
                                    focusNonce: todoFocusNonce,
                                    onTextChange: { next in
                                        stopWriteAnimationIfNeeded()
                                        goalStore.updateTodoText(next, for: item.id)
                                    },
                                    onToggleDone: {
                                        goalStore.toggleTodoDone(for: item.id)
                                    },
                                    onSubmitNewLine: {
                                        handleTodoEnter(for: item)
                                    },
                                    onDeleteEmptyRow: {
                                        handleTodoBackspaceOnEmpty(for: item)
                                    },
                                    onNavigateVertical: { delta in
                                        moveTodoFocus(from: item.id, delta: delta)
                                    },
                                    onDidFocus: { isUserInitiated in
                                        focusedTodoID = item.id
                                        if isUserInitiated {
                                            stopWriteAnimationIfNeeded()
                                        }
                                    }
                                )
                                .id(item.id)
                                .opacity(isTrailingBlank ? trailingBlankOpacity : 1)
                            }
                        }
                    }

                    // Clickable breathing area below the list so clicking anywhere focuses input
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: max(60, size.height - 140))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            focusDefaultInput(stopAnimation: true)
                        }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 12)
                .frame(width: size.width, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .onChange(of: focusedTodoID) { _, nextID in
                if let nextID {
                    withAnimation(.easeOut(duration: 0.14)) {
                        scrollProxy.scrollTo(nextID, anchor: .bottom)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear {
            draftGoal = goalStore.goal
            if goalStore.hasGoal {
                goalStore.ensureTrailingEmptyTodo()
            }
            syncAnimationPhase(drawerState.goalWriteAnimationPhase)
            drawerState.registerGoalTitleEditHandlers(
                owner: editBridge,
                commit: { [editBridge] in editBridge.commitPending?() },
                cancel: { [editBridge] in editBridge.cancelEditing?() ?? false },
                focusDefault: {
                    handlePendingGoalFocusRequestIfNeeded()
                }
            )
            handlePendingGoalFocusRequestIfNeeded()
        }
        .onDisappear {
            editBridge.commitPending?()
            goalStore.discardTransientTrailingEmptyTodoIfUntouched()
            animationTask?.cancel()
            animationTask = nil
            drawerState.isEditingGoalTitle = false
            drawerState.unregisterGoalTitleEditHandlers(owner: editBridge)
            drawerState.finishGoalWriteAnimationImmediately()
        }
        .onChange(of: drawerState.goalFocusRequestID) { _, _ in
            handlePendingGoalFocusRequestIfNeeded()
        }
        .onChange(of: goalStore.goal) { _, newValue in
            if !isEditingGoal {
                draftGoal = newValue
            }
        }
        .onChange(of: drawerState.goalWriteAnimationPhase) { _, phase in
            syncAnimationPhase(phase)
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                stopWriteAnimationIfNeeded()
            }
        }
    }

    private var goalHeadlineRow: some View {
        let isAnimating = drawerState.goalWriteAnimationPhase.isAnimatingOrPending && !isEditingGoal
        let currentTextReveal: CGFloat = isAnimating ? textReveal : 1
        let currentLineReveal: CGFloat = isAnimating ? lineReveal : 1

        // NSTextField adds a ~2pt internal leading inset that gives Hannotate SC's negative
        // left side bearings (e.g. 收 / 一 / 人) room without clipping the leftmost strokes.
        // We extend the field 2pt to the left via negative leading padding (NOT .offset inside
        // a 0-based mask) so the visual text origin aligns cleanly with the underline and todos,
        // and only apply the reveal mask during the pen-writing animation with a 6pt leading margin.
        let headlineField = GoalHeadlineField(
            text: Binding(
                get: { isEditingGoal ? draftGoal : goalStore.goal },
                set: { newValue in
                    draftGoal = newValue
                }
            ),
            savedGoal: goalStore.goal,
            placeholder: strings.goalPlaceholder,
            textColor: NSColor(palette.goalTitleText),
            placeholderColor: NSColor(palette.goalPlaceholderText),
            caretColor: NSColor(palette.goalUnderlineStroke),
            focusNonce: goalFocusNonce,
            editBridge: editBridge,
            drawerState: drawerState,
            onEditingChanged: { editing in
                isEditingGoal = editing
                drawerState.isEditingGoalTitle = editing
                if editing {
                    draftGoal = goalStore.goal
                    if goalStore.hasGoal {
                        stopWriteAnimationIfNeeded()
                    }
                }
            },
            onCommit: { committed, moveToTodo in
                goalStore.updateGoal(committed)
                draftGoal = goalStore.goal
                isEditingGoal = false
                drawerState.isEditingGoalTitle = false
                if moveToTodo, goalStore.hasGoal {
                    goalStore.ensureTrailingEmptyTodo()
                    if let firstTodo = goalStore.todos.first {
                        focusedTodoID = firstTodo.id
                        todoFocusNonce += 1
                    }
                }
            },
            onCancel: {
                draftGoal = goalStore.goal
                isEditingGoal = false
                drawerState.isEditingGoalTitle = false
            }
        )
        .frame(width: contentWidth + 4, height: 32, alignment: .leading)
        .padding(.leading, -2)

        return VStack(alignment: .leading, spacing: 0) {
            Group {
                if isAnimating {
                    headlineField
                        .mask(alignment: .leading) {
                            GeometryReader { proxy in
                                let revealWidth = max(0, (proxy.size.width + 14) * currentTextReveal)
                                Rectangle()
                                    .frame(width: revealWidth, height: proxy.size.height + 12)
                                    .offset(x: -6, y: -6)
                            }
                        }
                } else {
                    headlineField
                }
            }
            .offset(y: EditorFontResolver.isHandwrittenFontAvailable() ? -8 : 0)

            ZStack(alignment: .leading) {
                Color.clear.frame(height: 8)
                if hasVisibleUnderline {
                    GoalUnderlineShape()
                        .trim(from: 0, to: currentLineReveal)
                        .stroke(
                            palette.goalUnderlineStroke,
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: underlineWidth, height: 6)
                        .offset(x: 0, y: 1)
                }
            }
            .frame(height: 8, alignment: .leading)
        }
        .frame(height: 44, alignment: .topLeading)
    }

    private func handleTodoEnter(for item: GoalTodoItem) {
        let isEmpty = item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isEmpty && goalStore.todos.count == 1 {
            return
        }
        let created = goalStore.insertTodo(after: item.id)
        focusedTodoID = created.id
        todoFocusNonce += 1
    }

    private func handleTodoBackspaceOnEmpty(for item: GoalTodoItem) {
        guard goalStore.todos.count > 1 else { return }
        let nextFocus = goalStore.removeTodo(id: item.id)
        focusedTodoID = nextFocus
        todoFocusNonce += 1
    }

    private func moveTodoFocus(from id: UUID, delta: Int) {
        guard let index = goalStore.todos.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = index + delta
        guard goalStore.todos.indices.contains(targetIndex) else { return }
        focusedTodoID = goalStore.todos[targetIndex].id
        todoFocusNonce += 1
    }

    private func handlePendingGoalFocusRequestIfNeeded() {
        let requestID = drawerState.goalFocusRequestID
        guard requestID > 0, requestID != lastHandledGoalFocusRequestID else { return }
        lastHandledGoalFocusRequestID = requestID
        focusDefaultInput(stopAnimation: false)
    }

    private func focusDefaultInput(stopAnimation: Bool) {
        if stopAnimation {
            stopWriteAnimationIfNeeded()
        }
        if !goalStore.hasGoal {
            goalFocusNonce += 1
            return
        }
        if let target = goalStore.prepareTrailingEmptyTodoForFocus() {
            focusedTodoID = target.id
            todoFocusNonce += 1
        }
    }

    private func stopWriteAnimationIfNeeded() {
        animationTask?.cancel()
        animationTask = nil
        if drawerState.goalWriteAnimationPhase != .idle {
            drawerState.finishGoalWriteAnimationImmediately()
        }
        textReveal = 1
        lineReveal = 1
        trailingBlankOpacity = 1
    }

    private func syncAnimationPhase(_ phase: GoalWriteAnimationPhase) {
        animationTask?.cancel()
        animationTask = nil

        if reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            textReveal = 1
            lineReveal = 1
            trailingBlankOpacity = 1
            if phase != .idle {
                drawerState.finishGoalWriteAnimationImmediately()
            }
            return
        }

        switch phase {
        case .idle:
            textReveal = 1
            lineReveal = 1
            trailingBlankOpacity = 1

        case .pending:
            // Hidden before panel reveal finishes so the full text never flashes prior to animation.
            textReveal = 0
            lineReveal = 0
            trailingBlankOpacity = 0

        case let .writing(generation):
            textReveal = 0
            lineReveal = 0
            trailingBlankOpacity = 0
            animationTask = Task { @MainActor in
                withAnimation(.timingCurve(0.35, 0.1, 0.5, 1.0, duration: 1.15)) {
                    textReveal = 1
                }
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled, drawerState.goalWriteAnimationPhase == .writing(generation: generation) else {
                    return
                }
                withAnimation(.easeOut(duration: 0.65)) {
                    trailingBlankOpacity = 1
                }
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, drawerState.goalWriteAnimationPhase == .writing(generation: generation) else {
                    return
                }
                withAnimation(.timingCurve(0.4, 0, 0.2, 1.0, duration: 0.75)) {
                    lineReveal = 1
                }
                try? await Task.sleep(for: .milliseconds(780))
                guard !Task.isCancelled, drawerState.goalWriteAnimationPhase == .writing(generation: generation) else {
                    return
                }
                drawerState.finishGoalWriteAnimationImmediately()
            }
        }
    }
}

// MARK: - Goal Headline Field (AppKit NSTextField, borderless, IME-safe)

@MainActor
private final class GoalHeadlineEditBridge {
    var commitPending: (() -> Void)?
    var cancelEditing: (() -> Bool)?
}

private struct GoalHeadlineField: NSViewRepresentable {
    @Binding var text: String
    let savedGoal: String
    let placeholder: String
    let textColor: NSColor
    let placeholderColor: NSColor
    let caretColor: NSColor
    let focusNonce: Int
    let editBridge: GoalHeadlineEditBridge
    let drawerState: DrawerState
    let onEditingChanged: (Bool) -> Void
    let onCommit: (_ committedText: String, _ moveToTodo: Bool) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> GoalTitleTextField {
        let field = GoalTitleTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.focusRingType = .none
        // Keep `usesSingleLineMode = false` so NSTextFieldCell (unfocused text & focused
        // placeholder) and the active NSTextView field editor share identical TextKit baseline
        // metrics for Hannotate SC, eliminating the 8pt focus jump and top clipping.
        field.usesSingleLineMode = false
        field.maximumNumberOfLines = 1
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.cell?.truncatesLastVisibleLine = true
        field.font = EditorFontResolver.resolveGoalTitleNSFont()
        field.textColor = textColor
        field.caretColor = caretColor
        field.stringValue = text
        field.delegate = context.coordinator
        field.setAccessibilityLabel(placeholder)
        field.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.applyPendingFocusIfNeeded()
        }
        applyPlaceholder(to: field)
        context.coordinator.textField = field
        bindBridge(coordinator: context.coordinator)
        context.coordinator.applyPendingFocusIfNeeded()
        return field
    }

    func updateNSView(_ nsView: GoalTitleTextField, context: Context) {
        context.coordinator.parent = self
        context.coordinator.textField = nsView
        nsView.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.applyPendingFocusIfNeeded()
        }
        bindBridge(coordinator: context.coordinator)

        let font = EditorFontResolver.resolveGoalTitleNSFont()
        if nsView.font != font {
            nsView.font = font
        }
        if nsView.textColor != textColor {
            nsView.textColor = textColor
        }
        nsView.caretColor = caretColor
        applyPlaceholder(to: nsView)

        let isEditing = nsView.currentEditor() != nil
        if !isEditing && nsView.stringValue != text {
            nsView.stringValue = text
        }

        context.coordinator.applyPendingFocusIfNeeded()
    }

    private func bindBridge(coordinator: Coordinator) {
        editBridge.commitPending = { [weak coordinator] in
            coordinator?.commitPendingEdit()
        }
        editBridge.cancelEditing = { [weak coordinator] in
            coordinator?.cancelEditing() ?? false
        }
        drawerState.registerGoalTitleEditHandlers(
            owner: editBridge,
            commit: { [editBridge] in editBridge.commitPending?() },
            cancel: { [editBridge] in editBridge.cancelEditing?() ?? false }
        )
    }

    private func applyPlaceholder(to field: NSTextField) {
        let font = EditorFontResolver.resolveGoalTitleNSFont()
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: font,
                .foregroundColor: placeholderColor
            ]
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: GoalHeadlineField
        weak var textField: GoalTitleTextField?
        var lastFocusNonce = 0
        private var suppressEndEditingCommit = false
        private var isActivelyEditing = false
        private var hadMarkedTextBeforeEndEditing = false

        init(parent: GoalHeadlineField) {
            self.parent = parent
        }

        func applyPendingFocusIfNeeded() {
            guard lastFocusNonce != parent.focusNonce,
                  let nsView = textField,
                  let window = nsView.window,
                  window.canBecomeKey else {
                return
            }
            if window.makeFirstResponder(nsView) {
                lastFocusNonce = parent.focusNonce
                if let editor = nsView.currentEditor() as? NSTextView {
                    editor.insertionPointColor = parent.caretColor
                    editor.setSelectedRange(NSRange(location: (nsView.stringValue as NSString).length, length: 0))
                }
            }
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            isActivelyEditing = true
            suppressEndEditingCommit = false
            hadMarkedTextBeforeEndEditing = false
            parent.bindBridge(coordinator: self)
            if let field = obj.object as? GoalTitleTextField,
               let editor = field.currentEditor() as? NSTextView {
                editor.insertionPointColor = field.caretColor
            }
            parent.onEditingChanged(true)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            suppressEndEditingCommit = false
            hadMarkedTextBeforeEndEditing = false
            parent.bindBridge(coordinator: self)
            if !isActivelyEditing {
                isActivelyEditing = true
                parent.onEditingChanged(true)
            }
            if let editor = field.currentEditor() as? NSTextView,
               !editor.hasMarkedText(),
               editor.string.contains(where: { $0 == "\n" || $0 == "\r" }) {
                let flattened = editor.string
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                let selected = editor.selectedRange()
                editor.string = flattened
                let maxLoc = (flattened as NSString).length
                editor.setSelectedRange(NSRange(location: min(selected.location, maxLoc), length: 0))
            }
            parent.text = committedString(from: field)
        }

        func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
            hadMarkedTextBeforeEndEditing = (fieldEditor as? NSTextView)?.hasMarkedText() == true
            return true
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            isActivelyEditing = false
            let wasComposing = hadMarkedTextBeforeEndEditing
            hadMarkedTextBeforeEndEditing = false
            if suppressEndEditingCommit {
                suppressEndEditingCommit = false
                parent.onEditingChanged(false)
                return
            }
            let editor = field.currentEditor() as? NSTextView
            let hadMarkedText = (editor?.hasMarkedText() == true) || wasComposing
            let committed = Self.resolveCommittedGoalText(
                committed: committedString(from: field),
                hadMarkedText: hadMarkedText,
                savedGoal: parent.savedGoal
            )
            field.stringValue = committed
            parent.onCommit(committed, false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertLineBreak(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                commitPendingEdit(moveToTodo: true)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                return cancelEditing()
            }
            return false
        }

        /// Synchronously extracts committed (non-marked IME) text and saves immediately so
        /// page flips, collapses, pin toggles, edge hides, directory migrations, or quit never drop edits.
        func commitPendingEdit(moveToTodo: Bool = false) {
            guard let field = textField else { return }
            let editor = field.currentEditor() as? NSTextView
            guard isActivelyEditing || editor != nil else { return }

            let hadMarkedText = (editor?.hasMarkedText() == true) || hadMarkedTextBeforeEndEditing
            let committed = Self.resolveCommittedGoalText(
                committed: committedString(from: field),
                hadMarkedText: hadMarkedText,
                savedGoal: parent.savedGoal
            )
            suppressEndEditingCommit = true
            hadMarkedTextBeforeEndEditing = false
            defer { suppressEndEditingCommit = false }
            isActivelyEditing = false

            if let editor {
                if editor.hasMarkedText() {
                    editor.unmarkText()
                }
                if editor.string != committed {
                    editor.string = committed
                }
            }
            field.stringValue = committed
            if field.currentEditor() != nil {
                field.window?.makeFirstResponder(nil)
            }
            parent.onCommit(committed, moveToTodo)
        }

        static func resolveCommittedGoalText(
            committed: String,
            hadMarkedText: Bool,
            savedGoal: String
        ) -> String {
            if hadMarkedText,
               committed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return savedGoal
            }
            return committed
        }

        @discardableResult
        func cancelEditing() -> Bool {
            guard let field = textField else { return false }
            guard isActivelyEditing || field.currentEditor() != nil else { return false }
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return false
            }
            suppressEndEditingCommit = true
            defer { suppressEndEditingCommit = false }
            isActivelyEditing = false
            let reverted = parent.savedGoal
            if let editor = field.currentEditor() as? NSTextView {
                editor.string = reverted
            }
            field.stringValue = reverted
            parent.onCancel()
            if field.currentEditor() != nil {
                field.window?.makeFirstResponder(nil)
            }
            return true
        }

        /// Returns the text excluding any uncommitted IME composition (`markedRange`) so
        /// collapsing mid-composition keeps already-committed characters without saving raw pinyin.
        private func committedString(from field: NSTextField) -> String {
            guard let editor = field.currentEditor() as? NSTextView else {
                return field.stringValue
            }
            let raw = editor.string
            guard editor.hasMarkedText() else {
                return raw
            }
            let marked = editor.markedRange()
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

final class GoalTitleTextField: NSTextField {
    var caretColor: NSColor = NSColor(hex: 0xBD8B41)
    var onDidMoveToWindow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result, let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = caretColor
        }
        return result
    }
}

// MARK: - Goal Todo Row

private struct GoalTodoRowView: View {
    let item: GoalTodoItem
    let placeholder: String?
    let resolvedFont: ResolvedEditorFont
    let availableWidth: CGFloat
    let isFocused: Bool
    let focusNonce: Int
    let onTextChange: (String) -> Void
    let onToggleDone: () -> Void
    let onSubmitNewLine: () -> Void
    let onDeleteEmptyRow: () -> Void
    let onNavigateVertical: (Int) -> Void
    let onDidFocus: (Bool) -> Void

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 26

    private var canCheck: Bool {
        !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Button(action: onToggleDone) {
                GoalCheckboxGlyph(
                    isDone: item.isDone,
                    borderColor: palette.goalCheckboxBorder,
                    fillColor: palette.goalCheckboxFill,
                    checkmarkColor: palette.goalCheckboxCheckmark
                )
                .frame(width: 15, height: 15)
                .padding(.top, resolvedFont.isHandwrittenActive ? 5.5 : 4.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCheck)
            .accessibilityLabel(item.text.isEmpty ? (placeholder ?? "") : item.text)

            ZStack(alignment: .topLeading) {
                if let placeholder, item.text.isEmpty {
                    Text(placeholder)
                        .font(resolvedFont.swiftUIFont())
                        .foregroundStyle(palette.goalPlaceholderText)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                }

                GoalTodoTextView(
                    text: item.text,
                    isDone: item.isDone,
                    resolvedFont: resolvedFont,
                    textColor: NSColor(palette.goalTodoText),
                    caretColor: NSColor(palette.goalUnderlineStroke),
                    availableWidth: availableWidth,
                    isFocused: isFocused,
                    focusNonce: focusNonce,
                    measuredHeight: $measuredHeight,
                    onTextChange: onTextChange,
                    onSubmitNewLine: onSubmitNewLine,
                    onDeleteEmptyRow: onDeleteEmptyRow,
                    onNavigateVertical: onNavigateVertical,
                    onDidFocus: onDidFocus
                )
                .frame(width: availableWidth, height: max(26, measuredHeight), alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GoalCheckboxGlyph: View {
    let isDone: Bool
    let borderColor: Color
    let fillColor: Color
    let checkmarkColor: Color

    var body: some View {
        ZStack {
            Circle()
                .fill(isDone ? fillColor : .clear)
            Circle()
                .strokeBorder(isDone ? fillColor : borderColor, lineWidth: 1.5)
            if isDone {
                Path { p in
                    p.move(to: CGPoint(x: 3.8, y: 7.7))
                    p.addLine(to: CGPoint(x: 6.4, y: 10.3))
                    p.addLine(to: CGPoint(x: 11.4, y: 4.9))
                }
                .stroke(
                    checkmarkColor,
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }
}

// MARK: - Self-Sizing Multiline Todo NSTextView (IME-safe, zero-latency focus)

private struct GoalTodoTextView: NSViewRepresentable {
    let text: String
    let isDone: Bool
    let resolvedFont: ResolvedEditorFont
    let textColor: NSColor
    let caretColor: NSColor
    let availableWidth: CGFloat
    let isFocused: Bool
    let focusNonce: Int
    @Binding var measuredHeight: CGFloat
    let onTextChange: (String) -> Void
    let onSubmitNewLine: () -> Void
    let onDeleteEmptyRow: () -> Void
    let onNavigateVertical: (Int) -> Void
    let onDidFocus: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> GoalRowNSTextView {
        let tv = GoalRowNSTextView(frame: NSRect(x: 0, y: 0, width: availableWidth, height: 26))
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
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
        tv.delegate = context.coordinator
        tv.onDidBecomeFirstResponder = { [weak coordinator = context.coordinator] isProgrammatic in
            coordinator?.parent.onDidFocus(!isProgrammatic)
        }
        tv.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.applyPendingFocusIfNeeded()
        }
        applyStyling(to: tv, text: text)
        context.coordinator.textView = tv
        updateHeight(for: tv)
        context.coordinator.applyPendingFocusIfNeeded()
        return tv
    }

    func updateNSView(_ nsView: GoalRowNSTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.textView = nsView
        nsView.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.applyPendingFocusIfNeeded()
        }
        if let container = nsView.textContainer, abs(container.containerSize.width - availableWidth) > 0.5 {
            container.containerSize = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        let isComposing = nsView.hasMarkedText()
        if !isComposing {
            let needsTextUpdate = nsView.string != text
            let needsStyleUpdate = context.coordinator.lastAppliedFont != resolvedFont
                || context.coordinator.lastAppliedDone != isDone
                || context.coordinator.lastAppliedColor != textColor
            if needsTextUpdate || needsStyleUpdate {
                let savedSelection = nsView.selectedRange()
                context.coordinator.isProgrammaticUpdate = true
                applyStyling(to: nsView, text: text)
                let maxLen = (nsView.string as NSString).length
                let clampedLoc = min(savedSelection.location, maxLen)
                let clampedLen = min(savedSelection.length, maxLen - clampedLoc)
                nsView.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
                context.coordinator.isProgrammaticUpdate = false
                context.coordinator.lastAppliedFont = resolvedFont
                context.coordinator.lastAppliedDone = isDone
                context.coordinator.lastAppliedColor = textColor
            }
        }
        nsView.insertionPointColor = caretColor
        updateHeight(for: nsView)
        context.coordinator.applyPendingFocusIfNeeded()
    }

    private func makeAttributes() -> [NSAttributedString.Key: Any] {
        let font = resolvedFont.regularNSFont
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = max(22, ceil(font.ascender - font.descender + font.leading))
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping

        let color = isDone ? textColor.withAlphaComponent(0.55) : textColor
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        if isDone {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = color
        }
        return attrs
    }

    private func applyStyling(to tv: NSTextView, text: String) {
        let attrs = makeAttributes()
        let attributed = NSAttributedString(string: text, attributes: attrs)
        tv.textStorage?.setAttributedString(attributed)
        tv.typingAttributes = attrs
        tv.insertionPointColor = caretColor
    }

    private func updateHeight(for tv: NSTextView) {
        let font = resolvedFont.regularNSFont
        let minLine = max(22, ceil(font.ascender - font.descender + font.leading))
        let contentHeight: CGFloat
        if let layoutManager = tv.layoutManager, let container = tv.textContainer {
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            contentHeight = max(minLine, ceil(used.height)) + 4
        } else {
            let rect = (tv.string as NSString).boundingRect(
                with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: makeAttributes()
            )
            contentHeight = max(minLine, ceil(rect.height)) + 4
        }
        if abs(measuredHeight - contentHeight) > 0.5 {
            DispatchQueue.main.async {
                measuredHeight = contentHeight
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GoalTodoTextView
        weak var textView: GoalRowNSTextView?
        var isProgrammaticUpdate = false
        var lastHandledFocusNonce = -1
        var lastAppliedFont: ResolvedEditorFont?
        var lastAppliedDone: Bool?
        var lastAppliedColor: NSColor?

        init(parent: GoalTodoTextView) {
            self.parent = parent
        }

        func applyPendingFocusIfNeeded() {
            guard parent.isFocused,
                  lastHandledFocusNonce != parent.focusNonce,
                  let nsView = textView,
                  let window = nsView.window,
                  window.canBecomeKey else {
                return
            }
            nsView.isProgrammaticFocus = true
            let ok = window.makeFirstResponder(nsView)
            nsView.isProgrammaticFocus = false
            if ok {
                lastHandledFocusNonce = parent.focusNonce
                let len = (nsView.string as NSString).length
                nsView.setSelectedRange(NSRange(location: len, length: 0))
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let tv = notification.object as? NSTextView else { return }
            guard !tv.hasMarkedText() else {
                parent.updateHeight(for: tv)
                return
            }
            // Strip any accidental pasted newlines to keep single todo item clean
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
                parent.onTextChange(cleaned)
            } else {
                parent.onTextChange(raw)
            }
            parent.updateHeight(for: tv)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmitNewLine()
                return true
            }
            if commandSelector == #selector(NSResponder.deleteBackward(_:)) {
                let sel = textView.selectedRange()
                if sel.location == 0 && sel.length == 0 && textView.string.isEmpty {
                    parent.onDeleteEmptyRow()
                    return true
                }
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                if textView.selectedRange().location == 0 {
                    parent.onNavigateVertical(-1)
                    return true
                }
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                let len = (textView.string as NSString).length
                if textView.selectedRange().location >= len {
                    parent.onNavigateVertical(1)
                    return true
                }
            }
            return false
        }
    }
}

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
