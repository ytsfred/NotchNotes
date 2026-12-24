import AppKit
import MarkdownEngine
import NotchNotesCore
import SwiftUI

@MainActor
private enum WarmInkEditorConfigCache {
    private struct Key: Hashable {
        let language: AppLanguage
        let theme: NotchTheme
        let maxImageWidth: Int
        let imageStoreID: ObjectIdentifier
    }

    private static var cache: [Key: MarkdownEditorConfiguration] = [:]

    static func configuration(
        language: AppLanguage,
        theme: NotchTheme,
        editorWidth: CGFloat,
        imageStore: LocalImageStore
    ) -> MarkdownEditorConfiguration {
        let clampedWidth = max(240, Int((editorWidth - 36).rounded()))
        let key = Key(
            language: language,
            theme: theme,
            maxImageWidth: clampedWidth,
            imageStoreID: ObjectIdentifier(imageStore)
        )
        if let existing = cache[key] {
            return existing
        }

        let services = MarkdownEditorServices(
            images: imageStore,
            syntaxHighlighter: theme.syntaxHighlighter
        )
        let config = MarkdownEditorConfiguration(
            theme: theme.editorTheme,
            services: services,
            locale: language == .chinese ? .chinese : .english,
            lists: ListStyle(indentPerLevel: NoteMetrics.column, extraLineHeight: 0),
            headings: HeadingStyle(
                fontMultipliers: NoteMetrics.headings.map { $0 / NoteMetrics.body },
                topSpacingEm: Array(repeating: 0, count: 6)
            ),
            imageEmbed: ImageEmbedStyle(
                fallbackMaxWidth: CGFloat(clampedWidth),
                paragraphSpacing: 6,
                imageGap: 6
            ),
            paragraph: ParagraphStyle(
                spacingFactor: 0,
                lineHeightExtraSpacing: 0
            ),
            overscroll: OverscrollPolicy(
                percent: 0.25,
                maxPoints: 56,
                minPoints: 56,
                activationStartFraction: 0.95,
                activationRangeFraction: 0.05
            ),
            dragSelection: DragSelectionPolicy(movementThreshold: 8, edgeTriggerDistance: 8, scrollStepPerTick: 4, ticksPerSecond: 30),
            scrollers: .vertical,
            textInsets: TextInsets(horizontal: 20, vertical: 14)
        )
        if cache.count > 24 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = config
        return config
    }
}

private struct FloatingResizeCornerGrip: View {
    @Environment(\.notchPalette) private var palette

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 9, y: 2))
            path.addLine(to: CGPoint(x: 2, y: 9))
            path.move(to: CGPoint(x: 9, y: 6))
            path.addLine(to: CGPoint(x: 6, y: 9))
        }
        .stroke(palette.ink.opacity(0.24), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        .frame(width: 10, height: 10)
    }
}

struct NotebookContentLayoutMetrics: Equatable {
    static let contentHorizontalPadding: CGFloat = 0
    static let contentBottomPadding: CGFloat = 0
    /// The dots bar replaced the old title row.
    static let toolbarHeight: CGFloat = NoteDotsStyle.barHeight
    static let editorSpacing: CGFloat = 1
    static let fileShelfHeight: CGFloat = 72
    static let shelfSpacing: CGFloat = 6
    static let markdownToolbarHeight: CGFloat = 33
    static let markdownSeparatorHeight: CGFloat = 1
    static let minimumEditorPanelHeight: CGFloat = 76
    static let minimumTextEditorHeight: CGFloat = 42

    static func noteListLayout(space: CGFloat, count: Int, grouped: Bool) -> (row: CGFloat, height: CGFloat) {
        let available = space - (space >= 242 ? 41 : 8)
        let inset: CGFloat = grouped ? 21 : 12
        // Fit the first seven at compact sizes, then keep a comfortable scrolling target.
        let capacity = max(6, Int((available - inset) / 28))
        let rows = CGFloat(min(capacity, max(count, 1)))
        let row = min(40, max(24, floor((available - inset) / rows)))
        return (row, min(available, CGFloat(count) * row + inset))
    }

    let toolbarTopPadding: CGFloat
    let noteEditorPanelSize: CGSize
    let textEditorHeight: CGFloat
    let totalRequiredHeight: CGFloat

    init(
        layout: NotchLayout,
        isFileShelfVisible: Bool,
        isPinned: Bool = false,
        containerSize: CGSize? = nil
    ) {
        let effectiveSize = containerSize ?? layout.expandedSize
        let topPadding = isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset
        let shelfContribution = isFileShelfVisible ? (Self.fileShelfHeight + Self.shelfSpacing + 8) : 0
        let availablePanelHeight = effectiveSize.height
            - topPadding
            - Self.contentBottomPadding
            - Self.toolbarHeight
            - Self.editorSpacing
            - shelfContribution
        let panelHeight = max(availablePanelHeight, Self.minimumEditorPanelHeight)
        let editorHeight = max(
            panelHeight - Self.markdownToolbarHeight - Self.markdownSeparatorHeight,
            Self.minimumTextEditorHeight
        )
        let panelWidth = effectiveSize.width

        self.toolbarTopPadding = topPadding
        self.noteEditorPanelSize = CGSize(width: panelWidth, height: panelHeight)
        self.textEditorHeight = editorHeight
        self.totalRequiredHeight = topPadding
            + Self.toolbarHeight
            + Self.editorSpacing
            + max(panelHeight, editorHeight + Self.markdownSeparatorHeight + Self.markdownToolbarHeight)
            + shelfContribution
            + Self.contentBottomPadding
    }
}

@MainActor
final class DrawerState: ObservableObject {
    @Published var highlightedNoteID: UUID?
    @Published var isShowingGoalPage = false
    @Published var goalWriteAnimationPhase: GoalWriteAnimationPhase = .idle
    @Published var isEditingGoalTitle = false
    private weak var goalTitleEditOwner: AnyObject?
    var onCommitPendingGoalTitleEdit: (() -> Void)?
    var onCancelGoalTitleEdit: (() -> Bool)?
    private var goalWriteAnimationGeneration = 0

    func registerGoalTitleEditHandlers(
        owner: AnyObject,
        commit: @escaping () -> Void,
        cancel: @escaping () -> Bool
    ) {
        goalTitleEditOwner = owner
        onCommitPendingGoalTitleEdit = commit
        onCancelGoalTitleEdit = cancel
    }

    func unregisterGoalTitleEditHandlers(owner: AnyObject) {
        guard goalTitleEditOwner === owner else { return }
        goalTitleEditOwner = nil
        onCommitPendingGoalTitleEdit = nil
        onCancelGoalTitleEdit = nil
    }

    func commitPendingGoalTitleEditIfNeeded() {
        onCommitPendingGoalTitleEdit?()
    }

    func cancelPendingGoalTitleEditIfEditing() -> Bool {
        if let cancel = onCancelGoalTitleEdit, cancel() {
            return true
        }
        return false
    }

    func showNotes(_ store: NoteStore) {
        commitPendingGoalTitleEditIfNeeded()
        highlightedNoteID = store.activeTabID
    }

    func showGoalPage(store: NoteStore, editor: EditorInteractionState) {
        highlightedNoteID = nil
        guard !isShowingGoalPage else { return }
        if !editor.hasMarkedText(), let range = editor.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        finishGoalWriteAnimationImmediately()
        isShowingGoalPage = true
    }

    func selectNote(_ id: UUID, store: NoteStore, editor: EditorInteractionState) {
        commitPendingGoalTitleEditIfNeeded()
        highlightedNoteID = nil
        let wasShowingGoal = isShowingGoalPage
        if !wasShowingGoal && (store.activeTabID == id || editor.hasMarkedText()) {
            return
        }
        if !wasShowingGoal, let range = editor.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        finishGoalWriteAnimationImmediately()
        isShowingGoalPage = false
        store.selectTab(id)
    }

    @discardableResult
    func prepareGoalWriteAnimation() -> Int {
        goalWriteAnimationGeneration += 1
        goalWriteAnimationPhase = .pending(generation: goalWriteAnimationGeneration)
        return goalWriteAnimationGeneration
    }

    func startGoalWriteAnimation(generation: Int) {
        guard goalWriteAnimationGeneration == generation, isShowingGoalPage else { return }
        goalWriteAnimationPhase = .writing(generation: generation)
    }

    func finishGoalWriteAnimationImmediately() {
        goalWriteAnimationGeneration += 1
        if goalWriteAnimationPhase != .idle {
            goalWriteAnimationPhase = .idle
        }
    }

    let focusTimer = FocusTimer()
    @Published var isExpanded = false
    @Published var revealProgress: CGFloat = 0
    @Published var isPinned = false
    @Published var floatingSize: CGSize? = nil
    @Published var dockedHeight: CGFloat? = nil
    @Published var hasManualFloatingHeight = false
    @Published var isNotchSnapTargeted = false
    @Published var isRightEdgeDocked = false
    @Published var isRightEdgeRevealed = false
    @Published var isRightEdgeDockTargeted = false
    @Published var isWindowDragging = false
    let dotsHover = NoteDotsHoverState()
}

struct NotebookView: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var fileShelfStore: FileShelfStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    let layout: NotchLayout
    var onResetFloatingHeight: (() -> Void)? = nil
    var onShareNote: (() -> Void)? = nil
    var onWindowDragBegin: ((NSEvent) -> Void)? = nil
    var onWindowDragChange: ((NSEvent) -> Void)? = nil
    var onWindowDragEnd: ((NSEvent) -> Void)? = nil

    init(
        store: NoteStore,
        goalStore: GoalStore = GoalStore.ephemeral(),
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        fileShelfStore: FileShelfStore,
        workspaceState: NotebookWorkspaceState,
        drawerState: DrawerState,
        editorInteractionState: EditorInteractionState,
        slashSession: SlashCommandSession,
        layout: NotchLayout,
        onResetFloatingHeight: (() -> Void)? = nil,
        onShareNote: (() -> Void)? = nil,
        onWindowDragBegin: ((NSEvent) -> Void)? = nil,
        onWindowDragChange: ((NSEvent) -> Void)? = nil,
        onWindowDragEnd: ((NSEvent) -> Void)? = nil
    ) {
        self.store = store
        self.goalStore = goalStore
        self.settingsStore = settingsStore
        self.imageStore = imageStore
        self.fileShelfStore = fileShelfStore
        self.workspaceState = workspaceState
        self.drawerState = drawerState
        self.editorInteractionState = editorInteractionState
        self.slashSession = slashSession
        self.layout = layout
        self.onResetFloatingHeight = onResetFloatingHeight
        self.onShareNote = onShareNote
        self.onWindowDragBegin = onWindowDragBegin
        self.onWindowDragChange = onWindowDragChange
        self.onWindowDragEnd = onWindowDragEnd
    }

    private var activeSize: CGSize {
        if drawerState.isPinned {
            return drawerState.floatingSize ?? layout.expandedSize
        }
        if let dockedHeight = drawerState.dockedHeight {
            return CGSize(width: layout.expandedSize.width, height: dockedHeight)
        }
        return layout.expandedSize
    }

    var body: some View {
        // Preserve the editor and its scroll position across pin changes.
        // Capture the target with this state update. A cached GeometryReader
        // closure can otherwise retain the previous docked layout.
        let targetSize = activeSize
        let isPinned = drawerState.isPinned
        let revealProgress = drawerState.revealProgress
        let isNotchSnapTargeted = drawerState.isNotchSnapTargeted
        let isRightEdgeDocked = drawerState.isRightEdgeDocked
        let isRightEdgeDockTargeted = drawerState.isRightEdgeDockTargeted
        let highlightedNoteID = drawerState.highlightedNoteID
        GeometryReader { proxy in
            let live = (isPinned || (revealProgress >= 0.999 && abs(proxy.size.width - targetSize.width) <= 1))
                && proxy.size.width > 1
                && proxy.size.height > 1
            drawerView(
                size: live ? proxy.size : targetSize,
                isPinned: isPinned,
                isNotchSnapTargeted: isNotchSnapTargeted,
                isRightEdgeDocked: isRightEdgeDocked,
                isRightEdgeDockTargeted: isRightEdgeDockTargeted,
                highlightedNoteID: highlightedNoteID
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .dropDestination(for: URL.self) { urls, _ in
            guard !workspaceState.isDraggingShelfItem else {
                workspaceState.isShelfDropTargeted = false
                return false
            }
            return receiveDroppedFiles(urls)
        } isTargeted: { isTargeted in
            withAnimation(shelfAnimation) {
                workspaceState.isShelfDropTargeted = isTargeted
                    && !workspaceState.isDraggingShelfItem
            }
        }
        .notchTheme(settingsStore.theme)
        .environment(\.locale, settingsStore.language.locale)
    }

    /// NotebookView sets the environment palette, so it reads the theme directly.
    private var palette: NotchVisualPalette { settingsStore.theme.palette }

    private func drawerView(
        size: CGSize,
        isPinned: Bool,
        isNotchSnapTargeted: Bool,
        isRightEdgeDocked: Bool,
        isRightEdgeDockTargeted: Bool,
        highlightedNoteID: UUID?
    ) -> some View {
        let isSnapTargeted = isPinned && !isRightEdgeDocked && isNotchSnapTargeted
        let isEdgeTargeted = isPinned && !isRightEdgeDocked && isRightEdgeDockTargeted
        let isAnyDockTarget = isSnapTargeted || isEdgeTargeted
        let edgeDockedShape = UnevenRoundedRectangle(
            topLeadingRadius: 18,
            bottomLeadingRadius: 18,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
        )
        return ZStack(alignment: .top) {
            expandedContent(size: size, isPinned: isPinned)
                .frame(width: size.width, height: size.height)
                .opacity(expandedContentOpacity)

            if highlightedNoteID != nil {
                noteList(size: size)
                    .zIndex(1)
            }

            noteDotsBar(width: size.width, isPinned: isPinned, isListOpen: highlightedNoteID != nil)
                .opacity(expandedContentOpacity)
                .zIndex(2)
        }
        .onHover { inside in
            if drawerState.dotsHover.isPanelHovered != inside { drawerState.dotsHover.isPanelHovered = inside }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .background {
            if isPinned {
                LinearGradient(
                    colors: [palette.floatingTop, palette.floatingBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                DockedPanelBackground(
                    palette: palette,
                    hasPhysicalNotch: layout.hasPhysicalNotch
                )
            }
        }
        .mask {
            if isPinned {
                if isRightEdgeDocked {
                    edgeDockedShape
                } else {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                }
            } else {
                revealShape
            }
        }
        .overlay {
            let rimGradient = LinearGradient(
                colors: isAnyDockTarget
                    ? [
                        palette.accent.opacity(0.68),
                        palette.accent.opacity(0.28),
                        palette.rimTint.opacity(0.08)
                    ]
                    : palette.rimColors(pinned: isPinned),
                startPoint: isEdgeTargeted ? .trailing : .top,
                endPoint: isEdgeTargeted ? .leading : .bottom
            )
            if isPinned {
                if isRightEdgeDocked {
                    edgeDockedShape
                        .strokeBorder(rimGradient, lineWidth: 1)
                } else {
                    ZStack(alignment: .bottomTrailing) {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(rimGradient, lineWidth: isAnyDockTarget ? 1.5 : 1)

                        FloatingResizeCornerGrip()
                            .padding(.trailing, 5)
                            .padding(.bottom, 5)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                revealShape.stroke(rimGradient, lineWidth: 1)
            }
        }
        .scaleEffect(isAnyDockTarget ? 0.975 : 1.0, anchor: isEdgeTargeted ? .trailing : .top)
        .animation(.spring(response: 0.20, dampingFraction: 0.82), value: isAnyDockTarget)
        .contentShape(Rectangle())
        .allowsHitTesting(drawerState.isExpanded)
    }

    private func noteDotsBar(width: CGFloat, isPinned: Bool, isListOpen: Bool) -> some View {
        let tabs = store.tabs
        let language = settingsStore.language
        let strings = settingsStore.strings
        let goalTitle = goalStore.hasGoal ? goalStore.trimmedGoal : strings.goalPageTitle
        let dotTitles = [goalTitle] + tabs.map { store.title(for: $0.id, language: language) }
        let dotIDs = [GoalPageConstants.dotID] + tabs.map(\.id)
        let currentIndex: Int = {
            if drawerState.isShowingGoalPage { return 0 }
            return (tabs.firstIndex { $0.id == store.activeTabID } ?? 0) + 1
        }()
        return NoteDotsTopBar(
            titles: dotTitles,
            ids: dotIDs,
            currentIndex: currentIndex,
            hasGoalFirstDot: true,
            width: width,
            topInset: isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset,
            isListOpen: isListOpen,
            isWindowDragging: drawerState.isWindowDragging,
            isSnapTargeted: isPinned && drawerState.isNotchSnapTargeted,
            strings: strings,
            helpText: isPinned ? strings.dragToMoveWindow : strings.dragToDetachWindow,
            actions: NoteDotsTopBar.Actions(
                select: { index in
                    if index == 0 {
                        drawerState.showGoalPage(store: store, editor: editorInteractionState)
                    } else {
                        let tabIndex = index - 1
                        guard store.tabs.indices.contains(tabIndex) else { return }
                        drawerState.selectNote(store.tabs[tabIndex].id, store: store, editor: editorInteractionState)
                    }
                },
                toggleList: toggleNoteList,
                closeList: { drawerState.highlightedNoteID = nil },
                addNote: {
                    drawerState.commitPendingGoalTitleEditIfNeeded()
                    rememberSelection()
                    drawerState.highlightedNoteID = nil
                    drawerState.finishGoalWriteAnimationImmediately()
                    drawerState.isShowingGoalPage = false
                    store.addTab()
                },
                menu: { index in
                    guard index > 0 else { return nil }
                    let tabIndex = index - 1
                    return store.tabs.indices.contains(tabIndex) ? noteActionsMenu(store.tabs[tabIndex].id) : nil
                },
                dragBegin: onWindowDragBegin,
                dragChange: onWindowDragChange,
                dragEnd: onWindowDragEnd,
                doubleClickBlank: isPinned ? onResetFloatingHeight : nil
            ),
            hover: drawerState.dotsHover
        )
    }

    private func expandedContent(size: CGSize, isPinned: Bool) -> some View {
        let metrics = NotebookContentLayoutMetrics(
            layout: layout,
            isFileShelfVisible: isFileShelfVisible,
            isPinned: isPinned,
            containerSize: size
        )
        let currentShelfSize = CGSize(width: max(size.width - 24, 220), height: fileShelfHeight)

        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                Color.clear
                    .frame(width: size.width, height: toolbarHeight)
                VStack(spacing: shelfSpacing) {
                    MarkdownEditorPanel(
                        store: store,
                        goalStore: goalStore,
                        settingsStore: settingsStore,
                        imageStore: imageStore,
                        workspaceState: workspaceState,
                        drawerState: drawerState,
                        editorInteractionState: editorInteractionState,
                        slashSession: slashSession,
                        size: metrics.noteEditorPanelSize,
                        drawerSize: size,
                        onResetFloatingHeight: onResetFloatingHeight,
                        onShareNote: onShareNote
                    )
                    .frame(width: size.width, height: metrics.noteEditorPanelSize.height)

                    if isFileShelfVisible {
                        FileShelfView(
                            store: fileShelfStore,
                            workspaceState: workspaceState,
                            size: currentShelfSize,
                            language: settingsStore.language
                        )
                        .frame(width: currentShelfSize.width, height: currentShelfSize.height)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .transition(
                            .move(edge: .bottom)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.98, anchor: .bottom))
                        )
                    }
                }
                .animation(shelfAnimation, value: isFileShelfVisible)
            }
        }
        .padding(.top, metrics.toolbarTopPadding)
        .padding(.bottom, contentBottomPadding)
        .onAppear {
            editorInteractionState.onSelectionChange = { [weak store] range in
                guard let store else { return }
                store.updateSelection(for: store.activeTabID, range: range)
            }
            editorInteractionState.onEditorSnapshotChange = { [weak slashSession, weak editorInteractionState] snapshot in
                slashSession?.update(
                    text: snapshot.text,
                    selectedRange: snapshot.selectedRange,
                    hasMarkedText: snapshot.hasMarkedText
                )
                editorInteractionState?.onSlashSessionDidUpdate?()
            }
            editorInteractionState.restoreSelection(store.selectionRange(for: store.activeTabID))
        }
        .onChange(of: store.tabs.count) { _, _ in
            if let id = drawerState.highlightedNoteID, !store.tabs.contains(where: { $0.id == id }) {
                drawerState.highlightedNoteID = store.activeTabID
            }
        }
        .onChange(of: store.activeTabID) { _, newTabID in
            drawerState.highlightedNoteID = nil
            slashSession.reset()
            editorInteractionState.onSlashSessionDidUpdate?()
            editorInteractionState.restoreSelection(
                store.selectionRange(for: newTabID),
                reveal: false
            )
        }
        .onChange(of: drawerState.isExpanded) { _, isExpanded in
            if !isExpanded {
                let hover = drawerState.dotsHover
                hover.isBarHovered = false
                hover.hoveredIndex = nil
                hover.isPanelHovered = false
                slashSession.reset()
                editorInteractionState.onSlashSessionDidUpdate?()
            }
        }
        .onDisappear {
            slashSession.reset()
            workspaceState.isShelfDropTargeted = false
            workspaceState.isDraggingShelfItem = false
        }
    }

    private var revealShape: NotchRevealShape {
        NotchRevealShape(compact: layout.compactSize, progress: drawerState.revealProgress)
    }

    private var expandedContentOpacity: CGFloat {
        let progress = drawerState.revealProgress
        return min(max((progress - 0.42) / 0.34, 0), 1)
    }

    private var contentMetrics: NotebookContentLayoutMetrics {
        NotebookContentLayoutMetrics(
            layout: layout,
            isFileShelfVisible: isFileShelfVisible,
            isPinned: drawerState.isPinned,
            containerSize: activeSize
        )
    }

    private var noteEditorSize: CGSize {
        contentMetrics.noteEditorPanelSize
    }

    private var fileShelfSize: CGSize {
        CGSize(
            width: max(activeSize.width - 24, 220),
            height: fileShelfHeight
        )
    }

    private var toolbarTopPadding: CGFloat {
        contentMetrics.toolbarTopPadding
    }

    private var contentHorizontalPadding: CGFloat {
        NotebookContentLayoutMetrics.contentHorizontalPadding
    }

    private var contentBottomPadding: CGFloat {
        NotebookContentLayoutMetrics.contentBottomPadding
    }

    private var toolbarHeight: CGFloat {
        NotebookContentLayoutMetrics.toolbarHeight
    }

    private var editorSpacing: CGFloat {
        NotebookContentLayoutMetrics.editorSpacing
    }

    private var fileShelfHeight: CGFloat {
        NotebookContentLayoutMetrics.fileShelfHeight
    }

    private var shelfSpacing: CGFloat {
        NotebookContentLayoutMetrics.shelfSpacing
    }

    private var isFileShelfVisible: Bool {
        workspaceState.isShelfDropTargeted || !fileShelfStore.items.isEmpty
    }

    private var shelfAnimation: Animation {
        .spring(response: 0.22, dampingFraction: 0.88)
    }

    private func receiveDroppedFiles(_ urls: [URL]) -> Bool {
        let didAcceptDrop = fileShelfStore.acceptDrop(urls)
        workspaceState.isShelfDropTargeted = false
        return didAcceptDrop
    }

}

private struct SettingsMenu: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    let currentExpandedSize: NSSize
    @Environment(\.notchPalette) private var palette
    @State private var isHovering = false
    @State private var cliAlertTitle = ""
    @State private var cliAlertMessage: String?

    private var strings: AppStrings {
        settingsStore.strings
    }

    var body: some View {
        let language = settingsStore.language
        let strings = AppStrings(language: language)

        Menu {
            Text(strings.openTriggerHeader(settingsStore.triggerMode.title(for: language)))

            ForEach(TriggerMode.allCases) { mode in
                Button {
                    settingsStore.triggerMode = mode
                } label: {
                    Label(
                        mode.title(for: language),
                        systemImage: settingsStore.triggerMode == mode
                            ? "checkmark"
                            : mode.systemImage
                    )
                }
            }

            Divider()

            Menu {
                ForEach([DrawerSizePreset.small, .medium, .large]) { preset in
                    Button {
                        settingsStore.drawerSizePreset = preset
                    } label: {
                        Label(
                            strings.drawerSizePresetMenuItem(preset),
                            systemImage: settingsStore.drawerSizePreset == preset
                                ? "checkmark"
                                : preset.systemImage
                        )
                    }
                }

                Divider()

                Button {
                    SettingsDialogCoordinator.promptCustomWindowSize(
                        settingsStore: settingsStore,
                        currentExpandedSize: currentExpandedSize,
                        workspaceState: workspaceState
                    )
                } label: {
                    let title = settingsStore.drawerSizePreset == .custom
                        ? strings.customWindowSizeActiveMenuItem(
                            width: settingsStore.customDrawerWidth,
                            height: settingsStore.customDrawerHeight
                        )
                        : strings.customWindowSizeMenuItem
                    Label(
                        title,
                        systemImage: settingsStore.drawerSizePreset == .custom
                            ? "checkmark"
                            : DrawerSizePreset.custom.systemImage
                    )
                }
            } label: {
                Label(
                    strings.windowSizeHeader(strings.drawerSizeSummary(settingsStore.drawerSizePreference)),
                    systemImage: "aspectratio"
                )
            }

            Menu {
                Button {
                    settingsStore.displaySelection = .followPointer
                } label: {
                    Label(
                        strings.automaticDisplay,
                        systemImage: settingsStore.displaySelection == .followPointer
                            ? "checkmark"
                            : "rectangle.on.rectangle"
                    )
                }

                ForEach(NotchGeometry.displayOptions(language: language)) { display in
                    Button {
                        settingsStore.displaySelection = .fixed(display.id)
                    } label: {
                        Label(
                            display.name,
                            systemImage: settingsStore.displaySelection == .fixed(display.id)
                                ? "checkmark"
                                : "display"
                        )
                    }
                }
            } label: {
                Label(strings.displayHeader(selectedDisplayTitle), systemImage: "display")
            }

            Menu {
                if !store.displayStoragePath.isEmpty {
                    Text(strings.storageLocationPathHeader(store.displayStoragePath))
                    Divider()
                }

                Button {
                    SettingsDialogCoordinator.revealStorageLocation(in: store)
                } label: {
                    Label(strings.revealStorageInFinder, systemImage: "folder")
                }

                Button {
                    SettingsDialogCoordinator.chooseStorageLocation(
                        store: store,
                        settingsStore: settingsStore,
                        workspaceState: workspaceState
                    )
                } label: {
                    Label(strings.changeStorageLocation, systemImage: "folder.badge.gearshape")
                }

                Button {
                    SettingsDialogCoordinator.resetStorageLocation(
                        store: store,
                        settingsStore: settingsStore,
                        workspaceState: workspaceState
                    )
                } label: {
                    Label(strings.resetStorageLocation, systemImage: "arrow.counterclockwise")
                }
                .disabled(!store.isUsingCustomStorageDirectory)
            } label: {
                Label(strings.storageLocationMenuTitle, systemImage: "folder")
            }

            Menu {
                ForEach(AppearanceMode.allCases) { mode in
                    Button {
                        settingsStore.appearanceMode = mode
                    } label: {
                        Label(
                            strings.appearanceModeTitle(mode),
                            systemImage: settingsStore.appearanceMode == mode
                                ? "checkmark"
                                : mode.systemImage
                        )
                    }
                }
            } label: {
                Label(
                    strings.appearanceHeader(strings.appearanceModeTitle(settingsStore.appearanceMode)),
                    systemImage: "circle.lefthalf.filled"
                )
            }

            Menu {
                ForEach(EditorFontStyle.allCases) { fontOption in
                    Button {
                        settingsStore.editorFontStyle = fontOption
                    } label: {
                        Label(
                            strings.editorFontStyleTitle(fontOption),
                            systemImage: settingsStore.editorFontStyle == fontOption
                                ? "checkmark"
                                : fontOption.systemImage
                        )
                    }
                }
            } label: {
                Label(
                    strings.fontHeader(strings.editorFontStyleTitle(settingsStore.editorFontStyle)),
                    systemImage: settingsStore.editorFontStyle.systemImage
                )
            }

            Menu {
                ForEach(AppLanguage.allCases) { option in
                    Button {
                        settingsStore.language = option
                    } label: {
                        Label(
                            option.nativeDisplayName,
                            systemImage: language == option
                                ? "checkmark"
                                : "globe"
                        )
                    }
                }
            } label: {
                Label(strings.languageHeader, systemImage: "globe")
            }

            Divider()

            Button {
                settingsStore.toggleLaunchAtLogin()
            } label: {
                Label(
                    strings.launchAtLogin,
                    systemImage: settingsStore.isLaunchAtLoginEnabled
                        ? "checkmark"
                        : "power.circle"
                )
            }

            Button {
                installCLICommand()
            } label: {
                Label(strings.installCLICommand, systemImage: "terminal")
            }

            Button {
                copyAgentSkillPrompt()
            } label: {
                Label(strings.copyAgentSkillPrompt, systemImage: "sparkles")
            }

            Divider()

            Button {
                NSApp.terminate(nil)
            } label: {
                Label(strings.quitNotchNotes, systemImage: "power")
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.foreground(isHovering ? 0.88 : 0.76))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.ink.opacity(isHovering ? 0.085 : 0.055))
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(palette.foreground(0.76))
        .onHover { isHovering = $0 }
        .pointingHandCursor()
        .help(strings.settings)
        .accessibilityLabel(strings.settings)
        .background {
            Color.clear
                .alert(
                    strings.couldNotUpdateLaunchAtLoginTitle,
                    isPresented: Binding(
                        get: { settingsStore.launchAtLoginErrorMessage != nil },
                        set: { isPresented in
                            if !isPresented {
                                settingsStore.dismissLaunchAtLoginError()
                            }
                        }
                    )
                ) {
                    if settingsStore.launchAtLoginNeedsApproval {
                        Button(strings.openSystemSettings) {
                            settingsStore.openLaunchAtLoginApprovalSettings()
                        }
                    }
                    Button(strings.ok) {
                        settingsStore.dismissLaunchAtLoginError()
                    }
                } message: {
                    Text(settingsStore.launchAtLoginErrorMessage ?? "")
                }
        }
        .background {
            Color.clear
                .alert(
                    cliAlertTitle,
                    isPresented: Binding(
                        get: { cliAlertMessage != nil },
                        set: { isPresented in
                            if !isPresented {
                                cliAlertMessage = nil
                            }
                        }
                    )
                ) {
                    Button(strings.ok) {
                        cliAlertMessage = nil
                    }
                } message: {
                    Text(cliAlertMessage ?? "")
                }
        }
    }

    private func installCLICommand() {
        let strings = settingsStore.strings
        do {
            let result = try CLIInstaller.install()
            cliAlertTitle = strings.cliInstalledTitle
            cliAlertMessage = strings.cliInstallSuccessMessage(for: result)
        } catch {
            cliAlertTitle = strings.couldNotInstallCLITitle
            cliAlertMessage = strings.cliInstallErrorMessage(for: error)
        }
    }

    private func copyAgentSkillPrompt() {
        let strings = settingsStore.strings
        let prompt = AgentSkillSetup.installPrompt(isChinese: settingsStore.language == .chinese)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        cliAlertTitle = strings.agentSkillPromptCopiedTitle
        cliAlertMessage = strings.agentSkillPromptCopiedMessage
    }

    private var selectedDisplayTitle: String {
        let language = settingsStore.language
        let strings = AppStrings(language: language)
        guard let selectedDisplayID = settingsStore.selectedDisplayID else {
            return strings.automaticDisplay
        }
        guard let display = NotchGeometry.displayOptions(language: language).first(where: {
            $0.id == selectedDisplayID
        }) else {
            return strings.disconnectedDisplay
        }

        return display.name
    }
}

private struct KeepAwakeButton: View {
    @ObservedObject var settingsStore: AppSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var steamBurstID = 0

    var body: some View {
        let strings = settingsStore.strings

        Button {
            settingsStore.toggleKeepAwake()
        } label: {
            ZStack {
                Image(systemName: settingsStore.isKeepingAwake ? "cup.and.saucer.fill" : "cup.and.saucer")

                if steamBurstID > 0 {
                    CoffeeSteamBurst()
                        .id(steamBurstID)
                        .offset(y: -12)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: 24, height: 24)
            .overlay(alignment: .bottomTrailing) {
                if settingsStore.isUsingExternalKeepAwake {
                    Image(systemName: "link")
                        .font(.system(size: 8, weight: .bold))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(KeepAwakeButtonStyle(isActive: settingsStore.isKeepingAwake))
        .disabled(settingsStore.isChangingKeepAwake)
        .help(helpText)
        .accessibilityLabel(helpText)
        .accessibilityValue(
            settingsStore.isUsingExternalKeepAwake
                ? strings.accessibilityExternalOn
                : (settingsStore.isKeepingAwake ? strings.accessibilityOn : strings.accessibilityOff)
        )
        .onChange(of: settingsStore.isKeepingAwake) { oldValue, newValue in
            if !oldValue, newValue, !reduceMotion {
                steamBurstID += 1
            }
        }
        .alert(
            settingsStore.keepAwakeAlertTitle,
            isPresented: Binding(
                get: { settingsStore.keepAwakeErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        settingsStore.dismissKeepAwakeError(acknowledging: false)
                    }
                }
            )
        ) {
            if settingsStore.keepAwakeNeedsApproval {
                Button(strings.openSystemSettings) {
                    settingsStore.openKeepAwakeApprovalSettings()
                }
            }
            if settingsStore.cupRequiresRelaunch {
                Button(strings.saveAndQuit) {
                    settingsStore.dismissKeepAwakeError()
                    NSApp.terminate(nil)
                }
            }
            Button(strings.ok) {
                settingsStore.dismissKeepAwakeError()
            }
        } message: {
            Text(settingsStore.keepAwakeErrorMessage ?? "")
        }
    }

    private var helpText: String {
        let strings = settingsStore.strings
        if settingsStore.isChangingKeepAwake {
            return strings.changingKeepAwake
        }
        if settingsStore.isUsingExternalKeepAwake {
            return strings.externalKeepAwakeHelp
        }
        return settingsStore.isKeepingAwake
            ? strings.stopKeepingAwake
            : strings.keepMacAwake
    }
}

private struct CoffeeSteamBurst: View {
    var body: some View {
        HStack(spacing: 0.5) {
            CoffeeSteamTrail(delay: 0, bend: -1.15, drift: -0.75, height: 10)
            CoffeeSteamTrail(delay: 0.07, bend: 1.05, drift: 0.25, height: 12)
            CoffeeSteamTrail(delay: 0.14, bend: -0.9, drift: 0.75, height: 9)
        }
        .frame(width: 18, height: 14, alignment: .bottom)
    }
}

private struct CoffeeSteamTrail: View {
    @Environment(\.notchPalette) private var palette
    let delay: Double
    let bend: CGFloat
    let drift: CGFloat
    let height: CGFloat

    @State private var progress: CGFloat = 0
    @State private var trailOpacity = 0.0

    var body: some View {
        CoffeeSteamCurve(bend: bend)
            .trim(from: max(0, progress - 0.52), to: progress)
            .stroke(
                palette.foreground(0.94),
                style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round)
            )
            .frame(width: 4.5, height: height)
            .opacity(trailOpacity)
            .offset(
                x: drift * progress,
                y: 4 - (10 * progress)
            )
            .task {
                do {
                    try await Task.sleep(for: .seconds(delay))

                    withAnimation(.easeOut(duration: 0.16)) {
                        trailOpacity = 0.94
                    }
                    withAnimation(.easeOut(duration: 0.8)) {
                        progress = 1
                    }

                    try await Task.sleep(for: .milliseconds(380))

                    withAnimation(.easeIn(duration: 0.34)) {
                        trailOpacity = 0
                    }
                } catch {
                    trailOpacity = 0
                }
            }
    }
}

private struct CoffeeSteamCurve: Shape {
    let bend: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.midX + bend, y: rect.midY),
            control1: CGPoint(x: rect.midX - bend, y: rect.maxY * 0.82),
            control2: CGPoint(x: rect.midX + (bend * 1.35), y: rect.maxY * 0.64)
        )
        path.addCurve(
            to: CGPoint(x: rect.midX, y: rect.minY),
            control1: CGPoint(x: rect.midX + (bend * 0.65), y: rect.maxY * 0.34),
            control2: CGPoint(x: rect.midX - bend, y: rect.maxY * 0.18)
        )
        return path
    }
}

struct MarkdownEditorPanel: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    let size: CGSize
    let drawerSize: NSSize
    var onResetFloatingHeight: (() -> Void)? = nil
    var onShareNote: (() -> Void)? = nil

    private let toolbarHeight: CGFloat = NotebookContentLayoutMetrics.markdownToolbarHeight
    private let separatorHeight: CGFloat = NotebookContentLayoutMetrics.markdownSeparatorHeight

    @Environment(\.notchPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            if drawerState.isShowingGoalPage {
                GoalPageView(
                    goalStore: goalStore,
                    settingsStore: settingsStore,
                    drawerState: drawerState,
                    size: CGSize(width: size.width, height: editorHeight)
                )
                .frame(width: size.width, height: editorHeight)
            } else {
                MarkdownNoteEditor(
                    store: store,
                    imageStore: imageStore,
                    editorInteractionState: editorInteractionState,
                    slashSession: slashSession,
                    language: settingsStore.language,
                    theme: settingsStore.theme,
                    fontStyle: settingsStore.editorFontStyle,
                    focusTimer: drawerState.focusTimer,
                    editorSize: CGSize(width: size.width, height: editorHeight)
                )
                .frame(width: size.width, height: editorHeight)
            }

            Rectangle()
                .fill(palette.dividerColor)
                .frame(width: size.width, height: separatorHeight)

            MarkdownShortcutToolbar(
                store: store,
                settingsStore: settingsStore,
                workspaceState: workspaceState,
                drawerState: drawerState,
                editorInteractionState: editorInteractionState,
                drawerSize: drawerSize,
                onResetFloatingHeight: onResetFloatingHeight,
                onShareNote: onShareNote
            )
                .frame(width: size.width, height: toolbarHeight)
                .background(palette.footerSurface)
        }
    }

    private var editorHeight: CGFloat {
        return max(
            size.height - toolbarHeight - separatorHeight,
            NotebookContentLayoutMetrics.minimumTextEditorHeight
        )
    }
}

struct MarkdownShortcutToolbar: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    let drawerSize: NSSize
    var onResetFloatingHeight: (() -> Void)? = nil
    var onShareNote: (() -> Void)? = nil

    private var isGoalPage: Bool {
        drawerState.isShowingGoalPage
    }

    private var characterCountLabel: String? {
        guard !isGoalPage else { return nil }
        let count = store.text.count
        guard count > 0 else { return nil }
        return settingsStore.language == .chinese ? "\(count) 字" : "\(count)"
    }

    var isShareEnabled: Bool {
        !isGoalPage && !store.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @Environment(\.notchPalette) private var palette

    /// Minimum toolbar width that fits all 9 formatting buttons, right-side controls
    /// (including an active Pomodoro countdown and share icon), and the right-aligned character count.
    static func characterCountMinWidth(isPinned: Bool) -> CGFloat {
        isPinned ? 515 : 485
    }

    private var showsCharacterCount: Bool {
        drawerSize.width >= Self.characterCountMinWidth(isPinned: drawerState.isPinned)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(MarkdownCommand.allCases) { command in
                Button {
                    guard !isGoalPage else { return }
                    editorInteractionState.applyMarkdownCommand(command)
                } label: {
                    MarkdownCommandLabel(command: command)
                        .drawingGroup()
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MarkdownToolbarButtonStyle())
                .disabled(isGoalPage)
                .help(command.help(for: settingsStore.language))
            }

            Spacer(minLength: 0)

            if showsCharacterCount, let characterCountLabel {
                Text(characterCountLabel)
                    .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(palette.foreground(0.28))
                    .padding(.trailing, 6)
            }

            if drawerState.isPinned {
                Button {
                    onResetFloatingHeight?()
                } label: {
                    Image(systemName: "arrow.up.and.down.text.horizontal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(
                            drawerState.hasManualFloatingHeight
                                ? palette.accentText
                                : palette.foreground(0.46)
                        )
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    drawerState.hasManualFloatingHeight
                                        ? palette.accent.opacity(0.14)
                                        : .clear
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help(settingsStore.strings.fitHeightToContent)
                .accessibilityLabel(settingsStore.strings.fitHeightToContent)
            }

            Button {
                guard isShareEnabled else { return }
                onShareNote?()
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(KeepAwakeButtonStyle(isActive: false))
            .disabled(!isShareEnabled)
            .fixedSize()
            .help(
                isGoalPage
                    ? settingsStore.strings.goalShareDisabledHelp
                    : (isShareEnabled ? settingsStore.strings.shareNote : settingsStore.strings.shareNoteEmptyHelp)
            )
            .accessibilityLabel(settingsStore.strings.shareNote)

            FocusMenu(timer: drawerState.focusTimer, settings: settingsStore,
                      store: store, editor: editorInteractionState)

            KeepAwakeButton(settingsStore: settingsStore)
                .fixedSize()

            SettingsMenu(
                store: store,
                settingsStore: settingsStore,
                workspaceState: workspaceState,
                currentExpandedSize: drawerSize
            )
                .fixedSize()
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, 12)
        .animation(.easeOut(duration: 0.14), value: drawerState.isPinned)
    }
}

struct MarkdownCommandLabel: View {
    let command: MarkdownCommand

    var body: some View {
        switch command {
        case .bold:
            Image(systemName: "bold")
        case .italic:
            Image(systemName: "italic")
        case .strikethrough:
            Image(systemName: "strikethrough")
        case .inlineCode:
            Text("`")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
        case .link:
            Image(systemName: "link")
        case .quote:
            Image(systemName: "quote.opening")
        case .unorderedList:
            Image(systemName: "list.bullet")
        case .orderedList:
            Image(systemName: "list.number")
        case .todoList:
            Image(systemName: "checklist")
        }
    }
}

private extension NotebookView {
    func toggleNoteList() {
        if drawerState.highlightedNoteID == nil {
            guard !editorInteractionState.hasMarkedText() else { return }
            slashSession.dismiss()
            editorInteractionState.onSlashSessionDidUpdate?()
            drawerState.showNotes(store)
        } else {
            drawerState.highlightedNoteID = nil
        }
    }

    /// The same actions as `noteActions`, for the AppKit right-click menu on the dots.
    func noteActionsMenu(_ id: UUID) -> NSMenu {
        let strings = settingsStore.strings
        let pinned = store.isPinned(id)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(pinned ? strings.unpinNote : strings.pinNote,
                                     image: pinned ? "pin.slash" : "pin") { store.togglePinned(id) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(strings.deleteThisNote, image: "trash",
                                     enabled: store.tabs.count > 1 && !pinned) {
            rememberSelection()
            store.removeTab(id)
        })
        if store.canRestoreDeletedNote {
            menu.addItem(ClosureMenuItem(strings.restoreDeletedNote, image: "arrow.uturn.backward") {
                rememberSelection()
                store.restoreLastDeletedTab()
                drawerState.highlightedNoteID = nil
            })
        }
        return menu
    }

    func rememberSelection() {
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
    }

    @ViewBuilder func noteActions(_ id: UUID) -> some View {
        let strings = settingsStore.strings
        let pinned = store.isPinned(id)
        Button { store.togglePinned(id) } label: {
            Label(pinned ? strings.unpinNote : strings.pinNote, systemImage: pinned ? "pin.slash" : "pin")
        }
        Divider()
        Button(role: .destructive) {
            rememberSelection()
            store.removeTab(id)
        } label: {
            Label(strings.deleteThisNote, systemImage: "trash")
        }
        .disabled(store.tabs.count <= 1 || pinned)
        if store.canRestoreDeletedNote {
            Button {
                rememberSelection()
                store.restoreLastDeletedTab()
                drawerState.highlightedNoteID = nil
            } label: {
                Label(strings.restoreDeletedNote, systemImage: "arrow.uturn.backward")
            }
        }
    }

    func noteList(size: CGSize) -> some View {
        let top = (drawerState.isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset) + toolbarHeight
        let tabs = store.tabs
        let (rowHeight, height) = NotebookContentLayoutMetrics.noteListLayout(
            space: size.height - top, count: tabs.count + 1, grouped: true
        )
        return ZStack(alignment: .top) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { drawerState.highlightedNoteID = nil }

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        goalListRow(height: rowHeight)
                            .id(GoalPageConstants.dotID)

                        Rectangle().fill(palette.dividerColor).frame(height: 1)
                            .padding(.vertical, 4).padding(.horizontal, 8)

                        ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                            if index > 0 && tabs[index - 1].isPinned && !tab.isPinned {
                                Rectangle().fill(palette.dividerColor).frame(height: 1)
                                    .padding(.vertical, 4).padding(.horizontal, 8)
                            }
                            noteRow(index: index, id: tab.id, pinned: tab.isPinned, height: rowHeight)
                                .id(tab.id)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { proxy.scrollTo(drawerState.isShowingGoalPage ? GoalPageConstants.dotID : store.activeTabID) }
                .onChange(of: drawerState.highlightedNoteID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .padding(6)
            .frame(height: height)
            .background(palette.popoverFill)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.popoverStroke))
            .shadow(color: palette.popoverShadow, radius: 14, y: 6)
            .padding(.horizontal, 12)
        }
        .frame(width: size.width, height: size.height - top)
        .padding(.top, top)
    }

    func goalListRow(height: CGFloat) -> some View {
        let selected = drawerState.isShowingGoalPage
        let title = goalStore.hasGoal ? goalStore.trimmedGoal : settingsStore.strings.goalPageTitle
        return Button {
            drawerState.showGoalPage(store: store, editor: editorInteractionState)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(palette.goalDotFill)
                    .frame(width: 7, height: 7)
                    .frame(width: 16)
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .padding(.horizontal, 10)
            .frame(height: height)
            .foregroundStyle(selected ? palette.accentText : palette.listText)
            .background(selected ? palette.listSelectedBackground : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    func noteRow(index: Int, id: UUID, pinned: Bool, height: CGFloat) -> some View {
        let selected = !drawerState.isShowingGoalPage && store.activeTabID == id
        let title = store.title(for: id, language: settingsStore.language)
        let highlighted = drawerState.highlightedNoteID == id
        return Button {
            drawerState.selectNote(id, store: store, editor: editorInteractionState)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: pinned ? "pin.fill" : "doc.text")
                    .frame(width: 16)
                    .foregroundStyle(pinned || selected ? palette.accentText : palette.listIcon)
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                }
                if index < 9 {
                    Text("⌘\(index + 1)").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(selected ? palette.accentText : palette.listSecondaryText)
                        .opacity(selected ? 1 : palette.listSecondaryOpacity)
                }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .padding(.horizontal, 10)
            .frame(height: height)
            .foregroundStyle(selected ? palette.accentText : palette.listText)
            .background(selected ? palette.listSelectedBackground : palette.listHoverBackground.opacity(highlighted ? 1 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(selected ? settingsStore.strings.currentNoteAccessibility(title)
                                    : settingsStore.strings.openNoteAccessibility(title))
        .onHover { inside in
            if inside && drawerState.highlightedNoteID != nil { drawerState.highlightedNoteID = id }
        }
        .contextMenu { noteActions(id) }
    }
}

struct CompactNotchView: View {
    let focusTimer: FocusTimer
    let layout: NotchLayout
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var drawerState: DrawerState
    @State private var isHoveringActivationArea = false

    private var palette: NotchVisualPalette { settingsStore.theme.palette }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                if drawerState.isNotchSnapTargeted {
                    snapBackNotchHint(width: proxy.size.width, height: proxy.size.height)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
                } else {
                    ZStack(alignment: .bottom) {
                        Color.clear

                        FocusNotch(timer: focusTimer, settings: settingsStore, notch: layout.notchSize)

                        if settingsStore.triggerMode == .click,
                           isHoveringActivationArea {
                            Capsule()
                                .fill(.white.opacity(0.72))
                                .frame(width: 48, height: 2)
                                .shadow(color: .white.opacity(0.32), radius: 4)
                                .padding(.bottom, 1)
                                .transition(.opacity.combined(with: .scale(scale: 0.82)))
                        }
                    }
                    .frame(width: proxy.size.width, height: activationSize.height)
                    .contentShape(Rectangle())
                    .onHover { isHoveringActivationArea = $0 }
                    .pointingHandCursor()
                }

                Spacer(minLength: 0)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .animation(.easeOut(duration: 0.12), value: isHoveringActivationArea)
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: drawerState.isNotchSnapTargeted)
    }

    private func snapBackNotchHint(width: CGFloat, height: CGFloat) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 16,
            bottomTrailingRadius: 16,
            topTrailingRadius: 0,
            style: .continuous
        )
        return ZStack(alignment: .top) {
            shape
                .fill(
                    LinearGradient(
                        stops: palette.snapHintStops(
                            hasPhysicalNotch: layout.hasPhysicalNotch
                        ),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    palette.accent.opacity(0.35),
                                    palette.accentText.opacity(0.88)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1.5
                        )
                }
                .shadow(color: palette.accent.opacity(0.42), radius: 8, y: 2)

            if focusTimer.active {
                FocusNotch(timer: focusTimer, settings: settingsStore, notch: layout.notchSize)
            }

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.accentText.opacity(0.95))
                    Capsule(style: .continuous)
                        .fill(palette.accentText.opacity(0.92))
                        .frame(width: 34, height: 2.5)
                        .shadow(color: palette.accent.opacity(0.7), radius: 4)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.accentText.opacity(0.95))
                }
                .padding(.bottom, 5)
            }
        }
        .frame(width: max(width - 10, layout.notchSize.width), height: max(height - 4, activationSize.height + 10))
    }

    private var activationSize: NSSize {
        NSSize(width: layout.notchSize.width, height: layout.notchSize.height)
    }
}

struct EdgeDockHandleView: View {
    @ObservedObject var focusTimer: FocusTimer
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var settingsStore: AppSettingsStore
    @State private var isHovering = false

    private var palette: NotchVisualPalette { settingsStore.theme.palette }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: focusTimer.active && !drawerState.isRightEdgeDockTargeted ? 10 : 9,
            bottomLeadingRadius: focusTimer.active && !drawerState.isRightEdgeDockTargeted ? 10 : 9,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
        )
    }

    var body: some View {
        ZStack {
            if drawerState.isRightEdgeDockTargeted {
                previewContent
            } else if focusTimer.active {
                timerContent
            } else {
                idleLineContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(
                LinearGradient(
                    colors: [
                        palette.surfaceTop.opacity(0.95),
                        palette.surfaceBottom.opacity(0.95)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: drawerState.isRightEdgeDockTargeted ? 1.5 : 1)
        }
        .shadow(
            color: drawerState.isRightEdgeDockTargeted
                ? palette.accent.opacity(0.45)
                : palette.handleShadow,
            radius: drawerState.isRightEdgeDockTargeted ? 8 : 5,
            x: -2,
            y: 1
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .animation(.spring(response: 0.22, dampingFraction: 0.84), value: drawerState.isRightEdgeDockTargeted)
    }

    private var borderColor: Color {
        if drawerState.isRightEdgeDockTargeted {
            return palette.accentText.opacity(0.88)
        }
        if focusTimer.active {
            return focusTimer.color(in: palette).opacity(isHovering ? 0.60 : 0.36)
        }
        return isHovering ? palette.accentText.opacity(0.42) : palette.rimTint.opacity(0.18)
    }

    private var idleLineContent: some View {
        Capsule(style: .continuous)
            .fill(isHovering ? palette.accentText.opacity(0.88) : palette.rimTint.opacity(0.48))
            .frame(width: 2.5, height: 28)
    }

    private var timerContent: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(focusTimer.color(in: palette).opacity(0.25), lineWidth: 1.75)
                Circle()
                    .trim(from: 0, to: focusTimer.progress)
                    .stroke(focusTimer.color(in: palette), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if focusTimer.paused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 5))
                }
            }
            .frame(width: 10, height: 10)

            Text(focusTimer.clock)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(focusTimer.color(in: palette))
        .padding(.leading, 6)
        .padding(.trailing, 5)
    }

    private var previewContent: some View {
        VStack(spacing: 5) {
            Image(systemName: "chevron.left")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(palette.accentText.opacity(0.95))
            Capsule(style: .continuous)
                .fill(palette.accentText.opacity(0.92))
                .frame(width: 2.5, height: 34)
                .shadow(color: palette.accent.opacity(0.7), radius: 4)
            Image(systemName: "chevron.left")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(palette.accentText.opacity(0.95))
        }
    }
}

struct MarkdownNoteEditor: View {
    @ObservedObject var store: NoteStore
    let imageStore: LocalImageStore
    let editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    var language: AppLanguage = .english
    var theme: NotchTheme = .dark
    var fontStyle: EditorFontStyle = .handwritten
    @State private var hoveredTask: (title: String, y: CGFloat)?
    let focusTimer: FocusTimer
    let editorSize: CGSize
    @Environment(\.notchPalette) private var palette
    /// The theme and font the text view is drawn with. They trail live settings while an input
    /// method is composing, because restyling would cancel the composition.
    @State private var editorTheme: NotchTheme?
    @State private var editorFontStyle: EditorFontStyle?
    @State private var isWikiLinkActive = false
    @State private var pendingInlineReplacement: InlineReplacementRequest?

    private var activeFont: ResolvedEditorFont {
        EditorFontResolver.resolve(style: editorFontStyle ?? fontStyle)
    }

    var body: some View {
        let resolvedFont = activeFont
        ZStack(alignment: .topLeading) {
            NativeTextViewWrapper(
                text: Binding(
                    get: { store.text },
                    set: { store.updateText($0) }
                ),
                isWikiLinkActive: $isWikiLinkActive,
                pendingInlineReplacement: $pendingInlineReplacement,
                configuration: configuration,
                fontName: resolvedFont.fontName,
                fontSize: resolvedFont.fontSize,
                documentId: store.activeTabID.uuidString,
                isEditable: true,
                onPasteImage: savePastedImage,
                onCommandSelector: handleCommandSelector,
                onResignFirstResponder: {
                    editorInteractionState.handleEditorDidResignFirstResponder()
                }
            )
            .background {
                EditorFocusBinder(state: editorInteractionState)
            }

            if store.text.isEmpty {
                Text(AppStrings(language: language).startTypingPlaceholder)
                    .font(resolvedFont.swiftUIFont(size: resolvedFont.isHandwrittenActive ? resolvedFont.fontSize : 14.5))
                    .foregroundStyle(palette.placeholderText)
                    .padding(.horizontal, 19)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
            }

            if let task = hoveredTask {
                Button {
                    guard !focusTimer.active else { return }
                    focusTimer.start(title: task.title, noteID: store.activeTabID)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.accentText)
                        .frame(width: 21, height: 21)
                        .background(palette.playButtonFill, in: Circle())
                }
                .buttonStyle(.plain)
                .help(AppStrings(language: language).startFocus + " · " + AppStrings(language: language).minutes(FocusTimer.focusMinutes))
                .position(x: editorSize.width - 16, y: task.y)
            }
        }
        .onContinuousHover { phase in
            guard case .active(let point) = phase, !focusTimer.active, !slashSession.isPresented else {
                if hoveredTask != nil { hoveredTask = nil }
                return
            }
            if let task = hoveredTask, abs(point.y - task.y) <= 10 { return }
            let next = editorInteractionState.hoveredTask(at: point)
            if next != nil || hoveredTask != nil { hoveredTask = next }
        }
        .onReceive(focusTimer.$active) { if $0 { hoveredTask = nil } }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in
            if hoveredTask != nil { hoveredTask = nil }
        }
        .onChange(of: store.text) { _, _ in
            hoveredTask = nil
            if editorTheme != theme || editorFontStyle != fontStyle { syncEditorAppearance() }
        }
        .onAppear { syncEditorAppearance() }
        .onChange(of: theme) { _, _ in syncEditorAppearance() }
        .onChange(of: fontStyle) { _, _ in syncEditorAppearance() }
        .onChange(of: slashSession.isComposingMarkedText) { _, _ in
            // A cancelled composition leaves the text unchanged; check once the editor settles.
            DispatchQueue.main.async { syncEditorAppearance() }
        }
    }

    /// Restyling rebuilds the text view from `store.text`, so only do it when the
    /// two agree: not while an input method is composing, and not while a typed
    /// change is still on its way to the store.
    private func syncEditorAppearance() {
        guard (editorTheme != theme || editorFontStyle != fontStyle),
              editorInteractionState.isSettled(withStorageText: store.text) else { return }
        editorTheme = theme
        editorFontStyle = fontStyle
        editorInteractionState.setSelectionBackground(theme.editorSelectionBackground)
    }

    private func handleCommandSelector(_ selector: Selector) -> Bool {
        guard slashSession.isPresented else { return false }
        switch slashSession.handleCommandSelector(selector) {
        case .ignored:
            return false
        case .handled:
            return true
        case .commit(let item):
            return commitSlashCommand(item)
        }
    }

    @discardableResult
    private func commitSlashCommand(_ item: SlashCommandItem) -> Bool {
        editorInteractionState.commitSlashCommand(
            item,
            slashSession: slashSession,
            fallbackText: store.text
        )
    }

    private func savePastedImage(_ pasteboard: NSPasteboard) -> String? {
        imageStore.saveImage(from: pasteboard)
    }

    private var configuration: MarkdownEditorConfiguration {
        WarmInkEditorConfigCache.configuration(
            language: language,
            theme: editorTheme ?? theme,
            editorWidth: editorSize.width,
            imageStore: imageStore
        )
    }
}

/// Animate the clip inside fixed drawer bounds. Its top edge stays at the
/// screen edge even on the first render after the editor changes windows.
struct NotchRevealShape: Shape {
    let compact: CGSize
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let t = min(max(progress, 0), 1)
        let width = compact.width + (rect.width - compact.width) * t
        let height = compact.height + (rect.height - compact.height) * t
        let visible = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: height)
        return TopAttachedRoundedShape(radius: 12 + 6 * t).path(in: visible)
    }
}

private struct TopAttachedRoundedShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let radius = min(radius, rect.width / 2, rect.height / 2)
        var path = Path()

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - radius),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()

        return path
    }
}

struct DarkIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RoundedHoverButtonBody(
            configuration: configuration,
            font: .system(size: 13, weight: .semibold),
            normalOpacity: 0.055,
            hoverOpacity: 0.085,
            pressedOpacity: 0.12,
            strokeOpacity: 0.06,
            foregroundOpacity: 0.76,
            pressedForegroundOpacity: 0.55
        )
    }
}

struct TabIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RoundedHoverButtonBody(
            configuration: configuration,
            font: .system(size: 11.5, weight: .medium),
            normalOpacity: 0.0,
            hoverOpacity: 0.08,
            pressedOpacity: 0.13,
            strokeOpacity: 0.0,
            foregroundOpacity: 0.56,
            hoverForegroundOpacity: 0.92,
            pressedForegroundOpacity: 0.48
        )
    }
}

struct KeepAwakeButtonStyle: ButtonStyle {
    let isActive: Bool

    func makeBody(configuration: Configuration) -> some View {
        RoundedHoverButtonBody(
            configuration: configuration,
            font: .system(size: 12, weight: .semibold),
            normalOpacity: isActive ? 0.12 : 0,
            hoverOpacity: isActive ? 0.16 : 0,
            pressedOpacity: isActive ? 0.19 : 0,
            strokeOpacity: isActive ? 0.14 : 0,
            foregroundOpacity: isActive ? 0.94 : 0.76,
            hoverForegroundOpacity: isActive ? 1 : 0.88,
            pressedForegroundOpacity: 0.62
        )
    }
}

struct MarkdownToolbarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RoundedHoverButtonBody(
            configuration: configuration,
            font: .system(size: 10.5, weight: .medium),
            normalOpacity: 0,
            hoverOpacity: 0.075,
            pressedOpacity: 0.12,
            strokeOpacity: 0,
            foregroundOpacity: 0.40,
            hoverForegroundOpacity: 0.90,
            pressedForegroundOpacity: 0.56
        )
    }
}

private struct RoundedHoverButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let font: Font?
    let normalOpacity: CGFloat
    let hoverOpacity: CGFloat
    let pressedOpacity: CGFloat
    let strokeOpacity: CGFloat
    let foregroundOpacity: CGFloat
    let hoverForegroundOpacity: CGFloat
    let pressedForegroundOpacity: CGFloat

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.notchPalette) private var palette
    @State private var isHovering = false

    init(
        configuration: ButtonStyle.Configuration,
        font: Font?,
        normalOpacity: CGFloat,
        hoverOpacity: CGFloat,
        pressedOpacity: CGFloat,
        strokeOpacity: CGFloat,
        foregroundOpacity: CGFloat,
        hoverForegroundOpacity: CGFloat? = nil,
        pressedForegroundOpacity: CGFloat
    ) {
        self.configuration = configuration
        self.font = font
        self.normalOpacity = normalOpacity
        self.hoverOpacity = hoverOpacity
        self.pressedOpacity = pressedOpacity
        self.strokeOpacity = strokeOpacity
        self.foregroundOpacity = foregroundOpacity
        self.hoverForegroundOpacity = hoverForegroundOpacity ?? foregroundOpacity
        self.pressedForegroundOpacity = pressedForegroundOpacity
    }

    var body: some View {
        configuration.label
            .font(font)
            .foregroundStyle(palette.foreground(currentForegroundOpacity))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.ink.opacity(currentBackgroundOpacity))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(palette.ink.opacity(strokeOpacity), lineWidth: 1)
            }
            .animation(.easeOut(duration: 0.10), value: isHovering)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .onHover { hovering in
                guard isEnabled else { return }
                isHovering = hovering
            }
            .pointingHandCursor(isEnabled: isEnabled)
    }

    private var currentBackgroundOpacity: CGFloat {
        guard isEnabled else { return 0 }
        if configuration.isPressed {
            return pressedOpacity
        }
        return isHovering ? hoverOpacity : normalOpacity
    }

    private var currentForegroundOpacity: CGFloat {
        guard isEnabled else { return 0.22 }
        if configuration.isPressed {
            return pressedForegroundOpacity
        }
        return isHovering ? hoverForegroundOpacity : foregroundOpacity
    }
}

private extension View {
    func pointingHandCursor(isEnabled: Bool = true) -> some View {
        modifier(PointingHandCursorModifier(isEnabled: isEnabled))
    }
}

private struct PointingHandCursorModifier: ViewModifier {
    let isEnabled: Bool
    @State private var isCursorActive = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                if hovering, isEnabled, !isCursorActive {
                    NSCursor.pointingHand.push()
                    isCursorActive = true
                } else if (!hovering || !isEnabled), isCursorActive {
                    NSCursor.pop()
                    isCursorActive = false
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled, isCursorActive {
                    NSCursor.pop()
                    isCursorActive = false
                }
            }
            .onDisappear {
                if isCursorActive {
                    NSCursor.pop()
                    isCursorActive = false
                }
            }
    }
}
