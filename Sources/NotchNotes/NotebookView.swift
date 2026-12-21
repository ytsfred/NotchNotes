import AppKit
import MarkdownEngine
import NotchNotesCore
import SwiftUI

private struct NotchVisualPalette {
    static let accent = Color(red: 0.898, green: 0.643, blue: 0.302)            // #E5A44D
    static let accentSoft = Color(red: 0.953, green: 0.769, blue: 0.490)        // #F3C47D
    static let notchBlack = Color(red: 0.024, green: 0.024, blue: 0.024)        // #060606
    static let surfaceTop = Color(red: 0.106, green: 0.098, blue: 0.086)        // #1B1916
    static let surfaceBottom = Color(red: 0.125, green: 0.114, blue: 0.102)     // #201D1A
    static let floatingTop = Color(red: 0.133, green: 0.122, blue: 0.110).opacity(0.97)
    static let floatingBottom = Color(red: 0.114, green: 0.102, blue: 0.094).opacity(0.97)
    static let footerSurface = Color(red: 0.102, green: 0.094, blue: 0.086)     // #1A1816
    static let rimTint = Color(red: 1.0, green: 0.94, blue: 0.86)
    static let dividerColor = rimTint.opacity(0.075)
}

@MainActor
private enum WarmInkEditorConfigCache {
    private struct Key: Hashable {
        let language: AppLanguage
        let maxImageWidth: Int
        let imageStoreID: ObjectIdentifier
    }

    private static var cache: [Key: MarkdownEditorConfiguration] = [:]

    private static let editorTheme: MarkdownEditorTheme = {
        let amber = NSColor(calibratedRed: 0.898, green: 0.643, blue: 0.302, alpha: 1.0)     // #E5A44D
        let warmCoral = NSColor(calibratedRed: 0.941, green: 0.702, blue: 0.494, alpha: 1.0) // #F0B37E
        let ivory = NSColor(calibratedRed: 0.914, green: 0.890, blue: 0.847, alpha: 1.0)     // #E9E3D8
        let warmRim = NSColor(calibratedRed: 1.0, green: 0.94, blue: 0.86, alpha: 1.0)
        return MarkdownEditorTheme(
            bodyText: ivory,
            mutedText: ivory.withAlphaComponent(0.52),
            disabledText: ivory.withAlphaComponent(0.34),
            headingMarker: amber.withAlphaComponent(0.48),
            link: amber,
            incompleteLink: amber.withAlphaComponent(0.72),
            findMatchHighlight: amber.withAlphaComponent(0.35),
            findCurrentMatchHighlight: amber,
            latexLightModeText: ivory,
            latexDarkModeText: ivory,
            strikethroughColor: ivory.withAlphaComponent(0.42),
            blockquoteAccent: amber,
            blockquoteBackground: amber.withAlphaComponent(0.08),
            horizontalRuleColor: amber.withAlphaComponent(0.22),
            bulletColor: amber.withAlphaComponent(0.92),
            inlineCodeText: warmCoral,
            inlineCodeBackground: warmRim.withAlphaComponent(0.075),
            highlightBackground: amber.withAlphaComponent(0.24),
            highlightText: NSColor(calibratedRed: 0.992, green: 0.902, blue: 0.722, alpha: 1.0),
            checkboxFill: NSColor(calibratedRed: 0.851, green: 0.584, blue: 0.231, alpha: 1.0),
            checkboxCheckmark: NSColor(calibratedRed: 0.102, green: 0.086, blue: 0.071, alpha: 1.0),
            checkboxBorder: ivory.withAlphaComponent(0.30),
            codeBlockBorder: warmRim.withAlphaComponent(0.075),
            isCircularCheckbox: true
        )
    }()

    static func configuration(
        language: AppLanguage,
        editorWidth: CGFloat,
        imageStore: LocalImageStore
    ) -> MarkdownEditorConfiguration {
        let clampedWidth = max(240, Int((editorWidth - 36).rounded()))
        let key = Key(
            language: language,
            maxImageWidth: clampedWidth,
            imageStoreID: ObjectIdentifier(imageStore)
        )
        if let existing = cache[key] {
            return existing
        }

        let services = MarkdownEditorServices(
            images: imageStore,
            syntaxHighlighter: ObsidianSyntaxHighlighter.warmInk
        )
        let config = MarkdownEditorConfiguration(
            theme: editorTheme,
            services: services,
            locale: language == .chinese ? .chinese : .english,
            lists: ListStyle(indentPerLevel: 18, extraLineHeight: 3),
            headings: HeadingStyle(
                fontMultipliers: [1.38, 1.22, 1.10, 1.0, 0.95, 0.90],
                topSpacingEm: [0.32, 0.26, 0.20, 0.16, 0.12, 0.10]
            ),
            imageEmbed: ImageEmbedStyle(
                fallbackMaxWidth: CGFloat(clampedWidth),
                paragraphSpacing: 6,
                imageGap: 6
            ),
            paragraph: ParagraphStyle(
                spacingFactor: 0.44,
                lineHeightExtraSpacing: 4.5
            ),
            overscroll: OverscrollPolicy(percent: 0, maxPoints: 0, minPoints: 0),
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
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 9, y: 2))
            path.addLine(to: CGPoint(x: 2, y: 9))
            path.move(to: CGPoint(x: 9, y: 6))
            path.addLine(to: CGPoint(x: 6, y: 9))
        }
        .stroke(.white.opacity(0.24), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        .frame(width: 10, height: 10)
    }
}

private struct NotchDragRegionView: NSViewRepresentable {
    var onDragBegin: ((NSEvent) -> Void)? = nil
    var onDragChange: ((NSEvent) -> Void)? = nil
    var onDragEnd: ((NSEvent) -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil

    func makeNSView(context: Context) -> DragRegionNSView {
        let view = DragRegionNSView()
        updateCallbacks(on: view)
        return view
    }

    func updateNSView(_ nsView: DragRegionNSView, context: Context) {
        updateCallbacks(on: nsView)
    }

    private func updateCallbacks(on view: DragRegionNSView) {
        view.onDragBegin = onDragBegin
        view.onDragChange = onDragChange
        view.onDragEnd = onDragEnd
        view.onDoubleClick = onDoubleClick
    }

    final class DragRegionNSView: NSView {
        var onDragBegin: ((NSEvent) -> Void)?
        var onDragChange: ((NSEvent) -> Void)?
        var onDragEnd: ((NSEvent) -> Void)?
        var onDoubleClick: (() -> Void)?
        private var isTrackingDrag = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            isTrackingDrag = true
            onDragBegin?(event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard isTrackingDrag else { return }
            onDragChange?(event)
        }

        override func mouseUp(with event: NSEvent) {
            guard isTrackingDrag else { return }
            isTrackingDrag = false
            onDragEnd?(event)
        }
    }
}

struct NotebookContentLayoutMetrics: Equatable {
    static let contentHorizontalPadding: CGFloat = 0
    static let contentBottomPadding: CGFloat = 0
    static let toolbarHeight: CGFloat = 36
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
        let topPadding = isPinned ? 18 : (layout.compactSize.height + 2)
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

    func showNotes(_ store: NoteStore) {
        highlightedNoteID = store.activeTabID
    }

    func selectNote(_ id: UUID, store: NoteStore, editor: EditorInteractionState) {
        highlightedNoteID = nil
        guard store.activeTabID != id, !editor.hasMarkedText() else { return }
        if let range = editor.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        store.selectTab(id)
    }

    let focusTimer = FocusTimer()
    @Published var isExpanded = false
    @Published var revealProgress: CGFloat = 0
    @Published var isPinned = false
    @Published var floatingSize: CGSize? = nil
    @Published var hasManualFloatingHeight = false
    @Published var isNotchSnapTargeted = false
    @Published var isRightEdgeDocked = false
    @Published var isRightEdgeRevealed = false
    @Published var isRightEdgeDockTargeted = false
}

struct NotebookView: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var fileShelfStore: FileShelfStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    let layout: NotchLayout
    var onResetFloatingHeight: (() -> Void)? = nil
    var onWindowDragBegin: ((NSEvent) -> Void)? = nil
    var onWindowDragChange: ((NSEvent) -> Void)? = nil
    var onWindowDragEnd: ((NSEvent) -> Void)? = nil

    private var activeSize: CGSize {
        drawerState.floatingSize ?? layout.expandedSize
    }

    var body: some View {
        // Preserve the editor and its scroll position across pin changes.
        // Capture the target with this state update. A cached GeometryReader
        // closure can otherwise retain the previous docked layout.
        let targetSize = activeSize
        let isPinned = drawerState.isPinned
        let isNotchSnapTargeted = drawerState.isNotchSnapTargeted
        let isRightEdgeDocked = drawerState.isRightEdgeDocked
        let isRightEdgeDockTargeted = drawerState.isRightEdgeDockTargeted
        let highlightedNoteID = drawerState.highlightedNoteID
        GeometryReader { proxy in
            let live = isPinned && proxy.size.width > 1 && proxy.size.height > 1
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
        .environment(\.colorScheme, .dark)
        .environment(\.locale, settingsStore.language.locale)
    }

    private var palette: NotchVisualPalette.Type { NotchVisualPalette.self }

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
            if isPinned {
                pinnedDragHeader(width: size.width)
                    .zIndex(2)
            } else {
                dockedDragHeader(width: size.width)
                    .zIndex(2)
            }

            expandedContent(size: size, isPinned: isPinned)
                .frame(width: size.width, height: size.height)
                .opacity(expandedContentOpacity)

            if highlightedNoteID != nil {
                noteList(size: size)
                    .zIndex(1)
            }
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
                LinearGradient(
                    stops: [
                        .init(color: palette.notchBlack, location: 0.0),
                        .init(color: palette.surfaceTop, location: 0.11),
                        .init(color: palette.surfaceBottom, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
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
                    : [
                        palette.rimTint.opacity(isPinned ? 0.18 : 0.11),
                        palette.rimTint.opacity(isPinned ? 0.09 : 0.06),
                        palette.rimTint.opacity(0.05)
                    ],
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

    private func pinnedDragHeader(width: CGFloat) -> some View {
        ZStack {
            NotchDragRegionView(
                onDragBegin: onWindowDragBegin,
                onDragChange: onWindowDragChange,
                onDragEnd: onWindowDragEnd,
                onDoubleClick: onResetFloatingHeight
            )
            Capsule(style: .continuous)
                .fill(drawerState.isNotchSnapTargeted ? palette.accentSoft.opacity(0.85) : .white.opacity(0.24))
                .frame(width: 34, height: 3)
                .allowsHitTesting(false)
        }
        .frame(width: width, height: 18)
        .help(settingsStore.strings.dragToMoveWindow)
    }

    private func dockedDragHeader(width: CGFloat) -> some View {
        let stripHeight = max(layout.compactSize.height + 2, 18)
        return ZStack(alignment: .bottom) {
            NotchDragRegionView(
                onDragBegin: onWindowDragBegin,
                onDragChange: onWindowDragChange,
                onDragEnd: onWindowDragEnd
            )
            Capsule(style: .continuous)
                .fill(.white.opacity(0.20))
                .frame(width: 34, height: 3)
                .padding(.bottom, 4)
                .allowsHitTesting(false)
        }
        .frame(width: width, height: stripHeight)
        .opacity(expandedContentOpacity)
        .help(settingsStore.strings.dragToDetachWindow)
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
                noteHeader
                    .padding(.horizontal, 12)
                    .frame(
                        width: size.width,
                        height: toolbarHeight,
                        alignment: .center
                    )

                Rectangle()
                    .fill(palette.dividerColor)
                    .frame(width: size.width, height: 0.5)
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
            editorInteractionState.restoreSelection(
                store.selectionRange(for: newTabID),
                reveal: false
            )
        }
        .onChange(of: drawerState.isExpanded) { _, isExpanded in
            if !isExpanded {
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
                .foregroundStyle(.white.opacity(isHovering ? 0.88 : 0.76))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.white.opacity(isHovering ? 0.085 : 0.055))
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(.white.opacity(0.76))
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
            .frame(width: 28, height: 28)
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
                .white.opacity(0.94),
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
    @ObservedObject var settingsStore: AppSettingsStore
    let imageStore: LocalImageStore
    @ObservedObject var workspaceState: NotebookWorkspaceState
    @ObservedObject var drawerState: DrawerState
    let editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    let size: CGSize
    let drawerSize: NSSize
    var onResetFloatingHeight: (() -> Void)? = nil

    private let toolbarHeight: CGFloat = NotebookContentLayoutMetrics.markdownToolbarHeight
    private let separatorHeight: CGFloat = NotebookContentLayoutMetrics.markdownSeparatorHeight

    private var palette: NotchVisualPalette.Type { NotchVisualPalette.self }

    var body: some View {
        VStack(spacing: 0) {
            MarkdownNoteEditor(
                store: store,
                imageStore: imageStore,
                editorInteractionState: editorInteractionState,
                slashSession: slashSession,
                language: settingsStore.language,
                focusTimer: drawerState.focusTimer,
                editorSize: CGSize(width: size.width, height: editorHeight)
            )
            .frame(width: size.width, height: editorHeight)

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

    private var characterCountLabel: String? {
        let count = store.text.count
        guard count > 0 else { return nil }
        return settingsStore.language == .chinese ? "\(count) 字" : "\(count)"
    }

    private var palette: NotchVisualPalette.Type { NotchVisualPalette.self }

    private var showsFormattingButtons: Bool {
        drawerSize.width >= (drawerState.isPinned ? 520 : 420)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            if showsFormattingButtons {
                ForEach(MarkdownCommand.allCases) { command in
                    Button {
                        editorInteractionState.applyMarkdownCommand(command)
                    } label: {
                        MarkdownCommandLabel(command: command)
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MarkdownToolbarButtonStyle())
                    .help(command.help(for: settingsStore.language))
                }
            } else if let characterCountLabel {
                Text(characterCountLabel)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.32))
                    .padding(.leading, 4)
            }

            Spacer(minLength: 0)

            if showsFormattingButtons, drawerSize.width >= (drawerState.isPinned ? 575 : 465), let characterCountLabel {
                Text(characterCountLabel)
                    .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.28))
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
                                ? palette.accentSoft
                                : .white.opacity(0.46)
                        )
                        .frame(width: 24, height: 22)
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
                .padding(.trailing, 2)
            }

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
    var noteHeader: some View {
        let id = store.activeTabID
        let title = store.title(for: id, language: settingsStore.language)
        let index = store.tabs.firstIndex { $0.id == id } ?? 0
        let strings = settingsStore.strings
        return HStack(spacing: 6) {
            Button {
                if drawerState.highlightedNoteID == nil {
                    guard !editorInteractionState.hasMarkedText() else { return }
                    slashSession.dismiss()
                    editorInteractionState.onSlashSessionDidUpdate?()
                    drawerState.showNotes(store)
                } else {
                    drawerState.highlightedNoteID = nil
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: store.isPinned(id) ? "pin.fill" : "list.bullet")
                        .foregroundStyle(palette.accentSoft)
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(palette.rimTint.opacity(0.94))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accentSoft)
                }
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(palette.rimTint.opacity(drawerState.highlightedNoteID == nil ? 0.035 : 0.085),
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help(strings.switchNote)
            .accessibilityLabel(strings.switchNote + " · " + title)
            .contextMenu { noteActions(id) }

            NotchDragRegionView(
                onDragBegin: onWindowDragBegin,
                onDragChange: onWindowDragChange,
                onDragEnd: onWindowDragEnd,
                onDoubleClick: drawerState.isPinned ? onResetFloatingHeight : nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .help(drawerState.isPinned ? settingsStore.strings.dragToMoveWindow : settingsStore.strings.dragToDetachWindow)

            Text("\(index + 1) / \(store.tabs.count)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(palette.rimTint.opacity(0.58))
                .fixedSize()

            Button {
                rememberSelection()
                drawerState.highlightedNoteID = nil
                store.addTab()
            } label: {
                Image(systemName: "plus").frame(width: 27, height: 27).contentShape(Rectangle())
            }
            .buttonStyle(TabIconButtonStyle())
            .fixedSize()
            .help(strings.newNote)
            .accessibilityLabel(strings.newNote)
        }
        .frame(height: 30)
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
        let top = (drawerState.isPinned ? 18 : layout.compactSize.height + 2) + toolbarHeight
        let tabs = store.tabs
        let grouped = tabs.contains(where: \.isPinned) && tabs.contains { !$0.isPinned }
        let (rowHeight, height) = NotebookContentLayoutMetrics.noteListLayout(
            space: size.height - top, count: tabs.count, grouped: grouped
        )
        return ZStack(alignment: .top) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { drawerState.highlightedNoteID = nil }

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
            .padding(6)
            .frame(height: height)
            .background(Color(red: 0.19, green: 0.18, blue: 0.17))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.rimTint.opacity(0.12)))
            .shadow(color: .black.opacity(0.40), radius: 14, y: 6)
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
                    .foregroundStyle(pinned || selected ? palette.accentSoft : palette.rimTint.opacity(0.56))
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                }
                if index < 9 {
                    Text("⌘\(index + 1)").font(.system(size: 12).monospacedDigit())
                        .opacity(selected ? 1 : 0.58)
                }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .padding(.horizontal, 10)
            .frame(height: height)
            .foregroundStyle(selected ? palette.accentSoft : palette.rimTint.opacity(0.90))
            .background(selected ? palette.accent.opacity(0.15) : palette.rimTint.opacity(highlighted ? 0.09 : 0),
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

    private var palette: NotchVisualPalette.Type { NotchVisualPalette.self }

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
                        colors: [palette.notchBlack, Color(red: 0.11, green: 0.095, blue: 0.08)],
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
                                    palette.accentSoft.opacity(0.88)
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
                        .foregroundStyle(palette.accentSoft.opacity(0.95))
                    Capsule(style: .continuous)
                        .fill(palette.accentSoft.opacity(0.92))
                        .frame(width: 34, height: 2.5)
                        .shadow(color: palette.accent.opacity(0.7), radius: 4)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.accentSoft.opacity(0.95))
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
    @State private var isHovering = false

    private var palette: NotchVisualPalette.Type { NotchVisualPalette.self }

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
                : .black.opacity(0.32),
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
            return palette.accentSoft.opacity(0.88)
        }
        if focusTimer.active {
            return focusTimer.color.opacity(isHovering ? 0.60 : 0.36)
        }
        return isHovering ? palette.accentSoft.opacity(0.42) : palette.rimTint.opacity(0.18)
    }

    private var idleLineContent: some View {
        Capsule(style: .continuous)
            .fill(isHovering ? palette.accentSoft.opacity(0.88) : palette.rimTint.opacity(0.48))
            .frame(width: 2.5, height: 28)
    }

    private var timerContent: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(focusTimer.color.opacity(0.25), lineWidth: 1.75)
                Circle()
                    .trim(from: 0, to: focusTimer.progress)
                    .stroke(focusTimer.color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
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
        .foregroundStyle(focusTimer.color)
        .padding(.leading, 6)
        .padding(.trailing, 5)
    }

    private var previewContent: some View {
        VStack(spacing: 5) {
            Image(systemName: "chevron.left")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(palette.accentSoft.opacity(0.95))
            Capsule(style: .continuous)
                .fill(palette.accentSoft.opacity(0.92))
                .frame(width: 2.5, height: 34)
                .shadow(color: palette.accent.opacity(0.7), radius: 4)
            Image(systemName: "chevron.left")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(palette.accentSoft.opacity(0.95))
        }
    }
}

struct MarkdownNoteEditor: View {
    @ObservedObject var store: NoteStore
    let imageStore: LocalImageStore
    let editorInteractionState: EditorInteractionState
    @ObservedObject var slashSession: SlashCommandSession
    var language: AppLanguage = .english
    @State private var hoveredTask: (title: String, y: CGFloat)?
    let focusTimer: FocusTimer
    let editorSize: CGSize
    @State private var isWikiLinkActive = false
    @State private var pendingInlineReplacement: InlineReplacementRequest?

    var body: some View {
        ZStack(alignment: .topLeading) {
            NativeTextViewWrapper(
                text: Binding(
                    get: { store.text },
                    set: { store.updateText($0) }
                ),
                isWikiLinkActive: $isWikiLinkActive,
                pendingInlineReplacement: $pendingInlineReplacement,
                configuration: configuration,
                fontName: "SF Pro",
                fontSize: 14.5,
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
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.22))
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
                        .foregroundStyle(NotchVisualPalette.accentSoft)
                        .frame(width: 21, height: 21)
                        .background(.black.opacity(0.82), in: Circle())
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
        .onChange(of: store.text) { _, _ in hoveredTask = nil }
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
            .foregroundStyle(.white.opacity(currentForegroundOpacity))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.white.opacity(currentBackgroundOpacity))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(.white.opacity(strokeOpacity), lineWidth: 1)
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
