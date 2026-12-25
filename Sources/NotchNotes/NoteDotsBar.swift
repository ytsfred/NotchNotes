import AppKit
import SwiftUI

// MARK: - Style (all sizes in pt; tweak here)

enum NoteDotsStyle {
    /// Height of the top bar row that holds the dots and the "+".
    static let barHeight: CGFloat = 28
    /// Space above the bar in floating and edge-docked panels.
    static let floatingTopInset: CGFloat = 0

    static let dotSize: CGFloat = 4
    static let dotHoverSize: CGFloat = 5
    static let capsuleSize = CGSize(width: 14, height: 4)
    static let capsuleHoverSize = CGSize(width: 16, height: 5)
    /// Each dot owns a cell; the cell minus the dot is the visible gap.
    static let dotCellWidth: CGFloat = 10
    static let capsuleCellWidth: CGFloat = 20
    static let trackHorizontalPadding: CGFloat = 5
    static let trackHeight: CGFloat = 20
    /// Clickable height of each dot.
    static let hitHeight: CGFloat = 24
    static let edgeDotScale: CGFloat = 0.6
    static let maxVisibleDots = 7

    static let plusSize: CGFloat = 24
    static let plusTrailingInset: CGFloat = 8
    static let tooltipGap: CGFloat = 1

    // Colors: dotFill, dotHoverFill, capsuleFill, dotTrackFill and tooltip*
    // in NotchVisualPalette (NotchTheme.swift).

    static let switchAnimation = Animation.timingCurve(0.3, 0.8, 0.3, 1, duration: 0.28)
    static let hoverAnimation = Animation.easeOut(duration: 0.18)
}

// MARK: - Click or drag

/// Decides whether a press on the top bar is a click or a window drag.
@MainActor
struct TopBarPressTracker {
    enum Outcome: Equatable { case click, drag }

    let start: CGPoint
    let threshold: CGFloat
    private(set) var isDragging = false

    init(start: CGPoint, threshold: CGFloat = NotchGeometry.dragDetachThreshold) {
        self.start = start
        self.threshold = threshold
    }

    /// Returns true on the movement that turns the press into a drag.
    mutating func move(to point: CGPoint) -> Bool {
        guard !isDragging else { return false }
        if hypot(point.x - start.x, point.y - start.y) >= threshold {
            isDragging = true
            return true
        }
        return false
    }

    var outcome: Outcome { isDragging ? .drag : .click }
}

// MARK: - Layout

struct NoteDotsLayout {
    struct Dot: Equatable {
        let index: Int
        /// Horizontal slot in bar coordinates. Zero width when hidden.
        let cell: CGRect
        let isCurrent: Bool
        let isVisible: Bool
        let isEdgeShrunk: Bool

        func visibleSize(hovered: Bool) -> CGSize {
            if isCurrent { return hovered ? NoteDotsStyle.capsuleHoverSize : NoteDotsStyle.capsuleSize }
            let side = hovered ? NoteDotsStyle.dotHoverSize : NoteDotsStyle.dotSize
            return CGSize(width: side, height: side)
        }
    }

    let dots: [Dot]
    let trackFrame: CGRect
    let centerY: CGFloat

    static func visibleWindow(
        count: Int,
        current: Int,
        maxVisible: Int = NoteDotsStyle.maxVisibleDots
    ) -> (range: Range<Int>, shrinksLeading: Bool, shrinksTrailing: Bool) {
        guard count > 0 else { return (0..<0, false, false) }
        let current = min(max(current, 0), count - 1)
        let lower = max(0, min(current - maxVisible / 2, count - maxVisible))
        let upper = min(count, lower + maxVisible)
        return (lower..<upper, lower > 0, upper < count)
    }

    init(count: Int, current: Int, barWidth: CGFloat, centerY: CGFloat) {
        let window = Self.visibleWindow(count: count, current: current)
        let current = min(max(current, 0), max(count - 1, 0))
        let style = NoteDotsStyle.self
        let widths = (0..<count).map { index -> CGFloat in
            guard window.range.contains(index) else { return 0 }
            return index == current ? style.capsuleCellWidth : style.dotCellWidth
        }
        let trackWidth = widths.reduce(0, +) + 2 * style.trackHorizontalPadding
        let trackX = ((barWidth - trackWidth) / 2).rounded()
        var x = trackX + style.trackHorizontalPadding
        var dots: [Dot] = []
        for index in 0..<count {
            let visible = window.range.contains(index)
            let shrunk = (index == window.range.lowerBound && window.shrinksLeading)
                || (index == window.range.upperBound - 1 && window.shrinksTrailing)
            dots.append(Dot(
                index: index,
                cell: CGRect(x: x, y: centerY - style.hitHeight / 2, width: widths[index], height: style.hitHeight),
                isCurrent: index == current,
                isVisible: visible,
                isEdgeShrunk: shrunk
            ))
            x += widths[index]
        }
        self.dots = dots
        self.centerY = centerY
        self.trackFrame = CGRect(
            x: trackX,
            y: centerY - style.trackHeight / 2,
            width: trackWidth,
            height: style.trackHeight
        )
    }

    /// The note under `point`, or nil for blank bar space.
    func hitIndex(at point: CGPoint) -> Int? {
        guard abs(point.y - centerY) <= NoteDotsStyle.hitHeight / 2 else { return nil }
        let visible = dots.filter(\.isVisible)
        guard let first = visible.first, let last = visible.last else { return nil }
        // The track padding belongs to the outer dots.
        guard point.x >= trackFrame.minX, point.x <= trackFrame.maxX else { return nil }
        if point.x < first.cell.minX { return first.index }
        if point.x >= last.cell.maxX { return last.index }
        return visible.first { point.x >= $0.cell.minX && point.x < $0.cell.maxX }?.index
    }
}

// MARK: - Hover state

/// Kept outside DrawerState so hovering does not re-render the editor.
@MainActor
final class NoteDotsHoverState: ObservableObject {
    @Published var isBarHovered = false
    @Published var hoveredIndex: Int?
    @Published var isPanelHovered = false
}

// MARK: - Bar view

struct NoteDotsTopBar: View {
    struct Actions {
        var select: (Int) -> Void
        var toggleList: () -> Void
        var closeList: () -> Void
        var addNote: () -> Void
        var menu: (Int) -> NSMenu?
        var dragBegin: ((NSEvent) -> Bool)?
        var dragChange: ((NSEvent) -> Void)?
        var dragEnd: ((NSEvent) -> Void)?
        var doubleClickBlank: (() -> Void)?
    }

    let titles: [String]
    let ids: [UUID]
    let currentIndex: Int
    var hasGoalFirstDot: Bool = false
    let width: CGFloat
    /// Blank draggable space above the dots row (the notch strip when docked).
    let topInset: CGFloat
    let isListOpen: Bool
    let isWindowDragging: Bool
    let isSnapTargeted: Bool
    let strings: AppStrings
    let helpText: String
    let actions: Actions
    @ObservedObject var hover: NoteDotsHoverState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.notchPalette) private var palette
    @State private var isPressed = false

    private var centerY: CGFloat { topInset + NoteDotsStyle.barHeight / 2 }

    var body: some View {
        let layout = NoteDotsLayout(count: ids.count, current: currentIndex, barWidth: width, centerY: centerY)
        let barHovered = hover.isBarHovered
        let hoveredIndex = isListOpen ? nil : hover.hoveredIndex

        ZStack(alignment: .topLeading) {
            NoteTopBarRegion(
                onDragBegin: { event in
                    actions.dragBegin?(event) ?? false
                },
                onDragChange: { event in actions.dragChange?(event) },
                onDragEnd: { event in actions.dragEnd?(event) },
                onClick: { point in
                    if let index = layout.hitIndex(at: point) {
                        index == currentIndex ? actions.toggleList() : actions.select(index)
                    } else {
                        actions.closeList()
                    }
                },
                onDoubleClick: { point in
                    guard layout.hitIndex(at: point) == nil, let reset = actions.doubleClickBlank else { return false }
                    reset()
                    return true
                },
                onHover: { point in
                    let inside = point != nil
                    let index = point.flatMap { layout.hitIndex(at: $0) }
                    if hover.isBarHovered != inside { hover.isBarHovered = inside }
                    if hover.hoveredIndex != index { hover.hoveredIndex = index }
                },
                onPressChange: { pressed in isPressed = pressed },
                menu: { point in layout.hitIndex(at: point).flatMap(actions.menu) },
                // Dots show the note name instead of the drag hint.
                toolTip: { point in layout.hitIndex(at: point) == nil ? helpText : nil }
            )
            .frame(width: width, height: topInset + NoteDotsStyle.barHeight)

            Capsule(style: .continuous)
                .fill(palette.dotTrackFill)
                .frame(width: layout.trackFrame.width, height: layout.trackFrame.height)
                .position(x: layout.trackFrame.midX, y: layout.trackFrame.midY)
                .opacity(barHovered || isPressed ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            ForEach(Array(ids.enumerated()), id: \.element) { index, _ in
                if layout.dots.indices.contains(index) {
                    dotView(layout.dots[index], barHovered: barHovered, hoveredIndex: hoveredIndex)
                }
            }

            Button(action: actions.addNote) {
                Image(systemName: "plus")
                    .frame(width: NoteDotsStyle.plusSize, height: NoteDotsStyle.plusSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TabIconButtonStyle())
            .help(strings.newNoteHelp)
            .accessibilityLabel(strings.newNote)
            .opacity(hover.isPanelHovered || voiceOverEnabled ? 1 : 0)
            .animation(reduceMotion ? nil : NoteDotsStyle.hoverAnimation, value: hover.isPanelHovered)
            .position(
                x: width - NoteDotsStyle.plusTrailingInset - NoteDotsStyle.plusSize / 2,
                y: centerY
            )
        }
        .frame(width: width, height: topInset + NoteDotsStyle.barHeight, alignment: .topLeading)
        .overlay(alignment: .top) {
            if let hoveredIndex, titles.indices.contains(hoveredIndex), !isPressed, !isWindowDragging {
                tooltip(titles[hoveredIndex])
                    .offset(y: topInset + NoteDotsStyle.barHeight + NoteDotsStyle.tooltipGap)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : NoteDotsStyle.switchAnimation, value: currentIndex)
        .animation(reduceMotion ? nil : NoteDotsStyle.hoverAnimation, value: barHovered)
        .animation(reduceMotion ? nil : NoteDotsStyle.hoverAnimation, value: hoveredIndex)
        .accessibilityElement(children: .contain)
    }

    static func resolvedDotFill(
        isCurrent: Bool,
        isGoalDot: Bool,
        isHovered: Bool,
        isActiveInteraction: Bool,
        palette: NotchVisualPalette
    ) -> Color {
        if isCurrent {
            if isActiveInteraction {
                return palette.accent
            }
            return isGoalDot ? palette.todayGold : palette.capsuleFill
        } else if isGoalDot {
            return isHovered ? palette.goalDotHoverFill : palette.goalDotFill
        } else {
            return isHovered ? palette.dotHoverFill : palette.dotFill
        }
    }

    private func dotView(_ dot: NoteDotsLayout.Dot, barHovered: Bool, hoveredIndex: Int?) -> some View {
        let size = dot.visibleSize(hovered: barHovered)
        let isGoalDot = hasGoalFirstDot && dot.index == 0
        let fill = Self.resolvedDotFill(
            isCurrent: dot.isCurrent,
            isGoalDot: isGoalDot,
            isHovered: hoveredIndex == dot.index,
            isActiveInteraction: isPressed || isWindowDragging || isSnapTargeted,
            palette: palette
        )
        let title = titles.indices.contains(dot.index) ? titles[dot.index] : ""
        let a11yLabel = isGoalDot
            ? strings.todayDotAccessibility(title, count: ids.count)
            : strings.noteDotAccessibility(title, position: dot.index + 1, count: ids.count)
        let a11yHint = dot.isCurrent
            ? strings.showNoteListHint
            : (isGoalDot ? strings.switchToTodayHint : strings.switchToThisNoteHint)
        return Capsule(style: .continuous)
            .fill(fill)
            .frame(width: size.width, height: size.height)
            .scaleEffect(dot.isEdgeShrunk ? NoteDotsStyle.edgeDotScale : 1)
            .frame(width: max(dot.cell.width, 0.01), height: dot.cell.height)
            .opacity(dot.isVisible ? 1 : 0)
            .position(x: dot.cell.midX, y: dot.cell.midY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityHidden(!dot.isVisible)
            .accessibilityLabel(a11yLabel)
            .accessibilityHint(a11yHint)
            .accessibilityAddTraits(dot.isCurrent ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction {
                dot.isCurrent ? actions.toggleList() : actions.select(dot.index)
            }
    }

    private func tooltip(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(palette.tooltipText)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .frame(maxWidth: max(width - 48, 80))
            .fixedSize(horizontal: true, vertical: false)
            .background(palette.tooltipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(palette.tooltipStroke))
    }
}

// MARK: - Mouse region

/// One AppKit region for the whole top bar: hover, click, drag and right-click.
private struct NoteTopBarRegion: NSViewRepresentable {
    var onDragBegin: (NSEvent) -> Bool
    var onDragChange: (NSEvent) -> Void
    var onDragEnd: (NSEvent) -> Void
    var onClick: (CGPoint) -> Void
    var onDoubleClick: (CGPoint) -> Bool
    var onHover: (CGPoint?) -> Void
    var onPressChange: (Bool) -> Void
    var menu: (CGPoint) -> NSMenu?
    var toolTip: (CGPoint) -> String?

    func makeNSView(context: Context) -> RegionView {
        let view = RegionView()
        view.region = self
        return view
    }

    func updateNSView(_ nsView: RegionView, context: Context) {
        nsView.region = self
    }

    final class RegionView: NSView, NSViewToolTipOwner {
        var region: NoteTopBarRegion?
        private var press: TopBarPressTracker?
        private var pressPoint: CGPoint = .zero
        private var downEvent: NSEvent?
        private var trackingArea: NSTrackingArea?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func isAccessibilityElement() -> Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            removeAllToolTips()
            addToolTip(bounds, owner: self, userData: nil)
        }

        func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                  userData data: UnsafeMutableRawPointer?) -> String {
            region?.toolTip(point) ?? ""
        }

        private func localPoint(_ event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }

        private func screenPoint(_ event: NSEvent) -> CGPoint {
            event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        }

        override func mouseEntered(with event: NSEvent) { region?.onHover(localPoint(event)) }
        override func mouseMoved(with event: NSEvent) { region?.onHover(localPoint(event)) }
        override func mouseExited(with event: NSEvent) { region?.onHover(nil) }

        override func mouseDown(with event: NSEvent) {
            let point = localPoint(event)
            if event.clickCount >= 2, region?.onDoubleClick(point) == true { return }
            press = TopBarPressTracker(start: screenPoint(event))
            pressPoint = point
            downEvent = event
            region?.onPressChange(true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard var tracker = press else { return }
            if tracker.move(to: screenPoint(event)), let downEvent {
                if region?.onDragBegin(downEvent) == true {
                    // Async WindowServer performDrag(with:) started; controller tracks release.
                    press = nil
                    self.downEvent = nil
                    region?.onPressChange(false)
                    return
                }
            }
            press = tracker
            if tracker.isDragging { region?.onDragChange(event) }
        }

        override func mouseUp(with event: NSEvent) {
            guard let tracker = press else { return }
            press = nil
            downEvent = nil
            region?.onPressChange(false)
            switch tracker.outcome {
            case .drag: region?.onDragEnd(event)
            case .click: region?.onClick(pressPoint)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            region?.menu(localPoint(event))
        }
    }
}

// MARK: - Context menu

/// NSMenuItem that runs a closure, for the AppKit right-click menu on the dots.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, image: String? = nil, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
        if let image { self.image = NSImage(systemSymbolName: image, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}
