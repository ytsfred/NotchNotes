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
        self.heroRingTopOffset = compact ? 7 : 9.5
        self.heroGap = compact ? 13 : 15
        self.restTopMargin = compact ? 16 : 20
        // Optical alignment: hero ring center = 13 (compact 11.5); small ring = 19 -> leading offset ~3pt
        self.restLeadingOffset = compact ? 2 : 3
        self.restRowSpacing = 11
        self.restFontSize = compact ? 16 : 17
        self.restLineHeight = compact ? 22 : 24
        self.restRingSize = 19
        self.restGap = compact ? 15 : 18
        self.footerReservedHeight = hasDoneItems ? 44 : 24
    }

    func heroTextWidth(for containerWidth: CGFloat) -> CGFloat {
        max(120, containerWidth - horizontalPadding * 2 - heroRingSize - heroGap)
    }

    func restTextWidth(for containerWidth: CGFloat) -> CGFloat {
        max(120, containerWidth - horizontalPadding * 2 - restLeadingOffset - restRingSize - restGap)
    }
}

struct TodayDragReorderCalculator {
    static func targetIndex(
        sourceIndex: Int,
        translationY: CGFloat,
        rowFrames: [CGRect]
    ) -> Int {
        guard rowFrames.indices.contains(sourceIndex), rowFrames.count > 1 else {
            return sourceIndex
        }
        let draggedMidY = rowFrames[sourceIndex].midY + translationY
        var target = 0
        for (idx, frame) in rowFrames.enumerated() where idx != sourceIndex {
            if draggedMidY > frame.midY {
                target += 1
            }
        }
        return min(max(target, 0), rowFrames.count - 1)
    }
}

private struct TodayRowFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct TodayHeroRootFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private struct TodayListContentHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

struct GoalPageView: View {
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var settingsStore: AppSettingsStore
    @ObservedObject var drawerState: DrawerState
    let size: CGSize
    @ObservedObject var animationCoordinator: TodayAnimationCoordinator

    init(
        goalStore: GoalStore,
        settingsStore: AppSettingsStore,
        drawerState: DrawerState,
        size: CGSize,
        animationCoordinator: TodayAnimationCoordinator? = nil
    ) {
        self.goalStore = goalStore
        self.settingsStore = settingsStore
        self.drawerState = drawerState
        self.size = size
        self.animationCoordinator = animationCoordinator ?? drawerState.todayAnimationCoordinator
    }

    @Environment(\.notchPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var editController = TodayPageEditController()
    @State private var addRowDraft: String = ""
    @State private var lastHandledFocusRequestID = 0
    @State private var heroMeasuredWidth: CGFloat = 0
    @State private var heroRootFrame: CGRect = .zero
    @State private var listContentHeight: CGFloat = 0
    @State private var addRowScrollToken = 0

    // Drag-to-reorder state
    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var draggingTodoID: UUID?
    @State private var dragTranslationY: CGFloat = 0
    @State private var dragTargetIndex: Int?

    private var effectiveReduceMotion: Bool {
        reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var showingCompletedList: Bool {
        drawerState.isShowingCompletedTodayList && !goalStore.doneTodos.isEmpty
    }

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

        ZStack(alignment: .topLeading) {
            if showingCompletedList {
                completedListContent(done: done, metrics: currentMetrics)
            } else {
                activeListContent(undone: undone, done: done, metrics: currentMetrics)
            }

            if !showingCompletedList && !animationCoordinator.isHoldingHeroSlot && undone.isEmpty && !done.isEmpty {
                allDoneOverlay
                    .allowsHitTesting(false)
            }

            // Soft bottom fade when content overflows and scrolls, preventing hard half-glyph slicing.
            if listContentHeight > size.height - 2 {
                let fadeHeight: CGFloat = done.isEmpty ? 26 : 44
                LinearGradient(
                    stops: [
                        .init(color: palette.surfaceBottom.opacity(0), location: 0.0),
                        .init(color: palette.surfaceBottom.opacity(0.85), location: 0.58),
                        .init(color: palette.surfaceBottom, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: size.width, height: fadeHeight)
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .allowsHitTesting(false)
                .zIndex(1.5)
            }

            if !done.isEmpty {
                completedFooterButton(doneCount: done.count, metrics: currentMetrics)
                    .frame(width: size.width, height: size.height, alignment: .bottomLeading)
                    .zIndex(2)
            }

            // Unclipped tearing paper slip overlay above ScrollView (falls smoothly behind bottom toolbar).
            ForEach(animationCoordinator.activeTearingSlips) { slip in
                TearingHeroSlipOverlayView(
                    visual: slip,
                    config: animationCoordinator.config,
                    pinnedElapsed: animationCoordinator.pinnedElapsedForTesting,
                    onFrameRendered: animationCoordinator.onOverlayFrameRendered
                )
                .zIndex(10)
            }

            if let reducedFade = animationCoordinator.reducedMotionFadingHero {
                ReducedMotionFadingHeroOverlayView(
                    visual: reducedFade,
                    config: animationCoordinator.config
                )
                .zIndex(10)
            }

            if goalStore.lastSaveErrorMessage != nil {
                Button {
                    _ = goalStore.persistNow()
                } label: {
                    TodaySaveErrorToastView(message: strings.todaySaveFailedToast)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("todaySaveErrorToast")
                .accessibilityLabel(strings.todaySaveFailedToast)
                .padding(.bottom, done.isEmpty ? 10 : 34)
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .zIndex(12)
            }
        }
        .coordinateSpace(name: "todayPageRootSpace")
        .onPreferenceChange(TodayHeroRootFramePreferenceKey.self) { next in
            if next != .zero {
                heroRootFrame = next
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
            animationCoordinator.isTodoBeingEdited = { [weak editController] id in
                editController?.isEditingTodo(id: id) == true
            }
            editController.onTodoDidEndEditing = { [weak animationCoordinator] id in
                animationCoordinator?.resumeDeferredPromotionIfNeeded(endedTodoID: id)
            }
            if drawerState.isShowingCompletedTodayList && goalStore.doneTodos.isEmpty {
                drawerState.isShowingCompletedTodayList = false
            }
            drawerState.triggerTodayHeroCompleteForTesting = {
                guard let hero = goalStore.heroTodo else { return false }
                let m = TodayLayoutMetrics(size: size, hasDoneItems: goalStore.hasDoneTodos)
                completeHeroAndRestoreFocus(hero: hero, metrics: m, heroAvailWidth: m.heroTextWidth(for: size.width))
                return true
            }
            drawerState.triggerTodaySecondaryCompleteForTesting = { id in
                let secondaryList = animationCoordinator.isHoldingHeroSlot
                    ? goalStore.undoneTodos
                    : goalStore.secondaryUndoneTodos
                guard let offset = secondaryList.firstIndex(where: { $0.id == id }) else { return false }
                completeSecondaryAndRestoreFocus(item: secondaryList[offset], secondaryIndex: offset)
                return true
            }
            handlePendingFocusRequestIfNeeded()
            if drawerState.todayScrollY > 0.5 {
                let targetY = drawerState.todayScrollY
                let swipeState = drawerState.noteSwipe
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        guard let container = swipeState.livePageContainerView,
                              let scroll = NotePageSnapshotCache.firstScrollView(in: container),
                              let doc = scroll.documentView else { return }
                        scroll.layoutSubtreeIfNeeded()
                        let maxY = max(0, doc.bounds.height - scroll.contentView.bounds.height)
                        let clampedY = min(max(targetY, 0), maxY)
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
                        scroll.reflectScrolledClipView(scroll.contentView)
                    }
                }
            }
        }
        .onDisappear {
            drawerState.isReorderingTodayTodo = false
            editController.commitPendingEdits()
            animationCoordinator.isTodoBeingEdited = nil
            editController.onTodoDidEndEditing = nil
            animationCoordinator.cancelAllAnimations()
            drawerState.triggerTodayHeroCompleteForTesting = nil
            drawerState.triggerTodaySecondaryCompleteForTesting = nil
            drawerState.unregisterTodayEditHandlers(owner: editController)
        }
        .onChange(of: drawerState.goalFocusRequestID) { _, _ in
            handlePendingFocusRequestIfNeeded()
        }
        .onChange(of: goalStore.doneTodos.count) { _, newCount in
            if newCount == 0 && drawerState.isShowingCompletedTodayList {
                drawerState.isShowingCompletedTodayList = false
            }
        }
        .onChange(of: goalStore.baseDirectoryURL) { _, _ in
            animationCoordinator.cancelAllAnimations()
            addRowDraft = ""
            editController.clearAddRowDraftSynchronously()
        }
        .onChange(of: goalStore.lastMigrationFailureCount) { _, _ in
            editController.restoreFocusAfterAbortedSwitch()
        }
    }

    // MARK: - Main Undone List

    @ViewBuilder
    private func activeListContent(
        undone: [GoalTodoItem],
        done: [GoalTodoItem],
        metrics: TodayLayoutMetrics
    ) -> some View {
        let isHoldingHero = animationCoordinator.isHoldingHeroSlot
        let hero: GoalTodoItem? = isHoldingHero ? nil : undone.first
        let secondary: [GoalTodoItem] = isHoldingHero ? undone : Array(undone.dropFirst())
        let heroAvailWidth = metrics.heroTextWidth(for: size.width)
        let restAvailWidth = metrics.restTextWidth(for: size.width)
        let canReorder = !isHoldingHero && undone.count > 1

        ScrollViewReader { scrollProxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if isHoldingHero {
                        Color.clear
                            .frame(height: max(1, animationCoordinator.holdingHeroSlotHeight))
                            .allowsHitTesting(false)
                    } else if let hero {
                        let activePromo = animationCoordinator.activeHeroPromotion?.todoID == hero.id
                            ? animationCoordinator.activeHeroPromotion
                            : nil
                        TodayHeroRowView(
                            item: hero,
                            font: heroFont,
                            lineHeight: metrics.heroLineHeight,
                            ringSize: metrics.heroRingSize,
                            ringTopOffset: metrics.heroRingTopOffset,
                            gap: metrics.heroGap,
                            availableWidth: heroAvailWidth,
                            canReorder: canReorder,
                            isDragging: draggingTodoID == hero.id,
                            promotion: activePromo,
                            animationConfig: animationCoordinator.config,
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
                                completeHeroAndRestoreFocus(hero: hero, metrics: metrics, heroAvailWidth: heroAvailWidth)
                            },
                            onDragChanged: { dy in
                                updateReorderDrag(todoID: hero.id, translationY: dy, undone: undone)
                            },
                            onDragEnded: {
                                finishReorderDrag(undone: undone)
                            },
                            measuredTextWidth: $heroMeasuredWidth
                        )
                        .overlay(alignment: .top) {
                            dropIndicatorBar(visible: draggingTodoID != nil && draggingTodoID != hero.id && dragTargetIndex == 0)
                                .offset(y: -4)
                        }
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: TodayHeroRootFramePreferenceKey.self,
                                    value: proxy.frame(in: .named("todayPageRootSpace"))
                                )
                            }
                        )
                        .background(rowFrameReader(id: hero.id))
                        .offset(y: draggingTodoID == hero.id ? dragTranslationY : 0)
                        .scaleEffect(draggingTodoID == hero.id ? 1.015 : 1.0, anchor: .leading)
                        .opacity(draggingTodoID == hero.id ? 0.92 : 1.0)
                        .zIndex(draggingTodoID == hero.id ? 20 : 1)
                        .id(hero.id)
                    }

                    VStack(alignment: .leading, spacing: metrics.restRowSpacing) {
                        ForEach(Array(secondary.enumerated()), id: \.element.id) { offset, item in
                            ForEach(
                                animationCoordinator.fadingSecondaryItems.filter { $0.originalSecondaryIndex == offset }
                            ) { fading in
                                FadingSecondaryRowView(
                                    visual: fading,
                                    font: secondaryFont,
                                    ringSize: metrics.restRingSize,
                                    gap: metrics.restGap,
                                    config: animationCoordinator.config
                                )
                            }

                            let undoneIndex = isHoldingHero ? offset : offset + 1
                            let isDraggingThis = draggingTodoID == item.id
                            TodaySecondaryRowView(
                                item: item,
                                font: secondaryFont,
                                lineHeight: metrics.restLineHeight,
                                ringSize: metrics.restRingSize,
                                gap: metrics.restGap,
                                availableWidth: restAvailWidth,
                                canReorder: canReorder,
                                isDragging: isDraggingThis,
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
                                    completeSecondaryAndRestoreFocus(item: item, secondaryIndex: offset)
                                },
                                onDragChanged: { dy in
                                    updateReorderDrag(todoID: item.id, translationY: dy, undone: undone)
                                },
                                onDragEnded: {
                                    finishReorderDrag(undone: undone)
                                }
                            )
                            .overlay(alignment: .top) {
                                dropIndicatorBar(visible: shouldShowDropBefore(undoneIndex: undoneIndex, undone: undone))
                                    .offset(y: -6)
                            }
                            .overlay(alignment: .bottom) {
                                if undoneIndex == undone.count - 1 {
                                    dropIndicatorBar(visible: shouldShowDropAtEnd(undone: undone))
                                        .offset(y: 6)
                                }
                            }
                            .background(rowFrameReader(id: item.id))
                            .offset(y: isDraggingThis ? dragTranslationY : 0)
                            .scaleEffect(isDraggingThis ? 1.015 : 1.0, anchor: .leading)
                            .opacity(isDraggingThis ? 0.92 : 1.0)
                            .zIndex(isDraggingThis ? 20 : 1)
                            .id(item.id)
                        }

                        ForEach(
                            animationCoordinator.fadingSecondaryItems.filter { $0.originalSecondaryIndex >= secondary.count }
                        ) { fading in
                            FadingSecondaryRowView(
                                visual: fading,
                                font: secondaryFont,
                                ringSize: metrics.restRingSize,
                                gap: metrics.restGap,
                                config: animationCoordinator.config
                            )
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
                                let wasEmpty = !goalStore.hasUndoneTodos
                                if let created = goalStore.appendTodo(text: trimmed),
                                   wasEmpty,
                                   goalStore.lastSaveErrorMessage == nil {
                                    animationCoordinator.triggerFirstHeroEntrance(
                                        todoID: created.id,
                                        reduceMotion: effectiveReduceMotion
                                    )
                                }
                                addRowDraft = ""
                                addRowScrollToken += 1
                                editController.focusAddRow(stealthCaret: false)
                            }
                        )
                        .id("todayAddRow")
                    }
                    .padding(.top, (hero == nil && !isHoldingHero) ? 0 : metrics.restTopMargin)
                    .padding(.leading, metrics.restLeadingOffset)

                    Color.clear
                        .frame(height: metrics.footerReservedHeight)
                        .allowsHitTesting(false)
                        .id("todayListBottom")
                }
                .padding(.horizontal, metrics.horizontalPadding)
                .padding(.top, metrics.topPadding)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TodayListContentHeightPreferenceKey.self,
                            value: proxy.size.height
                        )
                    }
                )
                .frame(width: size.width, alignment: .leading)
                .coordinateSpace(name: "todayListSpace")
                .onPreferenceChange(TodayRowFramesPreferenceKey.self) { next in
                    rowFrames = next
                }
            }
            .scrollIndicators(.automatic)
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        editController.focusAddRow(stealthCaret: false)
                    }
            )
            .onPreferenceChange(TodayListContentHeightPreferenceKey.self) { nextHeight in
                guard abs(listContentHeight - nextHeight) > 0.5 else { return }
                listContentHeight = nextHeight
                drawerState.todayMeasuredContentHeight = nextHeight
                drawerState.onTodayContentHeightChanged?()
            }
            .onChange(of: addRowScrollToken) { _, _ in
                scrollToAddRow(proxy: scrollProxy)
            }
            .onChange(of: undone.count) { oldCount, newCount in
                guard newCount > oldCount else { return }
                scrollToAddRow(proxy: scrollProxy)
            }
        }
    }

    private func scrollToAddRow(proxy: ScrollViewProxy) {
        let controller = editController
        final class ScrollBox: @unchecked Sendable {
            let proxy: ScrollViewProxy
            init(_ proxy: ScrollViewProxy) { self.proxy = proxy }
        }
        let box = ScrollBox(proxy)
        // Schedule on RunLoop.main (.common) so it runs immediately after SwiftUI finishes
        // laying out the newly appended row without blocking on Swift's MainActor queue.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                box.proxy.scrollTo("todayListBottom", anchor: .bottom)
                controller.scrollAddRowIntoView()
            }
        }
        let timer = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                box.proxy.scrollTo("todayListBottom", anchor: .bottom)
                controller.scrollAddRowIntoView()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func rowFrameReader(id: UUID) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: TodayRowFramesPreferenceKey.self,
                value: [id: proxy.frame(in: .named("todayListSpace"))]
            )
        }
    }

    private func dropIndicatorBar(visible: Bool) -> some View {
        Capsule()
            .fill(palette.todayGold)
            .frame(height: visible ? 2 : 0)
            .opacity(visible ? 0.9 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: visible)
    }

    private func shouldShowDropBefore(undoneIndex: Int, undone: [GoalTodoItem]) -> Bool {
        guard let draggingTodoID,
              let sourceIndex = undone.firstIndex(where: { $0.id == draggingTodoID }),
              let targetIndex = dragTargetIndex,
              targetIndex != sourceIndex else {
            return false
        }
        if targetIndex < sourceIndex {
            return targetIndex == undoneIndex
        } else {
            return targetIndex + 1 == undoneIndex
        }
    }

    private func shouldShowDropAtEnd(undone: [GoalTodoItem]) -> Bool {
        guard let draggingTodoID,
              let sourceIndex = undone.firstIndex(where: { $0.id == draggingTodoID }),
              let targetIndex = dragTargetIndex,
              targetIndex != sourceIndex else {
            return false
        }
        return targetIndex > sourceIndex && targetIndex == undone.count - 1
    }

    private func updateReorderDrag(todoID: UUID, translationY: CGFloat, undone: [GoalTodoItem]) {
        guard undone.count > 1,
              let sourceIndex = undone.firstIndex(where: { $0.id == todoID }) else {
            return
        }
        if draggingTodoID != todoID {
            editController.commitPendingEdits()
            draggingTodoID = todoID
            drawerState.isReorderingTodayTodo = true
        }
        dragTranslationY = translationY

        // Build ordered frames matching `undone`, falling back to synthetic row rects if needed.
        var orderedFrames: [CGRect] = []
        var cursorY: CGFloat = 0
        for (idx, item) in undone.enumerated() {
            if let frame = rowFrames[item.id] {
                orderedFrames.append(frame)
                cursorY = frame.maxY + 11
            } else {
                let h: CGFloat = idx == 0 ? 60 : 28
                orderedFrames.append(CGRect(x: 0, y: cursorY, width: size.width, height: h))
                cursorY += h + (idx == 0 ? 22 : 11)
            }
        }
        dragTargetIndex = TodayDragReorderCalculator.targetIndex(
            sourceIndex: sourceIndex,
            translationY: translationY,
            rowFrames: orderedFrames
        )
    }

    private func triggerHeroCompletion(hero: GoalTodoItem, metrics: TodayLayoutMetrics, heroAvailWidth: CGFloat) {
        let fallbackTextWidth = ceil(
            (hero.text as NSString).boundingRect(
                with: NSSize(width: heroAvailWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: heroFont]
            ).width
        )
        let textWidth = min(max((heroMeasuredWidth > 1 ? heroMeasuredWidth : fallbackTextWidth) + 2, 36), heroAvailWidth)
        let contentWidth = min(metrics.heroRingSize + metrics.heroGap + textWidth, metrics.heroRingSize + metrics.heroGap + heroAvailWidth)
        let origin = heroRootFrame != .zero
            ? heroRootFrame.origin
            : CGPoint(x: metrics.horizontalPadding, y: metrics.topPadding)
        let height = heroRootFrame.height > 10 ? heroRootFrame.height : (metrics.heroLineHeight + 19)

        let snapshot = TodayHeroTearSnapshot(
            originInRoot: origin,
            contentWidth: contentWidth,
            contentHeight: height,
            underlineWidth: textWidth,
            ringSize: metrics.heroRingSize,
            ringTopOffset: metrics.heroRingTopOffset,
            gap: metrics.heroGap,
            font: heroFont,
            lineHeight: metrics.heroLineHeight
        )
        animationCoordinator.completeHero(
            item: hero,
            in: goalStore,
            reduceMotion: effectiveReduceMotion,
            snapshot: snapshot
        )
    }

    private func completeHeroAndRestoreFocus(
        hero: GoalTodoItem,
        metrics: TodayLayoutMetrics,
        heroAvailWidth: CGFloat
    ) {
        let wasEditingOther = editController.isEditingTodo(otherThan: hero.id)
        editController.commitEditIfEditing(todoID: hero.id)
        triggerHeroCompletion(hero: hero, metrics: metrics, heroAvailWidth: heroAvailWidth)
        if !wasEditingOther {
            refocusAddRowAfterCompletion()
        }
    }

    private func completeSecondaryAndRestoreFocus(
        item: GoalTodoItem,
        secondaryIndex: Int
    ) {
        let wasEditingOther = editController.isEditingTodo(otherThan: item.id)
        editController.commitEditIfEditing(todoID: item.id)
        animationCoordinator.completeSecondary(
            item: item,
            secondaryIndex: secondaryIndex,
            in: goalStore,
            reduceMotion: effectiveReduceMotion
        )
        if animationCoordinator.deferredPromotionTodoID == item.id {
            animationCoordinator.resumeDeferredPromotionIfNeeded(endedTodoID: item.id)
        }
        if !wasEditingOther {
            refocusAddRowAfterCompletion()
        }
    }

    private func refocusAddRowAfterCompletion() {
        // Rule D: if addRow is ALREADY first responder with text or active IME composition,
        // do NOT touch its selection, caret, or marked text at all!
        if editController.isAddRowFirstResponderWithContentOrComposition {
            return
        }
        let stealth = addRowDraft.isEmpty
        editController.focusAddRow(stealthCaret: stealth, preserveSelection: true)
        let controller = editController
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                guard !controller.isAddRowFirstResponderWithContentOrComposition,
                      !controller.isEditingTodo(otherThan: nil) else { return }
                let stillEmpty = controller.addRowCoordinator?.textView?.string.isEmpty ?? stealth
                controller.focusAddRow(stealthCaret: stillEmpty, preserveSelection: true)
            }
        }
    }

    private func finishReorderDrag(undone: [GoalTodoItem]) {
        defer {
            draggingTodoID = nil
            drawerState.isReorderingTodayTodo = false
            dragTranslationY = 0
            dragTargetIndex = nil
        }
        guard let draggingTodoID, let targetIndex = dragTargetIndex else { return }
        if reduceMotion {
            _ = goalStore.moveUndoneTodo(id: draggingTodoID, toUndoneIndex: targetIndex)
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                _ = goalStore.moveUndoneTodo(id: draggingTodoID, toUndoneIndex: targetIndex)
            }
        }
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
                                drawerState.isShowingCompletedTodayList = false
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
                        .padding(.top, 2.5)
                        .accessibilityLabel(strings.todayRestoreAction(item.text))

                        Text(item.text)
                            .font(Font(secondaryFont))
                            .foregroundStyle(palette.todayFaintText)
                            .strikethrough(true, color: palette.todayFaintText)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: metrics.restLineHeight, alignment: .leading)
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
        TodayCompletedFooterButton(
            title: showingCompletedList ? strings.todayBackToTodos : strings.todayDoneCount(doneCount)
        ) {
            editController.commitPendingEdits()
            drawerState.isShowingCompletedTodayList.toggle()
            if !drawerState.isShowingCompletedTodayList {
                DispatchQueue.main.async {
                    editController.focusAddRow(stealthCaret: true)
                }
            }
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

private struct TodayCompletedFooterButton: View {
    let title: String
    let action: () -> Void

    @Environment(\.notchPalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(isHovered ? palette.todayHeroText : palette.todayFaintText)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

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

private struct TodayDragHandleView: View {
    let visible: Bool
    let color: Color
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 20, height: 22)
            .contentShape(Rectangle())
            .opacity(visible ? 0.55 : 0)
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named("todayListSpace"))
                    .onChanged { value in
                        onDragChanged(value.translation.height)
                    }
                    .onEnded { _ in
                        onDragEnded()
                    }
            )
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
    let canReorder: Bool
    let isDragging: Bool
    let promotion: HeroPromotionVisual?
    let animationConfig: TodayTearAnimationConfig
    let strings: AppStrings
    let editController: TodayPageEditController
    let onTextChange: (String) -> Void
    let onCommitText: (String) -> Void
    let onEnter: () -> Void
    let onComplete: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    @Binding var measuredTextWidth: CGFloat

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 48
    @State private var isRingHovered = false
    @State private var isRowHovered = false

    private var effectiveUnderlineWidth: CGFloat {
        if measuredTextWidth > 1 {
            return min(max(measuredTextWidth + 2, 36), availableWidth)
        }
        let fallback = ceil(
            (item.text as NSString).boundingRect(
                with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            ).width
        )
        return min(max(fallback + 2, 36), availableWidth)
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

            // Keep a single stable TimelineView branch (paused when promotion == nil)
            // with VStack(spacing: 2) INSIDE so TodayEditableTextView is never dismantled
            // mid-IME when promotion finishes AND underline spacing stays exact (2pt).
            TimelineView(.animation(paused: promotion == nil)) { context in
                let promo = promotion.map {
                    animationConfig.sampleHeroPromotion(
                        elapsed: max(0, context.date.timeIntervalSince($0.startTime))
                    )
                }
                VStack(alignment: .leading, spacing: 2) {
                    heroTextAndUnderline(
                        textOffsetY: promo?.textOffsetY ?? 0,
                        textScale: promo?.textScale ?? 1,
                        textOpacity: promo?.textOpacity ?? 1,
                        underlineTrimEnd: promo?.underlineTrimEnd ?? 1
                    )
                }
            }
            .frame(width: availableWidth, alignment: .leading)
        }
        .overlay(alignment: .topTrailing) {
            if canReorder {
                TodayDragHandleView(
                    visible: isRowHovered || isDragging,
                    color: palette.todayFaintText,
                    onDragChanged: onDragChanged,
                    onDragEnded: onDragEnded
                )
                .padding(.top, ringTopOffset + 2)
            }
        }
        .onHover { hovering in
            isRowHovered = hovering
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func heroTextAndUnderline(
        textOffsetY: CGFloat,
        textScale: CGFloat,
        textOpacity: Double,
        underlineTrimEnd: CGFloat
    ) -> some View {
        TodayEditableTextView(
            todoID: item.id,
            role: .hero,
            text: item.text,
            font: font,
            lineHeight: lineHeight,
            textColor: NSColor(palette.todayHeroText),
            caretColor: NSColor(palette.todayGold),
            availableWidth: availableWidth,
            canReorder: canReorder,
            accessibilityLabel: strings.todayTodoAccessibility,
            editController: editController,
            measuredHeight: $measuredHeight,
            measuredWidth: $measuredTextWidth,
            onLiveTextChange: onTextChange,
            onCommit: onCommitText,
            onSubmitEnter: { _ in onEnter() },
            onRowDragChanged: onDragChanged,
            onRowDragEnded: onDragEnded
        )
        .frame(
            width: availableWidth + TodayEditableTextView.horizontalPaddingTotal,
            alignment: .topLeading
        )
        .padding(.leading, -TodayEditableTextView.leadingCompensation)
        .scaleEffect(textScale, anchor: UnitPoint(x: 0.0, y: 0.6))
        .offset(y: textOffsetY)
        .opacity(textOpacity)

        GoalUnderlineShape()
            .trim(from: 0, to: underlineTrimEnd)
            .stroke(
                palette.todayGold,
                style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
            )
            .frame(width: effectiveUnderlineWidth, height: 11)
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
    let canReorder: Bool
    let isDragging: Bool
    let strings: AppStrings
    let editController: TodayPageEditController
    let onTextChange: (String) -> Void
    let onCommitText: (String) -> Void
    let onEnter: () -> Void
    let onComplete: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void

    @Environment(\.notchPalette) private var palette
    @State private var measuredHeight: CGFloat = 28
    @State private var measuredWidth: CGFloat = 0
    @State private var isRingHovered = false
    @State private var isRowHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            Button(action: onComplete) {
                Circle()
                    .strokeBorder(isRingHovered ? palette.todayGold : palette.todayRingMuted, lineWidth: 1.6)
                    .frame(width: ringSize, height: ringSize)
                    .contentShape(Rectangle().inset(by: -9))
            }
            .buttonStyle(.plain)
            .padding(.top, 2.5)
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
                canReorder: canReorder,
                accessibilityLabel: strings.todayTodoAccessibility,
                editController: editController,
                measuredHeight: $measuredHeight,
                measuredWidth: $measuredWidth,
                onLiveTextChange: onTextChange,
                onCommit: onCommitText,
                onSubmitEnter: { _ in onEnter() },
                onRowDragChanged: onDragChanged,
                onRowDragEnded: onDragEnded
            )
            .frame(
                width: availableWidth + TodayEditableTextView.horizontalPaddingTotal,
                alignment: .topLeading
            )
            .padding(.leading, -TodayEditableTextView.leadingCompensation)
        }
        .overlay(alignment: .topTrailing) {
            if canReorder {
                TodayDragHandleView(
                    visible: isRowHovered || isDragging,
                    color: palette.todayFaintText,
                    onDragChanged: onDragChanged,
                    onDragEnded: onDragEnded
                )
                .padding(.top, 3)
            }
        }
        .onHover { hovering in
            isRowHovered = hovering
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
                .padding(.top, 2.5)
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
                    onSubmitEnter: { submitted in
                        let trimmed = GoalStore.normalizedTodoText(submitted)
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
    enum FocusTarget: Equatable {
        case addRow
        case todo(UUID)
    }

    private final class WeakCoordinatorBox {
        weak var value: TodayEditableTextView.Coordinator?
        init(_ value: TodayEditableTextView.Coordinator) { self.value = value }
    }

    weak var addRowCoordinator: TodayEditableTextView.Coordinator?
    weak var activeRowCoordinator: TodayEditableTextView.Coordinator?
    var onTodoDidEndEditing: ((UUID) -> Void)?
    private var todoRowCoordinators: [UUID: WeakCoordinatorBox] = [:]
    private var pendingAddFocusStealth: Bool?
    private var lastCommittedFocusTarget: FocusTarget?
    private var lastCommittedSelection: NSRange = NSRange(location: 0, length: 0)
    private var lastCommittedStealth: Bool = false

    var isAddRowFirstResponderWithContentOrComposition: Bool {
        guard let tv = addRowCoordinator?.textView, let window = tv.window else { return false }
        return window.firstResponder === tv && (!tv.string.isEmpty || tv.hasMarkedText())
    }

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

    func registerTodoRow(_ coordinator: TodayEditableTextView.Coordinator, id: UUID) {
        todoRowCoordinators[id] = WeakCoordinatorBox(coordinator)
    }

    func unregisterTodoRow(_ coordinator: TodayEditableTextView.Coordinator, id: UUID) {
        if todoRowCoordinators[id]?.value === coordinator {
            todoRowCoordinators.removeValue(forKey: id)
        }
    }

    func focusAddRow(stealthCaret: Bool, preserveSelection: Bool = false) {
        guard let add = addRowCoordinator else {
            pendingAddFocusStealth = stealthCaret
            return
        }
        guard add.focus(stealthCaret: stealthCaret, preserveSelection: preserveSelection) else {
            pendingAddFocusStealth = stealthCaret
            return
        }
        pendingAddFocusStealth = nil
    }

    func clearAddRowDraftSynchronously() {
        addRowCoordinator?.clearDraftSynchronously()
    }

    func restoreFocusAfterAbortedSwitch() {
        guard let target = lastCommittedFocusTarget else { return }
        switch target {
        case .addRow:
            if let add = addRowCoordinator {
                add.lastKnownSelection = lastCommittedSelection
                _ = add.focus(stealthCaret: lastCommittedStealth, preserveSelection: true)
            }
        case let .todo(id):
            if let coord = todoRowCoordinators[id]?.value {
                coord.lastKnownSelection = lastCommittedSelection
                _ = coord.focus(stealthCaret: false, preserveSelection: true)
            } else {
                focusAddRow(stealthCaret: false, preserveSelection: true)
            }
        }
    }

    func scrollAddRowIntoView() {
        guard let tv = addRowCoordinator?.textView else { return }
        var ancestor: NSView? = tv.superview
        while let current = ancestor {
            if let scrollView = current as? NSScrollView, let docView = scrollView.documentView {
                scrollView.layoutSubtreeIfNeeded()
                let clipBounds = scrollView.contentView.bounds
                let docBounds = docView.bounds
                let maxY = max(0, docBounds.height - clipBounds.height)
                let targetY = docView.isFlipped ? maxY : 0
                scrollView.contentView.scroll(to: NSPoint(x: clipBounds.origin.x, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return
            }
            ancestor = current.superview
        }
    }

    func isEditingTodo(id: UUID) -> Bool {
        guard let active = activeRowCoordinator,
              active.parent.role != .addRow,
              active.parent.todoID == id,
              let tv = active.textView,
              tv.window?.firstResponder === tv else {
            return false
        }
        return true
    }

    func isEditingTodo(otherThan excludedID: UUID?) -> Bool {
        guard let active = activeRowCoordinator,
              active.parent.role != .addRow,
              let tv = active.textView,
              tv.window?.firstResponder === tv else {
            return false
        }
        if let excludedID {
            return active.parent.todoID != excludedID
        }
        return true
    }

    func commitEditIfEditing(todoID: UUID) {
        guard let active = activeRowCoordinator,
              active.parent.role != .addRow,
              active.parent.todoID == todoID else {
            return
        }
        active.commitPendingEdit(endEditing: true)
    }

    func commitPendingEdits(excludingTodoID: UUID? = nil) {
        if let active = activeRowCoordinator, let tv = active.textView, tv.window?.firstResponder === tv {
            if active.parent.role == .addRow {
                lastCommittedFocusTarget = .addRow
                lastCommittedStealth = tv.isCaretHidden
                lastCommittedSelection = tv.selectedRange()
            } else if let todoID = active.parent.todoID {
                lastCommittedFocusTarget = .todo(todoID)
                lastCommittedStealth = false
                lastCommittedSelection = tv.selectedRange()
            }
        } else if let addTV = addRowCoordinator?.textView, addTV.window?.firstResponder === addTV {
            lastCommittedFocusTarget = .addRow
            lastCommittedStealth = addTV.isCaretHidden
            lastCommittedSelection = addTV.selectedRange()
        }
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
    static let verticalInset: CGFloat = 0
    static let verticalPaddingTotal: CGFloat = verticalInset * 2

    let todoID: UUID?
    let role: TodayTextRole
    let text: String
    let font: NSFont
    let lineHeight: CGFloat
    let textColor: NSColor
    let caretColor: NSColor
    let availableWidth: CGFloat
    var canReorder: Bool = false
    let accessibilityLabel: String
    let editController: TodayPageEditController
    @Binding var measuredHeight: CGFloat
    @Binding var measuredWidth: CGFloat
    let onLiveTextChange: (String) -> Void
    let onCommit: (String) -> Void
    let onSubmitEnter: (String) -> Void
    var onComposingChanged: ((Bool) -> Void)? = nil
    var onRowDragChanged: ((CGFloat) -> Void)? = nil
    var onRowDragEnded: (() -> Void)? = nil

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
        tv.canReorderRow = canReorder && role != .addRow
        tv.activeCaretColor = caretColor
        tv.onRowDragChanged = { [weak coordinator = context.coordinator] dy in
            coordinator?.parent.onRowDragChanged?(dy)
        }
        tv.onRowDragEnded = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onRowDragEnded?()
        }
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
        context.coordinator.lastAppliedFont = font
        context.coordinator.lastAppliedLineHeight = lineHeight
        context.coordinator.lastAppliedColor = textColor
        context.coordinator.lastMeasuredWidth = availableWidth
        context.coordinator.hasMeasuredOnce = true
        updateMetrics(for: tv)

        if role == .addRow {
            editController.registerAddRow(context.coordinator)
        } else if let todoID {
            editController.registerTodoRow(context.coordinator, id: todoID)
        }
        return tv
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GoalRowNSTextView, context: Context) -> CGSize? {
        let targetContainerWidth = availableWidth + Self.lineFragmentPadding * 2
        if let container = nsView.textContainer, abs(container.containerSize.width - targetContainerWidth) > 0.5 {
            container.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
            nsView.invalidateMeasuredSize()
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
        nsView.canReorderRow = canReorder && role != .addRow
        nsView.activeCaretColor = caretColor
        nsView.onRowDragChanged = { [weak coordinator = context.coordinator] dy in
            coordinator?.parent.onRowDragChanged?(dy)
        }
        nsView.onRowDragEnded = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onRowDragEnded?()
        }
        nsView.setAccessibilityLabel(accessibilityLabel)

        if role == .addRow {
            editController.registerAddRow(context.coordinator)
        } else if let todoID {
            editController.registerTodoRow(context.coordinator, id: todoID)
        }

        let targetContainerWidth = availableWidth + Self.lineFragmentPadding * 2
        var widthChanged = abs(context.coordinator.lastMeasuredWidth - availableWidth) > 0.5
        if let container = nsView.textContainer, abs(container.containerSize.width - targetContainerWidth) > 0.5 {
            container.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
            nsView.invalidateMeasuredSize()
            widthChanged = true
        }

        let isFirstResponder = nsView.window?.firstResponder === nsView
        let isComposing = nsView.hasMarkedText()
        if !isFirstResponder {
            context.coordinator.savedText = text
        }

        var didMutateContentOrStyle = false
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
                didMutateContentOrStyle = true
            }
        }
        nsView.syncInsertionPointColor()
        if didMutateContentOrStyle || widthChanged || !context.coordinator.hasMeasuredOnce {
            context.coordinator.lastMeasuredWidth = availableWidth
            context.coordinator.hasMeasuredOnce = true
            updateMetrics(for: nsView)
        }
    }

    static func dismantleNSView(_ nsView: GoalRowNSTextView, coordinator: Coordinator) {
        if coordinator.parent.role == .addRow {
            coordinator.parent.editController.unregisterAddRow(coordinator)
        } else if let todoID = coordinator.parent.todoID {
            coordinator.parent.editController.unregisterTodoRow(coordinator, id: todoID)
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
        tv.invalidateMeasuredSize()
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
        var lastKnownSelection: NSRange = NSRange(location: 0, length: 0)
        var lastAppliedFont: NSFont?
        var lastAppliedLineHeight: CGFloat?
        var lastAppliedColor: NSColor?
        var lastMeasuredWidth: CGFloat = -1
        var hasMeasuredOnce = false

        init(parent: TodayEditableTextView) {
            self.parent = parent
            self.savedText = parent.text
        }

        func clearDraftSynchronously() {
            guard let tv = textView else { return }
            if tv.hasMarkedText() {
                tv.unmarkText()
            }
            parent.onComposingChanged?(false)
            isProgrammaticUpdate = true
            parent.applyStyling(to: tv, text: "")
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            lastKnownSelection = NSRange(location: 0, length: 0)
            savedText = ""
            isProgrammaticUpdate = false
            parent.onLiveTextChange("")
            parent.updateMetrics(for: tv)
        }

        @discardableResult
        func focus(stealthCaret: Bool, preserveSelection: Bool = false) -> Bool {
            guard let tv = textView, let window = tv.window, window.canBecomeKey else {
                return false
            }
            // If this textView is ALREADY first responder, NEVER touch selection or active IME!
            if window.firstResponder === tv {
                if tv.hasMarkedText() || !tv.string.isEmpty {
                    return true
                }
                tv.isCaretHidden = stealthCaret
                tv.syncInsertionPointColor()
                if !stealthCaret {
                    tv.updateInsertionPointStateAndRestartTimer(true)
                }
                return true
            }
            tv.isProgrammaticFocus = true
            tv.isCaretHidden = stealthCaret
            let ok = window.makeFirstResponder(tv)
            tv.isProgrammaticFocus = false
            if ok {
                let len = (tv.string as NSString).length
                let targetSel: NSRange
                if preserveSelection {
                    let loc = min(max(0, lastKnownSelection.location), len)
                    let selLen = min(max(0, lastKnownSelection.length), len - loc)
                    targetSel = NSRange(location: loc, length: selLen)
                } else {
                    targetSel = NSRange(location: len, length: 0)
                }
                tv.setSelectedRange(targetSel)
                lastKnownSelection = targetSel
                tv.syncInsertionPointColor()
                if !stealthCaret {
                    tv.updateInsertionPointStateAndRestartTimer(true)
                }
            }
            return ok
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isProgrammaticUpdate, let tv = notification.object as? GoalRowNSTextView else { return }
            lastKnownSelection = tv.selectedRange()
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
                if parent.role != .addRow, let todoID = parent.todoID {
                    parent.editController.onTodoDidEndEditing?(todoID)
                }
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
                if let todoID = parent.todoID {
                    parent.editController.onTodoDidEndEditing?(todoID)
                }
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
                    guard let tv = self.textView else {
                        parent.onSubmitEnter(parent.text)
                        return true
                    }
                    // Synchronously capture & clear NSTextView before invoking submit so
                    // an immediate collapse or next keystroke in the same turn never
                    // duplicates the item or concatenates onto the old text.
                    let submitted = committedString(from: tv)
                    isProgrammaticUpdate = true
                    parent.applyStyling(to: tv, text: "")
                    tv.setSelectedRange(NSRange(location: 0, length: 0))
                    savedText = ""
                    isProgrammaticUpdate = false
                    parent.onLiveTextChange("")
                    parent.updateMetrics(for: tv)
                    parent.onSubmitEnter(submitted)
                    return true
                } else {
                    commitPendingEdit(endEditing: true)
                    parent.onSubmitEnter("")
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
            if endEditing, parent.role != .addRow, let todoID = parent.todoID {
                parent.editController.onTodoDidEndEditing?(todoID)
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
    var canReorderRow = false
    var onDidBecomeFirstResponder: ((_ isProgrammatic: Bool) -> Void)?
    var onDidMoveToWindow: (() -> Void)?
    var onMarkedTextStateChanged: ((_ hasMarkedText: Bool) -> Void)?
    var onRowDragChanged: ((CGFloat) -> Void)?
    var onRowDragEnded: (() -> Void)?
    var isProgrammaticFocus = false
    var activeCaretColor: NSColor = NSColor(hex: 0xD9A24F)
    var measuredTextWidth: CGFloat = 0

    // Non-blocking drag-vs-click state when pressing on an unfocused todo row.
    private var pendingPressStartInWindow: NSPoint?
    private var pendingPressLocalPoint: NSPoint?
    private var isDraggingRow = false
    private static let rowDragThreshold: CGFloat = 6.0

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

    private var cachedUsedSize: CGSize?
    private var cachedMeasureWidth: CGFloat = -1
    private(set) var measureUsedSizeCount = 0

    func invalidateMeasuredSize() {
        cachedUsedSize = nil
    }

    func measureUsedSize() -> CGSize {
        guard let layoutManager, let textContainer else { return .zero }
        let width = textContainer.containerSize.width
        if let cached = cachedUsedSize, abs(cachedMeasureWidth - width) <= 0.5 {
            return cached
        }
        measureUsedSizeCount += 1
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).size
        cachedUsedSize = used
        cachedMeasureWidth = width
        return used
    }

    override func didChangeText() {
        invalidateMeasuredSize()
        super.didChangeText()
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
        let isAlreadyFocused = window?.firstResponder === self
        if canReorderRow && role != .addRow && !isAlreadyFocused && event.clickCount == 1 {
            pendingPressStartInWindow = event.locationInWindow
            pendingPressLocalPoint = convert(event.locationInWindow, from: nil)
            isDraggingRow = false
            return
        }
        if isCaretHidden {
            isCaretHidden = false
            updateInsertionPointStateAndRestartTimer(true)
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let start = pendingPressStartInWindow {
            let dx = event.locationInWindow.x - start.x
            // AppKit window Y increases upward; SwiftUI translationY increases downward.
            let dy = start.y - event.locationInWindow.y
            if !isDraggingRow && hypot(dx, dy) >= Self.rowDragThreshold {
                isDraggingRow = true
            }
            if isDraggingRow {
                onRowDragChanged?(dy)
            }
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let localPoint = pendingPressLocalPoint {
            let wasDragging = isDraggingRow
            pendingPressStartInWindow = nil
            pendingPressLocalPoint = nil
            isDraggingRow = false
            if wasDragging {
                onRowDragEnded?()
                return
            }
            // Plain click on unfocused row: focus inline editing at the clicked character index.
            isCaretHidden = false
            if let window, window.makeFirstResponder(self) {
                let charIndex = characterIndexForInsertion(at: localPoint)
                let clamped = min(max(charIndex, 0), (string as NSString).length)
                setSelectedRange(NSRange(location: clamped, length: 0))
                updateInsertionPointStateAndRestartTimer(true)
            }
            return
        }
        super.mouseUp(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if isCaretHidden {
            isCaretHidden = false
        }
        super.insertText(string, replacementRange: replacementRange)
        invalidateMeasuredSize()
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if isCaretHidden {
            isCaretHidden = false
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        invalidateMeasuredSize()
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        invalidateMeasuredSize()
        onMarkedTextStateChanged?(false)
    }
}

/// Non-blocking save failure pill reusing the app's existing toast pill styling (`PrintToastPillView`).
private struct TodaySaveErrorToastView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x201E1B).opacity(0.94))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.24), radius: 10, x: 0, y: 4)
            .accessibilityLabel(message)
    }
}
