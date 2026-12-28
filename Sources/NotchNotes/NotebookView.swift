import AppKit
import MarkdownEngine
import NotchNotesCore
import SwiftUI

/// 笔记正文四周的留白。刘海面板高度固定、短笔记下面空得多，所以上边距放大，别让文字贴着顶上的圆点；
/// 悬浮窗和贴边面板的高度跟着内容走，保持紧凑。
enum NoteTextInsets {
    static let horizontal: CGFloat = 28
    static let notchVertical: CGFloat = 32
    static let floatingVertical: CGFloat = 14

    static func vertical(isPinned: Bool) -> CGFloat {
        isPinned ? floatingVertical : notchVertical
    }
}

@MainActor
enum WarmInkEditorConfigCache {
    private struct Key: Hashable {
        let language: AppLanguage
        let theme: NotchTheme
        let maxImageWidth: Int
        let verticalInset: CGFloat
        let imageStoreID: ObjectIdentifier
    }

    private static var cache: [Key: MarkdownEditorConfiguration] = [:]

    static func configuration(
        language: AppLanguage,
        theme: NotchTheme,
        editorWidth: CGFloat,
        verticalInset: CGFloat,
        imageStore: LocalImageStore
    ) -> MarkdownEditorConfiguration {
        let clampedWidth = max(240, Int((editorWidth - NoteTextInsets.horizontal * 2).rounded()))
        let key = Key(
            language: language,
            theme: theme,
            maxImageWidth: clampedWidth,
            verticalInset: verticalInset,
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
                percent: 0.28,
                maxPoints: 84,
                minPoints: 76,
                activationStartFraction: 0.78,
                activationRangeFraction: 0.12
            ),
            dragSelection: DragSelectionPolicy(movementThreshold: 8, edgeTriggerDistance: 8, scrollStepPerTick: 4, ticksPerSecond: 30),
            scrollers: .vertical,
            textInsets: TextInsets(horizontal: NoteTextInsets.horizontal, vertical: verticalInset)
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
        let editorHeight = max(panelHeight, Self.minimumTextEditorHeight)
        let panelWidth = effectiveSize.width

        self.toolbarTopPadding = topPadding
        self.noteEditorPanelSize = CGSize(width: panelWidth, height: panelHeight)
        self.textEditorHeight = editorHeight
        self.totalRequiredHeight = topPadding
            + Self.toolbarHeight
            + Self.editorSpacing
            + max(panelHeight, editorHeight)
            + shelfContribution
            + Self.contentBottomPadding
    }
}

@MainActor
final class DrawerState: ObservableObject {
    @Published var highlightedNoteID: UUID?

    func showNotes(_ store: NoteStore) {
        highlightedNoteID = store.activeTabID
    }

    func selectNote(_ id: UUID, store: NoteStore, editor: EditorInteractionState) {
        highlightedNoteID = nil
        if store.activeTabID == id || editor.hasMarkedText() {
            return
        }
        editor.flushPendingTextIfNeeded()
        editor.recordCurrentScrollPosition(for: store.activeTabID)
        if let range = editor.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        let targetSelection = store.selectionRange(for: id)
        store.selectTab(id)
        editor.restoreSelection(targetSelection, reveal: false)
    }

    let focusTimer: FocusTimer

    init(focusTimer: FocusTimer = FocusTimer()) {
        self.focusTimer = focusTimer
    }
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
    @Published var notchPullProgress: CGFloat = 0
    @Published var isMorphingToNotch = false
    let dotsHover = NoteDotsHoverState()
    let noteSwipe = NoteSwipePresentationState()
}

struct NotebookView: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var fileShelfStore: FileShelfStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    let slashSession: SlashCommandSession
    let layout: NotchLayout
    var onResetFloatingHeight: (() -> Void)? = nil
    var onWindowDragBegin: ((NSEvent) -> Bool)? = nil
    var onWindowDragChange: ((NSEvent) -> Void)? = nil
    var onWindowDragEnd: ((NSEvent) -> Void)? = nil

    init(
        store: NoteStore,
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        fileShelfStore: FileShelfStore,
        workspaceState: NotebookWorkspaceState,
        drawerState: DrawerState,
        editorInteractionState: EditorInteractionState,
        slashSession: SlashCommandSession,
        layout: NotchLayout,
        onResetFloatingHeight: (() -> Void)? = nil,
        onWindowDragBegin: ((NSEvent) -> Bool)? = nil,
        onWindowDragChange: ((NSEvent) -> Void)? = nil,
        onWindowDragEnd: ((NSEvent) -> Void)? = nil
    ) {
        self.store = store
        self.settingsStore = settingsStore
        self.imageStore = imageStore
        self.fileShelfStore = fileShelfStore
        self.workspaceState = workspaceState
        self.drawerState = drawerState
        self.editorInteractionState = editorInteractionState
        self.slashSession = slashSession
        self.layout = layout
        self.onResetFloatingHeight = onResetFloatingHeight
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        let notchPullProgress = drawerState.notchPullProgress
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
                highlightedNoteID: highlightedNoteID,
                notchPullProgress: notchPullProgress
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
        highlightedNoteID: UUID?,
        notchPullProgress: CGFloat
    ) -> some View {
        let isSnapTargeted = isPinned && !isRightEdgeDocked && isNotchSnapTargeted
        let isEdgeTargeted = isPinned && !isRightEdgeDocked && isRightEdgeDockTargeted
        let isAnyDockTarget = isSnapTargeted || isEdgeTargeted
        let pullTension = (!isPinned && !reduceMotion) ? min(max(notchPullProgress, 0), 1) : 0
        let contentDropOffset: CGFloat = (isPinned || reduceMotion) ? 0 : (1 - drawerState.revealProgress) * -8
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
                .offset(y: contentDropOffset)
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
        .scaleEffect(
            isAnyDockTarget ? 0.975 : (pullTension > 0 ? 1.0 - 0.014 * pullTension : 1.0),
            anchor: isAnyDockTarget ? (isEdgeTargeted ? .trailing : .top) : .bottom
        )
        .animation(.spring(response: 0.20, dampingFraction: 0.82), value: isAnyDockTarget)
        .contentShape(Rectangle())
        .allowsHitTesting(drawerState.isExpanded)
    }

    private func noteDotsBar(width: CGFloat, isPinned: Bool, isListOpen: Bool) -> some View {
        let tabs = store.tabs
        let language = settingsStore.language
        let strings = settingsStore.strings
        let dotTitles = tabs.map { store.title(for: $0.id, language: language) }
        let dotIDs = tabs.map(\.id)
        let currentIndex = tabs.firstIndex { $0.id == store.activeTabID } ?? 0
        return NoteDotsTopBar(
            titles: dotTitles,
            ids: dotIDs,
            currentIndex: currentIndex,
            width: width,
            topInset: isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset,
            isListOpen: isListOpen,
            isWindowDragging: drawerState.isWindowDragging,
            isSnapTargeted: isPinned && drawerState.isNotchSnapTargeted,
            strings: strings,
            helpText: isPinned ? strings.dragToMoveWindow : strings.dragToDetachWindow,
            actions: NoteDotsTopBar.Actions(
                select: { index in
                    guard store.tabs.indices.contains(index) else { return }
                    drawerState.selectNote(store.tabs[index].id, store: store, editor: editorInteractionState)
                },
                toggleList: toggleNoteList,
                closeList: { drawerState.highlightedNoteID = nil },
                addNote: {
                    rememberSelection()
                    drawerState.highlightedNoteID = nil
                    store.addTab()
                },
                menu: { index in
                    store.tabs.indices.contains(index) ? noteActionsMenu(store.tabs[index].id) : nil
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
                        settingsStore: settingsStore,
                        imageStore: imageStore,
                        workspaceState: workspaceState,
                        drawerState: drawerState,
                        editorInteractionState: editorInteractionState,
                        slashSession: slashSession,
                        size: metrics.noteEditorPanelSize,
                        drawerSize: size,
                        onResetFloatingHeight: onResetFloatingHeight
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
            if !editorInteractionState.hasPendingSelectionRestore {
                editorInteractionState.restoreSelection(
                    store.selectionRange(for: newTabID),
                    reveal: false
                )
            }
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
        NotchRevealShape(
            compact: layout.compactSize,
            progress: drawerState.revealProgress,
            hasPhysicalNotch: layout.hasPhysicalNotch,
            topCornerRadius: drawerState.isMorphingToNotch ? 18 : 0
        )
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

enum ToolbarPreviewHoverTarget: Hashable, Sendable {
    case heightReset
    case settings
}

private struct ToolbarPreviewHoverTargetKey: EnvironmentKey {
    static let defaultValue: ToolbarPreviewHoverTarget? = nil
}

private struct BottomBarPreviewVisibleKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    var toolbarPreviewHoverTarget: ToolbarPreviewHoverTarget? {
        get { self[ToolbarPreviewHoverTargetKey.self] }
        set { self[ToolbarPreviewHoverTargetKey.self] = newValue }
    }

    var bottomBarPreviewVisible: Bool? {
        get { self[BottomBarPreviewVisibleKey.self] }
        set { self[BottomBarPreviewVisibleKey.self] = newValue }
    }
}

enum BottomBarRevealMetrics {
    /// Narrow bottom edge strip that starts the dwell timer when the bar is hidden,
    /// avoiding accidental triggers while clicking text near the bottom.
    static let entryZoneHeight: CGFloat = 24
    /// Full height kept active while the bar is already visible.
    static let keepOpenZoneHeight: CGFloat = 38
    static let hoverZoneHeight: CGFloat = keepOpenZoneHeight
    /// Brief dwell before fading in so quick moves down to click/select bottom lines never get hijacked.
    static let showDelaySeconds: TimeInterval = 0.28
    static let hideDelaySeconds: TimeInterval = 0.14
    /// Suppress reveal while actively typing or scrolling so the bar never covers active input.
    static let typingSuppressSeconds: TimeInterval = 1.2
    static let scrollSuppressSeconds: TimeInterval = 0.45
}

/// Coordinates bottom-bar hover dwell, drag/scroll/typing suppression, and menu keep-open state.
@MainActor
final class BottomBarRevealGate: ObservableObject {
    @Published private(set) var isVisible = false

    private let now: () -> TimeInterval
    private let usesScheduledTimers: Bool
    private var isPointerInEntryZone = false
    private var isPointerInKeepOpenZone = false
    private var isMenuTracking = false
    private var hasMarkedText = false
    private var suppressedUntil: TimeInterval = -.infinity
    private var dwellDeadline: TimeInterval?
    private var hideDeadline: TimeInterval?
    private var showWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?

    init(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        usesScheduledTimers: Bool = true
    ) {
        self.now = now
        self.usesScheduledTimers = usesScheduledTimers
    }

    func handlePointerEnteredOrMoved(
        inEntryZone: Bool,
        inKeepOpenZone: Bool,
        isPrimaryMouseDown: Bool
    ) {
        isPointerInEntryZone = inEntryZone
        isPointerInKeepOpenZone = inKeepOpenZone

        if isPrimaryMouseDown {
            cancelShow()
            if !isMenuTracking {
                hideImmediately()
            }
            return
        }

        if isVisible {
            if inKeepOpenZone || isMenuTracking {
                cancelHide()
            } else {
                scheduleHide()
            }
            return
        }

        if inEntryZone && !hasMarkedText {
            scheduleShowIfNeeded()
        } else if !inEntryZone {
            cancelShow()
        }
    }

    func handlePointerExited() {
        isPointerInEntryZone = false
        isPointerInKeepOpenZone = false
        cancelShow()
        if isVisible && !isMenuTracking {
            scheduleHide()
        }
    }

    func handlePrimaryMouseDownInEditor() {
        cancelShow()
        if !isMenuTracking {
            hideImmediately()
        }
    }

    func recordUserTyping(hasMarkedText: Bool) {
        self.hasMarkedText = hasMarkedText
        suppressedUntil = max(suppressedUntil, now() + BottomBarRevealMetrics.typingSuppressSeconds)
        cancelShow()
        if !isMenuTracking {
            hideImmediately()
        }
    }

    func recordUserScrolling() {
        suppressedUntil = max(suppressedUntil, now() + BottomBarRevealMetrics.scrollSuppressSeconds)
        cancelShow()
        if !isMenuTracking {
            hideImmediately()
        }
    }

    func setMenuTracking(_ tracking: Bool) {
        if tracking {
            if isVisible {
                isMenuTracking = true
                cancelHide()
            }
        } else if isMenuTracking {
            isMenuTracking = false
            if !isPointerInKeepOpenZone {
                scheduleHide()
            }
        }
    }

    func reset() {
        isPointerInEntryZone = false
        isPointerInKeepOpenZone = false
        isMenuTracking = false
        hasMarkedText = false
        suppressedUntil = -.infinity
        cancelShow()
        cancelHide()
        if isVisible {
            isVisible = false
        }
    }

    /// Deterministic timer evaluation for unit tests using a simulated clock.
    func evaluateTimersForTesting() {
        let current = now()
        if let deadline = dwellDeadline, current >= deadline {
            dwellDeadline = nil
            completeDwellReveal()
        }
        if let deadline = hideDeadline, current >= deadline {
            hideDeadline = nil
            completeDelayedHide()
        }
    }

    private func scheduleShowIfNeeded() {
        guard !isVisible, dwellDeadline == nil else { return }
        let current = now()
        let targetDeadline = max(current + BottomBarRevealMetrics.showDelaySeconds, suppressedUntil)
        let delay = max(0, targetDeadline - current)
        dwellDeadline = targetDeadline
        guard usesScheduledTimers else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.showWorkItem = nil
            self.dwellDeadline = nil
            self.completeDwellReveal()
        }
        showWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func completeDwellReveal() {
        guard isPointerInEntryZone,
              !hasMarkedText,
              now() >= suppressedUntil else {
            return
        }
        if usesScheduledTimers && (NSEvent.pressedMouseButtons & 1) != 0 {
            return
        }
        cancelHide()
        if !isVisible {
            isVisible = true
        }
    }

    private func scheduleHide() {
        guard isVisible, !isMenuTracking, hideDeadline == nil else { return }
        let delay = BottomBarRevealMetrics.hideDelaySeconds
        hideDeadline = now() + delay
        guard usesScheduledTimers else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            self.hideDeadline = nil
            self.completeDelayedHide()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func completeDelayedHide() {
        guard !isPointerInKeepOpenZone, !isMenuTracking else { return }
        if isVisible {
            isVisible = false
        }
    }

    private func hideImmediately() {
        cancelHide()
        if isVisible {
            isVisible = false
        }
    }

    private func cancelShow() {
        showWorkItem?.cancel()
        showWorkItem = nil
        dwellDeadline = nil
    }

    private func cancelHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        hideDeadline = nil
    }
}

/// Unified optical sizing, stroke weight, and hover styling for right-side bottom-bar icons.
enum RightToolbarIconMetrics {
    static let buttonSize: CGFloat = 24
    static let compactButtonWidth: CGFloat = 22
    static let cornerRadius: CGFloat = 6
    static let iconWeight: Font.Weight = .medium
    static let restingForegroundOpacity: Double = 0.76
    static let hoverForegroundOpacity: Double = 0.92
    static let pressedForegroundOpacity: Double = 0.62
    static let hoverBackgroundOpacity: Double = 0.065
    static let pressedBackgroundOpacity: Double = 0.11

    // Optically matched per-symbol sizes (all `.medium` weight so stroke width matches).
    static let heightResetFontSize: CGFloat = 11.5
    static let settingsFontSize: CGFloat = 12.5

    static func buttonWidth(compact: Bool) -> CGFloat {
        compact ? compactButtonWidth : buttonSize
    }
}

private struct SettingsMenu: View, Equatable {
    let store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let settingsStoreID: ObjectIdentifier
    let workspaceState: NotebookWorkspaceState
    let storagePath: String
    let isUsingCustomStorageDirectory: Bool
    let isCompactWidth: Bool
    let expandedSizeProvider: () -> NSSize
    @Environment(\.notchPalette) private var palette
    @Environment(\.toolbarPreviewHoverTarget) private var previewHoverTarget
    @State private var isHovering = false
    @State private var cliAlertTitle = ""
    @State private var cliAlertMessage: String?
    @State private var cachedDisplays: [DisplayOption] = []
    @State private var cachedDisplaysLanguage: AppLanguage?

    nonisolated static func == (lhs: SettingsMenu, rhs: SettingsMenu) -> Bool {
        lhs.store === rhs.store
            && lhs.settingsStoreID == rhs.settingsStoreID
            && lhs.workspaceState === rhs.workspaceState
            && lhs.storagePath == rhs.storagePath
            && lhs.isUsingCustomStorageDirectory == rhs.isUsingCustomStorageDirectory
            && lhs.isCompactWidth == rhs.isCompactWidth
    }

    private var strings: AppStrings {
        settingsStore.strings
    }

    private func resolvedDisplays(for language: AppLanguage) -> [DisplayOption] {
        if cachedDisplaysLanguage == language {
            return cachedDisplays
        }
        return NotchGeometry.displayOptions(language: language)
    }

    var body: some View {
        let language = settingsStore.language
        let snapshot = SettingsMenuModel.snapshot(
            settingsStore: settingsStore,
            noteStore: store,
            language: language,
            displays: resolvedDisplays(for: language)
        )
        let effectiveHover = isHovering || previewHoverTarget == .settings
        let buttonWidth = RightToolbarIconMetrics.buttonWidth(compact: isCompactWidth)

        Menu {
            Text(snapshot.openTriggerHeader)

            ForEach(snapshot.triggerOptions) { option in
                menuOptionButton(option)
            }

            Divider()

            Menu {
                ForEach(snapshot.windowSizePresetOptions) { option in
                    menuOptionButton(option)
                }

                Divider()

                menuOptionButton(snapshot.customWindowSizeOption)
            } label: {
                Label(snapshot.windowSizeHeader, systemImage: "aspectratio")
            }

            Menu {
                ForEach(snapshot.displayOptions) { option in
                    menuOptionButton(option)
                }
                if let disconnectedTitle = snapshot.disconnectedDisplayTitle {
                    Divider()
                    Label(disconnectedTitle, systemImage: "checkmark")
                        .disabled(true)
                }
            } label: {
                Label(snapshot.displayHeader, systemImage: "display")
            }

            Menu {
                if let pathHeader = snapshot.storagePathHeader {
                    Text(pathHeader)
                    Divider()
                }

                menuOptionButton(snapshot.revealStorageOption)
                menuOptionButton(snapshot.changeStorageOption)
                menuOptionButton(snapshot.resetStorageOption)
            } label: {
                Label(snapshot.storageTitle, systemImage: "folder")
            }

            Menu {
                ForEach(snapshot.appearanceOptions) { option in
                    menuOptionButton(option)
                }
            } label: {
                Label(snapshot.appearanceHeader, systemImage: "circle.lefthalf.filled")
            }

            Menu {
                ForEach(snapshot.fontOptions) { option in
                    menuOptionButton(option)
                }
            } label: {
                Label(snapshot.fontHeader, systemImage: snapshot.fontSystemImage)
            }

            Menu {
                ForEach(snapshot.languageOptions) { option in
                    menuOptionButton(option)
                }
            } label: {
                Label(snapshot.languageHeader, systemImage: "globe")
            }

            Divider()

            menuOptionButton(snapshot.launchAtLoginOption)
            menuOptionButton(snapshot.installCLIOption)
            menuOptionButton(snapshot.copyAgentSkillOption)

            Divider()

            menuOptionButton(snapshot.quitOption)
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: RightToolbarIconMetrics.settingsFontSize, weight: RightToolbarIconMetrics.iconWeight))
                .foregroundStyle(
                    palette.foreground(
                        effectiveHover
                            ? RightToolbarIconMetrics.hoverForegroundOpacity
                            : RightToolbarIconMetrics.restingForegroundOpacity
                    )
                )
                .frame(width: buttonWidth, height: RightToolbarIconMetrics.buttonSize)
                .background(
                    RoundedRectangle(cornerRadius: RightToolbarIconMetrics.cornerRadius, style: .continuous)
                        .fill(effectiveHover ? palette.ink.opacity(RightToolbarIconMetrics.hoverBackgroundOpacity) : .clear)
                )
                .contentShape(Rectangle())
        }
        // 图标自己就是菜单按钮，整块可点；别再用透明 Menu 盖在图标上，
        // 那样实际可点区域会塌成几个像素宽，点不开。
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { isHovering = $0 }
        .pointingHandCursor()
        .help(strings.settings)
        .accessibilityLabel(strings.settings)
        .onAppear {
            let lang = settingsStore.language
            cachedDisplays = NotchGeometry.displayOptions(language: lang)
            cachedDisplaysLanguage = lang
        }
        .onChange(of: settingsStore.language) { _, newLang in
            cachedDisplays = NotchGeometry.displayOptions(language: newLang)
            cachedDisplaysLanguage = newLang
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            let lang = settingsStore.language
            cachedDisplays = NotchGeometry.displayOptions(language: lang)
            cachedDisplaysLanguage = lang
        }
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

    @ViewBuilder
    private func menuOptionButton(_ option: SettingsMenuOption) -> some View {
        Button {
            guard let action = option.action else { return }
            if let alert = SettingsMenuModel.perform(
                action,
                settingsStore: settingsStore,
                noteStore: store,
                workspaceState: workspaceState,
                currentExpandedSize: expandedSizeProvider()
            ) {
                cliAlertTitle = alert.title
                cliAlertMessage = alert.message
            }
        } label: {
            Label(
                option.title,
                systemImage: option.isSelected ? "checkmark" : option.systemImage
            )
        }
        .disabled(!option.isEnabled)
    }
}

/// Pass-through hover sensor pinned along the bottom reveal zone.
/// Uses `NSTrackingArea` + window-scoped local monitors so clicks, drag-selections, typing,
/// and scroll wheel gestures pass through unobstructed and immediately suppress the bottom bar.
struct BottomBarHoverSensor: NSViewRepresentable {
    let isEnabled: Bool
    let gate: BottomBarRevealGate

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.isEnabled = isEnabled
        view.gate = gate
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.gate = gate
        if !isEnabled {
            nsView.resetHoverState()
        }
    }

    final class TrackingNSView: NSView {
        var isEnabled: Bool = true
        weak var gate: BottomBarRevealGate?
        private var trackingArea: NSTrackingArea?
        private var localEventMonitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            handlePointer(locationInWindow: event.locationInWindow)
        }

        override func mouseMoved(with event: NSEvent) {
            handlePointer(locationInWindow: event.locationInWindow)
        }

        override func mouseExited(with event: NSEvent) {
            gate?.handlePointerExited()
        }

        private func handlePointer(locationInWindow: NSPoint) {
            guard isEnabled, let gate else { return }
            let local = convert(locationInWindow, from: nil)
            let inKeepOpen = bounds.contains(local)
            let inEntry = inKeepOpen && local.y <= BottomBarRevealMetrics.entryZoneHeight
            let isPrimaryDown = (NSEvent.pressedMouseButtons & 1) != 0
            gate.handlePointerEnteredOrMoved(
                inEntryZone: inEntry,
                inKeepOpenZone: inKeepOpen,
                isPrimaryMouseDown: isPrimaryDown
            )
        }

        func resetHoverState() {
            gate?.reset()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installLocalMonitorIfNeeded()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                removeLocalMonitor()
                resetHoverState()
            }
        }

        private func installLocalMonitorIfNeeded() {
            guard window != nil, localEventMonitor == nil else { return }
            localEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .scrollWheel, .keyDown, .leftMouseDown]
            ) { [weak self] event in
                guard let self,
                      self.isEnabled,
                      let window = self.window,
                      event.window === window,
                      let gate = self.gate else {
                    return event
                }
                switch event.type {
                case .mouseMoved:
                    // A panel move may arrive without a tracking-area enter (e.g. during expansion).
                    self.handlePointer(locationInWindow: event.locationInWindow)
                case .scrollWheel:
                    if abs(event.scrollingDeltaY) > 0.1 || abs(event.scrollingDeltaX) > 0.1 {
                        gate.recordUserScrolling()
                    }
                case .keyDown:
                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    if !flags.contains(.command) && !flags.contains(.control) {
                        gate.recordUserTyping(hasMarkedText: false)
                    }
                case .leftMouseDown:
                    let local = self.convert(event.locationInWindow, from: nil)
                    // If the bar is hidden OR the click lands outside the visible bar strip,
                    // treat it as an editor click/drag-select start and suppress bar reveal.
                    if !gate.isVisible || !self.bounds.contains(local) {
                        gate.handlePrimaryMouseDownInEditor()
                    }
                default:
                    break
                }
                return event
            }
        }

        private func removeLocalMonitor() {
            if let monitor = localEventMonitor {
                NSEvent.removeMonitor(monitor)
                localEventMonitor = nil
            }
        }
    }
}

struct MarkdownEditorPanel: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    let workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    let slashSession: SlashCommandSession
    let size: CGSize
    let drawerSize: NSSize
    var onResetFloatingHeight: (() -> Void)? = nil

    private let toolbarHeight: CGFloat = NotebookContentLayoutMetrics.markdownToolbarHeight
    private let separatorHeight: CGFloat = NotebookContentLayoutMetrics.markdownSeparatorHeight

    @Environment(\.notchPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bottomBarPreviewVisible) private var previewVisible
    @StateObject private var revealGate = BottomBarRevealGate()

    private var isBottomBarVisible: Bool {
        if let previewVisible {
            return previewVisible
        }
        if NSWorkspace.shared.isVoiceOverEnabled {
            return true
        }
        return drawerState.isExpanded && revealGate.isVisible
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NoteSwipePageStage(
                store: store,
                settingsStore: settingsStore,
                imageStore: imageStore,
                drawerState: drawerState,
                swipeState: drawerState.noteSwipe,
                editorInteractionState: editorInteractionState,
                slashSession: slashSession,
                size: CGSize(width: size.width, height: editorHeight)
            )
            .frame(width: size.width, height: editorHeight)
            .zIndex(1)

            VStack(spacing: 0) {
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
                    onResetFloatingHeight: onResetFloatingHeight
                )
                .frame(width: size.width, height: toolbarHeight)
                .background(palette.footerSurface.opacity(0.96))
            }
            .opacity(isBottomBarVisible ? 1 : 0)
            .offset(y: isBottomBarVisible ? 0 : 4)
            .allowsHitTesting(isBottomBarVisible)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isBottomBarVisible)
            .zIndex(6)

            BottomBarHoverSensor(
                isEnabled: drawerState.isExpanded && previewVisible == nil,
                gate: revealGate
            )
            .frame(width: size.width, height: BottomBarRevealMetrics.keepOpenZoneHeight)
            // The zero-spacing content stack centers the unused editor spacing.
            // Align the sensor with the last pixel without shifting the editor or toolbar.
            .offset(y: NotebookContentLayoutMetrics.editorSpacing / 2)
            .zIndex(7)
        }
        .frame(width: size.width, height: size.height, alignment: .bottom)
        .onChange(of: drawerState.isExpanded) { _, isExpanded in
            if !isExpanded {
                revealGate.reset()
            }
        }
        .onChange(of: store.text) { _, _ in
            revealGate.recordUserTyping(hasMarkedText: editorInteractionState.hasMarkedText())
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in
            revealGate.recordUserScrolling()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            revealGate.setMenuTracking(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            revealGate.setMenuTracking(false)
        }
    }

    private var editorHeight: CGFloat {
        max(size.height, NotebookContentLayoutMetrics.minimumTextEditorHeight)
    }
}

private struct NoteSwipePageStage: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var swipeState: NoteSwipePresentationState
    let editorInteractionState: EditorInteractionState
    let slashSession: SlashCommandSession
    let size: CGSize

    @Environment(\.notchPalette) private var palette

    private var stride: CGFloat {
        size.width + NoteSwipePresentationState.pageGap
    }

    var body: some View {
        let offset = swipeState.visualOffset
        let isSettleMode = swipeState.isShowingSettleSnapshots

        ZStack(alignment: .topLeading) {
            MarkdownNoteEditor(
                store: store,
                imageStore: imageStore,
                editorInteractionState: editorInteractionState,
                slashSession: slashSession,
                language: settingsStore.language,
                theme: settingsStore.theme,
                fontStyle: settingsStore.editorFontStyle,
                isExpanded: drawerState.isExpanded,
                editorSize: size,
                verticalInset: NoteTextInsets.vertical(isPinned: drawerState.isPinned)
            )
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(PageStageCaptureAnchor(swipeState: swipeState))
            .offset(x: isSettleMode ? 0 : offset)
            .opacity(isSettleMode ? 0 : 1)
            .animation(nil, value: offset)
            .animation(nil, value: isSettleMode)

            if isSettleMode,
               let outgoing = swipeState.outgoingSnapshot,
               let incoming = swipeState.incomingSnapshot {
                let outgoingX = offset - CGFloat(swipeState.settleDirection) * stride
                snapshotLayer(outgoing)
                    .offset(x: outgoingX)
                    .animation(nil, value: outgoingX)
                    .allowsHitTesting(false)

                snapshotLayer(incoming)
                    .overlay(alignment: swipeState.settleDirection > 0 ? .leading : .trailing) {
                        if abs(offset) > 0.5 {
                            Rectangle()
                                .fill(palette.dividerColor)
                                .frame(width: 1)
                                .offset(x: swipeState.settleDirection > 0 ? -1 : 1)
                        }
                    }
                    .offset(x: offset)
                    .animation(nil, value: offset)
                    .allowsHitTesting(false)
            } else if abs(offset) > 0.5,
                      swipeState.incomingSide != 0,
                      let incoming = swipeState.incomingSnapshot {
                let incomingX = offset + CGFloat(swipeState.incomingSide) * stride
                snapshotLayer(incoming)
                    .overlay(alignment: swipeState.incomingSide > 0 ? .leading : .trailing) {
                        Rectangle()
                            .fill(palette.dividerColor)
                            .frame(width: 1)
                            .offset(x: swipeState.incomingSide > 0 ? -1 : 1)
                    }
                    .offset(x: incomingX)
                    .animation(nil, value: incomingX)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func snapshotLayer(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .clipped()
    }
}

/// Captures a weak reference to an AppKit view sized exactly to `NoteSwipePageStage` so we can
/// locate its exact rect inside the hosting view for pixel-exact live page snapshots.
private struct PageStageCaptureAnchor: NSViewRepresentable {
    let swipeState: NoteSwipePresentationState

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.isHidden = true
        bind(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        bind(nsView)
    }

    private func bind(_ view: NSView) {
        let swipeState = self.swipeState
        RunLoop.main.perform(inModes: [.common]) { [weak view] in
            MainActor.assumeIsolated {
                guard let view else { return }
                swipeState.livePageContainerView = view
            }
        }
    }
}

struct MarkdownShortcutToolbar: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    let drawerSize: NSSize
    var onResetFloatingHeight: (() -> Void)? = nil

    private var characterCountLabel: String? {
        let count = store.text.count
        guard count > 0 else { return nil }
        return settingsStore.language == .chinese ? "\(count) 字" : "\(count)"
    }

    var showsHeightResetButton: Bool {
        drawerState.isPinned && !drawerState.isRightEdgeDocked
    }

    @Environment(\.notchPalette) private var palette

    /// Minimum toolbar width that fits all 9 formatting buttons, right-side controls
    /// (height reset in floating mode + settings gear), and the right-aligned character count.
    static func characterCountMinWidth(isPinned: Bool) -> CGFloat {
        isPinned ? 400 : 380
    }

    private var showsCharacterCount: Bool {
        drawerSize.width >= Self.characterCountMinWidth(isPinned: showsHeightResetButton)
    }

    private var isCompactRightBar: Bool {
        drawerSize.width <= (showsHeightResetButton ? 415 : 395)
    }

    var body: some View {
        let rightButtonWidth = RightToolbarIconMetrics.buttonWidth(compact: isCompactRightBar)
        HStack(alignment: .center, spacing: 2) {
            ForEach(MarkdownCommand.allCases) { command in
                Button {
                    editorInteractionState.applyMarkdownCommand(command)
                } label: {
                    MarkdownCommandLabel(command: command)
                        .drawingGroup()
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MarkdownToolbarButtonStyle())
                .help(command.help(for: settingsStore.language))
            }

            Spacer(minLength: 0)

            if showsCharacterCount, let characterCountLabel {
                Text(characterCountLabel)
                    .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(palette.characterCountText)
                    .padding(.trailing, 6)
            }

            if showsHeightResetButton {
                Button {
                    onResetFloatingHeight?()
                } label: {
                    Image(systemName: "arrow.up.and.down.text.horizontal")
                        .font(.system(size: RightToolbarIconMetrics.heightResetFontSize, weight: RightToolbarIconMetrics.iconWeight))
                        .frame(width: rightButtonWidth, height: RightToolbarIconMetrics.buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(
                    RightToolbarIconButtonStyle(
                        isActive: drawerState.hasManualFloatingHeight,
                        usesAccentWhenActive: true,
                        previewTarget: .heightReset
                    )
                )
                .fixedSize()
                .help(settingsStore.strings.fitHeightToContent)
                .accessibilityLabel(settingsStore.strings.fitHeightToContent)
            }

            SettingsMenu(
                store: store,
                settingsStore: settingsStore,
                settingsStoreID: ObjectIdentifier(settingsStore),
                workspaceState: workspaceState,
                storagePath: store.displayStoragePath,
                isUsingCustomStorageDirectory: store.isUsingCustomStorageDirectory,
                isCompactWidth: isCompactRightBar,
                expandedSizeProvider: { [drawerState] in
                    if drawerState.isPinned, let floating = drawerState.floatingSize {
                        return floating
                    }
                    return drawerSize
                }
            )
            .equatable()
            .fixedSize()
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, 12)
        .animation(.easeOut(duration: 0.14), value: showsHeightResetButton)
    }
}

struct MarkdownCommandLabel: View {
    let command: MarkdownCommand

    var body: some View {
        Image(systemName: command.symbolName)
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
        let hasPinnedGroup = tabs.contains(where: \.isPinned) && tabs.contains(where: { !$0.isPinned })
        let (rowHeight, height) = NotebookContentLayoutMetrics.noteListLayout(
            space: size.height - top, count: tabs.count, grouped: hasPinnedGroup
        )
        return ZStack(alignment: .top) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { drawerState.highlightedNoteID = nil }

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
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
                    .onAppear { proxy.scrollTo(store.activeTabID) }
                    .onChange(of: drawerState.highlightedNoteID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .frame(height: height)

                Rectangle()
                    .fill(palette.dividerColor)
                    .frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.top, 2)

                Text(settingsStore.strings.noteSwitchShortcutHint)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.listSecondaryText)
                    .opacity(palette.listSecondaryOpacity)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 10)
                    .padding(.top, 5)
                    .padding(.bottom, 2)
            }
            .padding(6)
            .frame(maxHeight: max(height, size.height - top - 8))
            .fixedSize(horizontal: false, vertical: true)
            .background(palette.popoverFill)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.popoverStroke))
            .shadow(color: palette.popoverShadow, radius: 14, y: 6)
            .padding(.horizontal, 12)
        }
        .frame(width: size.width, height: size.height - top)
        .padding(.top, top)
    }

    func noteRow(index: Int, id: UUID, pinned: Bool, height: CGFloat) -> some View {
        let selected = store.activeTabID == id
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
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var settingsStore: AppSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var palette: NotchVisualPalette { settingsStore.theme.palette }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 9,
            bottomLeadingRadius: 9,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
        )
    }

    var body: some View {
        ZStack {
            if drawerState.isRightEdgeDockTargeted {
                previewContent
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
        .offset(x: (isHovering && !drawerState.isRightEdgeDockTargeted && !reduceMotion) ? -1.5 : 0)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .spring(response: 0.16, dampingFraction: 0.85), value: isHovering)
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.84), value: drawerState.isRightEdgeDockTargeted)
    }

    private var borderColor: Color {
        if drawerState.isRightEdgeDockTargeted {
            return palette.accentText.opacity(0.88)
        }
        return isHovering ? palette.accentText.opacity(0.42) : palette.rimTint.opacity(0.18)
    }

    private var idleLineContent: some View {
        Capsule(style: .continuous)
            .fill(isHovering ? palette.accentText.opacity(0.88) : palette.rimTint.opacity(0.48))
            .frame(width: 2.5, height: 28)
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
    private struct LiveTextOverride: Equatable {
        let tabID: UUID
        let baseStoreText: String
        let hasVisibleText: Bool
    }

    @ObservedObject var store: NoteStore
    let imageStore: LocalImageStore
    let editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    var language: AppLanguage = .english
    var theme: NotchTheme = .dark
    var fontStyle: EditorFontStyle = .handwritten
    var isExpanded: Bool = true
    let editorSize: CGSize
    let verticalInset: CGFloat
    @Environment(\.notchPalette) private var palette
    /// The theme and font the text view is drawn with. They trail live settings while an input
    /// method is composing, because restyling would cancel the composition.
    @State private var editorTheme: NotchTheme?
    @State private var editorFontStyle: EditorFontStyle?
    @State private var isWikiLinkActive = false
    @State private var pendingInlineReplacement: InlineReplacementRequest?
    /// Active tab holding IME marked text; survives delayed async `store.text` syncs.
    @State private var composingTabID: UUID?
    /// Synchronous live content state reported directly by `NativeTextView` for the current
    /// `(activeTabID, store.text)` snapshot so placeholder visibility updates in the same refresh.
    @State private var liveTextOverride: LiveTextOverride?

    private var activeFont: ResolvedEditorFont {
        EditorFontResolver.resolve(style: editorFontStyle ?? fontStyle)
    }

    private var showsPlaceholder: Bool {
        if composingTabID == store.activeTabID {
            return false
        }
        if let override = liveTextOverride,
           override.tabID == store.activeTabID,
           override.baseStoreText == store.text {
            return !override.hasVisibleText
        }
        return store.text.isEmpty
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
                },
                onEditingDisplayStateChange: { hasVisibleContent, hasMarkedText in
                    let activeID = store.activeTabID
                    let wasComposing = composingTabID == activeID
                    let nextComposingID: UUID? = hasMarkedText ? activeID : nil
                    if composingTabID != nextComposingID {
                        composingTabID = nextComposingID
                    }
                    let nextOverride = LiveTextOverride(
                        tabID: activeID,
                        baseStoreText: store.text,
                        hasVisibleText: hasVisibleContent
                    )
                    if liveTextOverride != nextOverride {
                        liveTextOverride = nextOverride
                    }
                    if wasComposing && !hasMarkedText && (editorTheme != theme || editorFontStyle != fontStyle) {
                        DispatchQueue.main.async { syncEditorAppearance() }
                    }
                },
                scrollPositionStore: editorInteractionState.scrollPositionStore
            )
            .background {
                EditorFocusBinder(state: editorInteractionState, isExpanded: isExpanded)
            }

            if showsPlaceholder {
                Text(AppStrings(language: language).startTypingPlaceholder)
                    .font(resolvedFont.swiftUIFont(size: resolvedFont.isHandwrittenActive ? resolvedFont.fontSize : 14.5))
                    .foregroundStyle(palette.placeholderText)
                    .padding(.horizontal, NoteTextInsets.horizontal - 1)
                    .padding(.vertical, verticalInset)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: store.activeTabID) { _, _ in
            composingTabID = nil
            liveTextOverride = nil
        }
        .onChange(of: store.text) { _, newText in
            if liveTextOverride?.baseStoreText != newText {
                liveTextOverride = nil
            }
            if editorTheme != theme || editorFontStyle != fontStyle { syncEditorAppearance() }
        }
        .onAppear { syncEditorAppearance() }
        .onDisappear {
            composingTabID = nil
            liveTextOverride = nil
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                if let snapshot = editorInteractionState.currentEditorSnapshot() {
                    if !snapshot.hasMarkedText {
                        composingTabID = nil
                    }
                    if snapshot.text.isEmpty && !snapshot.hasMarkedText {
                        liveTextOverride = nil
                    }
                } else {
                    composingTabID = nil
                    liveTextOverride = nil
                }
            }
        }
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
            verticalInset: verticalInset,
            imageStore: imageStore
        )
    }
}

/// Animate the clip inside fixed drawer bounds. Its top edge stays at the
/// screen edge even on the first render after the editor changes windows.
struct NotchRevealShape: Shape {
    let compact: CGSize
    var progress: CGFloat
    var hasPhysicalNotch: Bool = true
    var topCornerRadius: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, topCornerRadius) }
        set {
            progress = newValue.first
            topCornerRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let t = min(max(progress, 0), 1)
        let startWidth = hasPhysicalNotch ? compact.width : compact.width * 0.72
        let startHeight: CGFloat = hasPhysicalNotch ? compact.height : 0
        let width = startWidth + (rect.width - startWidth) * t
        let height = startHeight + (rect.height - startHeight) * t
        guard width > 0.01, height > 0.01 else { return Path() }
        let visible = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: height)
        let maxRadius = min(width / 2, height / 2)
        let bottomRadius = min((hasPhysicalNotch ? 12 : 8) + (hasPhysicalNotch ? 6 : 10) * t, maxRadius)
        let topRadius = min(max(topCornerRadius, 0), maxRadius)
        if topRadius <= 0.01 {
            return TopAttachedRoundedShape(radius: bottomRadius).path(in: visible)
        }
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        ).path(in: visible)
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

struct RightToolbarIconButtonStyle: ButtonStyle {
    let isActive: Bool
    var usesAccentWhenActive: Bool = false
    var previewTarget: ToolbarPreviewHoverTarget? = nil

    func makeBody(configuration: Configuration) -> some View {
        RightToolbarIconButtonBody(
            configuration: configuration,
            isActive: isActive,
            usesAccentWhenActive: usesAccentWhenActive,
            previewTarget: previewTarget
        )
    }
}

private struct RightToolbarIconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let usesAccentWhenActive: Bool
    let previewTarget: ToolbarPreviewHoverTarget?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.notchPalette) private var palette
    @Environment(\.toolbarPreviewHoverTarget) private var previewHoverTarget
    @State private var isHovering = false

    private var effectiveHover: Bool {
        isEnabled && (isHovering || (previewTarget != nil && previewHoverTarget == previewTarget))
    }

    var body: some View {
        configuration.label
            .foregroundStyle(foregroundColor)
            .background(
                RoundedRectangle(cornerRadius: RightToolbarIconMetrics.cornerRadius, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay {
                if isActive && !usesAccentWhenActive {
                    RoundedRectangle(cornerRadius: RightToolbarIconMetrics.cornerRadius, style: .continuous)
                        .stroke(palette.ink.opacity(0.14), lineWidth: 1)
                }
            }
            .animation(.easeOut(duration: 0.10), value: isHovering)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .onHover { hovering in
                guard isEnabled else { return }
                isHovering = hovering
            }
            .pointingHandCursor(isEnabled: isEnabled)
    }

    private var foregroundColor: Color {
        guard isEnabled else { return palette.foreground(0.22) }
        if isActive && usesAccentWhenActive {
            return palette.accentText
        }
        if configuration.isPressed {
            return palette.foreground(RightToolbarIconMetrics.pressedForegroundOpacity)
        }
        if isActive {
            return palette.foreground(effectiveHover ? 1.0 : 0.94)
        }
        return palette.foreground(
            effectiveHover
                ? RightToolbarIconMetrics.hoverForegroundOpacity
                : RightToolbarIconMetrics.restingForegroundOpacity
        )
    }

    private var backgroundColor: Color {
        guard isEnabled else { return .clear }
        if isActive && usesAccentWhenActive {
            if configuration.isPressed {
                return palette.accent.opacity(0.24)
            }
            return palette.accent.opacity(effectiveHover ? 0.20 : 0.14)
        }
        if isActive {
            if configuration.isPressed {
                return palette.ink.opacity(0.19)
            }
            return palette.ink.opacity(effectiveHover ? 0.16 : 0.12)
        }
        if configuration.isPressed {
            return palette.ink.opacity(RightToolbarIconMetrics.pressedBackgroundOpacity)
        }
        return effectiveHover ? palette.ink.opacity(RightToolbarIconMetrics.hoverBackgroundOpacity) : .clear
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

extension View {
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
