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

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        targetFrame ?? super.constrainFrameRect(frameRect, to: screen)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.keyCode == 53 {
            onEscape?()
            return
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
    let sheetTransformView = FlippedContainerView()
    let actionBarContainer = FlippedContainerView()
    let toastContainer = FlippedContainerView()

    var hitTestTargetViews: [NSView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        laneClipView.wantsLayer = true
        laneClipView.layer?.backgroundColor = NSColor.clear.cgColor
        laneClipView.layer?.masksToBounds = true

        sheetTransformView.wantsLayer = true
        sheetTransformView.layer?.backgroundColor = NSColor.clear.cgColor
        sheetTransformView.layer?.masksToBounds = false

        actionBarContainer.wantsLayer = true
        actionBarContainer.layer?.backgroundColor = NSColor.clear.cgColor
        actionBarContainer.layer?.masksToBounds = false

        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.clear.cgColor
        toastContainer.layer?.masksToBounds = false

        laneClipView.addSubview(sheetTransformView)
        addSubview(laneClipView)
        addSubview(slotView)
        addSubview(actionBarContainer)
        addSubview(toastContainer)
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

// MARK: - Print Preview Controller

@MainActor
final class PrintPreviewController: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let settingsStore: AppSettingsStore
    private let imageStore: LocalImageStore
    private let allowsWindowPresentation: Bool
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
    private var slotStartTask: DispatchWorkItem?
    private var toastHideTask: DispatchWorkItem?
    private var activeShareExport: PrintPaperExporter.RenderedExport?
    private var activeShareTempURL: URL?
    private var customSaveService: NSSharingService?
    private var exportTask: Task<Void, Never>?
    private(set) var lastToastMessageForTesting: String?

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
    var sheetFrameInStageForTesting: CGRect? { stageView?.sheetTransformView.frame }
    var isActionBarVisibleForTesting: Bool {
        guard let bar = stageView?.actionBarContainer else { return false }
        return !bar.isHidden && bar.alphaValue > 0.01
    }

    /// Triggers the slot-retract and settle transitions deterministically for unit tests
    /// without waiting for live timers.
    func applyTransitionStateForTesting(from previousPhase: PrintFeedPhase) {
        guard let m = motion else { return }
        if previousPhase != .tearing && (m.phase == .tearing || m.phase == .settled) {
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
        reduceMotionProvider: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.settingsStore = settingsStore
        self.imageStore = imageStore
        self.allowsWindowPresentation = allowsWindowPresentation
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

        let style = settingsStore.printPaperStyle
        let snapshot = PaperSnapshot(markdown: markdown, createdAt: createdAt, style: style)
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
        var feedMotion = PrintFeedMotion(paperHeight: viewportHeight, reduceMotion: reduceMotion)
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

        // Sheet transform container (top-center anchor for natural tilt on tear-off)
        stage.sheetTransformView.frame = NSRect(
            x: laneX,
            y: 0,
            width: PaperSheetView.defaultWidth,
            height: viewportHeight
        )
        configureSheetShadow(on: stage.sheetTransformView)
        buildPaperView(in: stage.sheetTransformView, snapshot: snapshot, viewportSize: paperViewportSize, fullHeight: measuredHeight)

        // Action bar below settled paper
        rebuildActionBar(in: stage, style: style)
        stage.actionBarContainer.alphaValue = 0
        stage.actionBarContainer.isHidden = true

        stage.hitTestTargetViews = [stage.sheetTransformView, stage.actionBarContainer]

        self.panel = previewPanel
        self.stageView = stage

        previewPanel.setFrame(panelFrame, display: true)

        if reduceMotion {
            feedMotion.start()
            self.motion = feedMotion
            stage.laneClipView.layer?.masksToBounds = false
            applyMotionTransform(feedMotion)
            showActionBar(animated: false)
            previewPanel.alphaValue = 0
            previewPanel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                previewPanel.animator().alphaValue = 1
            }
            return
        }

        // Start hidden inside the slot, then widen slot -> begin 2.5s line-by-line feed
        stage.laneClipView.layer?.masksToBounds = true
        applyMotionTransform(feedMotion)
        previewPanel.alphaValue = 1
        previewPanel.makeKeyAndOrderFront(nil)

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
        let savedTransform = stage.sheetTransformView.layer?.transform ?? CATransform3DIdentity
        stage.sheetTransformView.layer?.transform = CATransform3DIdentity
        let laneX = round((stage.bounds.width - PaperSheetView.defaultWidth) / 2)
        stage.sheetTransformView.frame = NSRect(x: laneX, y: 0, width: PaperSheetView.defaultWidth, height: viewportHeight)
        buildPaperView(in: stage.sheetTransformView, snapshot: updated, viewportSize: paperViewportSize, fullHeight: measuredHeight)
        stage.sheetTransformView.layer?.transform = savedTransform
        CATransaction.commit()

        rebuildActionBar(in: stage, style: nextStyle)
        positionActionBar(in: stage)
    }

    func dismiss(animated: Bool = true) {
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
            activePanel.animator().alphaValue = 0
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
        let link = previewPanel.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        guard var m = motion else {
            stopDisplayLink()
            return
        }
        let dt: TimeInterval
        if let last = lastDisplayLinkTimestamp {
            dt = link.timestamp - last
        } else {
            let est = link.targetTimestamp - link.timestamp
            dt = (est > 0 && est <= PrintFeedMotion.maxStepDt) ? est : (1.0 / 60.0)
        }
        lastDisplayLinkTimestamp = link.timestamp

        let previousPhase = m.phase
        let settled = m.step(dt: dt)
        motion = m

        // When transitioning from pauseBeforeTear -> tearing, release top clip & retract slot!
        if previousPhase != .tearing && m.phase == .tearing {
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
        guard let sheetView = stageView?.sheetTransformView, let layer = sheetView.layer else { return }
        let bounds = sheetView.bounds
        // Pivot at top-center (matching prototype's transform-origin: 50% 0)
        let centerX = bounds.width / 2
        let radians = m.rotationDegrees * .pi / 180.0

        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, centerX, m.paperTranslationY, 0)
        transform = CATransform3DRotate(transform, radians, 0, 0, 1)
        transform = CATransform3DTranslate(transform, -centerX, 0, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = transform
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

    private func configureSheetShadow(on view: NSView) {
        guard let layer = view.layer else { return }
        layer.shadowColor = NSColor(hex: 0x281E0F).cgColor
        layer.shadowOpacity = 0.24
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 10)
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
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                stage.actionBarContainer.animator().alphaValue = 1
            }
        } else {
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

    private func renderCurrentExport() -> PrintPaperExporter.RenderedExport? {
        guard let snapshot = currentSnapshot else { return nil }
        return PrintPaperExporter.renderExport(
            snapshot: snapshot,
            imageResolver: PrintPaperExporter.imageResolver(imageStore: imageStore)
        )
    }

    private func handleCopyImage() {
        guard let snapshot = currentSnapshot else {
            showToast(settingsStore.strings.toastCopyFailed)
            return
        }
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let export = await PrintPaperExporter.renderExportAsync(snapshot: snapshot, imageResolver: resolver)
            guard !Task.isCancelled else { return }
            guard let export else {
                self.showToast(self.settingsStore.strings.toastCopyFailed)
                return
            }
            let ok = PrintPaperExporter.copyToPasteboard(export)
            self.showToast(ok ? self.settingsStore.strings.toastImageCopied : self.settingsStore.strings.toastCopyFailed)
        }
    }

    private func handleShareMenu() {
        guard let snapshot = currentSnapshot, let stage = stageView else {
            showToast(settingsStore.strings.toastShareFailed)
            return
        }
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self, weak stage] in
            guard let self, let stage else { return }
            let export = await PrintPaperExporter.renderExportAsync(snapshot: snapshot, imageResolver: resolver)
            guard !Task.isCancelled else { return }
            guard let export, let tempURL = PrintPaperExporter.writeTemporaryPNG(export) else {
                self.showToast(self.settingsStore.strings.toastShareFailed)
                return
            }
            // Remove any prior unused temp file before replacing
            if let prior = self.activeShareTempURL, prior != tempURL {
                try? FileManager.default.removeItem(at: prior)
            }
            self.activeShareExport = export
            self.activeShareTempURL = tempURL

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
            // User cancelled picker: release export cache and delete temp file immediately.
            cleanupActiveShareTempFile(immediate: true)
            activeShareExport = nil
            customSaveService = nil
            return
        }
        if service === customSaveService {
            // Custom save handler will clean up after save panel completes.
            return
        }
        // System service chosen: attach delegate for completion/failure cleanup and release cached bitmap memory.
        service.delegate = self
        activeShareExport = nil
        customSaveService = nil
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        // Delay temp file removal slightly so async recipients (AirDrop/Mail/WeChat) finish reading.
        cleanupActiveShareTempFile(immediate: false)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        cleanupActiveShareTempFile(immediate: true)
        showToast(settingsStore.strings.toastShareFailed)
    }

    private func cleanupActiveShareTempFile(immediate: Bool) {
        guard let url = activeShareTempURL else { return }
        activeShareTempURL = nil
        if immediate {
            try? FileManager.default.removeItem(at: url)
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func setActiveShareTempURLForTesting(_ url: URL?) {
        activeShareTempURL = url
    }

    private func presentSaveImagePanel() {
        defer {
            cleanupActiveShareTempFile(immediate: true)
            activeShareExport = nil
            customSaveService = nil
        }
        guard let snapshot = currentSnapshot,
              let export = activeShareExport ?? renderCurrentExport() else {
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
final class PinnedPaperPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Allow free movement across displays without forcing into menu bar constraints.
        frameRect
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
    private var trackingArea: NSTrackingArea?
    private var isDraggingPaper = false
    private var dragStartScreenPoint: NSPoint = .zero
    private var dragStartWindowOrigin: NSPoint = .zero

    var onCloseRequested: (() -> Void)?
    var onDragFinished: ((NSPoint) -> Void)?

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
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        paperContainer.frame = NSRect(
            x: Self.shadowPadX,
            y: Self.shadowPadTop,
            width: paperSize.width,
            height: paperSize.height
        )
        paperContainer.wantsLayer = true
        paperContainer.layer?.backgroundColor = NSColor.clear.cgColor
        paperContainer.layer?.masksToBounds = false
        paperContainer.layer?.shadowColor = NSColor(hex: 0x281E0F).cgColor
        paperContainer.layer?.shadowOpacity = 0.24
        paperContainer.layer?.shadowRadius = 12
        paperContainer.layer?.shadowOffset = CGSize(width: 0, height: 8)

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

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard !closeButton.frame.contains(local) || closeButton.isHidden else { return }
        guard let window else { return }
        isDraggingPaper = true
        dragStartScreenPoint = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
        window.orderFrontRegardless()
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingPaper, let window else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartScreenPoint.x
        let dy = current.y - dragStartScreenPoint.y
        window.setFrameOrigin(NSPoint(
            x: round(dragStartWindowOrigin.x + dx),
            y: round(dragStartWindowOrigin.y + dy)
        ))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingPaper else { return }
        isDraggingPaper = false
        NSCursor.pop()
        if let origin = window?.frame.origin {
            onDragFinished?(origin)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        presentWindow(for: paper, displays: allDisplays)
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
            rotationDegrees: 0
        )
    }

    func dismiss(id: UUID, animated: Bool = true) {
        do {
            try store.removeOrThrow(id: id)
        } catch {
            // Keep window open if removing from disk failed so user doesn't silently lose sync.
            return
        }
        guard let panel = windows.removeValue(forKey: id) else { return }
        if animated && allowsWindowPresentation {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                panel.animator().alphaValue = 0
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

    func reclampAllWindows(in displays: [DisplayMetrics]) {
        guard !displays.isEmpty else { return }
        let paperWidth = Self.pinnedPaperWidth
        let defaultWindowSize = CGSize(
            width: ceil(paperWidth + PinnedPaperCanvasView.shadowPadX * 2),
            height: 320
        )
        for paper in store.papers {
            let panel = windows[paper.id]
            let size = panel?.frame.size ?? defaultWindowSize
            let currentOrigin = panel?.frame.origin ?? paper.origin
            let clamped = PinnedPaperStore.clampedOrigin(currentOrigin, windowSize: size, in: displays)
            if abs(clamped.x - currentOrigin.x) > 0.5 || abs(clamped.y - currentOrigin.y) > 0.5 {
                panel?.setFrameOrigin(clamped)
                store.updateOrigin(id: paper.id, to: clamped)
            }
        }
    }

    func closeAllWindowsWithoutDeleting() {
        for (_, panel) in windows {
            panel.orderOut(nil)
            panel.close()
        }
        windows.removeAll()
    }

    private func presentWindow(for paper: PinnedPaper, displays: [DisplayMetrics]) {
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
            self?.store.updateOrigin(id: paper.id, to: newOrigin)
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
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = canvas
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        windows[paper.id] = panel
    }
}
