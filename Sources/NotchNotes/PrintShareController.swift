import AppKit
import Combine
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Slot Layout Geometry

struct PrintSlotGeometry: Equatable, Sendable {
    let hasPhysicalNotch: Bool
    let idleWidth: CGFloat
    let idleHeight: CGFloat
    let idleCornerRadius: CGFloat
    let expandedWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedCornerRadius: CGFloat
    let laneTopY: CGFloat

    static func resolve(for display: DisplayMetrics) -> PrintSlotGeometry {
        let hasNotch = display.measuredNotchSize.width > 0 && display.measuredNotchSize.height > 0
        if hasNotch {
            let idleW = max(display.measuredNotchSize.width, 168)
            let idleH = display.measuredNotchSize.height
            let expandedH = max(idleH + 8, 40)
            return PrintSlotGeometry(
                hasPhysicalNotch: true,
                idleWidth: idleW,
                idleHeight: idleH,
                idleCornerRadius: 11,
                expandedWidth: max(308, idleW + 84),
                expandedHeight: expandedH,
                expandedCornerRadius: 17,
                laneTopY: expandedH - 4
            )
        } else {
            let expandedH: CGFloat = 20
            return PrintSlotGeometry(
                hasPhysicalNotch: false,
                idleWidth: 168,
                idleHeight: 0,
                idleCornerRadius: 8,
                expandedWidth: 308,
                expandedHeight: expandedH,
                expandedCornerRadius: 11,
                laneTopY: expandedH - 3
            )
        }
    }
}

// MARK: - Print Preview Panel & Stage

@MainActor
private final class PrintPreviewPanel: NSPanel {
    var targetFrame: NSRect?
    var onEscape: (() -> Void)?
    var onSpace: (() -> Bool)?
    var onPrimaryClickInWindow: ((NSPoint) -> Bool)?
    var allowsKeyFocus = true

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        targetFrame ?? super.constrainFrameRect(frameRect, to: screen)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53 {
                onEscape?()
                return
            }
            if event.keyCode == 49,
               !event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               onSpace?() == true {
                return
            }
        } else if event.type == .leftMouseDown {
            if onPrimaryClickInWindow?(event.locationInWindow) == true {
                return
            }
        }
        super.sendEvent(event)
    }
}

/// Flipped container for the print preview overlay.
/// Only intercepts mouse hits on the active paper card, action bar, or slot so
/// surrounding transparent desktop areas stay click-through.
@MainActor
private final class PrintPreviewStageView: NSView {
    override var isFlipped: Bool { true }

    let slotView = PrintSlotOverlayView()
    let laneClipView = FlippedContainerView()
    let sheetPositionView = FlippedContainerView()
    let sheetTransformView = FlippedContainerView()
    let actionBarContainer = FlippedContainerView()
    let toastContainer = FlippedContainerView()

    var hitTestTargetViews: [NSView] = []
    var onLayout: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        laneClipView.clipsToBounds = true
        laneClipView.wantsLayer = true
        laneClipView.layer?.backgroundColor = NSColor.clear.cgColor
        laneClipView.layer?.masksToBounds = true

        sheetPositionView.wantsLayer = true
        sheetPositionView.layer?.backgroundColor = NSColor.clear.cgColor
        sheetPositionView.layer?.masksToBounds = false

        sheetTransformView.wantsLayer = true
        sheetTransformView.layer?.backgroundColor = NSColor.clear.cgColor
        sheetTransformView.layer?.masksToBounds = false

        actionBarContainer.wantsLayer = true
        actionBarContainer.layer?.backgroundColor = NSColor.clear.cgColor
        actionBarContainer.layer?.masksToBounds = false

        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.clear.cgColor
        toastContainer.layer?.masksToBounds = false

        sheetPositionView.addSubview(sheetTransformView)
        laneClipView.addSubview(sheetPositionView)
        addSubview(laneClipView)
        addSubview(slotView)
        addSubview(actionBarContainer)
        addSubview(toastContainer)
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for view in hitTestTargetViews where !view.isHidden && view.alphaValue > 0.01 {
            let rectInSelf = view.convert(view.bounds, to: self)
            if rectInSelf.contains(local) {
                return super.hitTest(point)
            }
        }
        return nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Top black printer mouth / notch expander view.
@MainActor
private final class PrintSlotOverlayView: NSView {
    override var isFlipped: Bool { true }
    private let pillLayer = CALayer()
    private let slitLayer = CALayer()

    var currentPillFrame: CGRect { pillLayer.frame }
    var currentPillOpacity: Float { pillLayer.opacity }
    var currentPillShadowOffset: CGSize { pillLayer.shadowOffset }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        pillLayer.backgroundColor = NSColor.black.cgColor
        pillLayer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        pillLayer.shadowColor = NSColor.black.cgColor
        pillLayer.shadowOffset = CGSize(width: 0, height: 4)
        pillLayer.shadowRadius = 9
        pillLayer.shadowOpacity = 0

        slitLayer.backgroundColor = NSColor(white: 1.0, alpha: 0.12).cgColor
        slitLayer.cornerRadius = 1
        slitLayer.opacity = 0

        layer?.addSublayer(pillLayer)
        pillLayer.addSublayer(slitLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(
        width: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        expanded: Bool,
        animated: Bool,
        duration: TimeInterval = 0.36
    ) {
        let targetFrame = CGRect(
            x: (bounds.width - width) / 2,
            y: 0,
            width: width,
            height: height
        )
        let slitWidth = max(0, width - 38)
        let slitFrame = CGRect(
            x: (width - slitWidth) / 2,
            y: max(0, height - 5),
            width: slitWidth,
            height: 1.5
        )

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(
                CAMediaTimingFunction(controlPoints: 0.3, 1.15, 0.5, 1.0)
            )
        }
        pillLayer.frame = targetFrame
        pillLayer.cornerRadius = min(cornerRadius, height / 2)
        pillLayer.shadowOpacity = expanded ? 0.30 : 0.0
        pillLayer.opacity = height > 0.5 ? 1.0 : 0.0
        slitLayer.frame = slitFrame
        slitLayer.opacity = expanded ? 1.0 : 0.0
        CATransaction.commit()
    }
}

/// Borderless scroll view used when a note is taller than the preview or pinned viewport.
@MainActor
private final class PaperScrollContainerView: NSScrollView {
    private let documentContainer = FlippedContainerView()
    private let hostingView: FirstMouseHostingView<AnyView>

    init(rootView: AnyView, contentSize: CGSize) {
        let host = FirstMouseHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: contentSize)
        self.hostingView = host
        super.init(frame: .zero)

        documentContainer.frame = NSRect(origin: .zero, size: contentSize)
        documentContainer.addSubview(host)

        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .allowed
        horizontalScrollElasticity = .none
        documentView = documentContainer
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: AnyView, contentSize: CGSize) {
        hostingView.rootView = rootView
        hostingView.frame = NSRect(origin: .zero, size: contentSize)
        documentContainer.frame = NSRect(origin: .zero, size: contentSize)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Action Bar & Toast SwiftUI Views

struct PrintActionBarView: View {
    let selectedStyle: PaperStyle
    let strings: AppStrings
    let onCopy: () -> Void
    let onShare: () -> Void
    let onPin: () -> Void
    let onSelectStyle: (PaperStyle) -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            actionButton(strings.copyImage, action: onCopy)
            actionButton(strings.shareMore, action: onShare)
            actionButton(strings.pinToDesktop, action: onPin)

            HStack(spacing: 7) {
                ForEach(PaperStyle.allCases) { style in
                    swatchButton(style)
                }
            }
            .padding(.horizontal, 9)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.20))
                    .frame(width: 1, height: 16)
            }
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color.white.opacity(0.20))
                    .frame(width: 1, height: 16)
            }
            .padding(.horizontal, 3)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PrintActionBarButtonStyle())
            .help(strings.dismissPaper)
            .accessibilityLabel(strings.dismissPaper)
        }
        .padding(5)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(hex: 0x201E1B).opacity(0.94))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.28), radius: 14, x: 0, y: 6)
        .environment(\.colorScheme, .dark)
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PrintActionBarButtonStyle())
    }

    private func swatchButton(_ style: PaperStyle) -> some View {
        let isSelected = style == selectedStyle
        return Button {
            onSelectStyle(style)
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(style.swatchColor)
                .frame(width: 20, height: 20)
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color(hex: 0xD9A557), lineWidth: 2)
                            .padding(-3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(strings.paperStyleTitle(style))
        .accessibilityLabel(strings.paperStyleTitle(style))
    }
}

private struct PrintActionBarButtonStyle: ButtonStyle {
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.72 : 0.96))
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.20 : (isHovering ? 0.14 : 0)))
            )
            .onHover { isHovering = $0 }
    }
}

private struct PrintToastPillView: View {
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
    }
}

struct PrintFrameTelemetry: Sendable {
    let displayID: CGDirectDisplayID
    let hasPhysicalNotch: Bool
    let refreshRateHz: Double
    let expectedFrameDuration: TimeInterval
    let frameCount: Int
    let totalDuration: TimeInterval
    let maxFrameInterval: TimeInterval
    let droppedOver1_5xCount: Int
}

// MARK: - Print Preview Controller

@MainActor
final class PrintPreviewController: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let settingsStore: AppSettingsStore
    private let imageStore: LocalImageStore
    private let allowsWindowPresentation: Bool
    private let allowsKeyFocus: Bool
    private let reduceMotionProvider: () -> Bool

    var onPinRequested: ((PaperSnapshot, DisplayMetrics, CGPoint) throws -> Void)?
    var onDismissed: (() -> Void)?

    private var panel: PrintPreviewPanel?
    private var stageView: PrintPreviewStageView?
    private var paperScrollView: PaperScrollContainerView?
    private var paperHostingView: NSHostingView<AnyView>?
    private var actionBarHostingView: NSHostingView<AnyView>?
    private var toastHostingView: NSHostingView<AnyView>?

    private(set) var currentSnapshot: PaperSnapshot?
    private(set) var currentDisplay: DisplayMetrics?
    private(set) var motion: PrintFeedMotion?
    private var slotGeometry: PrintSlotGeometry?
    private var paperViewportSize: CGSize = .zero
    private var fullPaperHeight: CGFloat = 0
    private var isScrollable = false

    private var displayLink: CADisplayLink?
    private var lastDisplayLinkTimestamp: CFTimeInterval?
    private var displayLinkTimestamps: [CFTimeInterval] = []
    private var displayLinkTargetDurations: [CFTimeInterval] = []
    private var slotStartTask: DispatchWorkItem?
    private var toastHideTask: DispatchWorkItem?
    private var activeShareExport: PrintPaperExporter.RenderedExport?
    private var pendingPickerTempURL: URL?
    private var inFlightServiceTempURLs: [ObjectIdentifier: URL] = [:]
    private var customSaveService: NSSharingService?
    private var exportTask: Task<Void, Never>?
    private var sessionToken = UUID()
    private(set) var lastToastMessageForTesting: String?

    var sessionTokenForTesting: UUID { sessionToken }
    var hasInFlightExportTaskForTesting: Bool { exportTask != nil }

    var isPresenting: Bool {
        guard currentSnapshot != nil else { return false }
        if allowsWindowPresentation {
            return panel?.isVisible == true
        }
        return true
    }

    var previewWindowNumberForTesting: Int? {
        guard let panel, panel.windowNumber > 0 else { return nil }
        return panel.windowNumber
    }

    var previewPanelForTesting: NSPanel? { panel }
    var slotShadowOffsetForTesting: CGSize? { stageView?.slotView.currentPillShadowOffset }
    var slotPillFrameForTesting: CGRect? { stageView?.slotView.currentPillFrame }
    var slotPillOpacityForTesting: Float? { stageView?.slotView.currentPillOpacity }
    var sheetShadowOffsetForTesting: CGSize? { stageView?.sheetTransformView.layer?.shadowOffset }
    var sheetShadowOpacityForTesting: Float? { stageView?.sheetTransformView.layer?.shadowOpacity }
    var isSheetHiddenForTesting: Bool { stageView?.sheetTransformView.isHidden ?? true }
    var sheetFrameInStageForTesting: CGRect? {
        guard let stage = stageView else { return nil }
        return stage.sheetPositionView.convert(stage.sheetTransformView.frame, to: stage)
    }
    var sheetVisibleHeightBelowSlotForTesting: CGFloat {
        guard let stage = stageView, let slot = slotGeometry, !stage.sheetTransformView.isHidden else { return 0 }
        let sheetInStage = stage.sheetPositionView.convert(stage.sheetTransformView.frame, to: stage)
        return max(0, sheetInStage.maxY - slot.expandedHeight)
    }
    var isActionBarVisibleForTesting: Bool {
        guard let bar = stageView?.actionBarContainer else { return false }
        return !bar.isHidden && bar.alphaValue > 0.01
    }

    func frameTelemetryForTesting() -> PrintFrameTelemetry? {
        guard let display = currentDisplay, displayLinkTimestamps.count >= 2 else { return nil }
        let intervals = zip(displayLinkTimestamps, displayLinkTimestamps.dropFirst()).map { $1 - $0 }
        let screenMaxFPS = NSScreen.screens
            .first(where: { $0.displayID == display.displayID })
            .map { Double($0.maximumFramesPerSecond) } ?? 0
        let sortedTargets = displayLinkTargetDurations.filter { $0 > 0 && $0 < 0.1 }.sorted()
        let medianTarget = sortedTargets.isEmpty ? (1.0 / 60.0) : sortedTargets[sortedTargets.count / 2]
        let expectedFrame = screenMaxFPS > 0 ? (1.0 / screenMaxFPS) : medianTarget
        let hz = expectedFrame > 0 ? (1.0 / expectedFrame) : 60.0
        let maxInterval = intervals.max() ?? 0
        let threshold = expectedFrame * 1.5
        let dropped = intervals.filter { $0 > threshold }.count
        let total = (displayLinkTimestamps.last ?? 0) - (displayLinkTimestamps.first ?? 0)
        return PrintFrameTelemetry(
            displayID: display.displayID,
            hasPhysicalNotch: display.measuredNotchSize.width > 0 && display.measuredNotchSize.height > 0,
            refreshRateHz: hz,
            expectedFrameDuration: expectedFrame,
            frameCount: displayLinkTimestamps.count,
            totalDuration: total,
            maxFrameInterval: maxInterval,
            droppedOver1_5xCount: dropped
        )
    }

    /// Triggers the slot-retract and settle transitions deterministically for unit tests
    /// without waiting for live timers.
    func applyTransitionStateForTesting(from previousPhase: PrintFeedPhase) {
        guard let m = motion else { return }
        if previousPhase != .tearing && (m.phase == .tearing || m.phase == .settled) {
            stageView?.laneClipView.clipsToBounds = false
            stageView?.laneClipView.layer?.masksToBounds = false
            if let slot = slotGeometry, let stage = stageView {
                stage.slotView.apply(
                    width: slot.idleWidth,
                    height: slot.idleHeight,
                    cornerRadius: slot.idleCornerRadius,
                    expanded: false,
                    animated: false
                )
            }
        }
        applyMotionTransform(m)
        if m.phase == .settled {
            showActionBar(animated: false)
        }
    }

    init(
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        allowsWindowPresentation: Bool = true,
        allowsKeyFocus: Bool = true,
        reduceMotionProvider: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.settingsStore = settingsStore
        self.imageStore = imageStore
        self.allowsWindowPresentation = allowsWindowPresentation
        self.allowsKeyFocus = allowsKeyFocus
        self.reduceMotionProvider = reduceMotionProvider
        super.init()
    }

    func present(
        markdown: String,
        createdAt: Date = Date(),
        on display: DisplayMetrics,
        initialDelay: TimeInterval = 0
    ) {
        cancelCurrentSession(notifyDismiss: false)
        sessionToken = UUID()

        let style = settingsStore.printPaperStyle
        let snapshot = PaperSnapshot(
            markdown: markdown,
            createdAt: createdAt,
            style: style,
            fontStyle: settingsStore.editorFontStyle
        )
        currentSnapshot = snapshot
        currentDisplay = display

        let slot = PrintSlotGeometry.resolve(for: display)
        slotGeometry = slot

        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        let measuredHeight = PrintPaperExporter.measurePaperHeight(
            snapshot: snapshot,
            width: PaperSheetView.defaultWidth,
            imageResolver: resolver
        )
        fullPaperHeight = measuredHeight

        let availableBelowSlot = max(240, display.frame.maxY - display.visibleFrame.minY - slot.laneTopY - 128)
        let maxViewportHeight = min(availableBelowSlot, 540)
        let viewportHeight = min(measuredHeight, maxViewportHeight)
        isScrollable = measuredHeight > maxViewportHeight + 1
        paperViewportSize = CGSize(width: PaperSheetView.defaultWidth, height: viewportHeight)

        let reduceMotion = reduceMotionProvider()
        var feedMotion = PrintFeedMotion(paperHeight: viewportHeight, reduceMotion: reduceMotion, adaptiveDuration: true)
        self.motion = feedMotion

        guard allowsWindowPresentation else {
            feedMotion.start()
            self.motion = feedMotion
            return
        }

        let stageWidth = min(max(520, PaperSheetView.defaultWidth + 240), display.frame.width)
        let stageHeight = min(
            max(slot.laneTopY + viewportHeight + PrintFeedMotion.settledDropY + 116, 360),
            display.frame.maxY - display.visibleFrame.minY
        )
        let panelFrame = NSRect(
            x: round(display.frame.midX - stageWidth / 2),
            y: round(display.frame.maxY - stageHeight),
            width: round(stageWidth),
            height: round(stageHeight)
        )

        let previewPanel = PrintPreviewPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        previewPanel.targetFrame = panelFrame
        previewPanel.allowsKeyFocus = allowsKeyFocus
        previewPanel.isOpaque = false
        previewPanel.backgroundColor = .clear
        previewPanel.hasShadow = false
        previewPanel.hidesOnDeactivate = false
        previewPanel.level = .statusBar
        previewPanel.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle, .moveToActiveSpace]
        previewPanel.isMovable = false
        previewPanel.isReleasedWhenClosed = false
        previewPanel.animationBehavior = .none
        previewPanel.onEscape = { [weak self] in
            self?.dismiss(animated: true)
        }
        previewPanel.onSpace = { [weak self] in
            self?.fastForwardFeedIfNeeded() ?? false
        }
        previewPanel.onPrimaryClickInWindow = { [weak self] windowPoint in
            guard let self, let stage = self.stageView else { return false }
            let localPoint = stage.convert(windowPoint, from: nil)
            let sheetRectInStage = stage.sheetTransformView.convert(stage.sheetTransformView.bounds, to: stage)
            guard sheetRectInStage.contains(localPoint) else { return false }
            return self.fastForwardFeedIfNeeded()
        }

        let stage = PrintPreviewStageView(frame: NSRect(origin: .zero, size: panelFrame.size))
        previewPanel.contentView = stage

        // Configure top slot
        stage.slotView.frame = NSRect(x: 0, y: 0, width: stageWidth, height: slot.expandedHeight + 16)
        stage.slotView.apply(
            width: slot.idleWidth,
            height: slot.idleHeight,
            cornerRadius: slot.idleCornerRadius,
            expanded: false,
            animated: false
        )

        // Configure paper lane (top edge anchored at slot mouth)
        let laneX = round((stageWidth - PaperSheetView.defaultWidth) / 2)
        stage.laneClipView.frame = NSRect(
            x: 0,
            y: slot.laneTopY,
            width: stageWidth,
            height: stageHeight - slot.laneTopY
        )

        // Position + rotation containers (position via NSView.frame so AppKit layout never resets initial offset;
        // rotation via sheetTransformView.layer.transform around top-center during tear-off/settle).
        stage.sheetPositionView.frame = NSRect(
            x: laneX,
            y: feedMotion.paperTranslationY,
            width: PaperSheetView.defaultWidth,
            height: viewportHeight
        )
        stage.sheetTransformView.frame = NSRect(
            x: 0,
            y: 0,
            width: PaperSheetView.defaultWidth,
            height: viewportHeight
        )
        configureSheetShadow(on: stage.sheetTransformView, style: style)
        buildPaperView(in: stage.sheetTransformView, snapshot: snapshot, viewportSize: paperViewportSize, fullHeight: measuredHeight)

        // Action bar below settled paper
        rebuildActionBar(in: stage, style: style)
        stage.actionBarContainer.alphaValue = 0
        stage.actionBarContainer.isHidden = true

        stage.hitTestTargetViews = [stage.sheetTransformView, stage.actionBarContainer]
        stage.onLayout = { [weak self] in
            guard let self, let m = self.motion else { return }
            self.applyMotionTransform(m)
        }

        self.panel = previewPanel
        self.stageView = stage

        if reduceMotion {
            feedMotion.start()
            self.motion = feedMotion
            applyMotionTransform(feedMotion)
            showActionBar(animated: false)
            previewPanel.alphaValue = 0
            previewPanel.setFrame(panelFrame, display: true)
            if allowsKeyFocus {
                previewPanel.makeKeyAndOrderFront(nil)
            } else {
                previewPanel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                (previewPanel as NSWindow).animator().alphaValue = 1
            }
            return
        }

        // Start completely hidden above the clipped slot mouth BEFORE the first display/orderFront,
        // then widen slot -> begin 2.5s line-by-line feed.
        applyMotionTransform(feedMotion)
        previewPanel.setFrame(panelFrame, display: false)
        previewPanel.alphaValue = 1
        if allowsKeyFocus {
            previewPanel.makeKeyAndOrderFront(nil)
        } else {
            previewPanel.orderFrontRegardless()
        }

        let openSlotAndFeed = DispatchWorkItem { [weak self] in
            guard let self, self.panel === previewPanel, let stage = self.stageView else { return }
            stage.slotView.apply(
                width: slot.expandedWidth,
                height: slot.expandedHeight,
                cornerRadius: slot.expandedCornerRadius,
                expanded: true,
                animated: true,
                duration: 0.36
            )
            let feedTask = DispatchWorkItem { [weak self] in
                guard let self, self.panel === previewPanel else { return }
                self.beginFeedDisplayLink()
            }
            self.slotStartTask = feedTask
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: feedTask)
        }
        slotStartTask = openSlotAndFeed
        if initialDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + initialDelay, execute: openSlotAndFeed)
        } else {
            openSlotAndFeed.perform()
        }
    }

    func switchStyle(to nextStyle: PaperStyle) {
        guard let current = currentSnapshot, current.style != nextStyle else { return }
        settingsStore.printPaperStyle = nextStyle
        let updated = current.withStyle(nextStyle)
        currentSnapshot = updated

        guard let stage = stageView, let display = currentDisplay, let slot = slotGeometry else { return }
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        let measuredHeight = PrintPaperExporter.measurePaperHeight(
            snapshot: updated,
            width: PaperSheetView.defaultWidth,
            imageResolver: resolver
        )
        fullPaperHeight = measuredHeight

        let availableBelowSlot = max(240, display.frame.maxY - display.visibleFrame.minY - slot.laneTopY - 128)
        let maxViewportHeight = min(availableBelowSlot, 540)
        let viewportHeight = min(measuredHeight, maxViewportHeight)
        isScrollable = measuredHeight > maxViewportHeight + 1
        paperViewportSize = CGSize(width: PaperSheetView.defaultWidth, height: viewportHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.sheetTransformView.layer?.transform = CATransform3DIdentity
        let laneX = round((stage.bounds.width - PaperSheetView.defaultWidth) / 2)
        let currentY = motion?.paperTranslationY ?? 0
        stage.sheetPositionView.frame = NSRect(x: laneX, y: currentY, width: PaperSheetView.defaultWidth, height: viewportHeight)
        stage.sheetTransformView.frame = NSRect(x: 0, y: 0, width: PaperSheetView.defaultWidth, height: viewportHeight)
        configureSheetShadow(on: stage.sheetTransformView, style: nextStyle)
        buildPaperView(in: stage.sheetTransformView, snapshot: updated, viewportSize: paperViewportSize, fullHeight: measuredHeight)
        CATransaction.commit()
        if let m = motion {
            applyMotionTransform(m)
        }

        rebuildActionBar(in: stage, style: nextStyle)
        positionActionBar(in: stage)
    }

    func dismiss(animated: Bool = true) {
        // Immediately invalidate session & cancel any in-flight async export (e.g., Share followed immediately by Esc).
        sessionToken = UUID()
        exportTask?.cancel()
        exportTask = nil
        cleanupPendingPickerTempFile()
        activeShareExport = nil
        customSaveService = nil

        guard currentSnapshot != nil else { return }
        stopDisplayLink()
        slotStartTask?.cancel()
        slotStartTask = nil

        guard animated, allowsWindowPresentation, let activePanel = panel else {
            cancelCurrentSession(notifyDismiss: true)
            return
        }

        // Retract slot if still expanded
        if let slot = slotGeometry, let stage = stageView {
            stage.slotView.apply(
                width: slot.idleWidth,
                height: slot.idleHeight,
                cornerRadius: slot.idleCornerRadius,
                expanded: false,
                animated: true,
                duration: 0.22
            )
        }

        currentSnapshot = nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            (activePanel as NSWindow).animator().alphaValue = 0
        } completionHandler: { [weak self, weak activePanel] in
            Task { @MainActor [weak self, weak activePanel] in
                guard let self else { return }
                if let activePanel {
                    activePanel.orderOut(nil)
                    activePanel.close()
                }
                if self.panel === activePanel {
                    self.cleanupPanelState()
                    self.onDismissed?()
                }
            }
        }
    }

    /// Skips remaining feed / pause wait and smoothly transitions straight into `.tearing`.
    @discardableResult
    func fastForwardFeedIfNeeded() -> Bool {
        guard var m = motion, m.fastForwardToTear() else { return false }
        slotStartTask?.cancel()
        slotStartTask = nil
        motion = m
        NotchHaptics.perform(.printTearOff)
        stageView?.laneClipView.clipsToBounds = false
        stageView?.laneClipView.layer?.masksToBounds = false
        if let slot = slotGeometry, let stage = stageView {
            stage.slotView.apply(
                width: slot.idleWidth,
                height: slot.idleHeight,
                cornerRadius: slot.idleCornerRadius,
                expanded: false,
                animated: !reduceMotionProvider(),
                duration: 0.30
            )
        }
        applyMotionTransform(m)
        return true
    }

    /// Starts feed motion & expands slot immediately for deterministic tests.
    func startMotionForTesting() {
        slotStartTask?.cancel()
        slotStartTask = nil
        guard var m = motion else { return }
        if let slot = slotGeometry, let stage = stageView {
            stage.slotView.apply(
                width: slot.expandedWidth,
                height: slot.expandedHeight,
                cornerRadius: slot.expandedCornerRadius,
                expanded: true,
                animated: false
            )
        }
        m.start()
        motion = m
        applyMotionTransform(m)
    }

    /// Deterministic step entry point for unit tests.
    func stepMotionForTesting(dt: TimeInterval) {
        guard var m = motion else { return }
        let previousPhase = m.phase
        let settled = m.step(dt: dt)
        motion = m
        applyTransitionStateForTesting(from: previousPhase)
        if settled {
            stopDisplayLink()
        }
    }

    private func beginFeedDisplayLink() {
        guard var m = motion, let previewPanel = panel else { return }
        m.start()
        motion = m
        applyMotionTransform(m)

        lastDisplayLinkTimestamp = nil
        displayLinkTimestamps.removeAll(keepingCapacity: true)
        displayLinkTargetDurations.removeAll(keepingCapacity: true)
        let link = previewPanel.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        guard var m = motion else {
            stopDisplayLink()
            return
        }
        displayLinkTimestamps.append(link.timestamp)
        let targetDt = link.targetTimestamp - link.timestamp
        if targetDt > 0 && targetDt < 0.1 {
            displayLinkTargetDurations.append(targetDt)
        }
        let dt: TimeInterval
        if let last = lastDisplayLinkTimestamp {
            dt = link.timestamp - last
        } else {
            dt = (targetDt > 0 && targetDt <= PrintFeedMotion.maxStepDt) ? targetDt : (1.0 / 60.0)
        }
        lastDisplayLinkTimestamp = link.timestamp

        let previousPhase = m.phase
        let settled = m.step(dt: dt)
        motion = m

        // When transitioning from pauseBeforeTear -> tearing, release top clip & retract slot!
        if previousPhase != .tearing && m.phase == .tearing {
            NotchHaptics.perform(.printTearOff)
            stageView?.laneClipView.clipsToBounds = false
            stageView?.laneClipView.layer?.masksToBounds = false
            if let slot = slotGeometry, let stage = stageView {
                stage.slotView.apply(
                    width: slot.idleWidth,
                    height: slot.idleHeight,
                    cornerRadius: slot.idleCornerRadius,
                    expanded: false,
                    animated: true,
                    duration: 0.34
                )
            }
        }

        applyMotionTransform(m)

        if settled {
            stopDisplayLink()
            showActionBar(animated: true)
        }
    }

    private func applyMotionTransform(_ m: PrintFeedMotion) {
        guard let stage = stageView else { return }
        let posView = stage.sheetPositionView
        let sheetView = stage.sheetTransformView
        guard let sheetLayer = sheetView.layer else { return }

        let shouldClip = m.isClippingTopEdge || (!m.reduceMotion && m.phase == .idle)
        if stage.laneClipView.clipsToBounds != shouldClip {
            stage.laneClipView.clipsToBounds = shouldClip
        }
        if stage.laneClipView.layer?.masksToBounds != shouldClip {
            stage.laneClipView.layer?.masksToBounds = shouldClip
        }

        let laneX = round((stage.bounds.width - paperViewportSize.width) / 2)
        let targetPosFrame = NSRect(
            x: laneX,
            y: m.paperTranslationY,
            width: paperViewportSize.width,
            height: paperViewportSize.height
        )

        let visibleInLane = paperViewportSize.height + m.paperTranslationY
        let slotOverlap = max(0, (slotGeometry?.expandedHeight ?? 0) - (slotGeometry?.laneTopY ?? 0))
        let visibleBelowSlot = max(0, visibleInLane - slotOverlap)
        let shouldHideSheet = !m.reduceMotion && (m.phase == .idle || visibleInLane <= 0.01)

        let targetShadowOpacity: Float
        if shouldHideSheet {
            targetShadowOpacity = 0
        } else if m.phase == .feeding {
            let ramp = min(max(visibleBelowSlot / 20.0, 0), 1)
            targetShadowOpacity = Float(0.24 * ramp)
        } else {
            targetShadowOpacity = 0.24
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if posView.frame != targetPosFrame {
            posView.frame = targetPosFrame
        }
        let targetSheetFrame = NSRect(origin: .zero, size: paperViewportSize)
        if sheetView.frame != targetSheetFrame {
            sheetView.frame = targetSheetFrame
        }
        if sheetView.isHidden != shouldHideSheet {
            sheetView.isHidden = shouldHideSheet
        }
        sheetLayer.shadowOpacity = targetShadowOpacity

        if abs(m.rotationDegrees) > 0.0001 {
            let centerX = sheetView.bounds.width / 2
            let radians = m.rotationDegrees * .pi / 180.0
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, centerX, 0, 0)
            transform = CATransform3DRotate(transform, radians, 0, 0, 1)
            transform = CATransform3DTranslate(transform, -centerX, 0, 0)
            sheetLayer.transform = transform
        } else if !CATransform3DIsIdentity(sheetLayer.transform) {
            sheetLayer.transform = CATransform3DIdentity
        }

        CATransaction.commit()
    }

    private func buildPaperView(
        in container: NSView,
        snapshot: PaperSnapshot,
        viewportSize: CGSize,
        fullHeight: CGFloat
    ) {
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        let paperView = AnyView(
            PaperSheetView(snapshot: snapshot, width: viewportSize.width, imageResolver: resolver)
                .environment(\.colorScheme, snapshot.style == .ink ? .dark : .light)
        )

        container.subviews.forEach { $0.removeFromSuperview() }
        paperScrollView = nil
        paperHostingView = nil

        if isScrollable {
            let scroll = PaperScrollContainerView(
                rootView: paperView,
                contentSize: CGSize(width: viewportSize.width, height: fullHeight)
            )
            scroll.frame = NSRect(origin: .zero, size: viewportSize)
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = snapshot.style.cornerRadius
            scroll.layer?.masksToBounds = true
            container.addSubview(scroll)
            paperScrollView = scroll
        } else {
            let host = FirstMouseHostingView(rootView: paperView)
            host.frame = NSRect(origin: .zero, size: viewportSize)
            container.addSubview(host)
            paperHostingView = host
        }
    }

    private func configureSheetShadow(on view: NSView, style: PaperStyle) {
        guard let layer = view.layer else { return }
        layer.shadowColor = NSColor(hex: 0x281E0F).cgColor
        layer.shadowOpacity = 0.24
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 10)
        let rect = view.bounds
        if rect.width > 1, rect.height > 1 {
            if style.hasZigzagEdges {
                layer.shadowPath = ReceiptZigzagShape().path(in: rect).cgPath
            } else {
                layer.shadowPath = CGPath(roundedRect: rect, cornerWidth: style.cornerRadius, cornerHeight: style.cornerRadius, transform: nil)
            }
        }
    }

    private func rebuildActionBar(in stage: PrintPreviewStageView, style: PaperStyle) {
        let strings = settingsStore.strings
        let barView = AnyView(
            PrintActionBarView(
                selectedStyle: style,
                strings: strings,
                onCopy: { [weak self] in self?.handleCopyImage() },
                onShare: { [weak self] in self?.handleShareMenu() },
                onPin: { [weak self] in self?.handlePinToDesktop() },
                onSelectStyle: { [weak self] next in self?.switchStyle(to: next) },
                onClose: { [weak self] in self?.dismiss(animated: true) }
            )
        )
        if let existing = actionBarHostingView {
            existing.rootView = barView
        } else {
            let host = FirstMouseHostingView(rootView: barView)
            stage.actionBarContainer.addSubview(host)
            actionBarHostingView = host
        }
        positionActionBar(in: stage)
    }

    private func positionActionBar(in stage: PrintPreviewStageView) {
        guard let host = actionBarHostingView, let slot = slotGeometry else { return }
        let fit = host.fittingSize
        let barWidth = max(fit.width, 320)
        let barHeight = max(fit.height, 38)
        let settledPaperBottom = slot.laneTopY + PrintFeedMotion.settledDropY + paperViewportSize.height
        let desiredY = settledPaperBottom + 24
        let maxY = stage.bounds.height - barHeight - 16
        let finalY = min(desiredY, maxY)
        let originX = round((stage.bounds.width - barWidth) / 2)

        stage.actionBarContainer.frame = NSRect(x: originX, y: round(finalY), width: barWidth, height: barHeight)
        host.frame = NSRect(origin: .zero, size: CGSize(width: barWidth, height: barHeight))
    }

    private func showActionBar(animated: Bool) {
        guard let stage = stageView else { return }
        positionActionBar(in: stage)
        stage.actionBarContainer.isHidden = false
        if animated {
            stage.actionBarContainer.alphaValue = 0
            if !reduceMotionProvider(), let barLayer = stage.actionBarContainer.layer {
                let glide = CABasicAnimation(keyPath: "transform")
                glide.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, 6, 0))
                glide.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                glide.duration = 0.24
                glide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                barLayer.transform = CATransform3DIdentity
                barLayer.add(glide, forKey: "actionBarEntranceGlide")
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                stage.actionBarContainer.animator().alphaValue = 1
            }
        } else {
            stage.actionBarContainer.layer?.removeAnimation(forKey: "actionBarEntranceGlide")
            stage.actionBarContainer.alphaValue = 1
        }
    }

    private func showToast(_ message: String) {
        lastToastMessageForTesting = message
        guard let stage = stageView else { return }
        toastHideTask?.cancel()
        let toast = AnyView(PrintToastPillView(message: message))
        let host: NSHostingView<AnyView>
        if let existing = toastHostingView {
            existing.rootView = toast
            host = existing
        } else {
            let created = NSHostingView(rootView: toast)
            stage.toastContainer.addSubview(created)
            toastHostingView = created
            host = created
        }
        let fit = host.fittingSize
        let x = round((stage.bounds.width - fit.width) / 2)
        let y = max(12, stage.actionBarContainer.frame.minY - fit.height - 12)
        stage.toastContainer.frame = NSRect(x: x, y: round(y), width: fit.width, height: fit.height)
        host.frame = NSRect(origin: .zero, size: fit)
        stage.toastContainer.isHidden = false

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            stage.toastContainer.animator().alphaValue = 1
        }

        let hide = DispatchWorkItem { [weak self] in
            guard let stage = self?.stageView else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                stage.toastContainer.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    stage.toastContainer.isHidden = true
                }
            }
        }
        toastHideTask = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: hide)
    }

    // MARK: - Actions

    func handleDisplaysChanged(_ displays: [DisplayMetrics]) {
        guard currentSnapshot != nil else { return }
        guard let current = currentDisplay,
              let matched = displays.first(where: { $0.displayID == current.displayID }),
              matched.frame == current.frame,
              matched.visibleFrame == current.visibleFrame else {
            dismiss(animated: false)
            return
        }
    }

    func copyImageForTesting(
        pasteboard: NSPasteboard,
        simulateRenderFailure: Bool = false,
        simulatePasteboardFailure: Bool = false
    ) async -> Bool {
        guard !simulateRenderFailure,
              let snapshot = currentSnapshot,
              let export = await PrintPaperExporter.renderExportAsync(
                  snapshot: snapshot,
                  imageResolver: PrintPaperExporter.imageResolver(imageStore: imageStore)
              ) else {
            showToast(settingsStore.strings.toastCopyFailed)
            return false
        }
        let ok = simulatePasteboardFailure ? false : PrintPaperExporter.copyToPasteboard(export, pasteboard: pasteboard)
        showToast(ok ? settingsStore.strings.toastImageCopied : settingsStore.strings.toastCopyFailed)
        return ok
    }

    func saveImageToURLForTesting(_ destination: URL, export: PrintPaperExporter.RenderedExport?) -> Bool {
        guard let export else {
            showToast(settingsStore.strings.toastSaveFailed)
            return false
        }
        do {
            try export.pngData.write(to: destination, options: .atomic)
            showToast(settingsStore.strings.toastImageSaved)
            return true
        } catch {
            showToast(settingsStore.strings.toastSaveFailed)
            return false
        }
    }

    func triggerShareExportForTesting() {
        guard let snapshot = currentSnapshot else { return }
        let token = sessionToken
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await PrintPaperExporter.renderExportResultAsync(snapshot: snapshot, imageResolver: resolver)
            guard !Task.isCancelled, self.sessionToken == token, self.isPresenting else { return }
            if case .success = result {
                self.showToast(self.settingsStore.strings.toastImageSaved)
            }
        }
    }

    private func handleCopyImage() {
        guard let snapshot = currentSnapshot else {
            showToast(settingsStore.strings.toastCopyFailed)
            return
        }
        let token = sessionToken
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await PrintPaperExporter.renderExportResultAsync(snapshot: snapshot, imageResolver: resolver)
            guard !Task.isCancelled, self.sessionToken == token, self.isPresenting else { return }
            self.exportTask = nil
            switch result {
            case .exceedsBudget:
                self.showToast(self.settingsStore.strings.toastExportTooLong)
            case .renderFailed:
                self.showToast(self.settingsStore.strings.toastCopyFailed)
            case let .success(export):
                let ok = PrintPaperExporter.copyToPasteboard(export)
                self.showToast(ok ? self.settingsStore.strings.toastImageCopied : self.settingsStore.strings.toastCopyFailed)
            }
        }
    }

    private func handleShareMenu() {
        guard let snapshot = currentSnapshot, let stage = stageView else {
            showToast(settingsStore.strings.toastShareFailed)
            return
        }
        let token = sessionToken
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self, weak stage] in
            guard let self, let stage else { return }
            let result = await PrintPaperExporter.renderExportResultAsync(snapshot: snapshot, imageResolver: resolver)
            guard !Task.isCancelled, self.sessionToken == token, self.isPresenting else { return }
            self.exportTask = nil
            let export: PrintPaperExporter.RenderedExport
            switch result {
            case .exceedsBudget:
                self.showToast(self.settingsStore.strings.toastExportTooLong)
                return
            case .renderFailed:
                self.showToast(self.settingsStore.strings.toastShareFailed)
                return
            case let .success(rendered):
                export = rendered
            }
            guard let tempURL = PrintPaperExporter.writeTemporaryPNG(export) else {
                self.showToast(self.settingsStore.strings.toastShareFailed)
                return
            }
            // Re-verify session is still live right before presenting the system picker
            guard self.sessionToken == token, self.isPresenting else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            // Only remove an unchosen pending picker file; NEVER touch files owned by earlier in-flight services!
            self.cleanupPendingPickerTempFile()
            self.activeShareExport = export
            self.pendingPickerTempURL = tempURL

            let picker = NSSharingServicePicker(items: [tempURL])
            picker.delegate = self
            let anchorRect = NSRect(
                x: stage.actionBarContainer.bounds.midX - 50,
                y: 0,
                width: 100,
                height: 4
            )
            picker.show(relativeTo: anchorRect, of: stage.actionBarContainer, preferredEdge: .minY)
        }
    }

    private func handlePinToDesktop() {
        guard let snapshot = currentSnapshot, let display = currentDisplay else { return }
        let currentScreenOrigin: CGPoint
        if let previewPanel = panel, let stage = stageView {
            let sheetInWindow = stage.sheetTransformView.convert(stage.sheetTransformView.bounds, to: nil)
            let screenRect = previewPanel.convertToScreen(sheetInWindow)
            currentScreenOrigin = screenRect.origin
        } else {
            currentScreenOrigin = CGPoint(x: display.visibleFrame.midX - 135, y: display.visibleFrame.midY - 120)
        }
        do {
            try onPinRequested?(snapshot, display, currentScreenOrigin)
            dismiss(animated: false)
        } catch {
            showToast(settingsStore.strings.toastPinFailed)
        }
    }

    // MARK: - NSSharingServicePickerDelegate & NSSharingServiceDelegate

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        sharingServicesForItems items: [Any],
        proposedSharingServices proposedServices: [NSSharingService]
    ) -> [NSSharingService] {
        let saveIcon = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
            ?? NSImage()
        let saveService = NSSharingService(
            title: settingsStore.strings.saveAsImage,
            image: saveIcon,
            alternateImage: nil
        ) { [weak self] in
            self?.presentSaveImagePanel()
        }
        customSaveService = saveService
        return proposedServices + [saveService]
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        guard let service else {
            // User cancelled picker: delete only this picker's pending temp file, leaving any earlier in-flight services intact.
            cleanupPendingPickerTempFile()
            activeShareExport = nil
            customSaveService = nil
            return
        }
        if service === customSaveService {
            // Custom save handler will clean up pendingPickerTempURL after save panel completes.
            return
        }
        // System service chosen: bind pending temp file specifically to this service instance.
        if let url = pendingPickerTempURL {
            pendingPickerTempURL = nil
            inFlightServiceTempURLs[ObjectIdentifier(service)] = url
        }
        service.delegate = self
        activeShareExport = nil
        customSaveService = nil
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        // Delay temp file removal slightly so async recipients (AirDrop/Mail/WeChat) finish reading.
        cleanupInFlightTempFile(for: sharingService, immediate: false)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        cleanupInFlightTempFile(for: sharingService, immediate: true)
        showToast(settingsStore.strings.toastShareFailed)
    }

    private func cleanupPendingPickerTempFile() {
        guard let url = pendingPickerTempURL else { return }
        pendingPickerTempURL = nil
        try? FileManager.default.removeItem(at: url)
    }

    private func cleanupInFlightTempFile(for service: NSSharingService, immediate: Bool) {
        let key = ObjectIdentifier(service)
        guard let url = inFlightServiceTempURLs.removeValue(forKey: key) else { return }
        if immediate {
            try? FileManager.default.removeItem(at: url)
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func setActiveShareTempURLForTesting(_ url: URL?) {
        pendingPickerTempURL = url
    }

    private func presentSaveImagePanel() {
        defer {
            cleanupPendingPickerTempFile()
            activeShareExport = nil
            customSaveService = nil
        }
        guard let snapshot = currentSnapshot,
              let export = activeShareExport else {
            showToast(settingsStore.strings.toastSaveFailed)
            return
        }
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.png]
        savePanel.canCreateDirectories = true
        savePanel.nameFieldStringValue = PrintPaperExporter.defaultSuggestedFilename(for: snapshot)
        savePanel.level = .statusBar + 1
        NSApp.activate(ignoringOtherApps: true)
        if savePanel.runModal() == .OK, let destination = savePanel.url {
            do {
                try export.pngData.write(to: destination, options: .atomic)
                showToast(settingsStore.strings.toastImageSaved)
            } catch {
                showToast(settingsStore.strings.toastSaveFailed)
            }
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTimestamp = nil
    }

    private func cancelCurrentSession(notifyDismiss: Bool) {
        sessionToken = UUID()
        exportTask?.cancel()
        exportTask = nil
        cleanupPendingPickerTempFile()
        stopDisplayLink()
        slotStartTask?.cancel()
        slotStartTask = nil
        toastHideTask?.cancel()
        toastHideTask = nil
        let hadSession = currentSnapshot != nil
        currentSnapshot = nil
        if let activePanel = panel {
            activePanel.orderOut(nil)
            activePanel.close()
        }
        cleanupPanelState()
        if notifyDismiss && hadSession {
            onDismissed?()
        }
    }

    private func cleanupPanelState() {
        exportTask?.cancel()
        exportTask = nil
        panel = nil
        stageView = nil
        paperScrollView = nil
        paperHostingView = nil
        actionBarHostingView = nil
        toastHostingView = nil
        currentDisplay = nil
        motion = nil
        slotGeometry = nil
        activeShareExport = nil
        customSaveService = nil
    }
}

// MARK: - Independent Non-Activating Pinned Paper Window

/// Non-activating borderless floating panel for a frozen paper pinned on the desktop.
/// Never steals keyboard focus and allows clicks outside the paper rect to pass through.
@MainActor
final class PinnedPaperPanel: NSPanel, NSWindowDelegate {
    var onWindowWillClose: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Allow free movement across displays without forcing into menu bar constraints.
        frameRect
    }

    func windowWillClose(_ notification: Notification) {
        onWindowWillClose?()
    }
}

@MainActor
private final class PinnedPaperCanvasView: NSView {
    override var isFlipped: Bool { true }

    static let shadowPadX: CGFloat = 24
    static let shadowPadTop: CGFloat = 22
    static let shadowPadBottom: CGFloat = 30
    static let closeButtonSize: CGFloat = 26

    let paperContainer = FlippedContainerView()
    let closeButton = NSButton()
    private var noticeHostingView: NSHostingView<AnyView>?
    private var noticeHideTask: DispatchWorkItem?
    private var trackingArea: NSTrackingArea?
    private(set) var isDraggingPaper = false
    private var dragStartOrigin: NSPoint = .zero
    private var pushedDragCursor = false
    private var dragMonitorTimer: Timer?
    private var localMouseUpMonitor: Any?
    private var globalMouseUpMonitor: Any?

    var onCloseRequested: (() -> Void)?
    var onDragFinished: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var performDragHandler: (NSWindow, NSEvent) -> Void = { window, event in
        window.performDrag(with: event)
    }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }

    var isDragMonitorActiveForTesting: Bool { dragMonitorTimer != nil }
    var hasPushedDragCursorForTesting: Bool { pushedDragCursor }

    init(
        paper: PinnedPaper,
        paperSize: CGSize,
        fullPaperHeight: CGFloat,
        imageResolver: @escaping (PaperImageReference) -> NSImage?,
        closeTooltip: String
    ) {
        let totalSize = CGSize(
            width: ceil(paperSize.width + Self.shadowPadX * 2),
            height: ceil(paperSize.height + Self.shadowPadTop + Self.shadowPadBottom)
        )
        super.init(frame: NSRect(origin: .zero, size: totalSize))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        paperContainer.frame = NSRect(
            x: Self.shadowPadX,
            y: Self.shadowPadTop,
            width: paperSize.width,
            height: paperSize.height
        )
        paperContainer.wantsLayer = true
        paperContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay
        paperContainer.layer?.backgroundColor = NSColor.clear.cgColor
        paperContainer.layer?.masksToBounds = false
        paperContainer.layer?.shadowColor = NSColor(hex: 0x281E0F).cgColor
        paperContainer.layer?.shadowOpacity = 0.24
        paperContainer.layer?.shadowRadius = 12
        paperContainer.layer?.shadowOffset = CGSize(width: 0, height: 8)
        let paperBounds = CGRect(origin: .zero, size: paperSize)
        if paper.style.hasZigzagEdges && fullPaperHeight <= paperSize.height + 1 {
            paperContainer.layer?.shadowPath = ReceiptZigzagShape().path(in: paperBounds).cgPath
        } else if paper.style.cornerRadius > 0 {
            let r = min(paper.style.cornerRadius, min(paperSize.width, paperSize.height) / 2)
            paperContainer.layer?.shadowPath = CGPath(roundedRect: paperBounds, cornerWidth: r, cornerHeight: r, transform: nil)
        } else {
            paperContainer.layer?.shadowPath = CGPath(rect: paperBounds, transform: nil)
        }

        let contentView = AnyView(
            PaperSheetView(snapshot: paper.snapshot, width: paperSize.width, imageResolver: imageResolver)
                .environment(\.colorScheme, paper.style == .ink ? .dark : .light)
        )

        if fullPaperHeight > paperSize.height + 1 {
            let scroll = PaperScrollContainerView(
                rootView: contentView,
                contentSize: CGSize(width: paperSize.width, height: fullPaperHeight)
            )
            scroll.frame = NSRect(origin: .zero, size: paperSize)
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = paper.style.cornerRadius
            scroll.layer?.masksToBounds = true
            paperContainer.addSubview(scroll)
        } else {
            let host = FirstMouseHostingView(rootView: contentView)
            host.frame = NSRect(origin: .zero, size: paperSize)
            paperContainer.addSubview(host)
        }

        // Apply subtle permanent tilt matching the prototype
        if abs(paper.rotationDegrees) > 0.01 {
            let cx = paperSize.width / 2
            let cy = paperSize.height / 2
            let rad = CGFloat(paper.rotationDegrees) * .pi / 180.0
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DRotate(t, rad, 0, 0, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            paperContainer.layer?.transform = t
        }

        addSubview(paperContainer)

        // Hover-revealed circular × close button at top-right corner of the paper
        closeButton.frame = NSRect(
            x: Self.shadowPadX + paperSize.width - Self.closeButtonSize / 2 - 2,
            y: Self.shadowPadTop - Self.closeButtonSize / 2 + 2,
            width: Self.closeButtonSize,
            height: Self.closeButtonSize
        )
        closeButton.isBordered = false
        closeButton.title = "×"
        closeButton.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor(hex: 0x2A2723).cgColor
        closeButton.layer?.cornerRadius = Self.closeButtonSize / 2
        closeButton.layer?.shadowColor = NSColor.black.cgColor
        closeButton.layer?.shadowOpacity = 0.25
        closeButton.layer?.shadowRadius = 4
        closeButton.layer?.shadowOffset = CGSize(width: 0, height: 2)
        closeButton.layer?.shadowPath = CGPath(
            ellipseIn: CGRect(origin: .zero, size: CGSize(width: Self.closeButtonSize, height: Self.closeButtonSize)),
            transform: nil
        )
        closeButton.toolTip = closeTooltip
        closeButton.setAccessibilityLabel(closeTooltip)
        closeButton.target = self
        closeButton.action = #selector(closeButtonClicked)
        closeButton.alphaValue = 0
        closeButton.isHidden = true
        addSubview(closeButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: paperContainer.frame.union(closeButton.frame).insetBy(dx: -6, dy: -6),
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        setCloseButtonVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDraggingPaper else { return }
        setCloseButtonVisible(false)
    }

    func setCloseButtonVisible(_ visible: Bool) {
        if visible {
            closeButton.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                closeButton.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                closeButton.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.closeButton.alphaValue <= 0.01 else { return }
                    self.closeButton.isHidden = true
                }
            })
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if !closeButton.isHidden && closeButton.frame.contains(local) {
            return closeButton
        }
        if paperContainer.frame.contains(local) {
            // Return self so dragging anywhere on the paper works cleanly without stealing focus,
            // while scroll wheel events still bubble/route to the scroll view.
            return self
        }
        // Clicks in transparent shadow padding pass through to underlying windows!
        return nil
    }

    override func scrollWheel(with event: NSEvent) {
        if let scroll = paperContainer.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView {
            scroll.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelSystemDragIfNeeded()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        paperContainer.layer?.contentsScale = scale
        closeButton.layer?.contentsScale = scale
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard !closeButton.frame.contains(local) || closeButton.isHidden else { return }
        guard let window, !isDraggingPaper else { return }
        isDraggingPaper = true
        dragStartOrigin = window.frame.origin
        window.orderFrontRegardless()
        NSCursor.closedHand.push()
        pushedDragCursor = true
        startSystemDragCompletionMonitoring()
        // Async handoff to WindowServer: performDrag(with:) returns right away and mouseUp may not be sent.
        performDragHandler(window, event)
        if (pressedMouseButtonsProvider() & 1) == 0 {
            finishSystemDragIfNeeded(persist: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingPaper {
            finishSystemDragIfNeeded(persist: true)
        } else {
            super.mouseUp(with: event)
        }
    }

    private func startSystemDragCompletionMonitoring() {
        stopSystemDragCompletionMonitoring()
        let timer = Timer(
            timeInterval: 1.0 / 60.0,
            target: self,
            selector: #selector(handleDragMonitorTimerTick),
            userInfo: nil,
            repeats: true
        )
        timer.tolerance = 0.004
        // .common ensures ticks run during tracking/modal RunLoop modes as well as default mode.
        RunLoop.main.add(timer, forMode: .common)
        dragMonitorTimer = timer

        localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            self?.finishSystemDragIfNeeded(persist: true)
            return event
        }
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.finishSystemDragIfNeeded(persist: true)
        }
    }

    private func stopSystemDragCompletionMonitoring() {
        dragMonitorTimer?.invalidate()
        dragMonitorTimer = nil
        if let monitor = localMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseUpMonitor = nil
        }
        if let monitor = globalMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseUpMonitor = nil
        }
    }

    @objc private func handleDragMonitorTimerTick() {
        checkSystemDragCompletion()
    }

    func checkSystemDragCompletion() {
        guard isDraggingPaper else {
            stopSystemDragCompletionMonitoring()
            return
        }
        guard let window, window.isVisible else {
            cancelSystemDragIfNeeded()
            return
        }
        if (pressedMouseButtonsProvider() & 1) == 0 {
            finishSystemDragIfNeeded(persist: true)
        }
    }

    func cancelSystemDragIfNeeded() {
        finishSystemDragIfNeeded(persist: false)
    }

    func finishSystemDragIfNeeded(persist: Bool) {
        guard isDraggingPaper else { return }
        isDraggingPaper = false
        stopSystemDragCompletionMonitoring()
        if pushedDragCursor {
            pushedDragCursor = false
            NSCursor.pop()
        }
        if let window, let trackingRect = trackingArea?.rect {
            let mouseLocal = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if !trackingRect.contains(mouseLocal) {
                setCloseButtonVisible(false)
            }
        }
        if persist, let finalOrigin = window?.frame.origin {
            if abs(finalOrigin.x - dragStartOrigin.x) > 0.5
                || abs(finalOrigin.y - dragStartOrigin.y) > 0.5 {
                onDragFinished?(finalOrigin)
            }
            onDragEnded?()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func showInlineNotice(_ message: String) {
        noticeHideTask?.cancel()
        let pill = AnyView(PrintToastPillView(message: message))
        let host: NSHostingView<AnyView>
        if let existing = noticeHostingView {
            existing.rootView = pill
            host = existing
        } else {
            let created = NSHostingView(rootView: pill)
            addSubview(created)
            noticeHostingView = created
            host = created
        }
        let fit = host.fittingSize
        let width = min(fit.width, bounds.width - 8)
        let x = round((bounds.width - width) / 2)
        let y = max(6, round(paperContainer.frame.midY - fit.height / 2))
        host.frame = NSRect(x: x, y: y, width: width, height: fit.height)
        host.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            host.animator().alphaValue = 1
        }
        let hide = DispatchWorkItem { [weak host] in
            guard let host else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                host.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    host.isHidden = true
                }
            }
        }
        noticeHideTask = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: hide)
    }

    @objc private func closeButtonClicked() {
        onCloseRequested?()
    }
}

// MARK: - Pinned Papers Manager

@MainActor
final class PinnedPaperManager {
    static let pinnedPaperWidth: CGFloat = 244
    static let maxPinnedPaperHeight: CGFloat = 460

    let store: PinnedPaperStore
    private let settingsStore: AppSettingsStore
    private let imageStore: LocalImageStore
    private let allowsWindowPresentation: Bool
    private var windows: [UUID: PinnedPaperPanel] = [:]
    private var pendingReclampDisplays: [DisplayMetrics]?
    private(set) var lastErrorMessageForTesting: String?
    private(set) var dragFinalizeCountForTesting = 0

    init(
        store: PinnedPaperStore,
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        allowsWindowPresentation: Bool = true
    ) {
        self.store = store
        self.settingsStore = settingsStore
        self.imageStore = imageStore
        self.allowsWindowPresentation = allowsWindowPresentation
    }

    var activeWindowCount: Int {
        windows.count
    }

    func panelForTesting(id: UUID) -> PinnedPaperPanel? {
        windows[id]
    }

    func shadowOffsetsForTesting(id: UUID) -> (paper: CGSize, closeButton: CGSize)? {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView,
              let paperOffset = canvas.paperContainer.layer?.shadowOffset,
              let closeOffset = canvas.closeButton.layer?.shadowOffset else {
            return nil
        }
        return (paperOffset, closeOffset)
    }

    func setHoverCloseVisibleForTesting(id: UUID, visible: Bool) {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return }
        canvas.setCloseButtonVisible(visible)
    }

    func setPerformDragHandlerForTesting(id: UUID, handler: @escaping (NSWindow, NSEvent) -> Void) {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return }
        canvas.performDragHandler = handler
    }

    func setPressedMouseButtonsProviderForTesting(id: UUID, provider: @escaping () -> Int) {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return }
        canvas.pressedMouseButtonsProvider = provider
    }

    func isDraggingPaperForTesting(id: UUID) -> Bool {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return false }
        return canvas.isDraggingPaper
    }

    func isDragMonitorActiveForTesting(id: UUID) -> Bool {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return false }
        return canvas.isDragMonitorActiveForTesting
    }

    func hasPushedDragCursorForTesting(id: UUID) -> Bool {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return false }
        return canvas.hasPushedDragCursorForTesting
    }

    func hasShadowPathForTesting(id: UUID) -> Bool {
        guard let canvas = windows[id]?.contentView as? PinnedPaperCanvasView else { return false }
        return canvas.paperContainer.layer?.shadowPath != nil
    }

    func restoreAll(in displays: [DisplayMetrics]) {
        for paper in store.papers {
            presentWindow(for: paper, displays: displays)
        }
    }

    @discardableResult
    func pinOrThrow(
        snapshot: PaperSnapshot,
        on display: DisplayMetrics,
        suggestedScreenOrigin: CGPoint? = nil,
        allDisplays: [DisplayMetrics]
    ) throws -> PinnedPaper {
        let count = store.papers.count
        let rotation: Double = count.isMultiple(of: 2) ? 1.4 : -1.2
        let paperWidth = Self.pinnedPaperWidth
        let fullHeight = PrintPaperExporter.measurePaperHeight(
            snapshot: snapshot,
            width: paperWidth,
            imageResolver: PrintPaperExporter.imageResolver(imageStore: imageStore)
        )
        let visibleHeight = min(fullHeight, min(Self.maxPinnedPaperHeight, max(220, display.visibleFrame.height * 0.65)))
        let windowSize = CGSize(
            width: ceil(paperWidth + PinnedPaperCanvasView.shadowPadX * 2),
            height: ceil(visibleHeight + PinnedPaperCanvasView.shadowPadTop + PinnedPaperCanvasView.shadowPadBottom)
        )

        let cascadeX = CGFloat(count % 4) * 26
        let cascadeY = CGFloat(count % 4) * 28
        let rawOrigin: CGPoint
        if let suggested = suggestedScreenOrigin {
            rawOrigin = CGPoint(
                x: suggested.x - PinnedPaperCanvasView.shadowPadX + 48 + cascadeX,
                y: suggested.y - PinnedPaperCanvasView.shadowPadBottom - 16 - cascadeY
            )
        } else {
            rawOrigin = CGPoint(
                x: display.visibleFrame.maxX - windowSize.width - 36 - cascadeX,
                y: display.visibleFrame.maxY - windowSize.height - 36 - cascadeY
            )
        }

        let safeOrigin = PinnedPaperStore.clampedOrigin(rawOrigin, windowSize: windowSize, in: allDisplays)
        let paper = try store.pinOrThrow(
            snapshot: snapshot,
            origin: safeOrigin,
            rotationDegrees: rotation,
            scale: Double(paperWidth / PaperSheetView.defaultWidth),
            imageStore: imageStore
        )
        presentWindow(for: paper, displays: allDisplays, animatedEntrance: true)
        return paper
    }

    @discardableResult
    func pin(
        snapshot: PaperSnapshot,
        on display: DisplayMetrics,
        suggestedScreenOrigin: CGPoint? = nil,
        allDisplays: [DisplayMetrics]
    ) -> PinnedPaper {
        if let saved = try? pinOrThrow(
            snapshot: snapshot,
            on: display,
            suggestedScreenOrigin: suggestedScreenOrigin,
            allDisplays: allDisplays
        ) {
            return saved
        }
        return PinnedPaper(
            markdown: snapshot.markdown,
            createdAt: snapshot.createdAt,
            style: snapshot.style,
            origin: suggestedScreenOrigin ?? .zero,
            rotationDegrees: 0,
            fontStyle: snapshot.fontStyle
        )
    }

    func dismiss(id: UUID, animated: Bool = true) {
        do {
            try store.removeOrThrow(id: id)
        } catch {
            // Keep window open & show explicit user-facing notice when disk write fails!
            let message = settingsStore.strings.toastUnpinFailed
            lastErrorMessageForTesting = message
            if let canvas = windows[id]?.contentView as? PinnedPaperCanvasView {
                canvas.showInlineNotice(message)
            }
            return
        }
        guard let panel = windows.removeValue(forKey: id) else { return }
        if let canvas = panel.contentView as? PinnedPaperCanvasView {
            canvas.cancelSystemDragIfNeeded()
        }
        if animated && allowsWindowPresentation {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                (panel as NSWindow).animator().alphaValue = 0
            } completionHandler: { [weak panel] in
                Task { @MainActor [weak panel] in
                    panel?.orderOut(nil)
                    panel?.close()
                }
            }
        } else {
            panel.orderOut(nil)
            panel.close()
        }
    }

    @discardableResult
    func commitDragOriginForTesting(id: UUID, to newOrigin: CGPoint) -> Bool {
        commitDragOrigin(id: id, to: newOrigin)
    }

    @discardableResult
    private func commitDragOrigin(id: UUID, to newOrigin: CGPoint) -> Bool {
        dragFinalizeCountForTesting += 1
        let previousOrigin = store.papers.first(where: { $0.id == id })?.origin
        do {
            try store.updateOriginOrThrow(id: id, to: newOrigin)
            return true
        } catch {
            let message = settingsStore.strings.toastMoveSaveFailed
            lastErrorMessageForTesting = message
            if let panel = windows[id] {
                if let previousOrigin {
                    panel.setFrameOrigin(previousOrigin)
                }
                if let canvas = panel.contentView as? PinnedPaperCanvasView {
                    canvas.showInlineNotice(message)
                }
            }
            return false
        }
    }

    func reclampAllWindows(in displays: [DisplayMetrics]) {
        guard !displays.isEmpty else { return }
        let paperWidth = Self.pinnedPaperWidth
        let defaultWindowSize = CGSize(
            width: ceil(paperWidth + PinnedPaperCanvasView.shadowPadX * 2),
            height: 320
        )
        var deferred = false
        for paper in store.papers {
            let panel = windows[paper.id]
            if let canvas = panel?.contentView as? PinnedPaperCanvasView, canvas.isDraggingPaper {
                canvas.checkSystemDragCompletion()
                if canvas.isDraggingPaper {
                    deferred = true
                    continue
                }
            }
            let size = panel?.frame.size ?? defaultWindowSize
            let currentOrigin = panel?.frame.origin ?? paper.origin
            let clamped = PinnedPaperStore.clampedOrigin(currentOrigin, windowSize: size, in: displays)
            if abs(clamped.x - currentOrigin.x) > 0.5 || abs(clamped.y - currentOrigin.y) > 0.5 {
                panel?.setFrameOrigin(clamped)
                store.updateOrigin(id: paper.id, to: clamped)
            }
        }
        if deferred {
            pendingReclampDisplays = displays
        }
    }

    private func flushPendingReclampIfIdle() {
        guard let displays = pendingReclampDisplays else { return }
        let anyDragging = windows.values.contains { ($0.contentView as? PinnedPaperCanvasView)?.isDraggingPaper == true }
        guard !anyDragging else { return }
        pendingReclampDisplays = nil
        reclampAllWindows(in: displays)
    }

    func closeAllWindowsWithoutDeleting() {
        pendingReclampDisplays = nil
        for (_, panel) in windows {
            if let canvas = panel.contentView as? PinnedPaperCanvasView {
                canvas.cancelSystemDragIfNeeded()
            }
            panel.orderOut(nil)
            panel.close()
        }
        windows.removeAll()
    }

    private func presentWindow(
        for paper: PinnedPaper,
        displays: [DisplayMetrics],
        animatedEntrance: Bool = false
    ) {
        guard allowsWindowPresentation else { return }
        if windows[paper.id] != nil { return }

        let paperWidth = Self.pinnedPaperWidth
        let resolver = store.imageResolver(for: paper)
        let fullHeight = PrintPaperExporter.measurePaperHeight(
            snapshot: paper.snapshot,
            width: paperWidth,
            imageResolver: resolver
        )
        let maxHeight = Self.maxPinnedPaperHeight
        let visibleHeight = min(fullHeight, maxHeight)
        let paperSize = CGSize(width: paperWidth, height: visibleHeight)

        let canvas = PinnedPaperCanvasView(
            paper: paper,
            paperSize: paperSize,
            fullPaperHeight: fullHeight,
            imageResolver: resolver,
            closeTooltip: settingsStore.strings.removePinnedPaper
        )
        canvas.onCloseRequested = { [weak self] in
            self?.dismiss(id: paper.id, animated: true)
        }
        canvas.onDragFinished = { [weak self] newOrigin in
            self?.commitDragOrigin(id: paper.id, to: newOrigin)
        }
        canvas.onDragEnded = { [weak self] in
            self?.flushPendingReclampIfIdle()
        }

        let clampedOrigin = PinnedPaperStore.clampedOrigin(
            paper.origin,
            windowSize: canvas.bounds.size,
            in: displays
        )
        let frame = NSRect(origin: clampedOrigin, size: canvas.bounds.size)
        let panel = PinnedPaperPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.delegate = panel
        panel.onWindowWillClose = { [weak canvas] in
            canvas?.cancelSystemDragIfNeeded()
        }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = canvas
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        if animatedEntrance,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let canvasLayer = canvas.layer {
            let cx = canvas.bounds.midX
            let cy = canvas.bounds.midY
            var startTransform = CATransform3DIdentity
            startTransform = CATransform3DTranslate(startTransform, cx, cy, 0)
            startTransform = CATransform3DScale(startTransform, 0.95, 0.95, 1)
            startTransform = CATransform3DTranslate(startTransform, -cx, -cy, 0)

            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = NSValue(caTransform3D: startTransform)
            scaleAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            scaleAnim.duration = 0.18
            scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

            let fadeAnim = CABasicAnimation(keyPath: "opacity")
            fadeAnim.fromValue = 0.0
            fadeAnim.toValue = 1.0
            fadeAnim.duration = 0.16
            fadeAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

            canvasLayer.add(scaleAnim, forKey: "pinnedPaperEntranceScale")
            canvasLayer.add(fadeAnim, forKey: "pinnedPaperEntranceFade")
        }
        windows[paper.id] = panel
    }
}
