import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
final class NotchPanel: NSPanel, NSWindowDelegate {
    var onTriggerClick: ((NSEvent) -> Bool)?
    private var editorUndoManager = UndoManager()

    convenience init(previous: NotchPanel? = nil) {
        self.init(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        if let previous { editorUndoManager = previous.editorUndoManager }
        delegate = self
    }

    private static let maxPlacementCorrectionAttempts = 3

    private var notchFrame: NSRect?
    private var placementCheckPending = false
    private var placementCorrectionAttempts = 0
    private(set) var placementGeneration: UInt64 = 0
    var isPinnedFloating = false
    var isDraggingFloatingWindow = false
    var allowsOffscreenPlacement = false
    var pinnedMinSize: NSSize = .zero
    var pinnedMaxSize: NSSize = .zero
    var isProgrammaticResize = false
    private(set) var isUserLiveResizing = false
    var onUserResize: ((NSSize) -> Void)?
    var onWindowDidMove: (() -> Void)?
    var onWindowWillClose: (() -> Void)?
    #if DEBUG
    var onSetFrameForTesting: ((NSRect) -> Void)?
    #endif

    override var minSize: NSSize {
        get {
            guard isPinnedFloating else { return super.minSize }
            let base = super.minSize
            return NSSize(
                width: max(base.width, pinnedMinSize.width),
                height: max(base.height, pinnedMinSize.height)
            )
        }
        set {
            if isPinnedFloating {
                super.minSize = NSSize(
                    width: max(newValue.width, pinnedMinSize.width),
                    height: max(newValue.height, pinnedMinSize.height)
                )
            } else {
                super.minSize = newValue
            }
        }
    }

    override var contentMinSize: NSSize {
        get {
            guard isPinnedFloating else { return super.contentMinSize }
            let base = super.contentMinSize
            return NSSize(
                width: max(base.width, pinnedMinSize.width),
                height: max(base.height, pinnedMinSize.height)
            )
        }
        set {
            if isPinnedFloating {
                super.contentMinSize = NSSize(
                    width: max(newValue.width, pinnedMinSize.width),
                    height: max(newValue.height, pinnedMinSize.height)
                )
            } else {
                super.contentMinSize = newValue
            }
        }
    }

    override var maxSize: NSSize {
        get {
            guard isPinnedFloating, pinnedMaxSize.width > 0, pinnedMaxSize.height > 0 else {
                return super.maxSize
            }
            let base = super.maxSize
            return NSSize(
                width: min(base.width, pinnedMaxSize.width),
                height: min(base.height, pinnedMaxSize.height)
            )
        }
        set {
            if isPinnedFloating, pinnedMaxSize.width > 0, pinnedMaxSize.height > 0 {
                super.maxSize = NSSize(
                    width: min(newValue.width, pinnedMaxSize.width),
                    height: min(newValue.height, pinnedMaxSize.height)
                )
            } else {
                super.maxSize = newValue
            }
        }
    }

    override var contentMaxSize: NSSize {
        get {
            guard isPinnedFloating, pinnedMaxSize.width > 0, pinnedMaxSize.height > 0 else {
                return super.contentMaxSize
            }
            let base = super.contentMaxSize
            return NSSize(
                width: min(base.width, pinnedMaxSize.width),
                height: min(base.height, pinnedMaxSize.height)
            )
        }
        set {
            if isPinnedFloating, pinnedMaxSize.width > 0, pinnedMaxSize.height > 0 {
                super.contentMaxSize = NSSize(
                    width: min(newValue.width, pinnedMaxSize.width),
                    height: min(newValue.height, pinnedMaxSize.height)
                )
            } else {
                super.contentMaxSize = newValue
            }
        }
    }

    func prepareAnimatedNotchPlacement(_ frame: NSRect) -> UInt64 {
        notchFrame = frame
        placementCorrectionAttempts = 0
        placementGeneration &+= 1
        return placementGeneration
    }

    func placeAtNotch(_ frame: NSRect, animated: Bool = false, duration: TimeInterval = 0.12) {
        notchFrame = frame
        placementCorrectionAttempts = 0
        placementGeneration &+= 1
        let expectedGeneration = placementGeneration
        if animated {
            isProgrammaticResize = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                (self as NSWindow).animator().setFrame(frame, display: true)
            } completionHandler: { [weak self] in
                let finish: @MainActor () -> Void = {
                    guard let self, self.placementGeneration == expectedGeneration else { return }
                    self.isProgrammaticResize = false
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated(finish) }
                }
            }
        } else {
            let wasProgrammatic = isProgrammaticResize
            isProgrammaticResize = true
            setFrame(frame, display: true)
            isProgrammaticResize = wasProgrammatic
        }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if isPinnedFloating {
            if isDraggingFloatingWindow || allowsOffscreenPlacement {
                return clampedFrameIfPinned(frameRect)
            }
            return clampedFrameIfPinned(super.constrainFrameRect(frameRect, to: screen))
        }
        // A notch overlay deliberately occupies the menu bar area, including in full screen.
        return notchFrame ?? super.constrainFrameRect(frameRect, to: screen)
    }

    // Must use Objective-C dynamic dispatch (`dynamic`): AppKit's `animator()` returns an
    // `_NSObjectAnimator` proxy (`NSProxy`), not a `NotchPanel`, even though Swift types it as `Self`.
    // Without `dynamic`, Release whole-module optimization on this `final` class devirtualizes and
    // inlines `setFrame`, reading `NotchPanel` ivars directly from the proxy's memory and crashing.
    override dynamic func setFrame(_ frameRect: NSRect, display flag: Bool) {
        #if DEBUG
        onSetFrameForTesting?(frameRect)
        #endif
        super.setFrame(clampedFrameIfPinned(frameRect), display: flag)
    }

    override dynamic func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        #if DEBUG
        onSetFrameForTesting?(frameRect)
        #endif
        super.setFrame(clampedFrameIfPinned(frameRect), display: displayFlag, animate: animateFlag)
    }

    override dynamic func setContentSize(_ size: NSSize) {
        if isPinnedFloating {
            super.setContentSize(Self.clampedFloatingSize(size, minSize: effectivePinnedMinSize, maxSize: effectivePinnedMaxSize))
        } else {
            super.setContentSize(size)
        }
    }

    private var effectivePinnedMinSize: NSSize {
        NSSize(
            width: max(super.minSize.width, pinnedMinSize.width),
            height: max(super.minSize.height, pinnedMinSize.height)
        )
    }

    private var effectivePinnedMaxSize: NSSize {
        if pinnedMaxSize.width > 0, pinnedMaxSize.height > 0 {
            return pinnedMaxSize
        }
        return super.maxSize
    }

    private func clampedFrameIfPinned(_ rect: NSRect) -> NSRect {
        guard isPinnedFloating else { return rect }
        let clampedSize = Self.clampedFloatingSize(
            rect.size,
            minSize: effectivePinnedMinSize,
            maxSize: effectivePinnedMaxSize
        )
        guard abs(clampedSize.width - rect.width) > 0.01 || abs(clampedSize.height - rect.height) > 0.01 else {
            return rect
        }
        var adjusted = rect
        if abs(clampedSize.width - rect.width) > 0.01 {
            // Keep right edge anchored when user drags the left edge past minWidth.
            if abs(rect.maxX - frame.maxX) <= 2 && rect.minX > frame.minX {
                adjusted.origin.x = rect.maxX - clampedSize.width
            }
            adjusted.size.width = clampedSize.width
        }
        if abs(clampedSize.height - rect.height) > 0.01 {
            // Keep top edge anchored when user drags the bottom edge past minHeight.
            if abs(rect.maxY - frame.maxY) <= 2 && rect.minY > frame.minY {
                adjusted.origin.y = rect.maxY - clampedSize.height
            }
            adjusted.size.height = clampedSize.height
        }
        return adjusted
    }

    @objc func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard isPinnedFloating else { return frameSize }
        return Self.clampedFloatingSize(
            frameSize,
            minSize: effectivePinnedMinSize,
            maxSize: effectivePinnedMaxSize
        )
    }

    static func clampedFloatingSize(
        _ proposed: NSSize,
        minSize: NSSize,
        maxSize: NSSize
    ) -> NSSize {
        let clampedWidth = min(
            max(proposed.width, minSize.width),
            maxSize.width > 0 ? maxSize.width : proposed.width
        )
        let clampedHeight = min(
            max(proposed.height, minSize.height),
            maxSize.height > 0 ? maxSize.height : proposed.height
        )
        return NSSize(width: clampedWidth, height: clampedHeight)
    }

    func windowDidMove(_ notification: Notification) {
        if isPinnedFloating {
            onWindowDidMove?()
            return
        }
        checkPlacementAfterLayout()
    }

    func windowWillClose(_ notification: Notification) {
        onWindowWillClose?()
    }
    func windowWillStartLiveResize(_ notification: Notification) {
        isUserLiveResizing = true
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        isUserLiveResizing = false
    }

    func windowDidResize(_ notification: Notification) {
        if isPinnedFloating {
            let clamped = clampedFrameIfPinned(frame)
            if abs(clamped.width - frame.width) > 0.5 || abs(clamped.height - frame.height) > 0.5 {
                let wasProgrammatic = isProgrammaticResize
                isProgrammaticResize = true
                super.setFrame(clamped, display: true)
                isProgrammaticResize = wasProgrammatic
            }
            if !isProgrammaticResize {
                onUserResize?(frame.size)
            }
            return
        }
        guard !isProgrammaticResize else { return }
        checkPlacementAfterLayout()
    }

    private var needsPlacementCorrection: Bool {
        guard !isPinnedFloating, let notchFrame else { return false }
        // The window server may round fractional origins to the nearest pixel.
        return abs(frame.midX - notchFrame.midX) > 0.5
            || abs(frame.maxY - notchFrame.maxY) > 0.5
            || abs(frame.width - notchFrame.width) > 0.5
            || abs(frame.height - notchFrame.height) > 0.5
    }

    private func checkPlacementAfterLayout() {
        guard !placementCheckPending,
              placementCorrectionAttempts < Self.maxPlacementCorrectionAttempts,
              needsPlacementCorrection else { return }
        placementCheckPending = true
        placementCorrectionAttempts += 1
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.placementCheckPending = false }
            // A display change or file drag may have selected a new frame in the meantime.
            guard self.needsPlacementCorrection, let target = self.notchFrame else { return }
            self.setFrame(target, display: true)
        }
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { editorUndoManager }

    var onInterceptMouseDown: ((NSEvent) -> Bool)?
    var onMouseEvent: ((NSEvent) -> Void)?
    var onScrollWheel: ((NSEvent) -> Bool)?
    var onEscape: (() -> Bool)?
    var onNoteKey: ((NSEvent) -> Bool)?
    var allowsKeyActivation = false

    override var canBecomeKey: Bool { allowsKeyActivation }
    override var canBecomeMain: Bool { allowsKeyActivation && !styleMask.contains(.nonactivatingPanel) }

    override func sendEvent(_ event: NSEvent) {
        if (event.type == .leftMouseDown || event.type == .rightMouseDown),
           onInterceptMouseDown?(event) == true {
            return
        }
        if event.type == .leftMouseDown, onTriggerClick?(event) == true { return }
        if event.type == .scrollWheel, onScrollWheel?(event) == true { return }
        if event.type == .keyDown, onNoteKey?(event) == true { return }
        if event.type == .keyDown, event.keyCode == 53 {
            let isComposingText = (firstResponder as? NSTextView)?.hasMarkedText() == true
            if !isComposingText, onEscape?() == true {
                return
            }
        }

        if event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp {
            onMouseEvent?(event)
        }

        super.sendEvent(event)
    }
}

@MainActor
class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Fixed-frame right-edge slide host container.
///
/// The outer view clips strictly to its bounds (flush with `display.frame.maxX`),
/// while `slideContentView` carries the SwiftUI panel and a precomputed GPU shadow
/// path and translates horizontally via `CALayer.transform` with zero per-frame
/// `NSWindow.setFrame` calls.
@MainActor
final class EdgeSlideContainerView: NSView {
    let slideContentView: NSView
    let hostingView: FirstMouseHostingView<NotebookView>
    private(set) var leadingShadowInset: CGFloat = 0
    private(set) var verticalShadowInset: CGFloat = 0
    private(set) var currentTranslationX: CGFloat = 0
    private var isEdgeShadowEnabled = false
    private var isDarkTheme = true

    init(hostingView: FirstMouseHostingView<NotebookView>) {
        self.hostingView = hostingView
        self.slideContentView = NSView(frame: .zero)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]

        slideContentView.wantsLayer = true
        slideContentView.layer?.masksToBounds = false
        slideContentView.layer?.backgroundColor = NSColor.clear.cgColor

        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = []
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = true

        slideContentView.addSubview(hostingView)
        addSubview(slideContentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let peelSnapBackAnimationKey = "edgePeelSnapBack"
    private static let notchSuctionAnimationKey = "notchSuction"

    var currentLayerTransform: CATransform3D {
        slideContentView.layer?.transform ?? CATransform3DIdentity
    }

    var hasActivePeelSnapBackAnimation: Bool {
        slideContentView.layer?.animation(forKey: Self.peelSnapBackAnimationKey) != nil
    }

    func animateNotchSuction(duration: TimeInterval = 0.18) {
        guard let layer = slideContentView.layer else { return }
        let bounds = slideContentView.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        // Anchor suction toward top-center (non-flipped AppKit coordinates: top = maxY).
        let anchorX = bounds.midX
        let anchorY = bounds.maxY
        var target = CATransform3DIdentity
        target = CATransform3DTranslate(target, anchorX, anchorY, 0)
        target = CATransform3DScale(target, 0.42, 0.24, 1.0)
        target = CATransform3DTranslate(target, -anchorX, -anchorY, 0)

        let from = layer.presentation()?.transform ?? CATransform3DIdentity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.notchSuctionAnimationKey)
        layer.transform = target
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: target)
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        anim.isRemovedOnCompletion = true
        layer.add(anim, forKey: Self.notchSuctionAnimationKey)
    }

    func clearNotchSuctionAnimation() {
        guard let layer = slideContentView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.notchSuctionAnimationKey)
        if !CATransform3DEqualToTransform(layer.transform, CATransform3DIdentity) && currentTranslationX == 0 {
            layer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }

    func configureEdgeInsets(leading: CGFloat, vertical: CGFloat, layoutImmediately: Bool = true) {
        guard leadingShadowInset != leading || verticalShadowInset != vertical else { return }
        leadingShadowInset = leading
        verticalShadowInset = vertical
        needsLayout = true
        if layoutImmediately {
            layoutSubtreeIfNeeded()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        slideContentView.layer?.contentsScale = scale
        CATransaction.commit()
    }

    func applyEdgeShadow(enabled: Bool, isDark: Bool) {
        isEdgeShadowEnabled = enabled
        isDarkTheme = isDark
        guard let layer = slideContentView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if enabled {
            layer.shadowColor = isDark
                ? NSColor.black.cgColor
                : NSColor(hex: 0x2A2216).cgColor
            layer.shadowOpacity = isDark ? 0.36 : 0.16
            layer.shadowRadius = isDark ? 14 : 12
            layer.shadowOffset = CGSize(width: -4, height: -2)
            updateShadowPath()
        } else {
            layer.shadowOpacity = 0
            layer.shadowRadius = 0
            layer.shadowPath = nil
        }
        CATransaction.commit()
    }

    func setTranslationX(_ tx: CGFloat) {
        let resolved = abs(tx) <= 0.001 ? 0 : tx
        currentTranslationX = resolved
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slideContentView.layer?.removeAnimation(forKey: Self.peelSnapBackAnimationKey)
        if resolved == 0 {
            slideContentView.layer?.transform = CATransform3DIdentity
        } else {
            slideContentView.layer?.transform = CATransform3DMakeTranslation(resolved, 0, 0)
        }
        CATransaction.commit()
    }

    func animateSnapBackToZero(duration: TimeInterval = 0.16) {
        guard abs(currentTranslationX) > 0.5, let layer = slideContentView.layer else {
            setTranslationX(0)
            return
        }
        let fromTransform = layer.presentation()?.transform ?? CATransform3DMakeTranslation(currentTranslationX, 0, 0)
        currentTranslationX = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.peelSnapBackAnimationKey)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: fromTransform)
        anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        anim.isRemovedOnCompletion = true
        layer.add(anim, forKey: Self.peelSnapBackAnimationKey)
    }

    override func layout() {
        super.layout()
        let contentFrame = NSRect(
            x: leadingShadowInset,
            y: verticalShadowInset,
            width: max(0, bounds.width - leadingShadowInset),
            height: max(0, bounds.height - verticalShadowInset * 2)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let savedTransform = slideContentView.layer?.transform ?? CATransform3DIdentity
        slideContentView.layer?.transform = CATransform3DIdentity
        slideContentView.frame = contentFrame
        hostingView.frame = NSRect(origin: .zero, size: contentFrame.size)
        slideContentView.layer?.transform = savedTransform
        updateShadowPath()
        CATransaction.commit()
    }

    private func updateShadowPath() {
        guard let layer = slideContentView.layer, isEdgeShadowEnabled else { return }
        let rect = slideContentView.bounds
        guard rect.width > 1, rect.height > 1 else {
            layer.shadowPath = nil
            return
        }
        // Match NotebookView's edgeDockedShape: left corners 18pt, right edge flush 0pt.
        let r = min(18, rect.height / 2, rect.width / 2)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.minY + r),
            radius: r
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.minX + r, y: rect.maxY),
            radius: r
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        layer.shadowPath = path
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let activeRect = NSRect(
            x: leadingShadowInset + currentTranslationX,
            y: verticalShadowInset,
            width: max(0, bounds.width - leadingShadowInset),
            height: max(0, bounds.height - verticalShadowInset * 2)
        )
        guard activeRect.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

struct EdgeDockHandleHostView: View {
    @ObservedObject var focusTimer: FocusTimer
    @ObservedObject var drawerState: DrawerState
    @ObservedObject var settingsStore: AppSettingsStore

    private var visualSize: NSSize {
        if drawerState.isRightEdgeDockTargeted {
            return NotchGeometry.edgeHandlePreviewSize
        }
        return focusTimer.active
            ? NotchGeometry.edgeHandleTimingSize
            : NotchGeometry.edgeHandleIdleSize
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.clear
            EdgeDockHandleView(
                focusTimer: focusTimer,
                drawerState: drawerState,
                settingsStore: settingsStore
            )
            .frame(width: visualSize.width, height: visualSize.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}

/// Native `NSTrackingArea`-backed container for the widened right-edge handle hot zone.
/// Clips rightward retreat shifts cleanly at the display's right edge while waking
/// the controller only on true WindowServer enter/exit events.
@MainActor
final class EdgeHandleTrackingContainerView: NSView {
    let hostingView: TransparentHitHostingView<EdgeDockHandleHostView>
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    init(hostingView: TransparentHitHostingView<EdgeDockHandleHostView>) {
        self.hostingView = hostingView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]

        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = false
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setHorizontalShift(_ dx: CGFloat) {
        let resolved = abs(dx) <= 0.001 ? 0 : dx
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if resolved == 0 {
            hostingView.layer?.transform = CATransform3DIdentity
        } else {
            hostingView.layer?.transform = CATransform3DMakeTranslation(resolved, 0, 0)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let saved = hostingView.layer?.transform ?? CATransform3DIdentity
        hostingView.layer?.transform = CATransform3DIdentity
        hostingView.frame = bounds
        hostingView.layer?.transform = saved
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
class TransparentHitHostingView<Content: View>: FirstMouseHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        // SwiftUI may return nil when every rendered pixel is transparent.
        // Keep the panel's full compact frame interactive without drawing a background.
        return super.hitTest(point) ?? self
    }
}

@MainActor
final class CompactFileDropHostingView<Content: View>: TransparentHitHostingView<Content> {
    var onFileDragTargeted: ((Bool) -> Void)?
    var onFilesDropped: (([URL]) -> Bool)?
    var onHoverSignal: (() -> Void)?

    private var isFileDragTargeted = false
    private var trackingArea: NSTrackingArea?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL])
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
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverSignal?()
    }

    override func mouseExited(with event: NSEvent) {
        onHoverSignal?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard supportsFileURLs(sender.draggingPasteboard) else { return [] }
        setFileDragTargeted(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        supportsFileURLs(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setFileDragTargeted(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        setFileDragTargeted(false)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        supportsFileURLs(sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { setFileDragTargeted(false) }
        let urls = FileDropPasteboardReader.fileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        return onFilesDropped?(urls) ?? false
    }

    private func supportsFileURLs(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.fileURL]) != nil
    }

    private func setFileDragTargeted(_ isTargeted: Bool) {
        guard isFileDragTargeted != isTargeted else { return }
        isFileDragTargeted = isTargeted
        onFileDragTargeted?(isTargeted)
    }
}

@MainActor
struct FileDragTrackingState {
    private(set) var mouseDownLocation: NSPoint?
    private(set) var mouseDownPasteboardChangeCount: Int?
    private(set) var didReachActivationDistance = false

    mutating func mouseDown(at location: NSPoint, pasteboardChangeCount: Int) {
        mouseDownLocation = location
        mouseDownPasteboardChangeCount = pasteboardChangeCount
        didReachActivationDistance = false
    }

    mutating func mouseDragged(to location: NSPoint) {
        guard let mouseDownLocation else { return }
        if FileDragGesturePolicy.shouldBegin(from: mouseDownLocation, to: location) {
            didReachActivationDistance = true
        }
    }

    mutating func mouseUp() {
        mouseDownLocation = nil
        mouseDownPasteboardChangeCount = nil
        didReachActivationDistance = false
    }

    func shouldTreatAsFileDrag(
        at point: NSPoint,
        isLeftMouseButtonDown: Bool,
        pasteboard: NSPasteboard,
        fileDropFrame: NSRect
    ) -> Bool {
        guard isLeftMouseButtonDown,
              didReachActivationDistance,
              let mouseDownPasteboardChangeCount,
              NotchGeometry.containsPoint(point, in: fileDropFrame, inclusiveMaxEdge: true),
              pasteboard.changeCount != mouseDownPasteboardChangeCount,
              FileDropPasteboardReader.containsFileURLs(pasteboard) else {
            return false
        }

        return true
    }
}

@MainActor
final class NotchPanelController: NSObject {
    private let store: NoteStore
    let goalStore: GoalStore
    private let settingsStore: AppSettingsStore
    private let nowProvider: () -> Date
    private let reduceMotionProvider: () -> Bool
    private let imageStore: LocalImageStore
    private let fileShelfStore: FileShelfStore
    let workspaceState = NotebookWorkspaceState()
    let drawerState: DrawerState
    private let editorInteractionState: EditorInteractionState
    private let slashSession: SlashCommandSession
    let slashPopupController: SlashCommandPopupController
    private let hotPanel: NotchPanel
    private(set) var drawerPanel: NotchPanel
    private let edgeHandlePanel: NotchPanel
    private var replaceDrawerBeforeOpening = false
    private var renewDrawerAfterOutsideClick = false
    private var suppressHoverUntilExit = false
    // Only mouse events participate in deduplication. A Space notification can
    // be delivered after the user has already clicked in the destination Space.
    private var lastTriggerEvent: TimeInterval = -.infinity
    // A click swallowed by the Space transition can be seen by Quartz before
    // AppKit delivers it to a window. Keep one opening intent through landing.
    private struct OpeningClick {
        let time: TimeInterval
        var needsLanding = true
        var confirmedAtNotch = false
        var lastDisplacedAt: TimeInterval?
    }
    private var pendingOpeningClick: OpeningClick?
    private var fullScreenSource: (id: CGWindowID, owner: pid_t)?
    private var nextSourceCheck: TimeInterval = 0
    private var lastTriggerProbe: TimeInterval = -.infinity
    private var previousPointer: NSPoint?
    private var lastOutsideDown: TimeInterval = -.infinity
    private var lastPolledDown: TimeInterval = -.infinity
    private var previousDownCount = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
    private var presentationGeneration = 0
    private var ipcServer: NotchNotesIPCServer?
    private var hostingView: NSHostingView<NotebookView>?
    private var edgeSlideContainerView: EdgeSlideContainerView?
    private var hotHostingView: CompactFileDropHostingView<CompactNotchView>?
    private var edgeHandleContainerView: EdgeHandleTrackingContainerView?
    private var lastBuiltDrawerLayout: NotchLayout?
    private var lastBuiltHotLayout: NotchLayout?
    private var mousePollingTimer: Timer?
    private var globalMouseDownMonitor: Any?
    private var globalMouseDragMonitor: Any?
    private var globalMouseUpMonitor: Any?
    private var edgeGlobalMouseMovedMonitor: Any?
    private var edgeLocalMouseMovedMonitor: Any?
    private var notchGlobalMouseMovedMonitor: Any?
    private var notchLocalMouseMovedMonitor: Any?
    private var coalescedMouseMoveTask: DispatchWorkItem?
    private var lastProcessedMouseMoveTime: TimeInterval = -.infinity
    private var cachedActiveHotDisplayFrame: NSRect?
    private var pendingPointerReevaluationTask: DispatchWorkItem?
    private var fileDragReleaseGraceDeadline: TimeInterval?
    private static let mouseMoveTopBandMargin: CGFloat = 96
    private static let mouseMoveCoalesceInterval: TimeInterval = 1.0 / 60.0
    private var edgeDisplayLink: CADisplayLink?
    private var lastEdgeDisplayLinkTimestamp: CFTimeInterval?
    private var rightEdgeMotion = RightEdgeDockMotion()
    private var suppressEdgeHoverReopenUntilExit = false
    private var activeEdgeCollapseReason: RightEdgeCollapseReason = .hoverLeave
    private var isPointerInsideEdgeHandleTrackingArea = false
    private var cachedDisplays: [DisplayMetrics]?
    private var fullScreenCheckGeneration = 0
    private var fullScreenRecoveryTimer: Timer?
    private var fullScreenSourceTimer: Timer?
    private var isSystemAsleep = false
    var simulatesLiveEdgeAnimationForTesting = false
    private(set) var isExpanded = false
    private var activeExpandedDisplayID: CGDirectDisplayID?
    private var activeHotDisplayID: CGDirectDisplayID?
    private var isRevealedForFileDrag = false
    private var isHotPanelExpandedForFileDrop = false
    private var fileDragTrackingState = FileDragTrackingState()
    private var activeMenuTrackingCount = 0
    private var collapseTask: DispatchWorkItem?
    private var activationRetry: DispatchWorkItem?
    private var settingsCancellables = Set<AnyCancellable>()
    private var floatingAutoFitPending = false
    private var autoGrowGeneration = 0
    private var pendingAutoGrowAllowShrink = true
    private var pendingAutoGrowEnsureCaret = false
    private var lastAutoGrowTimestamp: TimeInterval = 0
    private var floatingWidth: CGFloat = NotchPanelController.floatingDefaultWidth
    private var hasManualFloatingHeight = false
    private var manualFloatingBaselineHeight: CGFloat?
    private struct WindowDragSession {
        enum Origin {
            case dockedNotch(pendingNotchToggle: (point: NSPoint, timestamp: TimeInterval)?)
            case floating
            case rightEdgeRevealed(displayID: CGDirectDisplayID)
        }
        var origin: Origin
        let startPointer: NSPoint
        var dragAnchorOffset: NSPoint
        var isDetached: Bool
        var hasClearedNotchAfterDetach: Bool
        var maxDownwardPull: CGFloat
        var drivenByTopBar: Bool = false
    }
    private var dragSession: WindowDragSession? {
        didSet {
            syncWindowDraggingVisualState()
        }
    }
    private var isNativeWindowDragging = false
    var nativeWindowDragHandlerForTesting: ((NSWindow, NSEvent) -> Void)?
    private(set) var floatingDragFinalizeCountForTesting = 0
    private var noteSwipeStateMachine = NoteSwipeStateMachine()
    private var didEmitSwipeBoundaryHaptic = false
    let notePageSnapshotCache = NotePageSnapshotCache()
    private var lastEditorEditTimestamp: TimeInterval = -1
    private var swipeDisplayLink: CADisplayLink?
    private var lastSwipeDisplayLinkTimestamp: CFTimeInterval?
    private var heightDisplayLink: CADisplayLink?
    private var heightAnimStartTime: CFTimeInterval = 0
    private var heightAnimDuration: TimeInterval = 0.20
    private var heightAnimStartValue: CGFloat = 0
    private var heightAnimTargetValue: CGFloat = 0
    private var heightAnimFixedTopY: CGFloat = 0
    private var heightAnimWidth: CGFloat = 0
    private var heightAnimIsRightEdge: Bool = false
    private var pendingAutoGrowAfterSwipe = false
    private var pendingAutoGrowAfterEdgeReveal = false
    var usesManualSwipeClockForTesting = false
    var simulatesLiveHeightAnimationForTesting = false
    private var isTrackingBackgroundMove = false {
        didSet {
            syncWindowDraggingVisualState()
        }
    }
    private(set) var notchSnapTargetDisplayID: CGDirectDisplayID?
    private(set) var rightEdgeDockTargetDisplayID: CGDirectDisplayID?
    private(set) var dockedEdgeDisplayID: CGDirectDisplayID?
    private(set) var dockedEdgeVerticalCenterRatio: CGFloat = 0.5
    private(set) var isEdgeHandleHiddenForFullScreen = false
    private var edgeHoverEnterTask: DispatchWorkItem?
    private var edgeCollapseTask: DispatchWorkItem?

    static let floatingMinWidth: CGFloat = 420
    static let floatingDefaultWidth: CGFloat = 420
    static let floatingMaxWidth: CGFloat = 820
    static let floatingMinHeight: CGFloat = 228
    static let floatingMaxAutoHeight: CGFloat = 520
    static let floatingMaxManualHeight: CGFloat = 860
    /// ~2 lines of breathing room (2 × 25pt paragraph pitch) below the active caret line.
    static let autoGrowBottomPadding: CGFloat = 50
    /// Extra height below the today page's measured content.
    static let autoGrowGoalPageBottomExtra: CGFloat = 36
    /// Extra height on top of `measuredBaseContentHeight`, which already includes the bottom text inset,
    /// so the total room below the last line stays `autoGrowBottomPadding`.
    static func autoGrowNoteBottomExtra(isPinned: Bool) -> CGFloat {
        autoGrowBottomPadding - NoteTextInsets.vertical(isPinned: isPinned)
    }
    static let autoGrowScreenHeightFraction: CGFloat = 0.70
    static let autoGrowBottomScreenMargin: CGFloat = 12
    private let startsEventMonitoring: Bool
    private var focusOverlay: FocusOverlayController?
    let pinnedPaperStore: PinnedPaperStore
    let pinnedPaperManager: PinnedPaperManager
    let printPreviewController: PrintPreviewController
    private let pointerLocationProvider: () -> NSPoint
    private let pressedMouseButtonsProvider: () -> Int
    private let uptimeProvider: () -> TimeInterval
    private let dragPasteboardProvider: () -> NSPasteboard
    private let displaysProvider: () -> [DisplayMetrics]
    private let fullScreenChecker: (CGDirectDisplayID) -> Bool
    private let usesCustomFullScreenChecker: Bool
    /// Screen frame of the menu bar status item. Current macOS hosts the menu bar
    /// outside the app process, so clicks on our own status item also reach the
    /// global mouse monitors; they must not count as clicks outside the drawer.
    /// Excluding them by position keeps this independent of whether the monitor
    /// or the status item action runs first.
    var statusItemFrameProvider: (() -> NSRect?)?
    /// The regular app the user was working in before NotchNotes took focus.
    /// As an accessory app, NotchNotes stays active with no key window after the
    /// drawer orders out, so explicit dismissals hand focus back to this app.
    private var lastActiveRegularApp: NSRunningApplication?

    /// A drawer the user opened on purpose (menu bar icon, click trigger, menu
    /// command, or a click inside a preview), as opposed to a passive hover preview.
    private var isDrawerActivated: Bool {
        isExpanded && drawerPanel.allowsKeyActivation
    }

    var appSettingsStore: AppSettingsStore {
        settingsStore
    }

    var noteStore: NoteStore {
        store
    }

    var currentDrawerFrame: NSRect {
        if isRightEdgeDocked {
            return currentRightEdgeContentFrame
        }
        return drawerPanel.frame
    }

    var currentRightEdgeContentFrame: NSRect {
        let host = drawerPanel.frame
        let leading = edgeSlideContainerView?.leadingShadowInset ?? 0
        let vertical = edgeSlideContainerView?.verticalShadowInset ?? 0
        return NSRect(
            x: host.minX + leading,
            y: host.minY + vertical,
            width: max(0, host.width - leading),
            height: max(0, host.height - vertical * 2)
        )
    }

    /// The portion of the right-edge panel content currently exposed on screen,
    /// accounting for horizontal slide translation (`tx >= 0` during reveal/collapse,
    /// or `tx < 0` during leftward pre-undock peel).
    var currentVisibleRightEdgeContentFrame: NSRect {
        let base = currentRightEdgeContentFrame
        let tx = currentEdgeSlideTranslationX
        if tx < 0 {
            return NSRect(x: base.minX + tx, y: base.minY, width: base.width, height: base.height)
        }
        let visibleMinX = base.minX + tx
        let visibleWidth = max(0, base.maxX - visibleMinX)
        return NSRect(x: visibleMinX, y: base.minY, width: visibleWidth, height: base.height)
    }

    var isPanelOpenForIPC: Bool {
        if isRightEdgeDocked {
            return isRightEdgeRevealed
        }
        return isExpanded
    }

    var isFullScreenRecoveryTimerActive: Bool {
        fullScreenRecoveryTimer != nil
    }

    var currentFullScreenCheckGenerationForTesting: Int {
        fullScreenCheckGeneration
    }

    private var shouldAnimateRightEdgeMotion: Bool {
        startsEventMonitoring || simulatesLiveEdgeAnimationForTesting
    }

    var currentEdgeSlideLayerTransform: CATransform3D {
        edgeSlideContainerView?.currentLayerTransform ?? CATransform3DIdentity
    }

    var currentEdgeSlideTranslationX: CGFloat {
        edgeSlideContainerView?.currentTranslationX ?? 0
    }

    var rightEdgeMotionPhase: RightEdgeDockPhase {
        rightEdgeMotion.phase
    }

    var isMousePollingTimerActive: Bool { mousePollingTimer != nil }
    var isNotchGlobalMouseMovedMonitorActive: Bool { notchGlobalMouseMovedMonitor != nil }
    var isNotchLocalMouseMovedMonitorActive: Bool { notchLocalMouseMovedMonitor != nil }
    var activeHotDisplayIDForTesting: CGDirectDisplayID? { activeHotDisplayID }
    var isHotPanelVisibleForTesting: Bool { hotPanel.isVisible }
    var hotHostingViewForTesting: CompactFileDropHostingView<CompactNotchView>? { hotHostingView }

    var currentHotFrame: NSRect {
        hotPanel.frame
    }

    var currentExpandedSize: NSSize {
        layout(for: activeExpandedDisplay()).expandedSize
    }

    override convenience init() {
        self.init(
            store: NoteStore(),
            settingsStore: AppSettingsStore(),
            fileShelfStore: FileShelfStore(),
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            startsIPCServer: true,
            ipcSocketPath: nil
        )
    }

    var currentHotDisplayID: CGDirectDisplayID? {
        activeHotDisplayID
    }

    var currentExpandedDisplayID: CGDirectDisplayID? {
        activeExpandedDisplayID
    }

    var isRightEdgeDocked: Bool {
        dockedEdgeDisplayID != nil
    }

    var isRightEdgeRevealed: Bool {
        isRightEdgeDocked && (rightEdgeMotion.phase == .revealing || rightEdgeMotion.phase == .revealed)
    }

    var currentEdgeHandleHoverFrame: NSRect {
        edgeHandlePanel.frame
    }

    var currentEdgeHandleFrame: NSRect {
        if isRightEdgeDocked, let display = resolvedDockedEdgeDisplay() {
            let size = focusTimer.active
                ? NotchGeometry.edgeHandleTimingSize
                : NotchGeometry.edgeHandleIdleSize
            return NotchGeometry.edgeHandleFrame(
                verticalCenterRatio: dockedEdgeVerticalCenterRatio,
                size: size,
                in: display
            )
        }
        if let targetID = rightEdgeDockTargetDisplayID,
           let display = currentDisplays().first(where: { $0.displayID == targetID }) {
            let ratio = NotchGeometry.edgeDockedVerticalCenterRatio(for: currentDrawerFrame, in: display)
            return NotchGeometry.edgeHandleFrame(
                verticalCenterRatio: ratio,
                size: NotchGeometry.edgeHandlePreviewSize,
                in: display
            )
        }
        return edgeHandlePanel.frame
    }

    var isEdgeHandleVisible: Bool {
        isRightEdgeDocked && !isEdgeHandleHiddenForFullScreen && rightEdgeMotion.shouldShowHandleWindow
    }

    var edgeHandlePanelForTesting: NotchPanel {
        edgeHandlePanel
    }

    var hotPanelForTesting: NotchPanel {
        hotPanel
    }

    var hasActiveRightEdgePeelSnapBackAnimationForTesting: Bool {
        edgeSlideContainerView?.hasActivePeelSnapBackAnimation ?? false
    }

    init(
        store: NoteStore,
        goalStore: GoalStore? = nil,
        settingsStore: AppSettingsStore,
        fileShelfStore: FileShelfStore,
        editorInteractionState: EditorInteractionState = EditorInteractionState(),
        slashSession: SlashCommandSession = SlashCommandSession(),
        startsIPCServer: Bool = false,
        ipcSocketPath: String? = nil,
        startsEventMonitoring: Bool = true,
        pointerLocationProvider: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        pressedMouseButtonsProvider: @escaping () -> Int = { NSEvent.pressedMouseButtons },
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        dragPasteboardProvider: @escaping () -> NSPasteboard = { NSPasteboard(name: .drag) },
        displaysProvider: @escaping () -> [DisplayMetrics] = { NSScreen.screens.compactMap(\.displayMetrics) },
        fullScreenChecker: ((CGDirectDisplayID) -> Bool)? = nil,
        calendar: Calendar = .current,
        nowProvider: @escaping () -> Date = Date.init,
        reduceMotionProvider: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        focusTimer: FocusTimer? = nil
    ) {
        self.drawerState = focusTimer.map(DrawerState.init(focusTimer:)) ?? DrawerState()
        self.store = store
        self.nowProvider = nowProvider
        self.reduceMotionProvider = reduceMotionProvider
        self.goalStore = goalStore ?? GoalStore(
            baseDirectoryURL: store.storageDirectoryURL,
            calendar: calendar,
            nowProvider: nowProvider,
            defaults: store.recoveryDefaults
        )
        self.settingsStore = settingsStore
        self.imageStore = LocalImageStore(baseDirectoryURL: store.storageDirectoryURL)
        self.fileShelfStore = fileShelfStore
        self.editorInteractionState = editorInteractionState
        self.slashSession = slashSession
        self.startsEventMonitoring = startsEventMonitoring
        self.pointerLocationProvider = pointerLocationProvider
        self.pressedMouseButtonsProvider = pressedMouseButtonsProvider
        self.uptimeProvider = uptimeProvider
        self.dragPasteboardProvider = dragPasteboardProvider
        self.displaysProvider = displaysProvider
        self.usesCustomFullScreenChecker = fullScreenChecker != nil
        self.fullScreenChecker = fullScreenChecker ?? Self.defaultFullScreenCheck(for:)
        let resolvedPinnedStore = PinnedPaperStore(baseDirectoryURL: store.storageDirectoryURL)
        self.pinnedPaperStore = resolvedPinnedStore
        self.pinnedPaperManager = PinnedPaperManager(
            store: resolvedPinnedStore,
            settingsStore: settingsStore,
            imageStore: self.imageStore,
            allowsWindowPresentation: startsEventMonitoring
        )
        self.printPreviewController = PrintPreviewController(
            settingsStore: settingsStore,
            imageStore: self.imageStore,
            allowsWindowPresentation: startsEventMonitoring
        )
        hotPanel = NotchPanel(previous: nil)
        drawerPanel = NotchPanel(previous: nil)
        edgeHandlePanel = NotchPanel(previous: nil)
        self.slashPopupController = SlashCommandPopupController(
            parentWindow: drawerPanel,
            store: store,
            settingsStore: settingsStore,
            editorInteractionState: editorInteractionState,
            slashSession: slashSession,
            allowsWindowPresentation: startsEventMonitoring
        )

        super.init()
        store.onStorageDirectoryChanged = { [weak imageStore] newDirectory in
            imageStore?.updateBaseDirectory(newDirectory)
        }
        store.onWillSwitchStorageDirectory = { [weak self] in
            guard let self else { return }
            self.drawerState.commitPendingTodayEditsIfNeeded()
            try self.goalStore.ensurePersistedBeforeSwitch()
        }
        store.onWillMigrateStorageDirectory = { [weak self] _, destinationDirectory in
            self?.drawerState.commitPendingTodayEditsIfNeeded()
            try self?.pinnedPaperStore.prepareMigration(to: destinationDirectory)
            try self?.goalStore.prepareMigration(to: destinationDirectory, memoryOnly: false)
        }
        store.onWillMigrateMemoryOnlyStorageDirectory = { [weak self] destinationDirectory in
            self?.drawerState.commitPendingTodayEditsIfNeeded()
            try self?.goalStore.prepareMigration(to: destinationDirectory, memoryOnly: true)
        }
        store.onStorageDirectorySwitchFailed = { [weak self] in
            self?.goalStore.notifySwitchAborted()
        }
        store.onStorageDirectorySwitched = { [weak self] switchResult, _ in
            guard let self else { return }
            self.printPreviewController.dismiss(animated: false)
            self.pinnedPaperManager.closeAllWindowsWithoutDeleting()
            self.drawerState.cancelTodayAnimationsIfNeeded()
            self.drawerState.isShowingCompletedTodayList = false
            self.pinnedPaperStore.rebind(to: switchResult.directoryURL)
            self.goalStore.rebind(to: switchResult.directoryURL, flushPrevious: false)
            self.notePageSnapshotCache.invalidateAll()
            if self.startsEventMonitoring {
                self.pinnedPaperManager.restoreAll(in: self.currentDisplays())
            }
        }
        slashPopupController.isDrawerExpanded = { [weak self] in
            self?.isExpanded == true
        }
        configurePanel(hotPanel)
        configurePanel(drawerPanel)
        configureEdgeHandlePanel()
        rebuildContent()
        rebuildEdgeHandleContent()
        observePanelMouseEvents()
        observeSettingsChanges()
        observeFloatingContentChanges()
        editorInteractionState.onEditorContentChanged = { [weak self] hasMarkedText in
            guard let self else { return }
            self.lastEditorEditTimestamp = ProcessInfo.processInfo.systemUptime
            self.scheduleAutoGrow(allowShrink: !hasMarkedText, ensureCaretVisible: true)
        }
        drawerState.noteSwipe.onSettleCompleted = { [weak self] in
            self?.handleNoteSwipeSettled()
        }
        let activeFocusTimer = self.focusTimer
        Publishers.CombineLatest(activeFocusTimer.$active, activeFocusTimer.$resting)
            .map { $0 && $1 }
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self else { return }
                if self.printPreviewController.isPresenting {
                    self.printPreviewController.dismiss(animated: false)
                }
            }
            .store(in: &settingsCancellables)
        if startsEventMonitoring {
            focusOverlay = FocusOverlayController(
                timer: activeFocusTimer,
                strings: { [settingsStore] in settingsStore.strings },
                onBeforeRest: { [weak self] in
                    guard let self else { return }
                    if self.printPreviewController.isPresenting {
                        self.printPreviewController.dismiss(animated: false)
                    }
                }
            )
            settingsStore.startObservingSystemAppearance()
            PrintPaperExporter.cleanupStaleTemporaryShares()
            pinnedPaperManager.restoreAll(in: currentDisplays())
        }
        printPreviewController.onPinRequested = { [weak self] snapshot, display, origin in
            guard let self else { return }
            _ = try self.pinnedPaperManager.pinOrThrow(
                snapshot: snapshot,
                on: display,
                suggestedScreenOrigin: origin,
                allDisplays: self.currentDisplays()
            )
        }
        activeFocusTimer.$active.removeDuplicates().dropFirst().sink { [weak self] active in
            guard let self else { return }
            if self.isRightEdgeDocked {
                self.hotPanel.orderOut(nil)
                self.syncEdgeHandlePanel(timing: active)
                return
            }
            self.updateTimerPanel(active: active)
            self.schedulePointerReevaluation()
        }.store(in: &settingsCancellables)
        if startsEventMonitoring {
            syncNotchIdleMonitoring()
            observeScreenChanges()
            observeApplicationChanges()
            observeActiveApplications()
            observeGlobalMouseEvents()
            observeMenuTracking()
        }
        if startsIPCServer {
            ipcServer = NotchNotesIPCServer.start(
                store: store,
                fileShelfStore: fileShelfStore,
                socketPath: ipcSocketPath,
                onPanelAction: { [weak self] command in
                    guard let self else { return false }
                    return self.handlePanelCommand(command)
                },
                onBeforeSelectNote: { [weak self] in
                    self?.prepareForIPCNoteSelection()
                }
            )
            store.reloadFromDiskIfClean()
        }
    }

    func showDocked() {
        clearEdgeDockState()
        let display = resolveDisplay()
        let layout = layout(for: display)
        drawerState.dockedHeight = nil
        rebuildContent(layout: layout)
        slashPopupController.hide()
        isExpanded = false
        activeExpandedDisplayID = nil
        setActiveHotDisplay(display)
        isRevealedForFileDrag = false
        drawerState.isExpanded = false
        drawerState.revealProgress = 0
        drawerState.dockedHeight = nil
        hotPanel.placeAtNotch(hotFrame(for: layout, on: display))
        hotPanel.allowsKeyActivation = false
        if startsEventMonitoring && settingsStore.triggerMode != .menuBar {
            hotPanel.orderFrontRegardless()
        } else {
            hotPanel.orderOut(nil)
        }
        drawerPanel.placeAtNotch(drawerFrame(for: layout, on: display))
        drawerPanel.allowsKeyActivation = false
        drawerPanel.orderOut(nil)
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private var isDrawerOnCurrentSpace: Bool {
        !startsEventMonitoring || (drawerPanel.isVisible && drawerPanel.isOnActiveSpace)
    }

    func expand(
        animated: Bool,
        activate: Bool = true,
        on explicitScreen: NSScreen? = nil,
        routingToGoalIfFirstOpenToday: Bool = true
    ) {
        expand(
            animated: animated,
            activate: activate,
            onDisplay: explicitScreen?.displayMetrics,
            routingToGoalIfFirstOpenToday: routingToGoalIfFirstOpenToday
        )
    }

    private func expand(
        animated: Bool,
        activate: Bool = true,
        onDisplay explicitDisplay: DisplayMetrics?,
        routingToGoalIfFirstOpenToday: Bool = true
    ) {
        if printPreviewController.isPresenting {
            printPreviewController.dismiss(animated: false)
        }
        if isRightEdgeDocked {
            suppressEdgeHoverReopenUntilExit = false
            if activate && isEdgeHandleHiddenForFullScreen {
                updateEdgeDockFullScreenState(isFullScreen: false)
            }
            revealEdgeDockedPanel(
                animated: animated,
                activate: activate,
                routingToGoalIfFirstOpenToday: routingToGoalIfFirstOpenToday
            )
            return
        }
        if isExpanded && !isDrawerOnCurrentSpace { retireDrawer() }
        prepareDrawerIfNeeded()
        presentationGeneration += 1
        let generation = presentationGeneration
        if isExpanded {
            finishFileDragRevealIfNeeded()
            if activate {
                if hasActiveEditorKeyboardFocus(requireActiveKeyWindow: startsEventMonitoring) {
                    drawerPanel.allowsKeyActivation = true
                    if startsEventMonitoring {
                        drawerPanel.makeKeyAndOrderFront(nil)
                    }
                } else {
                    activateEditor()
                }
            }
            return
        }
        let display = explicitDisplay ?? resolveDisplay()
        activeExpandedDisplayID = display?.displayID
        let layout = layout(for: display)
        fullScreenSource = nil
        cancelCollapse()
        prepareGoalPageForOpening(routingToGoal: routingToGoalIfFirstOpenToday)
        isExpanded = true
        isRevealedForFileDrag = false
        drawerState.dockedHeight = nil
        edgeSlideContainerView?.clearNotchSuctionAnimation()
        let didRebuildDrawer = rebuildContentIfNeeded(layout: layout)
        drawerPanel.hasShadow = dockedNotchHasShadow
        drawerPanel.placeAtNotch(drawerFrame(for: layout, on: display))
        if didRebuildDrawer {
            hostingView?.layoutSubtreeIfNeeded()
        }
        if !drawerState.isShowingGoalPage {
            editorInteractionState.attachToEditorIfNeeded(searchingIn: hostingView)
        } else {
            updateAutoGrowHeight(allowShrink: false, animated: false, ensureCaretVisible: false)
        }
        schedulePrewarmSwipeNeighbors()
        if activate {
            activateEditor()
        } else {
            // Hover previews must remain passive. SwiftUI/AppKit descendants may
            // ask their window for first-responder status while they are rebuilt;
            // refusing key/main status here keeps that internal work from taking
            // keyboard focus away from the app the user is typing in.
            drawerPanel.allowsKeyActivation = false
            if startsEventMonitoring {
                drawerPanel.orderFrontRegardless()
            }
        }
        hotPanel.orderOut(nil)
        setDrawerExpanded(true, animated: animated)
        if !drawerState.isShowingGoalPage, !editorInteractionState.isBoundToLiveTextView(in: drawerPanel) {
            hostingView?.layoutSubtreeIfNeeded()
            editorInteractionState.attachToEditorIfNeeded(searchingIn: hostingView)
        }
        syncNotchIdleMonitoring()
        if startsEventMonitoring {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isExpanded, !self.isPinned, self.presentationGeneration == generation else { return }
                self.fullScreenSource = self.frontFullScreenWindow()
                self.syncMousePollingState()
            }
        }
        guard activate else { return }
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation, self.isDrawerActivated, self.startsEventMonitoring, self.isDrawerOnCurrentSpace,
                  !self.hasActiveEditorKeyboardFocus(requireActiveKeyWindow: true) else { return }
            self.activateEditor()
        }
        activationRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: retry)
    }

    /// Menu bar icon behavior: close an activated drawer, otherwise open and focus it.
    /// A passive hover preview is promoted to an activated drawer instead of closing.
    func toggle(animated: Bool, on screen: NSScreen? = nil) {
        toggle(animated: animated, onDisplay: screen?.displayMetrics)
    }

    private func toggle(animated: Bool, onDisplay display: DisplayMetrics?) {
        if printPreviewController.isPresenting {
            printPreviewController.dismiss(animated: false)
        }
        if isRightEdgeDocked {
            if isRightEdgeRevealed && drawerPanel.allowsKeyActivation {
                hideEdgeDockedPanel(animated: animated, returnFocus: true)
            } else {
                revealEdgeDockedPanel(animated: animated, activate: true)
            }
            return
        }
        if isDrawerActivated && isDrawerOnCurrentSpace {
            collapse(animated: animated, returnFocus: true)
        } else {
            expand(animated: animated, onDisplay: display)
        }
    }

    var focusTimer: FocusTimer { drawerState.focusTimer }
    private func updateTimerPanel(active: Bool) {
        if isRightEdgeDocked {
            hotPanel.orderOut(nil)
            syncEdgeHandlePanel(timing: active)
            return
        }
        guard !isExpanded || isPinned else { return }
        let display = isPinned ? (displayForFloatingPanel() ?? resolveDisplay()) : resolveDisplay()
        let layout = layout(for: display)
        setActiveHotDisplay(display)
        rebuildHotContent(layout: layout)
        hotPanel.placeAtNotch(hotFrame(for: layout, on: display, timing: active))
        if startsEventMonitoring && settingsStore.triggerMode != .menuBar && (!isPinned || active) {
            hotPanel.orderFrontRegardless()
        } else {
            hotPanel.orderOut(nil)
        }
    }

    var isPinned: Bool {
        drawerState.isPinned
    }

    func togglePinned(animated: Bool = true) {
        if isRightEdgeDocked {
            setPinned(false, animated: animated)
            return
        }
        setPinned(!isPinned, animated: animated)
    }

    func setPinned(_ pinned: Bool, animated: Bool = true) {
        drawerState.commitPendingTodayEditsIfNeeded()
        if printPreviewController.isPresenting {
            printPreviewController.dismiss(animated: false)
        }
        guard drawerState.isPinned != pinned || (!pinned && isRightEdgeDocked) else { return }
        drawerState.highlightedNoteID = nil

        if pinned {
            if isRightEdgeDocked {
                undockFromRightEdgeToFloating(animated: animated)
                return
            }
            if !isExpanded {
                expand(animated: false, activate: true)
            }
            let targetWidth = min(max(floatingWidth, Self.floatingMinWidth), Self.floatingMaxWidth)
            let display = activeExpandedDisplay() ?? resolveDisplay()
            let initialHeight = desiredFloatingHeight(forWidth: targetWidth, on: display)
            let targetSize = NSSize(width: targetWidth, height: initialHeight)
            let targetFrame = detachedFloatingFrame(from: drawerPanel.frame, targetSize: targetSize, on: display)
            enterFloatingMode(targetFrame: targetFrame, animated: animated, isDragging: false)
        } else {
            let wasEdgeDocked = isRightEdgeDocked
            let targetDisplay: DisplayMetrics?
            if wasEdgeDocked {
                targetDisplay = resolvedDockedEdgeDisplay() ?? activeExpandedDisplay() ?? resolveDisplay()
            } else {
                targetDisplay = displayForFloatingPanel() ?? activeExpandedDisplay() ?? resolveDisplay()
            }
            cancelActiveFloatingDrag()
            clearEdgeDockState()
            hotPanel.orderOut(nil)
            hasManualFloatingHeight = false
            manualFloatingBaselineHeight = nil
            drawerState.hasManualFloatingHeight = false
            let shouldAnimateFlight = animated && startsEventMonitoring && !reduceMotionProvider() && isExpanded && !wasEdgeDocked
            resetPinnedPanelAttributes(keepShadowDuringMorph: shouldAnimateFlight)
            if shouldAnimateFlight {
                drawerState.isMorphingToNotch = true
                withAnimation(.easeInOut(duration: 0.20)) {
                    drawerState.floatingSize = nil
                    drawerState.dockedHeight = nil
                    drawerState.isPinned = false
                    drawerState.isMorphingToNotch = false
                }
            } else {
                drawerState.isMorphingToNotch = false
                withAnimation((animated && !reduceMotionProvider()) ? .spring(response: 0.22, dampingFraction: 0.88) : nil) {
                    drawerState.floatingSize = nil
                    drawerState.dockedHeight = nil
                    drawerState.isPinned = false
                }
            }

            if wasEdgeDocked && !isExpanded {
                isExpanded = true
                drawerState.isExpanded = true
                drawerState.revealProgress = 1
                drawerPanel.allowsKeyActivation = true
                if startsEventMonitoring {
                    drawerPanel.makeKeyAndOrderFront(nil)
                }
            }

            if isExpanded {
                let targetLayout = layout(for: targetDisplay)
                activeExpandedDisplayID = targetDisplay?.displayID
                let didRebuild = rebuildContentIfNeeded(layout: targetLayout)
                let notchTarget = drawerFrame(for: targetLayout, on: targetDisplay)
                if didRebuild {
                    hostingView?.layoutSubtreeIfNeeded()
                }
                if animated && startsEventMonitoring && !reduceMotionProvider() {
                    let expectedPlacement = drawerPanel.prepareAnimatedNotchPlacement(notchTarget)
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.20
                        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        (drawerPanel as NSWindow).animator().setFrame(notchTarget, display: true)
                    } completionHandler: { [weak self] in
                        let finish: @MainActor () -> Void = {
                            guard let self,
                                  self.isExpanded,
                                  !self.isPinned,
                                  self.drawerPanel.placementGeneration == expectedPlacement else { return }
                            self.drawerPanel.hasShadow = self.dockedNotchHasShadow
                            self.drawerPanel.placeAtNotch(notchTarget)
                            if self.dockedNotchHasShadow {
                                self.drawerPanel.invalidateShadow()
                            }
                            self.slashPopupController.sync()
                        }
                        if Thread.isMainThread {
                            MainActor.assumeIsolated(finish)
                        } else {
                            DispatchQueue.main.async { MainActor.assumeIsolated(finish) }
                        }
                    }
                } else {
                    drawerPanel.hasShadow = dockedNotchHasShadow
                    drawerPanel.placeAtNotch(notchTarget)
                    slashPopupController.sync()
                }
            }
            syncNotchIdleMonitoring()
        }
    }

    private func enterFloatingMode(
        targetFrame: NSRect,
        animated: Bool,
        isDragging: Bool
    ) {
        cancelCollapse()
        pendingOpeningClick = nil
        fullScreenSource = nil
        renewDrawerAfterOutsideClick = false
        hasManualFloatingHeight = false
        manualFloatingBaselineHeight = nil
        drawerState.hasManualFloatingHeight = false
        drawerState.dockedHeight = nil
        clearNotchSnapHint()

        let minFloating = NSSize(width: Self.floatingMinWidth, height: Self.floatingMinHeight)
        let maxFloating = NSSize(width: Self.floatingMaxWidth, height: Self.floatingMaxManualHeight)
        drawerPanel.pinnedMinSize = minFloating
        drawerPanel.pinnedMaxSize = maxFloating
        drawerPanel.isPinnedFloating = true
        drawerPanel.isDraggingFloatingWindow = isDragging
        drawerPanel.styleMask.insert(.resizable)
        drawerPanel.minSize = minFloating
        drawerPanel.contentMinSize = minFloating
        drawerPanel.maxSize = maxFloating
        drawerPanel.contentMaxSize = maxFloating
        drawerPanel.isMovable = true
        drawerPanel.isMovableByWindowBackground = true
        drawerPanel.hasShadow = true
        drawerPanel.level = .floating
        drawerPanel.collectionBehavior = [
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
            .canJoinAllSpaces
        ]
        drawerPanel.allowsKeyActivation = true
        hotPanel.orderOut(nil)

        let shouldAnimateFloat = animated && !reduceMotionProvider()
        drawerState.isMorphingToNotch = false
        withAnimation(shouldAnimateFloat ? .easeOut(duration: 0.20) : nil) {
            drawerState.isPinned = true
            drawerState.floatingSize = targetFrame.size
        }
        applyProgrammaticFloatingFrame(targetFrame, animated: shouldAnimateFloat && startsEventMonitoring)

        if startsEventMonitoring {
            drawerPanel.orderFrontRegardless()
        }
        if focusTimer.active { updateTimerPanel(active: true) }
        if !isDragging {
            scheduleFloatingAutoFit()
        }
        slashPopupController.sync()
        syncNotchIdleMonitoring()
    }

    // MARK: - Drag to Float & Snap Back to Notch

    private func syncWindowDraggingVisualState() {
        let isDragging = dragSession != nil || isNativeWindowDragging || isTrackingBackgroundMove
        if drawerState.isWindowDragging != isDragging {
            drawerState.isWindowDragging = isDragging
        }
    }

    private func performNativeFloatingDrag(with event: NSEvent) -> Bool {
        guard isExpanded, isPinned, !isRightEdgeDocked, !isModalPanelActive else { return false }
        guard !isNativeWindowDragging else { return true }
        let handler: ((NSWindow, NSEvent) -> Void)?
        if let testHandler = nativeWindowDragHandlerForTesting {
            handler = testHandler
        } else if startsEventMonitoring {
            handler = { window, dragEvent in
                window.performDrag(with: dragEvent)
            }
        } else {
            handler = nil
        }
        guard let handler else { return false }

        resetNoteSwipeState()
        drawerState.highlightedNoteID = nil
        slashSession.dismiss()
        slashPopupController.hide()
        dragSession = nil
        isTrackingBackgroundMove = false
        // Clear any lingering programmatic-resize flag from a prior settle animation so
        // windowDidMove notifications during this drag are never dropped.
        drawerPanel.isProgrammaticResize = false
        drawerPanel.allowsKeyActivation = true
        if startsEventMonitoring {
            drawerPanel.makeKeyAndOrderFront(nil)
        }
        isNativeWindowDragging = true
        drawerPanel.isDraggingFloatingWindow = true
        syncWindowDraggingVisualState()
        syncNotchIdleMonitoring()

        // Async handoff to WindowServer: returns right away, and mouseUp may not be sent.
        // Completion is finalized once by mouseUp or the .common RunLoop button-up check.
        handler(drawerPanel, event)

        if (pressedMouseButtonsProvider() & 1) == 0 {
            finishNativeFloatingDragIfNeeded(animated: true)
        }
        return true
    }

    func finishNativeFloatingDragIfNeeded(animated: Bool = true) {
        guard isNativeWindowDragging else { return }
        isNativeWindowDragging = false
        drawerPanel.isDraggingFloatingWindow = false
        syncWindowDraggingVisualState()
        syncNotchIdleMonitoring()
        finishFloatingDragSession(at: pointerLocationProvider(), animated: animated)
    }

    private func cancelActiveFloatingDrag() {
        let wasActive = isNativeWindowDragging
            || dragSession != nil
            || isTrackingBackgroundMove
            || drawerPanel.isDraggingFloatingWindow
        isNativeWindowDragging = false
        dragSession = nil
        isTrackingBackgroundMove = false
        drawerPanel.isDraggingFloatingWindow = false
        if drawerState.notchPullProgress != 0 {
            drawerState.notchPullProgress = 0
        }
        if wasActive {
            clearNotchSnapHint()
            clearRightEdgeDockHint()
            syncWindowDraggingVisualState()
            syncNotchIdleMonitoring()
        }
    }

    func beginWindowDrag(
        at pointer: NSPoint,
        pendingNotchToggle: (point: NSPoint, timestamp: TimeInterval)? = nil,
        drivenByTopBar: Bool = false
    ) {
        guard isExpanded, !isModalPanelActive, !isNativeWindowDragging else { return }
        resetNoteSwipeState()
        drawerState.highlightedNoteID = nil
        slashSession.dismiss()
        slashPopupController.hide()
        isTrackingBackgroundMove = false

        if isRightEdgeDocked, let dockedID = dockedEdgeDisplayID {
            cancelEdgeHoverEnter()
            cancelEdgeCollapse()
            stopEdgeDisplayLink()
            rightEdgeMotion.snapRevealed()
            applyRightEdgeVisualState()
            drawerPanel.allowsKeyActivation = true
            if startsEventMonitoring {
                drawerPanel.makeKeyAndOrderFront(nil)
            }
            drawerPanel.isDraggingFloatingWindow = true
            let frame = currentDrawerFrame
            dragSession = WindowDragSession(
                origin: .rightEdgeRevealed(displayID: dockedID),
                startPointer: pointer,
                dragAnchorOffset: NSPoint(x: pointer.x - frame.origin.x, y: pointer.y - frame.origin.y),
                isDetached: false,
                hasClearedNotchAfterDetach: true,
                maxDownwardPull: 0,
                drivenByTopBar: drivenByTopBar
            )
            syncNotchIdleMonitoring()
            return
        }

        if isPinned {
            drawerPanel.allowsKeyActivation = true
            if startsEventMonitoring {
                drawerPanel.makeKeyAndOrderFront(nil)
            }
            drawerPanel.isDraggingFloatingWindow = true
            let frame = drawerPanel.frame
            dragSession = WindowDragSession(
                origin: .floating,
                startPointer: pointer,
                dragAnchorOffset: NSPoint(x: pointer.x - frame.origin.x, y: pointer.y - frame.origin.y),
                isDetached: true,
                hasClearedNotchAfterDetach: true,
                maxDownwardPull: 0,
                drivenByTopBar: drivenByTopBar
            )
        } else {
            dragSession = WindowDragSession(
                origin: .dockedNotch(pendingNotchToggle: pendingNotchToggle),
                startPointer: pointer,
                dragAnchorOffset: .zero,
                isDetached: false,
                hasClearedNotchAfterDetach: false,
                maxDownwardPull: 0,
                drivenByTopBar: drivenByTopBar
            )
        }
        syncNotchIdleMonitoring()
    }

    func updateWindowDrag(to pointer: NSPoint) {
        guard !isNativeWindowDragging, var session = dragSession else { return }
        let pull = session.startPointer.y - pointer.y
        session.maxDownwardPull = max(session.maxDownwardPull, pull)

        if case let .rightEdgeRevealed(dockedID) = session.origin, !session.isDetached {
            let displays = currentDisplays()
            let dockedDisplay = displays.first(where: { $0.displayID == dockedID })
            let contentSize = currentDrawerFrame.size
            let candidateOrigin = NSPoint(
                x: pointer.x - session.dragAnchorOffset.x,
                y: pointer.y - session.dragAnchorOffset.y
            )
            let candidateFrame = NSRect(origin: candidateOrigin, size: contentSize)
            let shouldUndock: Bool
            if let dockedDisplay {
                shouldUndock = NotchGeometry.shouldUndockFromRightEdge(
                    startPointer: session.startPointer,
                    currentPointer: pointer,
                    panelFrame: candidateFrame,
                    in: dockedDisplay
                )
            } else {
                shouldUndock = true
            }

            if !shouldUndock, let dockedDisplay {
                let ratio = NotchGeometry.edgeDockedVerticalCenterRatio(for: candidateFrame, in: dockedDisplay)
                dockedEdgeVerticalCenterRatio = ratio
                let hostFrame = NotchGeometry.edgeDockedHostFrame(
                    verticalCenterRatio: ratio,
                    panelSize: contentSize,
                    in: dockedDisplay
                )
                if abs(drawerPanel.frame.origin.x - hostFrame.origin.x) >= 0.25
                    || abs(drawerPanel.frame.origin.y - hostFrame.origin.y) >= 0.25 {
                    drawerPanel.setFrameOrigin(hostFrame.origin)
                }
                // Smooth leftward peel inside the 32pt left shadow inset up to the 24pt undock threshold
                // so crossing 23pt -> 24pt transitions seamlessly with zero horizontal snap.
                let pulledLeft = max(0, min(session.startPointer.x - pointer.x, NotchGeometry.edgeUndockPullThreshold))
                let peelTx = -NotchGeometry.pixelAlignedRound(pulledLeft, scale: dockedDisplay.backingScaleFactor)
                edgeSlideContainerView?.setTranslationX(peelTx)
                dragSession = session
                slashPopupController.sync()
                return
            }

            // Pulled outward from the right edge -> undock smoothly into a floating window with zero jump.
            undockFromRightEdgeDuringDrag(targetContentFrame: candidateFrame)
            NotchHaptics.perform(.detachToFloating)
            session.isDetached = true
            session.dragAnchorOffset = NSPoint(
                x: pointer.x - drawerPanel.frame.origin.x,
                y: pointer.y - drawerPanel.frame.origin.y
            )
            dragSession = session
            updateDragDockHints(pointer: pointer, floatingFrame: drawerPanel.frame)
            slashPopupController.sync()
            return
        }

        if !session.isDetached {
            guard NotchGeometry.shouldDetachFromNotch(
                startPointer: session.startPointer,
                currentPointer: pointer
            ) else {
                let pullProgress = min(max(pull / NotchGeometry.dragDetachThreshold, 0), 1)
                if abs(drawerState.notchPullProgress - pullProgress) > 0.005 {
                    drawerState.notchPullProgress = pullProgress
                }
                dragSession = session
                return
            }

            if drawerState.notchPullProgress != 0 {
                drawerState.notchPullProgress = 0
            }

            let targetWidth = min(max(floatingWidth, Self.floatingMinWidth), Self.floatingMaxWidth)
            let display = activeExpandedDisplay() ?? resolveDisplay(for: pointer)
            let targetHeight = desiredFloatingHeight(forWidth: targetWidth, on: display)
            let targetSize = NSSize(width: targetWidth, height: targetHeight)

            let dockedFrame = drawerPanel.frame
            let ratioX: CGFloat = dockedFrame.width > 0
                ? min(max((session.startPointer.x - dockedFrame.minX) / dockedFrame.width, 0.18), 0.82)
                : 0.5
            let rawAnchorFromTop = dockedFrame.maxY - session.startPointer.y
            let anchorFromTop = min(max(rawAnchorFromTop - 12, 12), 34)
            let detachedOrigin = NSPoint(
                x: pointer.x - ratioX * targetSize.width,
                y: pointer.y - (targetSize.height - anchorFromTop)
            )
            let detachedFrame = NSRect(origin: detachedOrigin, size: targetSize)

            enterFloatingMode(targetFrame: detachedFrame, animated: false, isDragging: true)
            NotchHaptics.perform(.detachToFloating)
            session.isDetached = true
            session.dragAnchorOffset = NSPoint(
                x: pointer.x - drawerPanel.frame.origin.x,
                y: pointer.y - drawerPanel.frame.origin.y
            )
            dragSession = session
            return
        }

        let nextOrigin = NSPoint(
            x: round(pointer.x - session.dragAnchorOffset.x),
            y: round(pointer.y - session.dragAnchorOffset.y)
        )
        if abs(drawerPanel.frame.origin.x - nextOrigin.x) >= 0.25
            || abs(drawerPanel.frame.origin.y - nextOrigin.y) >= 0.25 {
            drawerPanel.setFrameOrigin(nextOrigin)
        }

        let displays = currentDisplays()
        if let display = NotchGeometry.screenContaining(point: pointer, in: displays) {
            activeExpandedDisplayID = display.displayID
            if !session.hasClearedNotchAfterDetach {
                if session.maxDownwardPull >= 48 || drawerPanel.frame.maxY <= display.frame.maxY - 40 {
                    session.hasClearedNotchAfterDetach = true
                }
            }
        } else if !session.hasClearedNotchAfterDetach && session.maxDownwardPull >= 48 {
            session.hasClearedNotchAfterDetach = true
        }

        dragSession = session
        if session.hasClearedNotchAfterDetach {
            updateDragDockHints(pointer: pointer, floatingFrame: drawerPanel.frame)
        } else {
            updateRightEdgeDockHint(pointer: pointer, floatingFrame: drawerPanel.frame)
        }
        slashPopupController.sync()
    }

    func endWindowDrag(at pointer: NSPoint, animated: Bool = true) {
        guard let session = dragSession else { return }
        dragSession = nil
        drawerPanel.isDraggingFloatingWindow = false
        defer { syncNotchIdleMonitoring() }

        if !session.isDetached {
            if drawerState.notchPullProgress != 0 {
                withAnimation((animated && !reduceMotionProvider()) ? .spring(response: 0.18, dampingFraction: 0.82) : nil) {
                    drawerState.notchPullProgress = 0
                }
            }
            if case let .dockedNotch(pending) = session.origin, let pending {
                handleTriggerClick(at: pending.point, timestamp: pending.timestamp)
            } else if case .rightEdgeRevealed = session.origin {
                if animated {
                    edgeSlideContainerView?.animateSnapBackToZero()
                } else {
                    edgeSlideContainerView?.setTranslationX(0)
                }
            }
            return
        }

        finishFloatingDragSession(at: pointer, animated: animated)
    }

    private func finishFloatingDragSession(at pointer: NSPoint, animated: Bool) {
        floatingDragFinalizeCountForTesting += 1
        if let snapDisplayID = notchSnapTargetDisplayID {
            clearRightEdgeDockHint()
            snapFloatingWindowBackToNotch(displayID: snapDisplayID, animated: animated)
            return
        }

        if let edgeDisplayID = rightEdgeDockTargetDisplayID {
            clearNotchSnapHint()
            let displays = currentDisplays()
            let ratio: CGFloat
            if let display = displays.first(where: { $0.displayID == edgeDisplayID }) {
                ratio = NotchGeometry.edgeDockedVerticalCenterRatio(for: drawerPanel.frame, in: display)
            } else {
                ratio = 0.5
            }
            dockFloatingWindowToRightEdge(
                displayID: edgeDisplayID,
                verticalCenterRatio: ratio,
                animated: animated
            )
            return
        }

        clearNotchSnapHint()
        clearRightEdgeDockHint()
        settleFloatingWindowAfterDrag(pointer: pointer)
        scheduleFloatingAutoFit()
        slashPopupController.sync()
    }

    private func updateDragDockHints(pointer: NSPoint, floatingFrame: NSRect) {
        updateNotchSnapHint(pointer: pointer, floatingFrame: floatingFrame)
        if notchSnapTargetDisplayID != nil {
            clearRightEdgeDockHint()
        } else {
            updateRightEdgeDockHint(pointer: pointer, floatingFrame: floatingFrame)
        }
    }

    private func handleFloatingWindowDidMove() {
        guard isPinned, !isRightEdgeDocked, dragSession == nil, !drawerPanel.isProgrammaticResize else { return }
        let pointer = pointerLocationProvider()
        if let display = NotchGeometry.screenContaining(point: pointer, in: currentDisplays()) {
            activeExpandedDisplayID = display.displayID
        }
        if isNativeWindowDragging {
            updateDragDockHints(pointer: pointer, floatingFrame: drawerPanel.frame)
        } else if startsEventMonitoring && (pressedMouseButtonsProvider() & 1 == 1) {
            isTrackingBackgroundMove = true
            drawerPanel.isDraggingFloatingWindow = true
            syncWindowDraggingVisualState()
            syncMousePollingState()
            updateDragDockHints(pointer: pointer, floatingFrame: drawerPanel.frame)
        }
        slashPopupController.sync()
    }

    private func finishBackgroundMoveIfNeeded(animated: Bool = true) {
        guard isTrackingBackgroundMove else { return }
        isTrackingBackgroundMove = false
        drawerPanel.isDraggingFloatingWindow = false
        syncWindowDraggingVisualState()
        syncMousePollingState()
        finishFloatingDragSession(at: pointerLocationProvider(), animated: animated)
    }

    // MARK: - Right-Edge Docking & Full-Screen Auto-Hide

    func updateRightEdgeDockHint(pointer: NSPoint, floatingFrame: NSRect) {
        guard isPinned, !isRightEdgeDocked else {
            clearRightEdgeDockHint()
            return
        }
        let displays = currentDisplays()
        guard let target = NotchGeometry.rightEdgeDockTarget(
            pointer: pointer,
            floatingFrame: floatingFrame,
            in: displays,
            currentlyTargetedDisplayID: rightEdgeDockTargetDisplayID
        ) else {
            clearRightEdgeDockHint()
            return
        }

        let changedTarget = rightEdgeDockTargetDisplayID != target.displayID
        rightEdgeDockTargetDisplayID = target.displayID
        if changedTarget {
            NotchHaptics.perform(.edgeDockTargetHit)
        }
        if !drawerState.isRightEdgeDockTargeted {
            drawerState.isRightEdgeDockTargeted = true
        }
        let ratio = NotchGeometry.edgeDockedVerticalCenterRatio(for: floatingFrame, in: target)
        let previewFrame = NotchGeometry.edgeHandleHoverFrame(
            verticalCenterRatio: ratio,
            visualSize: NotchGeometry.edgeHandlePreviewSize,
            in: target
        )
        edgeHandlePanel.alphaValue = 1
        edgeHandleContainerView?.setHorizontalShift(0)
        if edgeHandlePanel.frame != previewFrame {
            edgeHandlePanel.placeAtNotch(previewFrame)
        }
        if startsEventMonitoring && !edgeHandlePanel.isVisible {
            edgeHandlePanel.orderFrontRegardless()
        }
    }

    private func clearRightEdgeDockHint() {
        guard rightEdgeDockTargetDisplayID != nil || drawerState.isRightEdgeDockTargeted else { return }
        rightEdgeDockTargetDisplayID = nil
        drawerState.isRightEdgeDockTargeted = false
        if !isRightEdgeDocked {
            edgeHandlePanel.orderOut(nil)
        }
    }

    private func configureRightEdgeDockedPanelAttributes(for display: DisplayMetrics) {
        let maxAutoHeight = max(
            Self.floatingMaxManualHeight,
            floor(display.visibleFrame.height * Self.autoGrowScreenHeightFraction)
        )
        let maxHost = NSSize(
            width: Self.floatingMaxWidth + NotchGeometry.edgeShadowInset,
            height: maxAutoHeight + NotchGeometry.edgeShadowVerticalInset * 2
        )
        let minHost = NSSize(
            width: Self.floatingMinWidth + NotchGeometry.edgeShadowInset,
            height: Self.floatingMinHeight + NotchGeometry.edgeShadowVerticalInset * 2
        )
        drawerPanel.pinnedMinSize = minHost
        drawerPanel.pinnedMaxSize = maxHost
        drawerPanel.isPinnedFloating = true
        drawerPanel.isDraggingFloatingWindow = false
        drawerPanel.allowsOffscreenPlacement = true
        drawerPanel.styleMask.remove(.resizable)
        drawerPanel.minSize = minHost
        drawerPanel.contentMinSize = minHost
        drawerPanel.maxSize = maxHost
        drawerPanel.contentMaxSize = maxHost
        drawerPanel.isMovable = false
        drawerPanel.isMovableByWindowBackground = false
        drawerPanel.hasShadow = false
        drawerPanel.level = .floating
        drawerPanel.collectionBehavior = [
            .canJoinAllApplications,
            .transient,
            .ignoresCycle,
            .canJoinAllSpaces
        ]
        edgeSlideContainerView?.configureEdgeInsets(
            leading: NotchGeometry.edgeShadowInset,
            vertical: NotchGeometry.edgeShadowVerticalInset
        )
        edgeSlideContainerView?.applyEdgeShadow(
            enabled: true,
            isDark: settingsStore.theme == .dark
        )
    }

    private func restoreFreeFloatingPanelAttributes(layoutImmediately: Bool = true) {
        let minFloating = NSSize(width: Self.floatingMinWidth, height: Self.floatingMinHeight)
        let maxFloating = NSSize(width: Self.floatingMaxWidth, height: Self.floatingMaxManualHeight)
        drawerPanel.pinnedMinSize = minFloating
        drawerPanel.pinnedMaxSize = maxFloating
        drawerPanel.isPinnedFloating = true
        drawerPanel.allowsOffscreenPlacement = false
        drawerPanel.styleMask.insert(.resizable)
        drawerPanel.minSize = minFloating
        drawerPanel.contentMinSize = minFloating
        drawerPanel.maxSize = maxFloating
        drawerPanel.contentMaxSize = maxFloating
        drawerPanel.isMovable = true
        drawerPanel.isMovableByWindowBackground = true
        drawerPanel.hasShadow = true
        drawerPanel.level = .floating
        drawerPanel.collectionBehavior = [
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
            .canJoinAllSpaces
        ]
        edgeSlideContainerView?.configureEdgeInsets(leading: 0, vertical: 0, layoutImmediately: layoutImmediately)
        edgeSlideContainerView?.applyEdgeShadow(enabled: false, isDark: settingsStore.theme == .dark)
        edgeSlideContainerView?.setTranslationX(0)
    }

    private func applyFixedEdgeHostFrame(_ hostFrame: NSRect) {
        let wasProgrammatic = drawerPanel.isProgrammaticResize
        drawerPanel.isProgrammaticResize = true
        drawerPanel.setFrame(hostFrame, display: true)
        drawerPanel.isProgrammaticResize = wasProgrammatic
    }

    private func cancelPendingDrawerWindowAnimations() {
        // Cancel any lingering NSAnimationContext alpha/frame animation (e.g. from drag-snap)
        // by overriding immediately with a zero-duration non-animated commit.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            (drawerPanel as NSWindow).animator().alphaValue = 1
        }
        edgeSlideContainerView?.clearNotchSuctionAnimation()
        drawerPanel.alphaValue = 1
    }

    func dockFloatingWindowToRightEdge(
        displayID: CGDirectDisplayID,
        verticalCenterRatio: CGFloat = 0.5,
        animated: Bool = true
    ) {
        let displays = currentDisplays()
        guard let targetDisplay = displays.first(where: { $0.displayID == displayID })
                ?? displays.first(where: { NotchGeometry.hasOuterRightEdge($0, in: displays) }) else {
            return
        }

        cancelCollapse()
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        stopEdgeDisplayLink()
        clearNotchSnapHint()
        clearRightEdgeDockHint()
        isNativeWindowDragging = false
        dragSession = nil
        resetNoteSwipeState()
        isTrackingBackgroundMove = false
        drawerPanel.isDraggingFloatingWindow = false
        cancelPendingDrawerWindowAnimations()

        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        drawerState.highlightedNoteID = nil
        slashSession.reset()
        slashPopupController.hide()
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        store.flush(waitForDisk: false)
        cancelPendingActivation()
        if isDrawerActivated, startsEventMonitoring, NSApp.isActive {
            returnFocusToPreviousApp()
        }

        let droppedContentFrame = currentDrawerFrame
        let currentContentSize = droppedContentFrame.size
        let panelSize = NSSize(
            width: max(currentContentSize.width >= Self.floatingMinWidth ? currentContentSize.width : floatingWidth, Self.floatingMinWidth),
            height: max(currentContentSize.height, Self.floatingMinHeight)
        )

        dockedEdgeDisplayID = targetDisplay.displayID
        dockedEdgeVerticalCenterRatio = min(max(verticalCenterRatio, 0.08), 0.92)
        activeExpandedDisplayID = targetDisplay.displayID
        invalidatePendingFullScreenChecks()
        suppressEdgeHoverReopenUntilExit = true
        activeEdgeCollapseReason = .explicit
        hotPanel.orderOut(nil)

        configureRightEdgeDockedPanelAttributes(for: targetDisplay)

        let hostFrame = NotchGeometry.edgeDockedHostFrame(
            verticalCenterRatio: dockedEdgeVerticalCenterRatio,
            panelSize: panelSize,
            in: targetDisplay
        )
        applyFixedEdgeHostFrame(hostFrame)

        drawerPanel.allowsKeyActivation = false
        drawerPanel.makeFirstResponder(nil)
        drawerState.isPinned = true
        drawerState.isRightEdgeDocked = true
        drawerState.floatingSize = panelSize
        drawerState.revealProgress = 1
        hostingView?.layoutSubtreeIfNeeded()

        refreshFullScreenStateForEdgeDock()

        if animated && shouldAnimateRightEdgeMotion {
            isExpanded = true
            drawerState.isExpanded = true
            drawerState.isRightEdgeRevealed = true
            let overhangRight = max(0, droppedContentFrame.maxX - targetDisplay.frame.maxX)
            let travelDistance = max(hostFrame.width, 1)
            let initialProgress = min(max(1.0 - Double(overhangRight / travelDistance), 0.05), 1.0)
            rightEdgeMotion.beginCollapse(fromProgress: initialProgress)
            applyRightEdgeVisualState()
            if startsEventMonitoring {
                drawerPanel.orderFrontRegardless()
            }
            startEdgeDisplayLinkIfNeeded()
            syncEdgeMouseMovedMonitoring()
            syncNotchIdleMonitoring()
        } else {
            rightEdgeMotion.snapCollapsed()
            isExpanded = false
            drawerState.isExpanded = false
            drawerState.isRightEdgeRevealed = false
            suppressEdgeHoverReopenUntilExit = isPointInEdgeHandleHoverZone(pointerLocationProvider())
            applyRightEdgeVisualState()
            drawerPanel.orderOut(nil)
            syncEdgeHandlePanel()
            syncEdgeMouseMovedMonitoring()
            syncNotchIdleMonitoring()
        }
    }

    func revealEdgeDockedPanel(
        animated: Bool = true,
        activate: Bool = false,
        routingToGoalIfFirstOpenToday: Bool = true
    ) {
        guard isRightEdgeDocked, !isEdgeHandleHiddenForFullScreen else { return }
        if printPreviewController.isPresenting {
            printPreviewController.dismiss(animated: false)
        }
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        if activate {
            suppressEdgeHoverReopenUntilExit = false
        }
        guard let display = resolvedDockedEdgeDisplay() else { return }

        switch rightEdgeMotion.phase {
        case .revealed:
            if activate {
                activateEditor()
            }
            return

        case .revealing:
            if activate {
                activateEditor()
            }
            startEdgeDisplayLinkIfNeeded()
            syncEdgeMouseMovedMonitoring()
            return

        case .collapsing:
            // Seamless mid-flight reversal: keep exact current progress & velocity without teleporting.
            isExpanded = true
            drawerState.isExpanded = true
            drawerState.isRightEdgeRevealed = true
            rightEdgeMotion.beginReveal()
            if activate {
                activateEditor()
            } else {
                drawerPanel.allowsKeyActivation = false
                if startsEventMonitoring {
                    drawerPanel.orderFrontRegardless()
                }
            }
            if !animated || !shouldAnimateRightEdgeMotion {
                rightEdgeMotion.snapRevealed()
                stopEdgeDisplayLink()
                applyRightEdgeVisualState()
            } else {
                applyRightEdgeVisualState()
                startEdgeDisplayLinkIfNeeded()
            }
            syncEdgeMouseMovedMonitoring()
            slashPopupController.sync()
            return

        case .collapsed:
            break
        }

        prepareGoalPageForOpening(routingToGoal: routingToGoalIfFirstOpenToday)

        let targetWidth = min(max(floatingWidth, Self.floatingMinWidth), Self.floatingMaxWidth)
        let targetHeight: CGFloat
        if hasManualFloatingHeight, let existingHeight = drawerState.floatingSize?.height {
            targetHeight = min(max(existingHeight, Self.floatingMinHeight), Self.floatingMaxManualHeight)
        } else {
            targetHeight = desiredFloatingHeight(forWidth: targetWidth, on: display)
        }
        let targetSize = NSSize(width: targetWidth, height: targetHeight)

        configureRightEdgeDockedPanelAttributes(for: display)
        cancelPendingDrawerWindowAnimations()

        let hostFrame = NotchGeometry.edgeDockedHostFrame(
            verticalCenterRatio: dockedEdgeVerticalCenterRatio,
            panelSize: targetSize,
            in: display
        )

        presentationGeneration += 1
        activeExpandedDisplayID = display.displayID
        isExpanded = true
        drawerState.isPinned = true
        drawerState.isRightEdgeDocked = true
        drawerState.isRightEdgeRevealed = true
        drawerState.isExpanded = true
        drawerState.revealProgress = 1
        drawerState.floatingSize = targetSize

        applyFixedEdgeHostFrame(hostFrame)
        hostingView?.layoutSubtreeIfNeeded()
        if !drawerState.isShowingGoalPage {
            editorInteractionState.attachToEditorIfNeeded(searchingIn: hostingView)
        } else {
            updateAutoGrowHeight(allowShrink: false, animated: false, ensureCaretVisible: false)
        }
        schedulePrewarmSwipeNeighbors()

        if animated && shouldAnimateRightEdgeMotion {
            rightEdgeMotion.beginReveal()
            // Position content layer fully clipped off-screen BEFORE ordering front to prevent any 1-frame flash.
            applyRightEdgeVisualState()
            if activate {
                activateEditor()
            } else {
                drawerPanel.allowsKeyActivation = false
                if startsEventMonitoring {
                    drawerPanel.orderFrontRegardless()
                }
            }
            startEdgeDisplayLinkIfNeeded()
        } else {
            rightEdgeMotion.snapRevealed()
            applyRightEdgeVisualState()
            if activate {
                activateEditor()
            } else {
                drawerPanel.allowsKeyActivation = false
                if startsEventMonitoring {
                    drawerPanel.orderFrontRegardless()
                }
            }
        }
        syncEdgeMouseMovedMonitoring()
        syncMousePollingState()
        slashPopupController.sync()
    }

    private func prepareGoalPageForOpening(routingToGoal: Bool = true) {
        guard routingToGoal else {
            // Explicit note/new-note entry: run cross-day cleanup at most once without consuming
            // today's first-open routing.
            _ = goalStore.performCrossDayCleanupIfNeeded(now: nowProvider())
            drawerState.isShowingCompletedTodayList = false
            drawerState.isShowingGoalPage = false
            return
        }
        let outcome = goalStore.handlePanelOpening(now: nowProvider())
        if outcome.isFirstOpenToday {
            drawerState.isShowingCompletedTodayList = false
            drawerState.isShowingGoalPage = outcome.shouldRouteToTodayPage
        } else if !goalStore.hasDoneTodos {
            drawerState.isShowingCompletedTodayList = false
        }
    }

    private func cancelPendingEdgeHoverIntent(suppressIfPointerInZone: Bool) {
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        if suppressIfPointerInZone && isPointInEdgeHandleHoverZone(pointerLocationProvider()) {
            suppressEdgeHoverReopenUntilExit = true
        }
    }

    func hideEdgeDockedPanel(
        animated: Bool = true,
        returnFocus: Bool = false,
        reason: RightEdgeCollapseReason = .explicit
    ) {
        guard isRightEdgeDocked else { return }
        cancelPendingEdgeHoverIntent(suppressIfPointerInZone: reason == .explicit)
        guard rightEdgeMotion.phase != .collapsed else { return }
        activeEdgeCollapseReason = reason
        if reason == .explicit {
            suppressEdgeHoverReopenUntilExit = true
        }

        if rightEdgeMotion.phase == .collapsing && animated && shouldAnimateRightEdgeMotion {
            return
        }

        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        resetNoteSwipeState()
        drawerState.highlightedNoteID = nil
        slashSession.reset()
        slashPopupController.hide()
        cancelPendingActivation()
        if returnFocus, startsEventMonitoring, NSApp.isActive {
            returnFocusToPreviousApp()
        }
        drawerPanel.allowsKeyActivation = false
        drawerPanel.makeFirstResponder(nil)

        if animated && shouldAnimateRightEdgeMotion {
            // Keep `drawerState.isExpanded` intact while sliding away so header chrome never flashes out at t=0.
            rightEdgeMotion.beginCollapse()
            applyRightEdgeVisualState()
            startEdgeDisplayLinkIfNeeded()
            syncEdgeMouseMovedMonitoring()
        } else {
            rightEdgeMotion.snapCollapsed()
            stopEdgeDisplayLink()
            finishEdgeCollapse()
        }
    }

    /// Starts a live animated collapse phase without immediately snapping, for deterministic frame-stepping tests.
    func beginRightEdgeMotionCollapseForTesting(reason: RightEdgeCollapseReason = .hoverLeave) {
        guard isRightEdgeDocked, rightEdgeMotion.phase != .collapsed else { return }
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        activeEdgeCollapseReason = reason
        if reason == .explicit {
            suppressEdgeHoverReopenUntilExit = true
        }
        drawerPanel.allowsKeyActivation = false
        rightEdgeMotion.beginCollapse()
        applyRightEdgeVisualState()
    }

    func stepRightEdgeMotion(dt: TimeInterval) {
        guard isRightEdgeDocked, rightEdgeMotion.isAnimating else { return }
        let settled = rightEdgeMotion.step(dt: dt)
        applyRightEdgeVisualState()
        if settled {
            stopEdgeDisplayLink()
            if rightEdgeMotion.phase == .collapsed {
                finishEdgeCollapse()
            } else {
                // Ensure exact identity transform on arrival.
                edgeSlideContainerView?.setTranslationX(0)
                syncEdgeMouseMovedMonitoring()
                slashPopupController.sync()
                if pendingAutoGrowAfterEdgeReveal {
                    pendingAutoGrowAfterEdgeReveal = false
                    scheduleAutoGrow(allowShrink: true, ensureCaretVisible: false)
                }
            }
        }
    }

    private func finishEdgeCollapse() {
        pendingAutoGrowAfterEdgeReveal = false
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        store.flush(waitForDisk: false)
        isExpanded = false
        drawerPanel.allowsKeyActivation = false
        drawerPanel.makeFirstResponder(nil)
        drawerState.isRightEdgeRevealed = false
        drawerState.isExpanded = false
        if activeEdgeCollapseReason == .explicit {
            suppressEdgeHoverReopenUntilExit = isPointInEdgeHandleHoverZone(pointerLocationProvider())
        } else {
            suppressEdgeHoverReopenUntilExit = false
        }
        applyRightEdgeVisualState()
        drawerPanel.orderOut(nil)
        notePageSnapshotCache.trimForIdle(keepCount: 4)
        syncEdgeHandlePanel()
        syncEdgeMouseMovedMonitoring()
        syncMousePollingState()
    }

    private func applyRightEdgeVisualState() {
        guard isRightEdgeDocked else { return }
        let scale = resolvedDockedEdgeDisplay()?.backingScaleFactor ?? 2.0
        let travelDistance = drawerPanel.frame.width
        let rawTx = rightEdgeMotion.drawerTranslationX(travelDistance: travelDistance)
        let tx = rightEdgeMotion.phase == .revealed
            ? 0
            : NotchGeometry.pixelAlignedRound(rawTx, scale: scale)
        edgeSlideContainerView?.setTranslationX(tx)

        // Continuous edge handle transition coupled to `progress ∈ [0, 0.25]`.
        if isEdgeHandleHiddenForFullScreen {
            isPointerInsideEdgeHandleTrackingArea = false
            edgeHandlePanel.alphaValue = 0
            edgeHandlePanel.orderOut(nil)
            return
        }
        if rightEdgeMotion.shouldShowHandleWindow {
            if let display = resolvedDockedEdgeDisplay() {
                let visualSize = focusTimer.active
                    ? NotchGeometry.edgeHandleTimingSize
                    : NotchGeometry.edgeHandleIdleSize
                let hoverFrame = NotchGeometry.edgeHandleHoverFrame(
                    verticalCenterRatio: dockedEdgeVerticalCenterRatio,
                    visualSize: visualSize,
                    in: display
                )
                if edgeHandlePanel.frame != hoverFrame {
                    edgeHandlePanel.placeAtNotch(hoverFrame)
                }
            }
            edgeHandlePanel.alphaValue = rightEdgeMotion.handleAlpha
            edgeHandleContainerView?.setHorizontalShift(
                NotchGeometry.pixelAlignedRound(rightEdgeMotion.handleHorizontalShift, scale: scale)
            )
            if startsEventMonitoring && !edgeHandlePanel.isVisible {
                if drawerPanel.isVisible && drawerPanel.windowNumber > 0 {
                    edgeHandlePanel.order(.below, relativeTo: drawerPanel.windowNumber)
                } else {
                    edgeHandlePanel.orderFrontRegardless()
                }
            }
        } else {
            isPointerInsideEdgeHandleTrackingArea = false
            edgeHandlePanel.alphaValue = 0
            edgeHandleContainerView?.setHorizontalShift(RightEdgeDockMotion.handleRetractOffset)
            if edgeHandlePanel.isVisible {
                edgeHandlePanel.orderOut(nil)
            }
        }
    }

    private func startEdgeDisplayLinkIfNeeded() {
        guard startsEventMonitoring, isRightEdgeDocked, rightEdgeMotion.isAnimating else { return }
        guard edgeDisplayLink == nil else { return }
        lastEdgeDisplayLinkTimestamp = nil
        let link = drawerPanel.displayLink(target: self, selector: #selector(edgeDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        edgeDisplayLink = link
    }

    private func stopEdgeDisplayLink() {
        edgeDisplayLink?.invalidate()
        edgeDisplayLink = nil
        lastEdgeDisplayLinkTimestamp = nil
    }

    @objc private func edgeDisplayLinkTick(_ link: CADisplayLink) {
        let dt: TimeInterval
        if let last = lastEdgeDisplayLinkTimestamp {
            dt = link.timestamp - last
        } else {
            let estimated = link.targetTimestamp - link.timestamp
            dt = (estimated > 0 && estimated <= RightEdgeDockMotion.maxStepDt) ? estimated : (1.0 / 120.0)
        }
        lastEdgeDisplayLinkTimestamp = link.timestamp
        stepRightEdgeMotion(dt: dt)
    }

    private func undockFromRightEdgeDuringDrag(targetContentFrame: NSRect? = nil) {
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        stopEdgeDisplayLink()
        invalidatePendingFullScreenChecks()
        var resolvedContentFrame = targetContentFrame ?? currentVisibleRightEdgeContentFrame
        let clampedWidth = min(max(resolvedContentFrame.width, Self.floatingMinWidth), Self.floatingMaxWidth)
        let clampedHeight = min(max(resolvedContentFrame.height, Self.floatingMinHeight), Self.floatingMaxManualHeight)
        if abs(clampedHeight - resolvedContentFrame.height) > 0.01 {
            // Preserve the visual top edge (`maxY`) under the drag hand if a tall auto-grown panel
            // exceeds the free-floating height cap.
            resolvedContentFrame.origin.y = resolvedContentFrame.maxY - clampedHeight
            resolvedContentFrame.size.height = clampedHeight
        }
        resolvedContentFrame.size.width = clampedWidth
        dockedEdgeDisplayID = nil
        pendingAutoGrowAfterEdgeReveal = false
        isEdgeHandleHiddenForFullScreen = false
        suppressEdgeHoverReopenUntilExit = false
        activeEdgeCollapseReason = .hoverLeave
        isPointerInsideEdgeHandleTrackingArea = false
        syncFullScreenRecoveryTimer()
        rightEdgeMotion.snapCollapsed()
        edgeHandlePanel.orderOut(nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restoreFreeFloatingPanelAttributes(layoutImmediately: false)
        applyProgrammaticFloatingFrame(resolvedContentFrame, animated: false)
        edgeSlideContainerView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
        drawerState.isRightEdgeDocked = false
        drawerState.isRightEdgeRevealed = false
        drawerState.isExpanded = true
        drawerState.floatingSize = resolvedContentFrame.size
        isExpanded = true
        if focusTimer.active {
            updateTimerPanel(active: true)
        }
        syncEdgeMouseMovedMonitoring()
        syncMousePollingState()
    }

    private func undockFromRightEdgeToFloating(animated: Bool) {
        guard isRightEdgeDocked else { return }
        let display = resolvedDockedEdgeDisplay()
        if !isRightEdgeRevealed {
            revealEdgeDockedPanel(animated: false, activate: true)
        }
        var targetFrame = currentRightEdgeContentFrame
        if let display {
            targetFrame.origin.x = max(display.visibleFrame.minX + 12, display.frame.maxX - targetFrame.width - 28)
        }
        undockFromRightEdgeDuringDrag(targetContentFrame: currentRightEdgeContentFrame)
        targetFrame.size = drawerPanel.frame.size
        targetFrame.origin.y = drawerPanel.frame.origin.y
        applyProgrammaticFloatingFrame(targetFrame, animated: animated && startsEventMonitoring)
        slashPopupController.sync()
    }

    private func clearEdgeDockState() {
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        stopEdgeDisplayLink()
        invalidatePendingFullScreenChecks()
        dockedEdgeDisplayID = nil
        pendingAutoGrowAfterEdgeReveal = false
        isEdgeHandleHiddenForFullScreen = false
        suppressEdgeHoverReopenUntilExit = false
        activeEdgeCollapseReason = .hoverLeave
        isPointerInsideEdgeHandleTrackingArea = false
        syncFullScreenRecoveryTimer()
        rightEdgeMotion.snapCollapsed()
        drawerState.isRightEdgeDocked = false
        drawerState.isRightEdgeRevealed = false
        drawerState.isRightEdgeDockTargeted = false
        rightEdgeDockTargetDisplayID = nil
        drawerPanel.allowsOffscreenPlacement = false
        edgeSlideContainerView?.configureEdgeInsets(leading: 0, vertical: 0)
        edgeSlideContainerView?.applyEdgeShadow(enabled: false, isDark: settingsStore.theme == .dark)
        edgeSlideContainerView?.setTranslationX(0)
        edgeHandlePanel.orderOut(nil)
        syncEdgeMouseMovedMonitoring()
        syncMousePollingState()
    }

    private func resolvedDockedEdgeDisplay() -> DisplayMetrics? {
        let displays = currentDisplays()
        guard !displays.isEmpty else { return nil }
        if let dockedID = dockedEdgeDisplayID,
           let matched = displays.first(where: { $0.displayID == dockedID }),
           NotchGeometry.hasOuterRightEdge(matched, in: displays) {
            return matched
        }
        // If the previous docked display was disconnected or is now interior,
        // migrate cleanly to the rightmost display that has an outer right edge.
        let fallback = displays
            .filter { NotchGeometry.hasOuterRightEdge($0, in: displays) }
            .max(by: { $0.frame.maxX < $1.frame.maxX })
        if let fallback, fallback.displayID != dockedEdgeDisplayID {
            dockedEdgeDisplayID = fallback.displayID
            invalidatePendingFullScreenChecks()
        }
        return fallback
    }

    private func syncEdgeHandlePanel(timing: Bool? = nil) {
        guard isRightEdgeDocked else {
            if rightEdgeDockTargetDisplayID == nil {
                edgeHandlePanel.orderOut(nil)
            }
            return
        }
        guard rightEdgeMotion.shouldShowHandleWindow else {
            edgeHandlePanel.alphaValue = 0
            edgeHandlePanel.orderOut(nil)
            return
        }
        guard let display = resolvedDockedEdgeDisplay() else {
            edgeHandlePanel.orderOut(nil)
            return
        }
        let visualSize = (timing ?? focusTimer.active)
            ? NotchGeometry.edgeHandleTimingSize
            : NotchGeometry.edgeHandleIdleSize
        let hoverFrame = NotchGeometry.edgeHandleHoverFrame(
            verticalCenterRatio: dockedEdgeVerticalCenterRatio,
            visualSize: visualSize,
            in: display
        )
        edgeHandlePanel.placeAtNotch(hoverFrame)
        edgeHandlePanel.alphaValue = rightEdgeMotion.handleAlpha
        edgeHandleContainerView?.setHorizontalShift(
            NotchGeometry.pixelAlignedRound(rightEdgeMotion.handleHorizontalShift, scale: display.backingScaleFactor)
        )
        if isEdgeHandleHiddenForFullScreen {
            edgeHandlePanel.orderOut(nil)
        } else if startsEventMonitoring {
            edgeHandlePanel.orderFrontRegardless()
        }
    }

    private func invalidatePendingFullScreenChecks() {
        fullScreenCheckGeneration += 1
    }

    func refreshFullScreenStateForEdgeDock() {
        guard isRightEdgeDocked, let display = resolvedDockedEdgeDisplay() else { return }
        if usesCustomFullScreenChecker || !startsEventMonitoring {
            let fullScreen = fullScreenChecker(display.displayID)
            updateEdgeDockFullScreenState(isFullScreen: fullScreen)
            return
        }
        fullScreenCheckGeneration += 1
        let generation = fullScreenCheckGeneration
        let displayID = display.displayID
        let screenBounds = CGDisplayBounds(displayID)
        let safeTop = NSScreen.screens
            .first(where: { $0.displayID == displayID })?
            .safeAreaInsets.top ?? 0
        let ownPID = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let occupied = Self.queryFullScreenOccupied(
                displayCGBounds: screenBounds,
                safeAreaTop: safeTop,
                ownPID: ownPID
            )
            Task { @MainActor [weak self] in
                self?.applyAsyncFullScreenResult(occupied, generation: generation, displayID: displayID)
            }
        }
    }

    func applyAsyncFullScreenResult(_ isFullScreen: Bool, generation: Int, displayID: CGDirectDisplayID) {
        guard isRightEdgeDocked,
              fullScreenCheckGeneration == generation,
              dockedEdgeDisplayID == displayID else {
            return
        }
        updateEdgeDockFullScreenState(isFullScreen: isFullScreen)
    }

    private func syncFullScreenRecoveryTimer() {
        let shouldRun = isRightEdgeDocked && isEdgeHandleHiddenForFullScreen && !isSystemAsleep
        if shouldRun {
            guard fullScreenRecoveryTimer == nil else { return }
            let timer = Timer(
                timeInterval: 1.5,
                target: self,
                selector: #selector(fullScreenRecoveryTick),
                userInfo: nil,
                repeats: true
            )
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            fullScreenRecoveryTimer = timer
        } else {
            fullScreenRecoveryTimer?.invalidate()
            fullScreenRecoveryTimer = nil
        }
    }

    @objc private func fullScreenRecoveryTick(_ timer: Timer) {
        guard isRightEdgeDocked, isEdgeHandleHiddenForFullScreen else {
            syncFullScreenRecoveryTimer()
            return
        }
        refreshFullScreenStateForEdgeDock()
    }

    func triggerFullScreenRecoveryCheckForTesting() {
        guard isRightEdgeDocked, isEdgeHandleHiddenForFullScreen else { return }
        refreshFullScreenStateForEdgeDock()
    }

    func updateEdgeDockFullScreenState(isFullScreen: Bool) {
        guard isRightEdgeDocked else { return }
        if isEdgeHandleHiddenForFullScreen == isFullScreen {
            syncFullScreenRecoveryTimer()
            if !isFullScreen && rightEdgeMotion.phase == .collapsed {
                syncEdgeHandlePanel()
            }
            return
        }
        isEdgeHandleHiddenForFullScreen = isFullScreen
        syncFullScreenRecoveryTimer()
        if isFullScreen {
            cancelEdgeHoverEnter()
            cancelEdgeCollapse()
            if rightEdgeMotion.isVisibleOnScreen && dragSession == nil {
                hideEdgeDockedPanel(animated: false, returnFocus: false, reason: .explicit)
            }
            isPointerInsideEdgeHandleTrackingArea = false
            edgeHandlePanel.orderOut(nil)
        } else {
            syncEdgeHandlePanel()
        }
    }

    func handleEdgeHandleClick() {
        guard isRightEdgeDocked, !isEdgeHandleHiddenForFullScreen else { return }
        suppressEdgeHoverReopenUntilExit = false
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        revealEdgeDockedPanel(animated: true, activate: true)
    }

    func handleRightEdgeOutsideClick(at location: NSPoint) {
        guard isRightEdgeDocked, rightEdgeMotion.isVisibleOnScreen else { return }
        guard !workspaceState.isPreviewingShelfItem else { return }
        guard !isPointInEdgeDockedContentOrSlash(location) else { return }
        hideEdgeDockedPanel(animated: true, returnFocus: false, reason: .explicit)
    }

    private func handleEdgeHandleHoverChanged(_ isHovering: Bool) {
        isPointerInsideEdgeHandleTrackingArea = isHovering
        guard isRightEdgeDocked, !isEdgeHandleHiddenForFullScreen else {
            cancelEdgeHoverEnter()
            return
        }
        let pressed = NSEvent.pressedMouseButtons
        if isHovering {
            if pressed & 1 != 0 {
                cancelEdgeHoverEnter()
                return
            }
            if suppressEdgeHoverReopenUntilExit {
                cancelEdgeHoverEnter()
                return
            }
            if rightEdgeMotion.phase == .collapsing {
                if activeEdgeCollapseReason == .hoverLeave {
                    cancelEdgeCollapse()
                    revealEdgeDockedPanel(animated: true, activate: false)
                }
            } else if rightEdgeMotion.phase == .collapsed {
                if startsEventMonitoring {
                    refreshFullScreenStateForEdgeDock()
                }
                scheduleEdgeHoverEnter()
            } else {
                cancelEdgeCollapse()
            }
        } else {
            if rightEdgeMotion.phase == .collapsed {
                suppressEdgeHoverReopenUntilExit = false
                cancelEdgeHoverEnter()
            } else if rightEdgeMotion.isVisibleOnScreen {
                handleEdgeDockPointer(pointerLocationProvider(), pressedMouseButtons: pressed)
            }
        }
    }

    private func scheduleEdgeHoverEnter() {
        guard edgeHoverEnterTask == nil else { return }
        guard isRightEdgeDocked,
              !isEdgeHandleHiddenForFullScreen,
              !suppressEdgeHoverReopenUntilExit,
              rightEdgeMotion.phase == .collapsed else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.edgeHoverEnterTask = nil
            guard self.isRightEdgeDocked,
                  !self.isEdgeHandleHiddenForFullScreen,
                  !self.suppressEdgeHoverReopenUntilExit,
                  self.rightEdgeMotion.phase == .collapsed else { return }
            let pressed = self.startsEventMonitoring ? NSEvent.pressedMouseButtons : 0
            guard pressed & 1 == 0 else { return }
            let pointer = self.pointerLocationProvider()
            guard self.isPointerInsideEdgeHandleTrackingArea || self.isPointInEdgeHandleHoverZone(pointer) else {
                return
            }
            self.revealEdgeDockedPanel(animated: true, activate: false)
        }
        edgeHoverEnterTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + RightEdgeDockMotion.hoverEnterDelay, execute: task)
    }

    private func cancelEdgeHoverEnter() {
        edgeHoverEnterTask?.cancel()
        edgeHoverEnterTask = nil
    }

    private func scheduleEdgeCollapse() {
        guard edgeCollapseTask == nil else { return }
        guard isRightEdgeDocked,
              (rightEdgeMotion.phase == .revealing || rightEdgeMotion.phase == .revealed),
              dragSession == nil else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.edgeCollapseTask = nil
            guard self.isRightEdgeDocked,
                  (self.rightEdgeMotion.phase == .revealing || self.rightEdgeMotion.phase == .revealed),
                  self.dragSession == nil else { return }
            guard !self.shouldKeepEdgeDockedPanelOpen() else { return }
            guard !self.isPointInEdgeDockedStayRegion(self.pointerLocationProvider()) else { return }
            self.hideEdgeDockedPanel(animated: true, returnFocus: false, reason: .hoverLeave)
        }
        edgeCollapseTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + RightEdgeDockMotion.leaveGraceDelay, execute: task)
    }

    private func cancelEdgeCollapse() {
        edgeCollapseTask?.cancel()
        edgeCollapseTask = nil
    }

    private func shouldKeepEdgeDockedPanelOpen() -> Bool {
        activeMenuTrackingCount > 0
            || isModalPanelActive
            || dragSession != nil
            || isNoteSwipeActive
            || isDrawerActivated
            || editorInteractionState.hasKeyboardFocus(requireActiveKeyWindow: startsEventMonitoring)
            || editorInteractionState.isDraggingSelection
            || editorInteractionState.hasMarkedText()
            || workspaceState.isDraggingShelfItem
            || workspaceState.isPreviewingShelfItem
            || drawerState.highlightedNoteID != nil
            || slashSession.isPresented
    }

    private func isPointInEdgeHandleHoverZone(_ point: NSPoint) -> Bool {
        guard let display = resolvedDockedEdgeDisplay() else { return false }
        let visualSize = focusTimer.active
            ? NotchGeometry.edgeHandleTimingSize
            : NotchGeometry.edgeHandleIdleSize
        let hoverRect = NotchGeometry.edgeHandleHoverFrame(
            verticalCenterRatio: dockedEdgeVerticalCenterRatio,
            visualSize: visualSize,
            in: display
        )
        let expandedRight = NSRect(
            x: hoverRect.minX,
            y: hoverRect.minY,
            width: hoverRect.width + 4,
            height: hoverRect.height
        )
        return NotchGeometry.containsPoint(point, in: expandedRight, inclusiveMaxEdge: true)
    }

    /// Exact currently-exposed visible content area (excluding the transparent shadow inset
    /// and any unrevealed portion during early slide-in) + slash menu, used for outside-click dismissal.
    private func isPointInEdgeDockedContentOrSlash(_ point: NSPoint) -> Bool {
        let visible = currentVisibleRightEdgeContentFrame
        if visible.width > 0.5 && NotchGeometry.containsPoint(point, in: visible, inclusiveMaxEdge: true) {
            return true
        }
        if let slashFrame = slashPopupController.visibleFrame,
           NotchGeometry.containsPoint(point, in: slashFrame, inclusiveMaxEdge: true) {
            return true
        }
        return false
    }

    /// Expanded stay region with spatial hysteresis: target content frame (+16pt left, ±12pt vertical)
    /// union widened handle hover zone union slash popup frame.
    private func isPointInEdgeDockedStayRegion(_ point: NSPoint) -> Bool {
        let content = currentRightEdgeContentFrame
        let stayRect = NSRect(
            x: content.minX - NotchGeometry.edgeStayLeftMargin,
            y: content.minY - NotchGeometry.edgeStayVerticalMargin,
            width: content.width + NotchGeometry.edgeStayLeftMargin + 4,
            height: content.height + NotchGeometry.edgeStayVerticalMargin * 2
        )
        if NotchGeometry.containsPoint(point, in: stayRect, inclusiveMaxEdge: true) {
            return true
        }
        if isPointInEdgeHandleHoverZone(point) {
            return true
        }
        if let slashFrame = slashPopupController.visibleFrame,
           NotchGeometry.containsPoint(point, in: slashFrame.insetBy(dx: -12, dy: -12), inclusiveMaxEdge: true) {
            return true
        }
        return false
    }

    private func handleEdgeDockPointer(_ point: NSPoint, pressedMouseButtons: Int) {
        guard !isEdgeHandleHiddenForFullScreen else {
            cancelEdgeHoverEnter()
            cancelEdgeCollapse()
            return
        }

        switch rightEdgeMotion.phase {
        case .collapsed:
            if isPointInEdgeHandleHoverZone(point) {
                if !suppressEdgeHoverReopenUntilExit && pressedMouseButtons & 1 == 0 {
                    scheduleEdgeHoverEnter()
                }
            } else {
                suppressEdgeHoverReopenUntilExit = false
                cancelEdgeHoverEnter()
            }

        case .collapsing:
            if activeEdgeCollapseReason == .explicit || suppressEdgeHoverReopenUntilExit {
                // Never bounce back open during an explicit dismissal (Esc, outside click, app switch, or drag-dock drop).
                return
            }
            if pressedMouseButtons & 1 == 0,
               (isPointInEdgeHandleHoverZone(point) || isPointInEdgeDockedStayRegion(point)) {
                cancelEdgeCollapse()
                revealEdgeDockedPanel(animated: true, activate: false)
            }

        case .revealing, .revealed:
            if shouldKeepEdgeDockedPanelOpen() {
                cancelEdgeCollapse()
                return
            }
            if isPointInEdgeDockedStayRegion(point) {
                cancelEdgeCollapse()
            } else {
                scheduleEdgeCollapse()
            }
        }
    }

    private func syncEdgeMouseMovedMonitoring() {
        let shouldMonitor = startsEventMonitoring && isRightEdgeDocked && rightEdgeMotion.phase != .collapsed
        if shouldMonitor {
            if edgeGlobalMouseMovedMonitor == nil {
                edgeGlobalMouseMovedMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                    guard let self, self.isRightEdgeDocked else { return }
                    self.handleEdgeDockPointer(
                        self.pointerLocationProvider(),
                        pressedMouseButtons: NSEvent.pressedMouseButtons
                    )
                }
            }
            if edgeLocalMouseMovedMonitor == nil {
                edgeLocalMouseMovedMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                    guard let self, self.isRightEdgeDocked else { return event }
                    self.handleEdgeDockPointer(
                        self.pointerLocationProvider(),
                        pressedMouseButtons: NSEvent.pressedMouseButtons
                    )
                    return event
                }
            }
        } else {
            if let monitor = edgeGlobalMouseMovedMonitor {
                NSEvent.removeMonitor(monitor)
                edgeGlobalMouseMovedMonitor = nil
            }
            if let monitor = edgeLocalMouseMovedMonitor {
                NSEvent.removeMonitor(monitor)
                edgeLocalMouseMovedMonitor = nil
            }
        }
    }

    private static func defaultFullScreenCheck(for displayID: CGDirectDisplayID) -> Bool {
        let screen = CGDisplayBounds(displayID)
        let safeTop = NSScreen.screens
            .first(where: { $0.displayID == displayID })?
            .safeAreaInsets.top ?? 0
        return queryFullScreenOccupied(
            displayCGBounds: screen,
            safeAreaTop: safeTop,
            ownPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    nonisolated private static func queryFullScreenOccupied(
        displayCGBounds screen: CGRect,
        safeAreaTop: CGFloat,
        ownPID: pid_t
    ) -> Bool {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        let snapshots: [NotchGeometry.WindowLayerSnapshot] = rawList.compactMap { row in
            guard let layer = row[kCGWindowLayer as String] as? Int,
                  let ownerPID = row[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                return nil
            }
            let ownerName = row[kCGWindowOwnerName as String] as? String ?? ""
            let name = row[kCGWindowName as String] as? String ?? ""
            return NotchGeometry.WindowLayerSnapshot(
                layer: layer,
                ownerPID: ownerPID,
                ownerName: ownerName,
                name: name,
                bounds: bounds
            )
        }
        return NotchGeometry.isDisplayOccupiedByFullScreenApp(
            windows: snapshots,
            displayCGBounds: screen,
            safeAreaTop: safeAreaTop,
            ownPID: ownPID
        )
    }

    func updateNotchSnapHint(pointer: NSPoint, floatingFrame: NSRect) {
        guard isPinned else {
            clearNotchSnapHint()
            return
        }
        let displays = currentDisplays()
        let match = NotchGeometry.notchSnapTarget(
            pointer: pointer,
            floatingFrame: floatingFrame,
            in: displays,
            selection: settingsStore.displaySelection,
            sizePreference: settingsStore.drawerSizePreference,
            currentlyTargetedDisplayID: notchSnapTargetDisplayID
        )

        guard let target = match else {
            clearNotchSnapHint()
            return
        }

        let targetLayout = NotchGeometry.layout(
            screenFrame: target.frame,
            visibleFrame: target.visibleFrame,
            measuredNotchSize: target.measuredNotchSize,
            sizePreference: settingsStore.drawerSizePreference
        )
        let hintFrame = NotchGeometry.snapHintFrame(
            for: targetLayout,
            in: target.frame,
            timing: focusTimer.active
        )
        let changedDisplay = notchSnapTargetDisplayID != target.displayID
        notchSnapTargetDisplayID = target.displayID
        activeHotDisplayID = target.displayID
        if changedDisplay {
            NotchHaptics.perform(.snapTargetHit)
        }
        if !drawerState.isNotchSnapTargeted {
            drawerState.isNotchSnapTargeted = true
        }
        rebuildHotContent(layout: targetLayout, force: changedDisplay)
        if hotPanel.frame != hintFrame {
            hotPanel.placeAtNotch(hintFrame)
        }
        if startsEventMonitoring && (!hotPanel.isVisible || changedDisplay) {
            hotPanel.orderFrontRegardless()
        }
    }

    private func clearNotchSnapHint() {
        guard notchSnapTargetDisplayID != nil || drawerState.isNotchSnapTargeted else { return }
        notchSnapTargetDisplayID = nil
        drawerState.isNotchSnapTargeted = false
        if isPinned {
            if focusTimer.active {
                updateTimerPanel(active: true)
            } else {
                hotPanel.orderOut(nil)
            }
        }
    }

    func snapFloatingWindowBackToNotch(displayID: CGDirectDisplayID, animated: Bool = true) {
        let displays = currentDisplays()
        let targetDisplay = displays.first(where: { $0.displayID == displayID })
            ?? NotchGeometry.resolveDisplay(
                in: displays,
                selection: settingsStore.displaySelection,
                pointerLocation: pointerLocationProvider()
            )
        let targetFrame = displayFrame(for: targetDisplay)
        let targetLayout = layout(for: targetDisplay)
        let resolvedDisplayID = targetDisplay?.displayID ?? resolveScreen()?.displayID

        isNativeWindowDragging = false
        notchSnapTargetDisplayID = nil
        drawerState.isNotchSnapTargeted = false
        dragSession = nil
        resetNoteSwipeState()
        isTrackingBackgroundMove = false
        drawerPanel.isDraggingFloatingWindow = false
        activeExpandedDisplayID = resolvedDisplayID
        activeHotDisplayID = resolvedDisplayID

        let notchRect = NotchGeometry.activationFrame(for: targetLayout, in: targetFrame)

        if animated && startsEventMonitoring && !reduceMotionProvider() {
            presentationGeneration += 1
            let generation = presentationGeneration
            let currentFrame = drawerPanel.frame
            // Keep window size constant during snap-back so SwiftUI never crushes text/toolbar into 185x32;
            // GPU CALayer handles top-center scale suction while the window glides upward and fades out.
            let suctionFrame = NSRect(
                x: round(notchRect.midX - currentFrame.width / 2),
                y: round(notchRect.maxY - currentFrame.height),
                width: currentFrame.width,
                height: currentFrame.height
            )
            drawerPanel.isPinnedFloating = false
            let expectedPlacement = drawerPanel.prepareAnimatedNotchPlacement(suctionFrame)
            edgeSlideContainerView?.animateNotchSuction(duration: 0.18)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                let windowAnimator = (drawerPanel as NSWindow).animator()
                windowAnimator.setFrame(suctionFrame, display: true)
                windowAnimator.alphaValue = 0
            } completionHandler: { [weak self] in
                let finish: @MainActor () -> Void = {
                    guard let self,
                          self.presentationGeneration == generation,
                          self.drawerPanel.placementGeneration == expectedPlacement else { return }
                    self.edgeSlideContainerView?.clearNotchSuctionAnimation()
                    self.drawerPanel.alphaValue = 1
                    self.finishCollapseToNotch(
                        targetDisplayID: resolvedDisplayID,
                        targetFrame: targetFrame,
                        targetLayout: targetLayout
                    )
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated(finish) }
                }
            }
        } else {
            edgeSlideContainerView?.clearNotchSuctionAnimation()
            finishCollapseToNotch(
                targetDisplayID: resolvedDisplayID,
                targetFrame: targetFrame,
                targetLayout: targetLayout
            )
        }
    }

    private func finishCollapseToNotch(
        targetDisplayID: CGDirectDisplayID?,
        targetFrame: NSRect,
        targetLayout: NotchLayout
    ) {
        resetNoteSwipeState()
        drawerState.highlightedNoteID = nil
        pendingOpeningClick = nil
        fullScreenSource = nil
        hasManualFloatingHeight = false
        manualFloatingBaselineHeight = nil
        drawerState.hasManualFloatingHeight = false
        drawerState.isPinned = false
        drawerState.isMorphingToNotch = false
        drawerState.notchPullProgress = 0
        drawerState.floatingSize = nil
        drawerState.dockedHeight = nil
        drawerState.isNotchSnapTargeted = false
        edgeSlideContainerView?.clearNotchSuctionAnimation()
        resetPinnedPanelAttributes()

        cancelCollapse()
        presentationGeneration += 1
        slashSession.reset()
        slashPopupController.hide()
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        store.flush(waitForDisk: false)
        cancelPendingActivation()
        if isDrawerActivated, startsEventMonitoring, NSApp.isActive {
            returnFocusToPreviousApp()
        }
        isExpanded = false
        suppressHoverUntilExit = isInTrigger(pointerLocationProvider())
        drawerPanel.allowsKeyActivation = false
        drawerPanel.makeFirstResponder(nil)
        isRevealedForFileDrag = false
        isHotPanelExpandedForFileDrop = false
        if workspaceState.isShelfDropTargeted {
            workspaceState.isShelfDropTargeted = false
        }
        setDrawerExpanded(false, animated: false)
        activeExpandedDisplayID = nil
        activeHotDisplayID = targetDisplayID
        cachedActiveHotDisplayFrame = targetFrame
        drawerPanel.orderOut(nil)
        notePageSnapshotCache.trimForIdle(keepCount: 4)
        rebuildHotContent(layout: targetLayout, force: true)
        let baseHot = NotchGeometry.activationFrame(for: targetLayout, in: targetFrame)
        let finalHot = focusTimer.active ? baseHot.insetBy(dx: -FocusTimer.wingWidth, dy: 0) : baseHot
        hotPanel.placeAtNotch(finalHot)
        if startsEventMonitoring && settingsStore.triggerMode != .menuBar {
            hotPanel.orderFrontRegardless()
        }
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private func settleFloatingWindowAfterDrag(pointer: NSPoint) {
        let displays = currentDisplays()
        guard let display = NotchGeometry.screenContaining(point: pointer, in: displays) else { return }
        activeExpandedDisplayID = display.displayID
        var frame = drawerPanel.frame
        let maxTop = display.visibleFrame.maxY - 4
        if frame.maxY > maxTop {
            frame.origin.y = maxTop - frame.height
        }
        let minTop = display.visibleFrame.minY + 44
        if frame.maxY < minTop {
            frame.origin.y = minTop - frame.height
        }
        let minVisibleWidth = min(frame.width, 80)
        if frame.maxX < display.visibleFrame.minX + minVisibleWidth {
            frame.origin.x = display.visibleFrame.minX + minVisibleWidth - frame.width
        }
        if frame.minX > display.visibleFrame.maxX - minVisibleWidth {
            frame.origin.x = display.visibleFrame.maxX - minVisibleWidth
        }
        if frame != drawerPanel.frame {
            applyProgrammaticFloatingFrame(frame, animated: startsEventMonitoring)
        }
        if focusTimer.active { updateTimerPanel(active: true) }
    }

    private func currentDisplays() -> [DisplayMetrics] {
        if let cachedDisplays {
            return cachedDisplays
        }
        let resolved = displaysProvider()
        cachedDisplays = resolved
        return resolved
    }

    private func refreshCachedDisplays() {
        cachedDisplays = displaysProvider()
    }

    func resetFloatingHeightToAutoFit(animated: Bool = true) {
        guard isExpanded && isPinned else { return }
        hasManualFloatingHeight = false
        manualFloatingBaselineHeight = nil
        drawerState.hasManualFloatingHeight = false
        updateAutoGrowHeight(allowShrink: true, animated: animated, ensureCaretVisible: false)
    }

    func updateFloatingHeightToFitContent(animated: Bool = false) {
        updateAutoGrowHeight(allowShrink: true, animated: animated, ensureCaretVisible: false)
    }

    private func resolvedDisplayMetricsForPanel() -> DisplayMetrics {
        let displays = currentDisplays()
        if !displays.isEmpty {
            if isPinned {
                let center = NSPoint(x: drawerPanel.frame.midX, y: drawerPanel.frame.midY)
                if let byCenter = NotchGeometry.screenContaining(point: center, in: displays) {
                    return byCenter
                }
            }
            if let activeID = activeExpandedDisplayID,
               let matched = displays.first(where: { $0.displayID == activeID }) {
                return matched
            }
            if let screenID = drawerPanel.screen?.displayID,
               let matched = displays.first(where: { $0.displayID == screenID }) {
                return matched
            }
            return displays[0]
        }
        let screen = drawerPanel.screen ?? activeExpandedScreen() ?? resolveScreen()
        if let metrics = screen?.displayMetrics {
            return metrics
        }
        let fallbackFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        return DisplayMetrics(
            displayID: 0,
            frame: fallbackFrame,
            visibleFrame: fallbackFrame,
            measuredNotchSize: .zero,
            isBuiltIn: true,
            isMain: true
        )
    }

    private func autoGrowChromeHeight(isPinned: Bool, layout: NotchLayout) -> CGFloat {
        let isShelfVisible = workspaceState.isShelfDropTargeted || !fileShelfStore.items.isEmpty
        let shelfContribution: CGFloat = isShelfVisible
            ? (NotebookContentLayoutMetrics.fileShelfHeight + NotebookContentLayoutMetrics.shelfSpacing + 8)
            : 0
        let topPadding = isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset
        return topPadding
            + NotebookContentLayoutMetrics.toolbarHeight
            + NotebookContentLayoutMetrics.editorSpacing
            + NotebookContentLayoutMetrics.markdownSeparatorHeight
            + NotebookContentLayoutMetrics.markdownToolbarHeight
            + shelfContribution
    }

    private func updateAutoGrowHeight(
        allowShrink: Bool,
        animated: Bool,
        ensureCaretVisible: Bool,
        shrinkOnly: Bool = false,
        bypassRapidSuppression: Bool = false
    ) {
        guard isExpanded, !drawerPanel.isUserLiveResizing, dragSession == nil,
              !isNativeWindowDragging, !isTrackingBackgroundMove else { return }
        if isNoteSwipeActive {
            pendingAutoGrowAfterSwipe = true
            return
        }
        if isRightEdgeDocked && rightEdgeMotion.isAnimating {
            pendingAutoGrowAfterEdgeReveal = true
            return
        }

        let current = currentDrawerFrame
        let display = resolvedDisplayMetricsForPanel()
        let activeLayout = NotchGeometry.layout(
            screenFrame: display.frame,
            visibleFrame: display.visibleFrame,
            measuredNotchSize: display.measuredNotchSize,
            sizePreference: settingsStore.drawerSizePreference
        )

        let targetWidth = isPinned ? current.width : activeLayout.expandedSize.width
        let chromeHeight = autoGrowChromeHeight(isPinned: isPinned, layout: activeLayout)
        let baseContentHeight: CGFloat
        if drawerState.isShowingGoalPage {
            baseContentHeight = estimatedGoalPageContentHeight(containerWidth: targetWidth)
        } else {
            let verticalInset = NoteTextInsets.vertical(isPinned: isPinned)
            // Right after a swipe settle, avoid measuring the outgoing note's stale TextKit layout
            // if the live text view hasn't finished swapping to the incoming note yet.
            // Never suppress measurement during active typing or IME composition.
            let isStaleAfterNoteSwipe = bypassRapidSuppression
                && !editorInteractionState.hasMarkedText()
                && !editorInteractionState.isSettled(withStorageText: store.text)
            let measuredTextHeight = isStaleAfterNoteSwipe
                ? nil
                : editorInteractionState.measuredContentHeight(
                    verticalInset: verticalInset,
                    searchingIn: hostingView
                )
            let estimatedHeight = estimatedTextHeight(
                for: store.text,
                containerWidth: targetWidth,
                verticalInset: verticalInset
            )
            if let measuredTextHeight, abs(current.width - targetWidth) <= 2 {
                baseContentHeight = max(measuredTextHeight, 44)
            } else {
                baseContentHeight = max(estimatedHeight, measuredTextHeight ?? 44)
            }
        }

        let bottomExtra = drawerState.isShowingGoalPage
            ? Self.autoGrowGoalPageBottomExtra
            : Self.autoGrowNoteBottomExtra(isPinned: isPinned)
        let desiredEditorHeight = max(
            baseContentHeight + bottomExtra,
            NotebookContentLayoutMetrics.minimumTextEditorHeight
        )
        let rawDesiredHeight = ceil(chromeHeight + desiredEditorHeight)

        let baselineHeight: CGFloat = isPinned
            ? (manualFloatingBaselineHeight ?? Self.floatingMinHeight)
            : activeLayout.expandedSize.height

        let screenCap = floor(display.visibleFrame.height * Self.autoGrowScreenHeightFraction)
        let topY = isPinned ? current.maxY : (display.frame.maxY + activeLayout.expandedTopOffset)
        let availableDownward = floor(topY - (display.visibleFrame.minY + Self.autoGrowBottomScreenMargin))
        let ceiling = min(screenCap, availableDownward)
        let maxAutoHeight = max(baselineHeight, ceiling)

        var targetHeight = min(max(rawDesiredHeight, baselineHeight), maxAutoHeight)
        if !allowShrink {
            targetHeight = max(current.height, targetHeight)
        }
        if shrinkOnly {
            targetHeight = min(current.height, targetHeight)
        }

        let didChangeHeight = abs(targetHeight - current.height) > 2
        if didChangeHeight {
            let now = ProcessInfo.processInfo.systemUptime
            let isRapidRepeat = !bypassRapidSuppression && (now - lastAutoGrowTimestamp) < 0.16
            lastAutoGrowTimestamp = now
            let shouldAnimate = animated
                && !reduceMotionProvider()
                && (startsEventMonitoring || simulatesLiveHeightAnimationForTesting)
                && !editorInteractionState.hasMarkedText()
                && !isRapidRepeat

            if isRightEdgeDocked {
                let effectiveMaxHostHeight = max(Self.floatingMaxManualHeight, screenCap)
                    + NotchGeometry.edgeShadowVerticalInset * 2
                if drawerPanel.pinnedMaxSize.height < effectiveMaxHostHeight {
                    drawerPanel.pinnedMaxSize.height = effectiveMaxHostHeight
                    drawerPanel.maxSize.height = effectiveMaxHostHeight
                    drawerPanel.contentMaxSize.height = effectiveMaxHostHeight
                }
                if shouldAnimate {
                    beginSmoothHeightTransition(
                        from: current.height,
                        to: targetHeight,
                        width: current.width,
                        topY: current.maxY,
                        isRightEdge: true,
                        duration: 0.20
                    )
                } else {
                    stopHeightDisplayLink()
                    applyEdgeDockedHeight(targetHeight, width: current.width, topY: current.maxY, display: display)
                }
            } else if isPinned {
                let effectiveMaxHeight = max(Self.floatingMaxManualHeight, screenCap)
                if drawerPanel.pinnedMaxSize.height < effectiveMaxHeight {
                    drawerPanel.pinnedMaxSize.height = effectiveMaxHeight
                    drawerPanel.maxSize.height = effectiveMaxHeight
                    drawerPanel.contentMaxSize.height = effectiveMaxHeight
                }
                if shouldAnimate {
                    beginSmoothHeightTransition(
                        from: current.height,
                        to: targetHeight,
                        width: current.width,
                        topY: current.maxY,
                        isRightEdge: false,
                        duration: 0.20
                    )
                } else {
                    stopHeightDisplayLink()
                    let nextFrame = NSRect(
                        x: current.origin.x,
                        y: current.maxY - targetHeight,
                        width: current.width,
                        height: targetHeight
                    )
                    drawerState.floatingSize = nextFrame.size
                    applyProgrammaticFloatingFrame(nextFrame, animated: false)
                }
            } else {
                stopHeightDisplayLink()
                let nextFrame = NotchGeometry.topCenteredFrame(
                    for: NSSize(width: activeLayout.expandedSize.width, height: targetHeight),
                    topY: topY,
                    in: display.frame
                )
                drawerState.dockedHeight = abs(targetHeight - baselineHeight) <= 1 ? nil : targetHeight
                drawerPanel.placeAtNotch(nextFrame, animated: shouldAnimate, duration: 0.12)
            }
            hostingView?.layoutSubtreeIfNeeded()
            slashPopupController.sync()
        }

        if ensureCaretVisible {
            editorInteractionState.ensureCaretVisible(
                bottomPadding: Self.autoGrowBottomPadding,
                searchingIn: hostingView
            )
            slashPopupController.sync()
        }
    }

    private func applyProgrammaticFloatingFrame(
        _ frame: NSRect,
        animated: Bool,
        duration: TimeInterval = 0.20
    ) {
        drawerPanel.isProgrammaticResize = true
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                (drawerPanel as NSWindow).animator().setFrame(frame, display: true)
            } completionHandler: { [weak self] in
                let finish: @MainActor () -> Void = {
                    self?.drawerPanel.isProgrammaticResize = false
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated(finish) }
                }
            }
        } else {
            drawerPanel.setFrame(frame, display: true)
            drawerPanel.isProgrammaticResize = false
        }
    }

    private func desiredFloatingHeight(forWidth width: CGFloat, on display: DisplayMetrics?) -> CGFloat {
        let display = display ?? resolvedDisplayMetricsForPanel()
        let activeLayout = NotchGeometry.layout(
            screenFrame: display.frame,
            visibleFrame: display.visibleFrame,
            measuredNotchSize: display.measuredNotchSize,
            sizePreference: settingsStore.drawerSizePreference
        )
        let chromeHeight = autoGrowChromeHeight(isPinned: true, layout: activeLayout)
        let contentHeight: CGFloat
        if drawerState.isShowingGoalPage {
            contentHeight = estimatedGoalPageContentHeight(containerWidth: width)
        } else {
            let measuredTextHeight = editorInteractionState.measuredContentHeight(
                verticalInset: NoteTextInsets.floatingVertical,
                searchingIn: hostingView
            )
            let estimatedHeight = estimatedTextHeight(
                for: store.text,
                containerWidth: width,
                verticalInset: NoteTextInsets.floatingVertical
            )
            if let measuredTextHeight, abs(drawerPanel.frame.width - width) <= 2 {
                contentHeight = max(measuredTextHeight, 44)
            } else {
                contentHeight = max(estimatedHeight, measuredTextHeight ?? 44)
            }
        }

        let maxAutoHeight = floor(display.visibleFrame.height * Self.autoGrowScreenHeightFraction)
        let baseline = manualFloatingBaselineHeight ?? Self.floatingMinHeight
        let bottomExtra = drawerState.isShowingGoalPage
            ? Self.autoGrowGoalPageBottomExtra
            : Self.autoGrowNoteBottomExtra(isPinned: true)
        let desired = ceil(chromeHeight + contentHeight + bottomExtra)
        return min(max(desired, baseline), max(baseline, maxAutoHeight))
    }

    private func estimatedGoalPageContentHeight(containerWidth: CGFloat) -> CGFloat {
        if let measured = drawerState.todayMeasuredContentHeight,
           measured > 20,
           abs(drawerPanel.frame.width - containerWidth) <= 2 {
            return measured
        }
        let metrics = TodayLayoutMetrics(
            size: CGSize(width: containerWidth, height: 408),
            hasDoneItems: goalStore.hasDoneTodos
        )
        let undone = goalStore.undoneTodos
        guard let hero = undone.first else {
            return goalStore.hasDoneTodos ? 220 : 120
        }
        let heroFont = EditorFontResolver.resolveGoalTitleNSFont(size: metrics.heroFontSize)
        let heroAvail = metrics.heroTextWidth(for: containerWidth)
        let heroPara = NSMutableParagraphStyle()
        heroPara.minimumLineHeight = metrics.heroLineHeight
        heroPara.maximumLineHeight = metrics.heroLineHeight
        heroPara.lineBreakMode = .byWordWrapping
        let heroRect = (hero.text as NSString).boundingRect(
            with: NSSize(width: heroAvail, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: heroFont, .paragraphStyle: heroPara]
        )
        let heroBlockHeight = max(metrics.heroLineHeight, ceil(heroRect.height)) + 2 + 11

        let restFont = settingsStore.editorFontStyle == .handwritten
            ? EditorFontResolver.resolveGoalTitleNSFont(size: metrics.restFontSize)
            : NSFont.systemFont(ofSize: max(14.5, metrics.restFontSize - 1.5), weight: .regular)
        let restAvail = metrics.restTextWidth(for: containerWidth)
        let restPara = NSMutableParagraphStyle()
        restPara.minimumLineHeight = metrics.restLineHeight
        restPara.maximumLineHeight = metrics.restLineHeight
        restPara.lineBreakMode = .byWordWrapping
        let restRowsHeight = undone.dropFirst().reduce(CGFloat(0)) { partial, item in
            let rect = (item.text as NSString).boundingRect(
                with: NSSize(width: restAvail, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: restFont, .paragraphStyle: restPara]
            )
            return partial + max(metrics.restLineHeight, ceil(rect.height)) + metrics.restRowSpacing
        }
        let addRowHeight = metrics.restLineHeight
        return metrics.topPadding + heroBlockHeight + metrics.restTopMargin + restRowsHeight + addRowHeight + metrics.footerReservedHeight
    }

    private func estimatedTextHeight(
        for text: String,
        containerWidth: CGFloat,
        verticalInset: CGFloat
    ) -> CGFloat {
        let usableWidth = max(160, containerWidth - NoteTextInsets.horizontal * 2)
        let avgCharWidth: CGFloat = 13.5
        let charsPerLine = max(12, Int(usableWidth / avgCharWidth))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var totalVisualLines = 0
        for line in lines {
            let count = max(1, line.count)
            totalVisualLines += max(1, Int(ceil(Double(count) / Double(charsPerLine))))
        }
        let lineHeight: CGFloat = 25
        return CGFloat(max(1, totalVisualLines)) * lineHeight + verticalInset * 2
    }

    private func scheduleAutoGrow(allowShrink: Bool, ensureCaretVisible: Bool) {
        guard isExpanded, !drawerPanel.isUserLiveResizing, dragSession == nil,
              !isNativeWindowDragging, !isTrackingBackgroundMove else { return }
        if isNoteSwipeActive {
            pendingAutoGrowAfterSwipe = true
            return
        }
        if isRightEdgeDocked && rightEdgeMotion.isAnimating {
            pendingAutoGrowAfterEdgeReveal = true
            return
        }
        if ensureCaretVisible {
            pendingAutoGrowEnsureCaret = true
        }
        if !allowShrink {
            pendingAutoGrowAllowShrink = false
        }
        guard !floatingAutoFitPending else { return }
        floatingAutoFitPending = true
        let generation = autoGrowGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.floatingAutoFitPending = false
            let shouldAllowShrink = self.pendingAutoGrowAllowShrink && !self.editorInteractionState.hasMarkedText()
            let shouldEnsureCaret = self.pendingAutoGrowEnsureCaret
            self.pendingAutoGrowAllowShrink = true
            self.pendingAutoGrowEnsureCaret = false
            guard self.autoGrowGeneration == generation else { return }
            self.updateAutoGrowHeight(
                allowShrink: shouldAllowShrink,
                animated: shouldAllowShrink,
                ensureCaretVisible: shouldEnsureCaret
            )
        }
    }

    private func scheduleFloatingAutoFit() {
        guard isExpanded && isPinned else { return }
        scheduleAutoGrow(allowShrink: !editorInteractionState.hasMarkedText(), ensureCaretVisible: false)
    }

    private func observeFloatingContentChanges() {
        store.$tabs
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.isExpanded, self.isPinned else { return }
                self.scheduleAutoGrow(
                    allowShrink: !self.editorInteractionState.hasMarkedText(),
                    ensureCaretVisible: false
                )
            }
            .store(in: &settingsCancellables)

        store.$activeTabID
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.isExpanded else { return }
                if !self.isNoteSwipeActive {
                    self.schedulePrewarmSwipeNeighbors()
                }
                if self.isPinned {
                    self.scheduleAutoGrow(allowShrink: true, ensureCaretVisible: false)
                } else if self.drawerState.dockedHeight != nil {
                    DispatchQueue.main.async { [weak self] in
                        self?.updateAutoGrowHeight(
                            allowShrink: true,
                            animated: true,
                            ensureCaretVisible: false,
                            shrinkOnly: true
                        )
                    }
                }
            }
            .store(in: &settingsCancellables)

        fileShelfStore.$items
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.isExpanded else { return }
                if self.isPinned || self.drawerState.dockedHeight != nil {
                    self.scheduleAutoGrow(allowShrink: true, ensureCaretVisible: false)
                }
            }
            .store(in: &settingsCancellables)

        goalStore.$todos
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.goalStore.hasDoneTodos && self.drawerState.isShowingCompletedTodayList {
                    self.drawerState.isShowingCompletedTodayList = false
                }
                guard self.isExpanded, self.drawerState.isShowingGoalPage else { return }
                let allowShrink = !self.drawerState.todayAnimationCoordinator.isHoldingHeroSlot
                self.scheduleAutoGrow(allowShrink: allowShrink, ensureCaretVisible: false)
            }
            .store(in: &settingsCancellables)

        drawerState.$isShowingGoalPage
            .dropFirst()
            .sink { [weak self] showingToday in
                guard let self, self.isExpanded else { return }
                if !self.isNoteSwipeActive {
                    self.schedulePrewarmSwipeNeighbors()
                }
                if showingToday {
                    self.scheduleAutoGrow(allowShrink: true, ensureCaretVisible: false)
                } else if self.isPinned || self.drawerState.dockedHeight != nil {
                    self.scheduleAutoGrow(allowShrink: true, ensureCaretVisible: false)
                }
            }
            .store(in: &settingsCancellables)

        drawerState.onTodayContentHeightChanged = { [weak self] in
            guard let self, self.isExpanded, self.drawerState.isShowingGoalPage else { return }
            let allowShrink = !self.drawerState.todayAnimationCoordinator.isHoldingHeroSlot
            self.scheduleAutoGrow(allowShrink: allowShrink, ensureCaretVisible: false)
        }
    }

    private func handleFloatingUserResize(to newSize: NSSize) {
        // Right-edge docked host windows include transparent shadow padding and are non-resizable;
        // never record host dimensions as user floating/manual sizes.
        guard isPinned, !isRightEdgeDocked else { return }
        let clampedWidth = min(max(newSize.width, Self.floatingMinWidth), Self.floatingMaxWidth)
        let clampedHeight = max(newSize.height, Self.floatingMinHeight)
        let previousSize = drawerState.floatingSize ?? newSize
        let widthChanged = abs(clampedWidth - previousSize.width) > 1.5
        let heightChanged = abs(clampedHeight - previousSize.height) > 1.5

        if widthChanged {
            floatingWidth = clampedWidth
        }
        if heightChanged {
            stopHeightDisplayLink()
            autoGrowGeneration &+= 1
            manualFloatingBaselineHeight = clampedHeight
            hasManualFloatingHeight = true
            drawerState.hasManualFloatingHeight = true
        }
        drawerState.floatingSize = NSSize(width: clampedWidth, height: clampedHeight)

        if widthChanged && !hasManualFloatingHeight && !drawerPanel.isUserLiveResizing {
            scheduleFloatingAutoFit()
        }
        slashPopupController.sync()
    }

    private var dockedNotchHasShadow: Bool {
        settingsStore.theme == .light && !isRightEdgeDocked
    }

    private func resetPinnedPanelAttributes(keepShadowDuringMorph: Bool = false) {
        drawerPanel.isPinnedFloating = false
        drawerPanel.isDraggingFloatingWindow = false
        drawerPanel.allowsOffscreenPlacement = false
        drawerPanel.pinnedMinSize = .zero
        drawerPanel.pinnedMaxSize = .zero
        drawerPanel.styleMask.remove(.resizable)
        drawerPanel.minSize = .zero
        drawerPanel.contentMinSize = .zero
        let unlimited = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        drawerPanel.maxSize = unlimited
        drawerPanel.contentMaxSize = unlimited
        drawerPanel.isMovable = false
        drawerPanel.isMovableByWindowBackground = false
        if !keepShadowDuringMorph {
            drawerPanel.hasShadow = dockedNotchHasShadow
        }
        drawerPanel.level = .statusBar
        drawerPanel.collectionBehavior = [
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
            .moveToActiveSpace
        ]
    }

    private func detachedFloatingFrame(
        from current: NSRect,
        targetSize: NSSize,
        on display: DisplayMetrics?
    ) -> NSRect {
        let dropOffset: CGFloat = 28
        var originX = current.midX - targetSize.width / 2
        var originY = current.maxY - dropOffset - targetSize.height
        if let display {
            let maxTop = display.visibleFrame.maxY - 10
            let desiredMaxY = min(current.maxY - dropOffset, maxTop)
            originY = max(display.visibleFrame.minY + 12, desiredMaxY - targetSize.height)
            originX = min(
                max(originX, display.visibleFrame.minX + 12),
                max(display.visibleFrame.minX + 12, display.visibleFrame.maxX - targetSize.width - 12)
            )
        }
        return NSRect(origin: NSPoint(x: originX, y: originY), size: targetSize)
    }

    /// - Parameter returnFocus: Pass `true` for explicit dismissals (menu bar icon,
    ///   Escape, Hide Notes) so typing goes back to the app the user came from.
    ///   Outside clicks already activated their target and must not steal it back.
    func collapse(animated: Bool, returnFocus: Bool = false) {
        if isRightEdgeDocked {
            if isRightEdgeRevealed {
                hideEdgeDockedPanel(animated: animated, returnFocus: returnFocus)
            }
            return
        }
        cancelActiveFloatingDrag()
        resetNoteSwipeState()
        drawerState.highlightedNoteID = nil
        pendingOpeningClick = nil
        fullScreenSource = nil
        if drawerState.isPinned {
            hasManualFloatingHeight = false
            manualFloatingBaselineHeight = nil
            drawerState.hasManualFloatingHeight = false
            drawerState.isPinned = false
            drawerState.floatingSize = nil
            resetPinnedPanelAttributes()
        }
        if !animated {
            drawerState.dockedHeight = nil
        }
        guard isExpanded else { return }
        cancelCollapse()
        presentationGeneration += 1
        let generation = presentationGeneration
        slashSession.reset()
        slashPopupController.hide()
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        store.flush(waitForDisk: false)
        cancelPendingActivation()
        if returnFocus, isDrawerActivated, startsEventMonitoring, NSApp.isActive {
            returnFocusToPreviousApp()
        }
        isExpanded = false
        suppressHoverUntilExit = isInTrigger(pointerLocationProvider())
        drawerPanel.allowsKeyActivation = false
        drawerPanel.makeFirstResponder(nil)
        isRevealedForFileDrag = false
        isHotPanelExpandedForFileDrop = false
        if workspaceState.isShelfDropTargeted {
            workspaceState.isShelfDropTargeted = false
        }
        setDrawerExpanded(false, animated: animated)
        syncNotchIdleMonitoring()
        let delay: TimeInterval = (animated && !reduceMotionProvider()) ? 0.15 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard !self.isExpanded, self.presentationGeneration == generation else { return }
            self.activeExpandedDisplayID = nil
            self.drawerState.dockedHeight = nil
            let display = self.resolveDisplay()
            let layout = self.layout(for: display)
            self.setActiveHotDisplay(display)
            self.drawerPanel.orderOut(nil)
            self.rebuildHotContent(layout: layout)
            self.hotPanel.placeAtNotch(self.hotFrame(for: layout, on: display))
            if self.startsEventMonitoring && self.settingsStore.triggerMode != .menuBar {
                self.hotPanel.orderFrontRegardless()
            }
            self.syncNotchIdleMonitoring()
            self.schedulePointerReevaluation()
        }
    }

    private func prepareForIPCNoteSelection() {
        if drawerState.isShowingGoalPage {
            drawerState.commitPendingTodayEditsIfNeeded()
            goalStore.flush()
            drawerState.highlightedNoteID = nil
            drawerState.isShowingCompletedTodayList = false
            drawerState.isShowingGoalPage = false
        } else if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
    }

    @discardableResult
    func handlePanelCommand(_ command: PanelCommand) -> Bool {
        if isRightEdgeDocked {
            switch command {
            case .open:
                revealEdgeDockedPanel(animated: true, activate: true)
            case .close:
                hideEdgeDockedPanel(animated: true, returnFocus: true, reason: .explicit)
            case .toggle:
                if isRightEdgeRevealed {
                    hideEdgeDockedPanel(animated: true, returnFocus: true, reason: .explicit)
                } else {
                    revealEdgeDockedPanel(animated: true, activate: true)
                }
            }
            return isPanelOpenForIPC
        }
        switch command {
        case .open:
            expand(animated: true, activate: true)
        case .close:
            collapse(animated: true)
        case .toggle:
            if isExpanded && isDrawerOnCurrentSpace {
                collapse(animated: true)
            } else {
                expand(animated: true, activate: true)
            }
        }
        return isExpanded
    }

    var isPanelVisibleForNoteSwitching: Bool {
        isExpanded && !isModalPanelActive && (!isRightEdgeDocked || isRightEdgeRevealed)
    }

    var hasActiveIMEComposition: Bool {
        if editorInteractionState.hasMarkedText() {
            return true
        }
        if let responderTextView = drawerPanel.firstResponder as? NSTextView,
           responderTextView.hasMarkedText() {
            return true
        }
        return false
    }

    var currentNotebookPageIndex: Int {
        NotebookPage.currentIndex(
            isShowingGoalPage: drawerState.isShowingGoalPage,
            activeTabID: store.activeTabID,
            tabs: store.tabs
        )
    }

    var currentNotebookPage: NotebookPage {
        if drawerState.isShowingGoalPage {
            return .goal
        }
        return .note(store.activeTabID)
    }

    var isNoteSwipeActive: Bool {
        noteSwipeStateMachine.isHorizontallyLocked
            || drawerState.noteSwipe.isInteracting
            || drawerState.noteSwipe.isAnimatingSettle
    }

    var isHeightAnimatingForTesting: Bool {
        heightDisplayLink != nil
    }

    var isSwipeDisplayLinkActiveForTesting: Bool {
        swipeDisplayLink != nil
    }

    private func resetNoteSwipeState() {
        stopSwipeDisplayLink()
        stopHeightDisplayLink()
        notePageSnapshotCache.cancelPrewarm()
        pendingAutoGrowAfterSwipe = false
        didEmitSwipeBoundaryHaptic = false
        noteSwipeStateMachine.reset()
        drawerState.noteSwipe.resetImmediately()
    }

    private func applyEdgeDockedHeight(
        _ height: CGFloat,
        width: CGFloat,
        topY: CGFloat,
        display: DisplayMetrics
    ) {
        let nextContentOriginY = NotchGeometry.pixelAlignedFloor(
            topY - height,
            scale: display.backingScaleFactor
        )
        let nextContentFrame = NSRect(
            x: NotchGeometry.pixelAlignedFloor(
                display.frame.maxX - width,
                scale: display.backingScaleFactor
            ),
            y: nextContentOriginY,
            width: width,
            height: height
        )
        let hostOriginX = NotchGeometry.pixelAlignedFloor(
            nextContentFrame.minX - NotchGeometry.edgeShadowInset,
            scale: display.backingScaleFactor
        )
        let hostOriginY = NotchGeometry.pixelAlignedFloor(
            nextContentFrame.minY - NotchGeometry.edgeShadowVerticalInset,
            scale: display.backingScaleFactor
        )
        let nextHostFrame = NSRect(
            x: hostOriginX,
            y: hostOriginY,
            width: ceil(display.frame.maxX) - hostOriginX,
            height: ceil(height + NotchGeometry.edgeShadowVerticalInset * 2)
        )
        dockedEdgeVerticalCenterRatio = NotchGeometry.edgeDockedVerticalCenterRatio(
            for: nextContentFrame,
            in: display
        )
        drawerState.floatingSize = nextContentFrame.size
        applyFixedEdgeHostFrame(nextHostFrame)
        if rightEdgeMotion.phase == .revealed {
            edgeSlideContainerView?.setTranslationX(0)
        }
    }

    private func beginSmoothHeightTransition(
        from startHeight: CGFloat,
        to targetHeight: CGFloat,
        width: CGFloat,
        topY: CGFloat,
        isRightEdge: Bool,
        duration: TimeInterval
    ) {
        stopHeightDisplayLink()
        guard abs(targetHeight - startHeight) > 1 else {
            applyInterpolatedHeight(targetHeight, width: width, topY: topY, isRightEdge: isRightEdge)
            return
        }
        heightAnimStartTime = ProcessInfo.processInfo.systemUptime
        heightAnimDuration = max(duration, 0.05)
        heightAnimStartValue = startHeight
        heightAnimTargetValue = targetHeight
        heightAnimFixedTopY = topY
        heightAnimWidth = width
        heightAnimIsRightEdge = isRightEdge

        let link = makeRefreshDisplayLink(selector: #selector(heightDisplayLinkTick(_:)))
        link?.add(to: .main, forMode: .common)
        heightDisplayLink = link
    }

    private func makeRefreshDisplayLink(selector: Selector) -> CADisplayLink? {
        if drawerPanel.isVisible {
            return drawerPanel.displayLink(target: self, selector: selector)
        }
        if let screen = drawerPanel.screen ?? NSScreen.main ?? NSScreen.screens.first {
            return screen.displayLink(target: self, selector: selector)
        }
        return drawerPanel.displayLink(target: self, selector: selector)
    }

    private func stopHeightDisplayLink() {
        heightDisplayLink?.invalidate()
        heightDisplayLink = nil
    }

    @objc private func heightDisplayLinkTick(_ link: CADisplayLink) {
        guard isExpanded, !drawerPanel.isUserLiveResizing, dragSession == nil, !isNoteSwipeActive else {
            stopHeightDisplayLink()
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - heightAnimStartTime
        let progress = min(max(elapsed / heightAnimDuration, 0), 1)
        let inv = 1 - progress
        let eased = 1 - inv * inv * inv
        let value = heightAnimStartValue + (heightAnimTargetValue - heightAnimStartValue) * CGFloat(eased)
        let display = resolvedDisplayMetricsForPanel()
        let aligned = progress >= 1
            ? heightAnimTargetValue
            : NotchGeometry.pixelAlignedRound(value, scale: display.backingScaleFactor)
        applyInterpolatedHeight(
            aligned,
            width: heightAnimWidth,
            topY: heightAnimFixedTopY,
            isRightEdge: heightAnimIsRightEdge
        )
        if progress >= 1 {
            stopHeightDisplayLink()
            schedulePrewarmSwipeNeighbors()
        }
    }

    private func applyInterpolatedHeight(
        _ height: CGFloat,
        width: CGFloat,
        topY: CGFloat,
        isRightEdge: Bool
    ) {
        let display = resolvedDisplayMetricsForPanel()
        if isRightEdge {
            applyEdgeDockedHeight(height, width: width, topY: topY, display: display)
        } else {
            let nextFrame = NSRect(
                x: currentDrawerFrame.origin.x,
                y: topY - height,
                width: width,
                height: height
            )
            drawerState.floatingSize = nextFrame.size
            applyProgrammaticFloatingFrame(nextFrame, animated: false)
        }
        hostingView?.layoutSubtreeIfNeeded()
        slashPopupController.sync()
    }

    func currentEditorViewportSize() -> CGSize {
        let current = currentDrawerFrame
        let layout = currentLayout()
        let isShelfVisible = workspaceState.isShelfDropTargeted || !fileShelfStore.items.isEmpty
        let metrics = NotebookContentLayoutMetrics(
            layout: layout,
            isFileShelfVisible: isShelfVisible,
            isPinned: isPinned,
            containerSize: current.size
        )
        let editorHeight = max(
            metrics.noteEditorPanelSize.height
                - NotebookContentLayoutMetrics.markdownToolbarHeight
                - NotebookContentLayoutMetrics.markdownSeparatorHeight,
            NotebookContentLayoutMetrics.minimumTextEditorHeight
        )
        return CGSize(width: metrics.noteEditorPanelSize.width, height: editorHeight)
    }

    func currentBackingScaleFactor() -> CGFloat {
        let panelScale = drawerPanel.backingScaleFactor
        if panelScale > 0 {
            return panelScale
        }
        return max(1, resolvedDisplayMetricsForPanel().backingScaleFactor)
    }

    func snapshotForNeighbor(delta: Int) -> NSImage? {
        guard let target = NotebookPage.neighbor(
            from: currentNotebookPageIndex,
            delta: delta,
            tabs: store.tabs
        ) else {
            return nil
        }
        return snapshotForPage(target)
    }

    func snapshotForPage(_ page: NotebookPage) -> NSImage? {
        notePageSnapshotCache.snapshot(
            for: page,
            store: store,
            goalStore: goalStore,
            settingsStore: settingsStore,
            imageStore: imageStore,
            drawerState: drawerState,
            editorInteractionState: editorInteractionState,
            size: currentEditorViewportSize(),
            scale: currentBackingScaleFactor()
        )
    }

    func captureLiveOutgoingSnapshot() -> NSImage? {
        let size = currentEditorViewportSize()
        let scale = currentBackingScaleFactor()
        let appearance = NSAppearance(named: settingsStore.theme.appearanceName)

        if !drawerState.isShowingGoalPage,
           let scrollView = editorInteractionState.enclosingScrollView() {
            let savedVAlpha = scrollView.verticalScroller?.alphaValue ?? 0
            let savedHAlpha = scrollView.horizontalScroller?.alphaValue ?? 0
            scrollView.verticalScroller?.alphaValue = 0
            scrollView.horizontalScroller?.alphaValue = 0
            defer {
                scrollView.verticalScroller?.alphaValue = savedVAlpha
                scrollView.horizontalScroller?.alphaValue = savedHAlpha
            }
            if let captured = NotePageSnapshotCache.captureLiveView(
                scrollView,
                size: size,
                scale: scale,
                appearance: appearance
            ) {
                return captured
            }
        }

        if let stageSnapshot = captureRenderedStageRegion() {
            return stageSnapshot
        }
        return snapshotForPage(currentNotebookPage)
    }

    /// Captures the exact screen-composited `NoteSwipePageStage` rectangle from `hostingView`
    /// (including panel background + whichever live view or swipe snapshot is currently shown).
    func captureRenderedStageRegion() -> NSImage? {
        guard let host = hostingView else { return nil }
        let size = currentEditorViewportSize()
        let scale = currentBackingScaleFactor()
        let appearance = NSAppearance(named: settingsStore.theme.appearanceName)
        let targetRect: NSRect
        if let anchor = drawerState.noteSwipe.livePageContainerView,
           anchor.window === drawerPanel,
           anchor.bounds.width > 1,
           anchor.bounds.height > 1 {
            targetRect = anchor.convert(anchor.bounds, to: host)
        } else {
            let layout = currentLayout()
            let topPadding = isPinned ? NoteDotsStyle.floatingTopInset : layout.dockedTopInset
            let stageTop = topPadding + NotebookContentLayoutMetrics.toolbarHeight
            targetRect = NSRect(x: 0, y: stageTop, width: size.width, height: size.height)
        }
        return NotePageSnapshotCache.captureLiveView(
            host,
            rect: targetRect,
            size: size,
            scale: scale,
            appearance: appearance
        )
    }

    func schedulePrewarmSwipeNeighbors() {
        guard isPanelVisibleForNoteSwitching, !isNoteSwipeActive else { return }
        notePageSnapshotCache.schedulePrewarmNeighbors(
            currentIndex: currentNotebookPageIndex,
            store: store,
            goalStore: goalStore,
            settingsStore: settingsStore,
            imageStore: imageStore,
            drawerState: drawerState,
            editorInteractionState: editorInteractionState,
            sizeProvider: { [weak self] in
                self?.currentEditorViewportSize() ?? .zero
            },
            scaleProvider: { [weak self] in
                self?.currentBackingScaleFactor() ?? 2.0
            },
            canPrewarm: { [weak self] in
                guard let self else { return false }
                let idleAfterEdit = (ProcessInfo.processInfo.systemUptime - self.lastEditorEditTimestamp) >= 0.35
                return self.isPanelVisibleForNoteSwitching
                    && !self.isNoteSwipeActive
                    && self.heightDisplayLink == nil
                    && !self.hasActiveIMEComposition
                    && idleAfterEdit
            }
        )
    }

    private func startSwipeDisplayLinkIfNeeded() {
        guard drawerState.noteSwipe.isAnimatingSettle else {
            stopSwipeDisplayLink()
            return
        }
        guard !usesManualSwipeClockForTesting else { return }
        guard swipeDisplayLink == nil else { return }
        lastSwipeDisplayLinkTimestamp = nil
        let link = makeRefreshDisplayLink(selector: #selector(swipeDisplayLinkTick(_:)))
        link?.add(to: .main, forMode: .common)
        swipeDisplayLink = link
    }

    private func stopSwipeDisplayLink() {
        swipeDisplayLink?.invalidate()
        swipeDisplayLink = nil
        lastSwipeDisplayLinkTimestamp = nil
    }

    @objc private func swipeDisplayLinkTick(_ link: CADisplayLink) {
        let dt: TimeInterval
        if let last = lastSwipeDisplayLinkTimestamp {
            dt = link.timestamp - last
        } else {
            let estimated = link.targetTimestamp - link.timestamp
            dt = (estimated > 0 && estimated <= NoteSwipeSpringMotion.maxStepDt) ? estimated : (1.0 / 120.0)
        }
        lastSwipeDisplayLinkTimestamp = link.timestamp
        _ = stepSwipeAnimation(dt: dt)
    }

    @discardableResult
    func stepSwipeAnimation(dt: TimeInterval) -> Bool {
        let settled = drawerState.noteSwipe.stepSpring(dt: dt)
        if settled {
            stopSwipeDisplayLink()
        }
        return settled
    }

    private func handleNoteSwipeSettled() {
        stopSwipeDisplayLink()
        let shouldRunAutoGrow = pendingAutoGrowAfterSwipe
        pendingAutoGrowAfterSwipe = false
        if shouldRunAutoGrow && isExpanded {
            let runHeightUpdate: @MainActor () -> Void = { [weak self] in
                guard let self, self.isExpanded, !self.isNoteSwipeActive else { return }
                if self.isPinned {
                    self.updateAutoGrowHeight(
                        allowShrink: true,
                        animated: true,
                        ensureCaretVisible: false,
                        bypassRapidSuppression: true
                    )
                } else if self.drawerState.dockedHeight != nil {
                    self.updateAutoGrowHeight(
                        allowShrink: true,
                        animated: true,
                        ensureCaretVisible: false,
                        shrinkOnly: true,
                        bypassRapidSuppression: true
                    )
                }
            }
            if !drawerState.isShowingGoalPage && !editorInteractionState.isSettled(withStorageText: store.text) {
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated { runHeightUpdate() }
                }
            } else {
                runHeightUpdate()
            }
        }
        if !drawerState.isShowingGoalPage && drawerPanel.isKeyWindow {
            editorInteractionState.restartCaretBlinkIfFocused()
        }
        schedulePrewarmSwipeNeighbors()
    }

    @discardableResult
    func selectPreviousNotePage() -> Bool {
        guard isPanelVisibleForNoteSwitching, !hasActiveIMEComposition else { return false }
        resetNoteSwipeState()
        let switched = switchNotePage(by: -1, focusAfterSwitch: true)
        if switched { schedulePrewarmSwipeNeighbors() }
        return switched
    }

    @discardableResult
    func selectNextNotePage() -> Bool {
        guard isPanelVisibleForNoteSwitching, !hasActiveIMEComposition else { return false }
        resetNoteSwipeState()
        let switched = switchNotePage(by: 1, focusAfterSwitch: true)
        if switched { schedulePrewarmSwipeNeighbors() }
        return switched
    }

    @discardableResult
    func switchNotePage(by delta: Int, focusAfterSwitch: Bool) -> Bool {
        guard isPanelVisibleForNoteSwitching, !hasActiveIMEComposition, delta != 0 else { return false }
        let currentIndex = currentNotebookPageIndex
        guard let target = NotebookPage.neighbor(from: currentIndex, delta: delta, tabs: store.tabs) else {
            return false
        }
        slashSession.reset()
        slashPopupController.hide()
        switch target {
        case .goal:
            drawerState.showGoalPage(store: store, editor: editorInteractionState)
        case .note(let id):
            drawerState.selectNote(id, store: store, editor: editorInteractionState)
            if focusAfterSwitch {
                editorInteractionState.requestFocus(searchingIn: hostingView)
            }
        }
        return true
    }

    func handleDrawerScrollWheel(_ event: NSEvent) -> Bool {
        guard isPanelVisibleForNoteSwitching else {
            resetNoteSwipeState()
            return false
        }
        if isRightEdgeDocked && rightEdgeMotion.phase != .revealed {
            resetNoteSwipeState()
            return false
        }

        let canStartNewGesture = !isModalPanelActive
            && dragSession == nil
            && !isNativeWindowDragging
            && !isTrackingBackgroundMove
            && !drawerPanel.isUserLiveResizing
            && (pressedMouseButtonsProvider() & 1 == 0)
            && !drawerState.isReorderingTodayTodo
            && drawerState.highlightedNoteID == nil
            && !slashSession.isPresented
            && !hasActiveIMEComposition

        let input = NoteScrollEventInput(event: event)
        let isNewPhysicalTouch = input.phase.contains(.mayBegin) || input.phase.contains(.began)
        var caughtOffset: CGFloat? = nil
        if isNewPhysicalTouch && canStartNewGesture {
            didEmitSwipeBoundaryHaptic = false
            stopHeightDisplayLink()
            if drawerState.noteSwipe.isAnimatingSettle {
                stopSwipeDisplayLink()
                caughtOffset = drawerState.noteSwipe.catchMidFlight()
            }
        }

        let currentIndex = currentNotebookPageIndex
        let pageCount = 1 + store.tabs.count
        let hasPrevious = currentIndex > 0
        let hasNext = currentIndex < pageCount - 1
        let pageWidth = max(currentDrawerFrame.width, 240)
        let reduceMotion = reduceMotionProvider()
        let location = event.locationInWindow

        let action = noteSwipeStateMachine.handle(
            input,
            pageWidth: pageWidth,
            hasPrevious: hasPrevious,
            hasNext: hasNext,
            reduceMotion: reduceMotion,
            canStartNewGesture: canStartNewGesture,
            activeSettleOffset: caughtOffset
        ) { [weak self] deltaX in
            guard let self else { return false }
            return HorizontalScrollProbe.canScrollHorizontally(
                at: location,
                in: self.drawerPanel.contentView,
                deltaX: deltaX
            )
        }

        switch action {
        case .passThrough:
            // If we froze an in-flight settle glide on touch-down and then locked vertical/diagonal,
            // resume settling the page cleanly to 0 while letting the vertical scroll pass through.
            if drawerState.noteSwipe.isInteracting && abs(drawerState.noteSwipe.visualOffset) > 0.5 {
                if drawerState.noteSwipe.beginSpringToZero(initialVelocityX: 0, reduceMotion: reduceMotion) {
                    startSwipeDisplayLinkIfNeeded()
                }
            }
            return false
        case .consumeNoOp:
            return true
        case .updateOffset(let offset):
            cancelCollapse()
            cancelEdgeCollapse()
            notePageSnapshotCache.cancelPrewarm()
            if !didEmitSwipeBoundaryHaptic,
               ((!hasPrevious && offset > 14) || (!hasNext && offset < -14)) {
                didEmitSwipeBoundaryHaptic = true
                NotchHaptics.perform(.swipeBoundary)
            }
            drawerState.noteSwipe.updateInteractiveOffset(offset) { [weak self] side in
                self?.snapshotForNeighbor(delta: side)
            }
            return true
        case let .cancelToZero(releaseVelocityX):
            if drawerState.noteSwipe.beginSpringToZero(
                initialVelocityX: releaseVelocityX,
                reduceMotion: reduceMotion
            ) {
                startSwipeDisplayLinkIfNeeded()
            }
            return true
        case let .commit(direction, releaseOffset, releaseVelocityX):
            let reversingMidFlight = drawerState.noteSwipe.outgoingSnapshot != nil
                && drawerState.noteSwipe.settleDirection != 0
                && direction == -drawerState.noteSwipe.settleDirection
            let outgoingSnap: NSImage?
            let incomingSnap: NSImage?
            if reversingMidFlight {
                // Seamlessly reuse existing snapshots when reversing a caught mid-flight glide.
                outgoingSnap = drawerState.noteSwipe.incomingSnapshot
                incomingSnap = drawerState.noteSwipe.outgoingSnapshot
            } else {
                outgoingSnap = reduceMotion ? nil : captureLiveOutgoingSnapshot()
                if reduceMotion {
                    incomingSnap = nil
                } else if drawerState.noteSwipe.incomingSide == direction,
                          let existing = drawerState.noteSwipe.incomingSnapshot {
                    incomingSnap = existing
                } else {
                    incomingSnap = snapshotForNeighbor(delta: direction)
                }
            }

            let shouldFocus = drawerPanel.isKeyWindow
            if switchNotePage(by: direction, focusAfterSwitch: shouldFocus) {
                NotchHaptics.perform(.swipeCommit)
                if isPinned || drawerState.dockedHeight != nil {
                    pendingAutoGrowAfterSwipe = true
                }
                if drawerState.noteSwipe.beginCommitGlide(
                    outgoingSnapshot: outgoingSnap,
                    incomingSnapshot: incomingSnap,
                    direction: direction,
                    releaseOffset: releaseOffset,
                    releaseVelocityX: releaseVelocityX,
                    pageWidth: pageWidth,
                    reduceMotion: reduceMotion
                ) {
                    startSwipeDisplayLinkIfNeeded()
                }
            } else if drawerState.noteSwipe.beginSpringToZero(
                initialVelocityX: releaseVelocityX,
                reduceMotion: reduceMotion
            ) {
                startSwipeDisplayLinkIfNeeded()
            }
            return true
        }
    }

    func handleNoteKey(code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard isPanelVisibleForNoteSwitching else { return false }
        let flags = modifiers.intersection([.option, .control, .command, .shift])

        // ⌥⌘← / ⌥⌘→: flip to previous / next page (including Today page at index 0).
        // Keep ⌘← / ⌘→ untouched for line-start/line-end navigation. While composing with an IME,
        // consume the shortcut without switching so marked text is never lost or mis-committed.
        if flags == [.option, .command], (code == 123 || code == 124) {
            guard !hasActiveIMEComposition else { return true }
            resetNoteSwipeState()
            if switchNotePage(by: code == 123 ? -1 : 1, focusAfterSwitch: true) {
                schedulePrewarmSwipeNeighbors()
            }
            return true
        }

        guard !hasActiveIMEComposition else { return false }
        if flags == .command, characters == "0" {
            resetNoteSwipeState()
            drawerState.showGoalPage(store: store, editor: editorInteractionState)
            schedulePrewarmSwipeNeighbors()
            return true
        }
        if flags == .command, let number = Int(characters), (1...9).contains(number),
           store.tabs.indices.contains(number - 1) {
            resetNoteSwipeState()
            drawerState.selectNote(store.tabs[number - 1].id, store: store, editor: editorInteractionState)
            editorInteractionState.requestFocus(searchingIn: hostingView)
            schedulePrewarmSwipeNeighbors()
            return true
        }
        guard let highlighted = drawerState.highlightedNoteID, flags.isEmpty else { return false }
        switch code {
        case 125, 126:
            let orderedIDs = [GoalPageConstants.dotID] + store.tabs.map(\.id)
            let index = orderedIDs.firstIndex(of: highlighted) ?? 0
            let count = orderedIDs.count
            guard count > 0 else { return false }
            drawerState.highlightedNoteID = orderedIDs[(index + (code == 125 ? 1 : -1) + count) % count]
        case 36, 76:
            if highlighted == GoalPageConstants.dotID {
                drawerState.showGoalPage(store: store, editor: editorInteractionState)
            } else {
                drawerState.selectNote(highlighted, store: store, editor: editorInteractionState)
                editorInteractionState.requestFocus(searchingIn: hostingView)
            }
            schedulePrewarmSwipeNeighbors()
        case 53:
            return false // Escape is handled after input method composition.
        default:
            return true // Do not type into the note behind the list.
        }
        return true
    }

    func shareCurrentNote(createdAt: Date = Date()) {
        guard !drawerState.isShowingGoalPage else { return }
        let markdown = store.text
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let targetDisplay = resolveShareDisplay() else { return }

        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        drawerState.highlightedNoteID = nil
        slashSession.reset()
        slashPopupController.hide()
        if let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.commitPendingTodayEditsIfNeeded()
        drawerState.cancelTodayAnimationsIfNeeded()
        drawerState.isShowingCompletedTodayList = false
        goalStore.flush()
        store.flush(waitForDisk: false)

        let delay: TimeInterval
        if isRightEdgeDocked {
            // Preserve right-edge docked state; slide the revealed drawer back out of the way.
            if isRightEdgeRevealed {
                hideEdgeDockedPanel(animated: true, returnFocus: false, reason: .explicit)
                delay = 0.24
            } else {
                delay = 0
            }
        } else if isPinned {
            // Preserve floating window intact; never unpin or lose it.
            delay = 0
        } else {
            // Docked at notch: collapse panel smoothly into the notch before expanding the slot.
            collapse(animated: true, returnFocus: false)
            delay = 0.24
        }

        printPreviewController.present(
            markdown: markdown,
            createdAt: createdAt,
            on: targetDisplay,
            initialDelay: delay
        )
    }

    func resolveShareDisplay() -> DisplayMetrics? {
        if isRightEdgeDocked {
            return resolvedDockedEdgeDisplay() ?? activeExpandedDisplay() ?? resolveDisplay()
        }
        if isPinned {
            return displayForFloatingPanel() ?? activeExpandedDisplay() ?? resolveDisplay()
        }
        return activeExpandedDisplay() ?? resolveDisplay()
    }

    @discardableResult
    func handleDrawerEscape() -> Bool {
        if drawerState.cancelPendingTodayEditIfEditing() {
            return true
        }
        if printPreviewController.isPresenting {
            printPreviewController.dismiss(animated: true)
            return true
        }
        if drawerState.highlightedNoteID != nil {
            drawerState.highlightedNoteID = nil
            return true
        }
        if drawerState.isShowingGoalPage && drawerState.isShowingCompletedTodayList {
            drawerState.isShowingCompletedTodayList = false
            return true
        }
        if editorInteractionState.hasMarkedText() {
            return false
        }
        if slashSession.isPresented {
            slashSession.dismiss()
            slashPopupController.hide()
            return true
        }
        if editorInteractionState.dismissFindBarIfVisible() {
            return true
        }
        if isRightEdgeDocked {
            if isRightEdgeRevealed {
                hideEdgeDockedPanel(animated: true, returnFocus: true)
            }
            return true
        }
        if isPinned {
            cancelActiveFloatingDrag()
            if startsEventMonitoring && NSApp.isActive {
                returnFocusToPreviousApp()
            }
            return true
        }
        collapse(animated: true, returnFocus: true)
        return true
    }

    func createNote() {
        drawerState.commitPendingTodayEditsIfNeeded()
        if !drawerState.isShowingGoalPage, let range = editorInteractionState.currentSelectionRange() {
            store.updateSelection(for: store.activeTabID, range: range)
        }
        drawerState.isShowingGoalPage = false
        store.addTab()
        expand(animated: true, activate: true, routingToGoalIfFirstOpenToday: false)
    }

    private func configureEdgeHandlePanel() {
        edgeHandlePanel.appearance = NSAppearance(named: settingsStore.theme.appearanceName)
        edgeHandlePanel.isOpaque = false
        edgeHandlePanel.backgroundColor = .clear
        edgeHandlePanel.hasShadow = false
        edgeHandlePanel.hidesOnDeactivate = false
        edgeHandlePanel.level = .floating
        // Deliberately omit .fullScreenAuxiliary so macOS automatically hides
        // the edge handle on native Full-Screen Spaces while keeping it visible
        // across every normal Desktop Space.
        edgeHandlePanel.collectionBehavior = [
            .canJoinAllApplications,
            .transient,
            .ignoresCycle,
            .canJoinAllSpaces
        ]
        edgeHandlePanel.isMovable = false
        edgeHandlePanel.isReleasedWhenClosed = false
        edgeHandlePanel.animationBehavior = .none
        edgeHandlePanel.acceptsMouseMovedEvents = true
        edgeHandlePanel.allowsKeyActivation = false
        edgeHandlePanel.orderOut(nil)
    }

    private func rebuildEdgeHandleContent() {
        let view = EdgeDockHandleHostView(
            focusTimer: focusTimer,
            drawerState: drawerState,
            settingsStore: settingsStore
        )
        if let edgeHandleContainerView {
            edgeHandleContainerView.hostingView.rootView = view
        } else {
            let host = TransparentHitHostingView(rootView: view)
            let container = EdgeHandleTrackingContainerView(hostingView: host)
            container.onHoverChanged = { [weak self] isHovering in
                self?.handleEdgeHandleHoverChanged(isHovering)
            }
            edgeHandlePanel.contentView = container
            edgeHandleContainerView = container
        }
    }

    private func configurePanel(_ panel: NotchPanel) {
        // The notch strip stays black in both themes; the drawer follows the theme.
        panel.appearance = NSAppearance(named: panel === hotPanel ? .darkAqua : settingsStore.theme.appearanceName)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.collectionBehavior.insert(panel === hotPanel ? .canJoinAllSpaces : .moveToActiveSpace)
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
    }

    @discardableResult
    private func rebuildContentIfNeeded(layout: NotchLayout? = nil, force: Bool = false) -> Bool {
        let layout = layout ?? currentLayout()
        rebuildHotContent(layout: layout, force: force)
        if !force, hostingView != nil, lastBuiltDrawerLayout == layout {
            return false
        }
        lastBuiltDrawerLayout = layout
        let view = NotebookView(
            store: store,
            goalStore: goalStore,
            settingsStore: settingsStore,
            imageStore: imageStore,
            fileShelfStore: fileShelfStore,
            workspaceState: workspaceState,
            drawerState: drawerState,
            editorInteractionState: editorInteractionState,
            slashSession: slashSession,
            layout: layout,
            onResetFloatingHeight: { [weak self] in
                self?.resetFloatingHeightToAutoFit(animated: true)
            },
            onShareNote: { [weak self] in
                self?.shareCurrentNote()
            },
            onWindowDragBegin: { [weak self] event in
                guard let self else { return false }
                if self.performNativeFloatingDrag(with: event) {
                    return true
                }
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                self.beginWindowDrag(at: location, drivenByTopBar: true)
                return false
            },
            onWindowDragChange: { [weak self] event in
                guard let self else { return }
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                self.updateWindowDrag(to: location)
            },
            onWindowDragEnd: { [weak self] event in
                guard let self else { return }
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                self.endWindowDrag(at: location)
            }
        )

        if let hostingView {
            hostingView.rootView = view
            return true
        }

        let host = FirstMouseHostingView(rootView: view)
        let container = EdgeSlideContainerView(hostingView: host)
        drawerPanel.contentView = container
        edgeSlideContainerView = container
        hostingView = host
        return true
    }

    private func rebuildContent(layout: NotchLayout? = nil) {
        _ = rebuildContentIfNeeded(layout: layout, force: true)
    }

    private func rebuildHotContent(layout: NotchLayout, force: Bool = false) {
        if !force, hotHostingView != nil, lastBuiltHotLayout == layout {
            return
        }
        lastBuiltHotLayout = layout
        let hotView = CompactNotchView(
            focusTimer: focusTimer,
            layout: layout,
            settingsStore: settingsStore,
            drawerState: drawerState
        )
        if let hotHostingView {
            hotHostingView.rootView = hotView
            configureCompactFileDropCallbacks(hotHostingView)
        } else {
            let host = CompactFileDropHostingView(rootView: hotView)
            configureCompactFileDropCallbacks(host)
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = [.width, .height]
            host.wantsLayer = true
            host.layer?.masksToBounds = true
            hotPanel.contentView = host
            hotHostingView = host
        }
    }

    private func configureCompactFileDropCallbacks(
        _ host: CompactFileDropHostingView<CompactNotchView>
    ) {
        host.onFileDragTargeted = { [weak self] isTargeted in
            self?.handleFileDragTargeted(isTargeted)
        }
        host.onFilesDropped = { [weak self] urls in
            self?.receiveDroppedFiles(urls) ?? false
        }
        host.onHoverSignal = { [weak self] in
            self?.handleNotchPointerTrackingCallback()
        }
    }

    private func setDrawerExpanded(_ expanded: Bool, animated: Bool) {
        guard animated && !reduceMotionProvider() else {
            drawerState.isExpanded = expanded
            drawerState.revealProgress = expanded ? 1 : 0
            return
        }

        let animation: Animation = expanded
            ? .spring(response: 0.19, dampingFraction: 0.90)
            : .spring(response: 0.16, dampingFraction: 1.0)

        withAnimation(animation) {
            drawerState.isExpanded = expanded
            drawerState.revealProgress = expanded ? 1 : 0
        }
    }

    private func startMousePolling() {
        guard mousePollingTimer == nil else { return }
        let timer = Timer(
            timeInterval: 1.0 / 60.0,
            target: self,
            selector: #selector(mousePollingTick),
            userInfo: nil,
            repeats: true
        )
        timer.tolerance = 0.004
        RunLoop.main.add(timer, forMode: .common)
        mousePollingTimer = timer
    }

    private func stopMousePolling() {
        mousePollingTimer?.invalidate()
        mousePollingTimer = nil
    }

    // SwiftUI drop highlighting is presentation state, not a drag lifetime.
    private func shouldRunMousePollingTimer(triggerMode: TriggerMode? = nil) -> Bool {
        guard startsEventMonitoring, !isRightEdgeDocked, !isSystemAsleep else { return false }
        if isNativeWindowDragging || isTrackingBackgroundMove { return true }
        if isRevealedForFileDrag { return true }
        if pendingOpeningClick?.confirmedAtNotch == false { return true }
        return false
    }

    private func shouldRunFullScreenSourceTimer() -> Bool {
        startsEventMonitoring
            && !isRightEdgeDocked
            && !isSystemAsleep
            && isExpanded
            && !isPinned
            && fullScreenSource != nil
            && drawerPanel.isVisible
    }

    private func syncFullScreenSourceTimer() {
        if shouldRunFullScreenSourceTimer() {
            guard fullScreenSourceTimer == nil else { return }
            let timer = Timer(
                timeInterval: 0.15,
                target: self,
                selector: #selector(fullScreenSourceTick),
                userInfo: nil,
                repeats: true
            )
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            fullScreenSourceTimer = timer
        } else {
            fullScreenSourceTimer?.invalidate()
            fullScreenSourceTimer = nil
        }
    }

    @objc private func fullScreenSourceTick(_ timer: Timer) {
        guard shouldRunFullScreenSourceTimer() else {
            syncFullScreenSourceTimer()
            return
        }
        checkFullScreenSource(at: uptimeProvider())
    }

    private func syncMousePollingState(triggerMode: TriggerMode? = nil) {
        if shouldRunMousePollingTimer(triggerMode: triggerMode) {
            startMousePolling()
        } else {
            stopMousePolling()
        }
        syncFullScreenSourceTimer()
    }

    private func shouldMonitorNotchMouseMoved(triggerMode: TriggerMode) -> Bool {
        guard startsEventMonitoring, !isRightEdgeDocked, !isSystemAsleep else { return false }
        if !isExpanded {
            if triggerMode == .menuBar { return false }
            if triggerMode == .click, case .fixed = settingsStore.displaySelection {
                return false
            }
            return true
        }
        return !isPinned && triggerMode == .hover
    }

    private func syncNotchMouseMovedMonitoring(triggerMode: TriggerMode? = nil) {
        let effectiveMode = triggerMode ?? settingsStore.triggerMode
        if shouldMonitorNotchMouseMoved(triggerMode: effectiveMode) {
            if notchGlobalMouseMovedMonitor == nil {
                notchGlobalMouseMovedMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                    self?.handleNotchMouseMovedCallback()
                }
            }
            if notchLocalMouseMovedMonitor == nil {
                notchLocalMouseMovedMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                    self?.handleNotchMouseMovedCallback()
                    return event
                }
            }
        } else {
            coalescedMouseMoveTask?.cancel()
            coalescedMouseMoveTask = nil
            if let monitor = notchGlobalMouseMovedMonitor {
                NSEvent.removeMonitor(monitor)
                notchGlobalMouseMovedMonitor = nil
            }
            if let monitor = notchLocalMouseMovedMonitor {
                NSEvent.removeMonitor(monitor)
                notchLocalMouseMovedMonitor = nil
            }
        }
    }

    private func syncNotchIdleMonitoring(triggerMode: TriggerMode? = nil) {
        syncMousePollingState(triggerMode: triggerMode)
        syncNotchMouseMovedMonitoring(triggerMode: triggerMode)
    }

    private func setActiveHotDisplay(_ display: DisplayMetrics?) {
        activeHotDisplayID = display?.displayID
        cachedActiveHotDisplayFrame = display?.frame
    }

    /// Real callback invoked by both global and local `.mouseMoved` monitors.
    /// Fast-paths middle-of-screen movement on the current display in O(1), and
    /// coalesces dense (>60Hz) motion without ever dropping the final resting position.
    func handleNotchMouseMovedCallback() {
        guard !isRightEdgeDocked else { return }
        let point = pointerLocationProvider()
        // An exit must survive even if the next move returns before the trailing sample.
        if suppressHoverUntilExit && !isInTrigger(point) {
            suppressHoverUntilExit = false
        }
        if !isExpanded, let activeFrame = cachedActiveHotDisplayFrame {
            if case .fixed = settingsStore.displaySelection {
                if !activeFrame.contains(point) || activeFrame.maxY - point.y > Self.mouseMoveTopBandMargin {
                    return
                }
            } else if activeFrame.contains(point),
                      activeFrame.maxY - point.y > Self.mouseMoveTopBandMargin {
                return
            }
        }
        let now = uptimeProvider()
        let elapsed = now - lastProcessedMouseMoveTime
        let shouldTriggerImmediately = !isExpanded
            && settingsStore.triggerMode == .hover
            && !suppressHoverUntilExit
            && isInTrigger(point)
        if elapsed >= Self.mouseMoveCoalesceInterval || shouldTriggerImmediately {
            coalescedMouseMoveTask?.cancel()
            coalescedMouseMoveTask = nil
            processNotchPointerEvent(at: point, now: now)
        } else {
            guard coalescedMouseMoveTask == nil else { return }
            let delay = max(0.001, Self.mouseMoveCoalesceInterval - elapsed)
            let task = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.coalescedMouseMoveTask = nil
                guard !self.isRightEdgeDocked else { return }
                self.processNotchPointerEvent(
                    at: self.pointerLocationProvider(),
                    now: self.uptimeProvider()
                )
            }
            coalescedMouseMoveTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
        }
    }

    /// Unified second signal from `hotPanel`'s `NSTrackingArea` (`mouseEntered`/`mouseExited`).
    func handleNotchPointerTrackingCallback() {
        guard !isRightEdgeDocked else { return }
        coalescedMouseMoveTask?.cancel()
        coalescedMouseMoveTask = nil
        processNotchPointerEvent(at: pointerLocationProvider(), now: uptimeProvider())
    }

    private func processNotchPointerEvent(at point: NSPoint, now: TimeInterval) {
        lastProcessedMouseMoveTime = now
        if settingsStore.triggerMode == .hover, now - lastTriggerProbe >= 0.1, isInTrigger(point) {
            lastTriggerProbe = now
            retireDisplacedDrawer()
        }
        handleMouseLocation(point, pressedMouseButtons: pressedMouseButtonsProvider())
    }

    /// Single-shot pointer re-evaluation scheduled after state changes where the mouse
    /// may stay stationary (collapse animation completion, wake, Space change, screen
    /// reconfiguration, settings change, timer start/stop, menu close).
    private func schedulePointerReevaluation() {
        guard startsEventMonitoring, !isRightEdgeDocked else { return }
        pendingPointerReevaluationTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingPointerReevaluationTask = nil
            guard !self.isRightEdgeDocked else { return }
            self.processNotchPointerEvent(
                at: self.pointerLocationProvider(),
                now: self.uptimeProvider()
            )
        }
        pendingPointerReevaluationTask = task
        DispatchQueue.main.async(execute: task)
    }

    private func observeScreenChanges() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceDidChangeSpace(_:)),
                                                         name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemWillSleep(_:)),
                                                         name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemWillSleep(_:)),
                                                         name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake(_:)),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake(_:)),
                                                         name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc func systemWillSleep(_ notification: Notification) {
        isSystemAsleep = true
        stopMousePolling()
        syncFullScreenSourceTimer()
        syncFullScreenRecoveryTimer()
        stopEdgeDisplayLink()
        stopSwipeDisplayLink()
        stopHeightDisplayLink()
        syncNotchMouseMovedMonitoring()
        focusTimer.setSystemAsleep(true)
    }

    @objc func systemDidWake(_ notification: Notification) {
        isSystemAsleep = false
        focusTimer.setSystemAsleep(false)
        refreshCachedDisplays()
        if isRightEdgeDocked {
            refreshFullScreenStateForEdgeDock()
            syncFullScreenRecoveryTimer()
            if !isEdgeHandleHiddenForFullScreen && !isRightEdgeRevealed {
                syncEdgeHandlePanel()
            }
            return
        }
        if !isExpanded {
            let display = resolveDisplay()
            let hotLayout = layout(for: display)
            setActiveHotDisplay(display)
            rebuildHotContent(layout: hotLayout)
            hotPanel.placeAtNotch(hotFrame(for: hotLayout, on: display))
            if startsEventMonitoring && settingsStore.triggerMode != .menuBar {
                hotPanel.orderFrontRegardless()
            }
        }
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private func observeApplicationChanges() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @objc private func workspaceDidChangeSpace(_ notification: Notification) {
        activeSpaceChanged(
            leftButtonDown: CGEventSource.buttonState(.combinedSessionState, button: .left),
            drawerStillOnActiveSpace: isExpanded && drawerPanel.isVisible && drawerPanel.isOnActiveSpace
        )
    }

    func activeSpaceChanged(
        leftButtonDown: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        drawerStillOnActiveSpace: Bool = false
    ) {
        if isRightEdgeDocked {
            refreshFullScreenStateForEdgeDock()
            if !isEdgeHandleHiddenForFullScreen && !isRightEdgeRevealed {
                syncEdgeHandlePanel()
            }
            return
        }
        guard !isModalPanelActive, !isPinned else { return }
        if drawerStillOnActiveSpace && pendingOpeningClick?.needsLanding != true {
            return
        }
        let reopen = pendingOpeningClick.map {
            now >= $0.time && now - ($0.lastDisplacedAt ?? $0.time) <= 0.85 && (leftButtonDown || $0.needsLanding)
        } == true && settingsStore.triggerMode == .click
        retireDrawer()
        if reopen { expand(animated: true) }
    }

    private func retireDrawer() {
        cancelActiveFloatingDrag()
        pendingOpeningClick = nil
        drawerPanel.orderOut(nil)
        if isExpanded { collapse(animated: false) }
        // Invalidate callbacks from an in-flight close even when the flag is already false.
        presentationGeneration += 1
        cancelPendingActivation()
        cancelCollapse()
        endFileDragTracking()
        // A Space transition retires the old drawer. The destination should
        // evaluate its first pointer sample even if no exit event was observed.
        suppressHoverUntilExit = false
        drawerPanel.allowsKeyActivation = false
        setDrawerExpanded(false, animated: false)
        replaceDrawerBeforeOpening = true
        activeExpandedDisplayID = nil
        let display = resolveDisplay()
        setActiveHotDisplay(display)
        let hotLayout = layout(for: display)
        rebuildHotContent(layout: hotLayout)
        hotPanel.placeAtNotch(hotFrame(for: hotLayout, on: display))
        if startsEventMonitoring && settingsStore.triggerMode != .menuBar { hotPanel.orderFrontRegardless() }
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private func prepareDrawerIfNeeded() {
        guard replaceDrawerBeforeOpening || (!isExpanded && renewDrawerAfterOutsideClick) else { return }
        replaceDrawerBeforeOpening = false
        renewDrawerAfterOutsideClick = false
        let old = drawerPanel
        drawerPanel = NotchPanel(previous: old)
        configurePanel(drawerPanel)
        let editor = old.contentView
        old.contentView = nil
        drawerPanel.contentView = editor
        slashPopupController.attach(to: drawerPanel)
        old.onMouseEvent = nil
        old.onScrollWheel = nil
        old.onEscape = nil
        old.onNoteKey = nil
        stopSwipeDisplayLink()
        stopHeightDisplayLink()
        old.onUserResize = nil
        old.onWindowDidMove = nil
        old.onWindowWillClose = nil
        old.onTriggerClick = { _ in true }
        old.close()
        observePanelMouseEvents()
    }

    private func isInTrigger(_ point: NSPoint) -> Bool {
        let display = isExpanded ? activeExpandedDisplay() : resolveDisplay(for: point)
        guard NotchGeometry.containsPoint(point, in: activationFrame(on: display)) else {
            return false
        }
        if isExpanded, !isPinned, isPointOnExpandedNoteDots(point) {
            return false
        }
        return true
    }

    /// On displays without a physical notch, the note dots sit flush at the top
    /// inside the menu bar band. Exclude their clickable hit region from the
    /// top collapse/toggle trigger so clicking a dot switches notes instead of
    /// closing the drawer.
    private func isPointOnExpandedNoteDots(_ point: NSPoint) -> Bool {
        guard isExpanded, !isPinned else { return false }
        let activeLayout = currentLayout()
        guard !activeLayout.hasPhysicalNotch else { return false }
        let frame = drawerPanel.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        let localPoint = CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
        let dotsLayout = NoteDotsLayout(
            count: 1 + store.tabs.count,
            current: currentNotebookPageIndex,
            barWidth: frame.width,
            centerY: activeLayout.dockedTopInset + NoteDotsStyle.barHeight / 2
        )
        return dotsLayout.hitIndex(at: localPoint) != nil
    }

    @discardableResult
    func handleTriggerClick(at point: NSPoint, timestamp: TimeInterval) -> Bool {
        guard !isModalPanelActive, !isRightEdgeDocked, settingsStore.triggerMode != .menuBar, isInTrigger(point), !isPointInStatusItem(point) else { return false }
        guard timestamp > lastTriggerEvent, abs(timestamp - lastPolledDown) > 0.03 else { return true }
        if isPinned {
            if focusTimer.active { drawerPanel.makeKeyAndOrderFront(nil) }
            return true
        }
        lastTriggerEvent = timestamp
        if startsEventMonitoring { retireDisplacedDrawer() }
        suppressHoverUntilExit = false
        if settingsStore.triggerMode == .click {
            toggle(animated: true, onDisplay: resolveDisplay(for: point))
            pendingOpeningClick = isExpanded ? OpeningClick(time: timestamp) : nil
            syncMousePollingState()
        } else {
            expand(animated: true, onDisplay: resolveDisplay(for: point))
        }
        return true
    }

    private func observePanelMouseEvents() {
        hotPanel.onMouseEvent = { [weak self] event in
            guard let self else { return }
            switch event.type {
            case .leftMouseDown:
                let clickLocation = self.screenLocation(for: event)
                self.beginFileDragTracking(at: clickLocation)
                guard self.settingsStore.triggerMode != .menuBar else { return }
                self.syncMousePollingState()
                let wasExpanded = self.isExpanded
                self.handleTriggerClick(at: clickLocation, timestamp: event.timestamp)
                if !wasExpanded && self.isExpanded && !self.isPinned {
                    self.beginWindowDrag(at: clickLocation, pendingNotchToggle: nil)
                }
            case .leftMouseDragged:
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                if let session = self.dragSession, !session.drivenByTopBar {
                    self.updateWindowDrag(to: location)
                }
                self.noteFileDragMouseDragged(at: location)
            case .leftMouseUp:
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                if let session = self.dragSession, !session.drivenByTopBar {
                    self.endWindowDrag(at: location)
                }
                self.recoverTriggerPress(at: location, release: event.timestamp)
                self.endFileDragTracking()
                self.syncNotchIdleMonitoring()
            default:
                break
            }
        }

        drawerPanel.onTriggerClick = { [weak self] event in
            guard let self else { return false }
            guard !self.isPinned else { return false }
            // Consume a queued mouse-down from the outgoing drawer without activating it.
            guard event.window === self.drawerPanel, !self.replaceDrawerBeforeOpening else { return true }
            let location = self.screenLocation(for: event)
            guard self.isInTrigger(location) else { return false }
            if self.startsEventMonitoring && self.isExpanded {
                if self.settingsStore.triggerMode == .click {
                    self.beginWindowDrag(
                        at: location,
                        pendingNotchToggle: (point: location, timestamp: event.timestamp)
                    )
                    return true
                }
                // In hover mode, allow dragging straight down from the notch strip.
                return false
            }
            return self.handleTriggerClick(at: location, timestamp: event.timestamp)
        }
        drawerPanel.onInterceptMouseDown = { [weak self] event in
            guard let self, self.isRightEdgeDocked else { return false }
            let location = self.screenLocation(for: event, fallbackWindow: self.drawerPanel)
            guard !self.isPointInEdgeDockedContentOrSlash(location) else { return false }
            // Click landed in the transparent shadow padding or unrevealed region:
            // never activate the panel; dismiss explicitly instead.
            self.handleRightEdgeOutsideClick(at: location)
            return true
        }
        drawerPanel.onMouseEvent = { [weak self] event in
            guard let self else { return }
            if event.type == .leftMouseDown {
                let location = self.screenLocation(for: event, fallbackWindow: self.drawerPanel)
                if self.isRightEdgeDocked && !self.isPointInEdgeDockedContentOrSlash(location) {
                    self.handleRightEdgeOutsideClick(at: location)
                    return
                }
                self.lastOutsideDown = event.timestamp
                self.pendingOpeningClick = nil
                self.beginFileDragTracking(at: location)
                self.drawerPanel.allowsKeyActivation = true
                self.cancelCollapse()
                self.syncNotchIdleMonitoring()
                self.drawerPanel.makeKeyAndOrderFront(nil)
            } else if event.type == .leftMouseDragged {
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                if !self.isNativeWindowDragging, let session = self.dragSession, !session.drivenByTopBar {
                    self.updateWindowDrag(to: location)
                }
                self.noteFileDragMouseDragged(at: location)
            } else if event.type == .leftMouseUp {
                let location = self.startsEventMonitoring
                    ? self.pointerLocationProvider()
                    : self.screenLocation(for: event)
                self.finishNativeFloatingDragIfNeeded()
                if let session = self.dragSession, !session.drivenByTopBar {
                    self.endWindowDrag(at: location)
                }
                self.finishBackgroundMoveIfNeeded()
                self.recoverTriggerPress(at: location, release: event.timestamp)
                self.endFileDragTracking()
                if self.workspaceState.isDraggingShelfItem {
                    self.workspaceState.isDraggingShelfItem = false
                }
                self.resetFileDropState()
                self.syncNotchIdleMonitoring()
            }
            if !self.drawerState.isShowingGoalPage {
                self.editorInteractionState.handleMouseEvent(event, searchingIn: self.hostingView)
            }
        }

        edgeHandlePanel.onMouseEvent = { [weak self] event in
            guard let self, event.type == .leftMouseDown, self.isRightEdgeDocked else { return }
            self.handleEdgeHandleClick()
        }

        hotPanel.onEscape = { [weak self] in
            self?.collapse(animated: true, returnFocus: true)
            return true
        }
        drawerPanel.onScrollWheel = { [weak self] event in
            self?.handleDrawerScrollWheel(event) ?? false
        }
        drawerPanel.onNoteKey = { [weak self] event in
            self?.handleNoteKey(code: event.keyCode, characters: event.charactersIgnoringModifiers ?? "",
                                modifiers: event.modifierFlags) ?? false
        }
        drawerPanel.onEscape = { [weak self] in
            self?.handleDrawerEscape() ?? false
        }
        drawerPanel.onUserResize = { [weak self] newSize in
            self?.handleFloatingUserResize(to: newSize)
        }
        drawerPanel.onWindowDidMove = { [weak self] in
            self?.handleFloatingWindowDidMove()
        }
        drawerPanel.onWindowWillClose = { [weak self] in
            self?.cancelActiveFloatingDrag()
        }
    }

    private func observeGlobalMouseEvents() {
        // AppKit delivers global monitor callbacks on the main thread. Handle the
        // click sequence in delivery order, before another Space change can intervene.
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return }
            let location = self.screenLocation(for: event)
            self.handleGlobalMouseDown(
                at: location,
                isRightClick: event.type == .rightMouseDown,
                timestamp: event.timestamp
            )
        }

        globalMouseDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
            guard let self else { return }
            self.handleGlobalMouseDragged(at: self.screenLocation(for: event))
        }

        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            guard let self else { return }
            let location = self.screenLocation(for: event)
            self.handleGlobalMouseUp(at: location, timestamp: event.timestamp)
        }
    }

    func handleGlobalMouseDownForTesting(at location: NSPoint, isRightClick: Bool = false, timestamp: TimeInterval) {
        handleGlobalMouseDown(at: location, isRightClick: isRightClick, timestamp: timestamp)
    }

    private func isPointInTopBand(_ point: NSPoint) -> Bool {
        for display in currentDisplays() {
            if point.x >= display.frame.minX - 24
                && point.x <= display.frame.maxX + 24
                && point.y >= display.frame.maxY - Self.mouseMoveTopBandMargin
                && point.y <= display.frame.maxY + 24 {
                return true
            }
        }
        return false
    }

    func handleGlobalMouseDragged(at location: NSPoint) {
        if dragSession != nil {
            updateWindowDrag(to: location)
        }
        noteFileDragMouseDragged(at: location)
        editorInteractionState.noteGlobalMouseDragged()
        if !isExpanded, !isRightEdgeDocked, settingsStore.triggerMode != .menuBar,
           fileDragTrackingState.didReachActivationDistance,
           isPointInTopBand(location) {
            handleMouseLocation(location, pressedMouseButtons: pressedMouseButtonsProvider())
        }
    }

    func handleGlobalMouseUpForTesting(at location: NSPoint, timestamp: TimeInterval) {
        handleGlobalMouseUp(at: location, timestamp: timestamp)
    }

    private func handleGlobalMouseDown(at location: NSPoint, isRightClick: Bool, timestamp: TimeInterval) {
        if drawerState.highlightedNoteID != nil { drawerState.highlightedNoteID = nil }
        if isRightEdgeDocked {
            // Dismiss immediately on mouseDown ONLY while still sliding in (`.revealing`)
            // when clicking an uncovered underlying app, so holding the button while the
            // panel slides under the cursor cannot misclassify mouseUp as an inside click.
            // Once fully `.revealed`, defer outside-click dismissal to mouseUp so dragging
            // a file from Finder into the file shelf does not collapse the drop target.
            if rightEdgeMotion.phase == .revealing,
               !isModalPanelActive,
               !isPointInStatusItem(location) {
                handleRightEdgeOutsideClick(at: location)
            }
            return
        }
        guard !isRightClick else { return }
        if settingsStore.triggerMode != .menuBar || isExpanded {
            beginFileDragTracking(at: location)
        }
        syncMousePollingState()
        if !isInTrigger(location) {
            lastOutsideDown = timestamp
            pendingOpeningClick = nil
            // Show Desktop translates previously visible windows even after
            // they are ordered out. Keep the editor, retire its old window.
            if !isPinned,
               drawerPanel.isVisible && !isPointInExpandedStayRegion(location)
                && !isPointInStatusItem(location) {
                renewDrawerAfterOutsideClick = true
            }
        }
        if settingsStore.triggerMode == .click {
            handleTriggerClick(at: location, timestamp: timestamp)
        }
    }

    private func handleGlobalMouseUp(at location: NSPoint, timestamp: TimeInterval) {
        finishNativeFloatingDragIfNeeded()
        if dragSession != nil {
            endWindowDrag(at: location)
        }
        finishBackgroundMoveIfNeeded()
        let isCurrentClickSequence = timestamp >= lastTriggerEvent
        if isCurrentClickSequence {
            recoverTriggerPress(at: location, release: timestamp)
        }
        endFileDragTracking()
        editorInteractionState.noteGlobalMouseUp()
        if workspaceState.isDraggingShelfItem {
            workspaceState.isDraggingShelfItem = false
        }
        resetFileDropState()
        finishFileDragRevealIfNeeded()
        syncNotchIdleMonitoring()
        guard isCurrentClickSequence, !isModalPanelActive, !isPointInStatusItem(location) else { return }
        if isRightEdgeDocked {
            handleRightEdgeOutsideClick(at: location)
            return
        }
        if isPinned {
            return
        }
        if isExpanded,
           !workspaceState.isPreviewingShelfItem,
           !isPointInExpandedStayRegion(location) {
            collapse(animated: true)
        } else {
            handleMouseLocation(location, pressedMouseButtons: pressedMouseButtonsProvider())
        }
    }

    private func observeMenuTracking() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuTrackingDidBegin),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuTrackingDidEnd),
            name: NSMenu.didEndTrackingNotification,
            object: nil
        )
    }

    private func observeSettingsChanges() {
        settingsStore.$triggerMode
            .dropFirst()
            .sink { [weak self] mode in
                guard let self else { return }
                self.cancelCollapse()
                self.endFileDragTracking()
                self.pendingOpeningClick = nil
                self.suppressHoverUntilExit = false
                if mode == .menuBar {
                    self.hotPanel.orderOut(nil)
                    self.finishFileDragRevealIfNeeded()
                } else if !self.isExpanded || (self.isPinned && self.focusTimer.active) {
                    let display = self.resolveDisplay()
                    let layout = self.layout(for: display)
                    self.setActiveHotDisplay(display)
                    self.rebuildHotContent(layout: layout)
                    self.hotPanel.placeAtNotch(self.hotFrame(for: layout, on: display))
                    if self.startsEventMonitoring {
                        self.hotPanel.orderFrontRegardless()
                    }
                }
                self.syncNotchIdleMonitoring(triggerMode: mode)
                self.schedulePointerReevaluation()
            }
            .store(in: &settingsCancellables)

        settingsStore.$theme
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] theme in
                self?.applyTheme(theme)
            }
            .store(in: &settingsCancellables)

        settingsStore.$selectedDisplayID
            .dropFirst()
            .sink { [weak self] selectedDisplayID in
                self?.relocatePanelsToTargetScreen(preferredDisplayID: selectedDisplayID)
            }
            .store(in: &settingsCancellables)

        settingsStore.$drawerSizePreference
            .dropFirst()
            .sink { [weak self] preference in
                self?.applyDrawerSizeChange(sizePreference: preference)
            }
            .store(in: &settingsCancellables)
    }

    /// Live switch: SwiftUI content redraws from the settings store; AppKit
    /// panels (menus, alerts, scrollers) need their appearance swapped too.
    private func applyTheme(_ theme: NotchTheme) {
        let appearance = NSAppearance(named: theme.appearanceName)
        drawerPanel.appearance = appearance
        edgeHandlePanel.appearance = appearance
        if !isPinned && !isRightEdgeDocked {
            drawerPanel.hasShadow = (theme == .light)
            if drawerPanel.hasShadow && isExpanded {
                drawerPanel.invalidateShadow()
            }
        }
        edgeSlideContainerView?.applyEdgeShadow(
            enabled: isRightEdgeDocked,
            isDark: theme == .dark
        )
    }

    private func observeActiveApplications() {
        rememberIfExternalRegularApp(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidActivate),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func applicationDidActivate(_ notification: Notification) {
        rememberIfExternalRegularApp(
            notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        )
        if isRightEdgeDocked {
            refreshFullScreenStateForEdgeDock()
        }
    }

    private func rememberIfExternalRegularApp(_ app: NSRunningApplication?) {
        // Accessory apps (other menu bar extras, launchers) often have no key
        // window left to type into, so only regular apps are worth returning to.
        guard let app,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular else {
            return
        }
        lastActiveRegularApp = app
    }

    private func returnFocusToPreviousApp() {
        if let app = lastActiveRegularApp, !app.isTerminated {
            NSApp.yieldActivation(to: app)
            if app.activate(from: .current, options: []) { return }
        }
        if NSApp.keyWindow == nil || NSApp.keyWindow === drawerPanel {
            NSApp.deactivate()
        }
    }

    private func cancelPendingActivation() {
        activationRetry?.cancel()
        activationRetry = nil
        editorInteractionState.cancelPendingFocus()
    }

    private func relocatePanelsToTargetScreen(preferredDisplayID: CGDirectDisplayID?) {
        let selection: DisplaySelection = preferredDisplayID.map(DisplaySelection.fixed) ?? .followPointer
        let displays = currentDisplays()
        let display: DisplayMetrics?
        switch selection {
        case .fixed:
            display = NotchGeometry.resolveDisplay(
                in: displays,
                selection: selection,
                pointerLocation: pointerLocationProvider()
            )
        case .followPointer:
            if isExpanded,
               let activeExpandedDisplayID,
               let currentDisplay = displays.first(where: { $0.displayID == activeExpandedDisplayID }) {
                display = currentDisplay
            } else {
                display = NotchGeometry.resolveDisplay(
                    in: displays,
                    selection: .followPointer,
                    pointerLocation: pointerLocationProvider()
                )
            }
        }

        let wasRightEdgeDocked = isRightEdgeDocked
        if isRightEdgeDocked {
            if let target = display, NotchGeometry.hasOuterRightEdge(target, in: displays) {
                dockedEdgeDisplayID = target.displayID
                activeExpandedDisplayID = target.displayID
                invalidatePendingFullScreenChecks()
                configureRightEdgeDockedPanelAttributes(for: target)
                let clampedSize = NotchGeometry.clampedEdgeDockedPanelSize(
                    currentDrawerFrame.size,
                    in: target,
                    minSize: NSSize(width: Self.floatingMinWidth, height: Self.floatingMinHeight)
                )
                drawerState.floatingSize = clampedSize
                if let manualBaseline = manualFloatingBaselineHeight {
                    manualFloatingBaselineHeight = min(manualBaseline, clampedSize.height)
                }
                let hostFrame = NotchGeometry.edgeDockedHostFrame(
                    verticalCenterRatio: dockedEdgeVerticalCenterRatio,
                    panelSize: clampedSize,
                    in: target
                )
                applyFixedEdgeHostFrame(hostFrame)
                hostingView?.layoutSubtreeIfNeeded()
                refreshFullScreenStateForEdgeDock()
                applyRightEdgeVisualState()
                syncEdgeHandlePanel()
                if rightEdgeMotion.isVisibleOnScreen {
                    editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
                    slashPopupController.sync()
                }
                return
            }

            // Target display has no outer right edge (interior seam): cleanly exit right-edge dock
            // before relocating to the top notch so state never splits.
            let wasVisible = rightEdgeMotion.isVisibleOnScreen
            clearEdgeDockState()
            hasManualFloatingHeight = false
            manualFloatingBaselineHeight = nil
            drawerState.hasManualFloatingHeight = false
            drawerState.isPinned = false
            drawerState.floatingSize = nil
            resetPinnedPanelAttributes()
            isExpanded = wasVisible
            drawerState.isExpanded = wasVisible
            drawerState.revealProgress = wasVisible ? 1 : 0
        }

        let layout = layout(for: display)
        drawerState.dockedHeight = nil
        rebuildContent(layout: layout)

        if isExpanded {
            activeExpandedDisplayID = display?.displayID
            drawerPanel.placeAtNotch(drawerFrame(for: layout, on: display))
            editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
            slashPopupController.sync()
        } else {
            setActiveHotDisplay(display)
            drawerPanel.orderOut(nil)
            hotPanel.placeAtNotch(hotFrame(for: layout, on: display))
            if (startsEventMonitoring || (wasRightEdgeDocked && simulatesLiveEdgeAnimationForTesting))
                && settingsStore.triggerMode != .menuBar {
                hotPanel.orderFrontRegardless()
            } else if settingsStore.triggerMode == .menuBar {
                hotPanel.orderOut(nil)
            }
            slashPopupController.hide()
        }
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private func applyDrawerSizeChange(sizePreference: DrawerSizePreference) {
        if isRightEdgeDocked {
            let targetDisplay = resolvedDockedEdgeDisplay() ?? resolveDisplay()
            let targetLayout = layout(for: targetDisplay, sizePreference: sizePreference)
            let newContentWidth = min(max(targetLayout.expandedSize.width, Self.floatingMinWidth), Self.floatingMaxWidth)
            let newContentHeight = min(max(targetLayout.expandedSize.height, Self.floatingMinHeight), Self.floatingMaxManualHeight)
            let newContentSize = NSSize(width: newContentWidth, height: newContentHeight)

            floatingWidth = newContentWidth
            hasManualFloatingHeight = false
            manualFloatingBaselineHeight = nil
            drawerState.hasManualFloatingHeight = false
            drawerState.dockedHeight = nil
            drawerState.floatingSize = newContentSize
            rebuildContent(layout: targetLayout)

            if let targetDisplay {
                configureRightEdgeDockedPanelAttributes(for: targetDisplay)
                let hostFrame = NotchGeometry.edgeDockedHostFrame(
                    verticalCenterRatio: dockedEdgeVerticalCenterRatio,
                    panelSize: newContentSize,
                    in: targetDisplay
                )
                applyFixedEdgeHostFrame(hostFrame)
                hostingView?.layoutSubtreeIfNeeded()
                applyRightEdgeVisualState()
                if rightEdgeMotion.isVisibleOnScreen {
                    editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
                    slashPopupController.sync()
                }
            }
            return
        }

        let display = isExpanded ? activeExpandedDisplay() : resolveDisplay()
        let layout = layout(for: display, sizePreference: sizePreference)
        drawerState.dockedHeight = nil
        rebuildContent(layout: layout)

        if isExpanded && isPinned {
            let current = drawerPanel.frame
            let newSize = layout.expandedSize
            let nextFrame = NSRect(
                x: current.midX - newSize.width / 2,
                y: current.maxY - newSize.height,
                width: newSize.width,
                height: newSize.height
            )
            drawerPanel.setFrame(nextFrame, display: true)
            editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
            slashPopupController.sync()
            return
        }

        let nextFrame = drawerFrame(for: layout, on: display)
        if isExpanded {
            drawerPanel.placeAtNotch(nextFrame)
            editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
            slashPopupController.sync()
        } else {
            drawerPanel.placeAtNotch(nextFrame)
        }
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        handleScreenParametersChanged()
    }

    func handleScreenParametersChangedForTesting() {
        handleScreenParametersChanged()
    }

    private func handleScreenParametersChanged() {
        refreshCachedDisplays()
        invalidatePendingFullScreenChecks()
        let latestDisplays = currentDisplays()
        printPreviewController.handleDisplaysChanged(latestDisplays)
        pinnedPaperManager.reclampAllWindows(in: latestDisplays)
        if isNativeWindowDragging {
            // Never mutate drawerPanel frame/styleMask/collectionBehavior/level mid-system-drag.
            clearNotchSnapHint()
            clearRightEdgeDockHint()
            if (pressedMouseButtonsProvider() & 1) == 0 {
                finishNativeFloatingDragIfNeeded(animated: false)
            }
            return
        }
        if isRightEdgeDocked {
            cancelEdgeHoverEnter()
            cancelEdgeCollapse()
            if let display = resolvedDockedEdgeDisplay() {
                activeExpandedDisplayID = display.displayID
                configureRightEdgeDockedPanelAttributes(for: display)
                if rightEdgeMotion.isVisibleOnScreen {
                    let clampedSize = NotchGeometry.clampedEdgeDockedPanelSize(
                        currentDrawerFrame.size,
                        in: display,
                        minSize: NSSize(width: Self.floatingMinWidth, height: Self.floatingMinHeight)
                    )
                    drawerState.floatingSize = clampedSize
                    if let manualBaseline = manualFloatingBaselineHeight {
                        manualFloatingBaselineHeight = min(manualBaseline, clampedSize.height)
                    }
                    let hostFrame = NotchGeometry.edgeDockedHostFrame(
                        verticalCenterRatio: dockedEdgeVerticalCenterRatio,
                        panelSize: clampedSize,
                        in: display
                    )
                    applyFixedEdgeHostFrame(hostFrame)
                    hostingView?.layoutSubtreeIfNeeded()
                    applyRightEdgeVisualState()
                    refreshFullScreenStateForEdgeDock()
                    editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
                    slashPopupController.sync()
                } else {
                    refreshFullScreenStateForEdgeDock()
                    syncEdgeHandlePanel()
                }
                return
            } else {
                clearEdgeDockState()
            }
        }
        let display = isExpanded ? activeExpandedDisplay() : resolveDisplay()
        let layout = layout(for: display)
        cancelCollapse()
        rebuildContent(layout: layout)
        if isExpanded {
            activeExpandedDisplayID = display?.displayID
        } else {
            setActiveHotDisplay(display)
        }
        if isExpanded && isPinned {
            activeExpandedDisplayID = displayForFloatingPanel()?.displayID ?? display?.displayID
            hotPanel.placeAtNotch(hotFrame(for: layout, on: display))
            slashPopupController.sync()
            syncNotchIdleMonitoring()
            return
        }
        hotPanel.placeAtNotch(hotFrame(for: layout, on: display))
        if !isExpanded && startsEventMonitoring && settingsStore.triggerMode != .menuBar {
            hotPanel.orderFrontRegardless()
        }
        drawerPanel.placeAtNotch(drawerFrame(for: layout, on: display))
        slashPopupController.sync()
        syncNotchIdleMonitoring()
        schedulePointerReevaluation()
    }

    private func windowInfo(_ id: CGWindowID) -> [String: Any]? {
        (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first
    }

    private func bounds(of info: [String: Any]) -> CGRect? {
        (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }

    private func frontFullScreenWindow() -> (id: CGWindowID, owner: pid_t)? {
        if usesCustomFullScreenChecker {
            let displayID = activeExpandedDisplayID ?? activeExpandedDisplay()?.displayID
            guard let displayID, fullScreenChecker(displayID) else { return nil }
        }
        guard let target = activeExpandedScreen(), let display = target.displayID else { return nil }
        let screen = CGDisplayBounds(display)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        for row in windows as? [[String: Any]] ?? [] where row[kCGWindowLayer as String] as? Int == 0 {
            guard let frame = bounds(of: row), frame.contains(CGPoint(x: screen.midX, y: screen.midY)) else { continue }
            // A native full-screen app can reserve the camera/menu strip.
            let reservedTop = max(target.safeAreaInsets.top, NSStatusBar.system.thickness)
            let fillsScreen = abs(frame.minX - screen.minX) <= 1 && abs(frame.width - screen.width) <= 1
                && abs(frame.maxY - screen.maxY) <= 1 && frame.minY >= screen.minY - 1
                && frame.minY <= screen.minY + reservedTop + 1
            guard fillsScreen, let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let owner = row[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return (id, owner)
        }
        return nil
    }

    private func checkFullScreenSource(at now: TimeInterval) {
        guard let source = fullScreenSource, drawerPanel.isVisible, now >= nextSourceCheck else { return }
        nextSourceCheck = now + 0.06
        // AppKit substitutes a snapshot for the primary window at the start of
        // native full-screen exit. Retire the accessory before the source Space
        // is destroyed and its windows are composited onto the desktop.
        guard windowInfo(source.id)?[kCGWindowIsOnscreen as String] as? Bool != true,
              let display = activeExpandedScreen()?.displayID, let panelBounds = presentedDrawerBounds(),
              !panelBounds.intersects(CGDisplayBounds(display)),
              let replacement = frontFullScreenWindow(), replacement.owner == source.owner,
              replacement.id != source.id else { return }
        // Leave it with the source until it has actually moved off screen.
        // The workspace notification will finish closing it and honor any
        // click during the transition. A replacement snapshot disappearing
        // under a correctly positioned new drawer must not dismiss that drawer.
        drawerPanel.orderOut(nil)
        fullScreenSource = nil
        syncMousePollingState()
    }

    func presentedDrawerBounds() -> CGRect? {
        guard drawerPanel.windowNumber > 0,
              let windowID = CGWindowID(exactly: drawerPanel.windowNumber) else {
            return nil
        }
        return windowInfo(windowID).flatMap(bounds(of:))
    }

    private func confirmOpeningPresentation(at now: TimeInterval) {
        guard let click = pendingOpeningClick, !click.confirmedAtNotch else { return }
        if now - (click.lastDisplacedAt ?? click.time) > 0.90 {
            pendingOpeningClick = nil
            syncMousePollingState()
            return
        }
        guard drawerPanel.isVisible, let rect = presentedDrawerBounds() else { return }
        // A normal click that was already presented at the notch belongs to
        // the source page, even if the user immediately starts switching.
        let arrived = abs(rect.midX - drawerPanel.frame.midX) <= 1 && drawerPanel.isOnActiveSpace
        // Quartz can put the new window at its destination several frames
        // before AppKit announces the landing. Keep that click across the
        // notification, but remember an off-screen presentation immediately.
        recordOpeningPresentation(atNotch: arrived, timestamp: click.time, sampledAt: now)
        if pendingOpeningClick?.confirmedAtNotch == true {
            syncMousePollingState()
        }
    }

    func recordOpeningPresentation(atNotch: Bool, timestamp: TimeInterval, sampledAt: TimeInterval) {
        guard let click = pendingOpeningClick, click.time == timestamp, !click.confirmedAtNotch else { return }
        if !atNotch {
            pendingOpeningClick?.lastDisplacedAt = sampledAt
            pendingOpeningClick?.needsLanding = true
        } else if sampledAt - (click.lastDisplacedAt ?? click.time) >= 0.12 {
            pendingOpeningClick?.confirmedAtNotch = true
            pendingOpeningClick?.needsLanding = false
        }
    }

    private func retireDisplacedDrawer() {
        guard !isPinned, drawerPanel.isVisible, let display = activeExpandedScreen()?.displayID,
              let rect = presentedDrawerBounds(),
              abs(rect.minY - CGDisplayBounds(display).minY + currentLayout().expandedTopOffset) > 2 else { return }
        // Show Desktop can translate a live panel while NSWindow.frame still
        // reports the notch position. Reuse its editor in a new physical window.
        retireDrawer()
    }

    @objc func mousePollingTick(_ timer: Timer) {
        let point = pointerLocationProvider()
        let now = uptimeProvider()
        let buttons = pressedMouseButtonsProvider()
        let leftButtonDown = (buttons & 1) == 1
        if isNativeWindowDragging {
            if !leftButtonDown {
                finishNativeFloatingDragIfNeeded()
            }
        } else if dragSession != nil {
            if leftButtonDown {
                updateWindowDrag(to: point)
            } else {
                endWindowDrag(at: point)
            }
        } else if isTrackingBackgroundMove && !leftButtonDown {
            finishBackgroundMoveIfNeeded()
        }
        if !leftButtonDown {
            endFileDragTracking()
            // A missed mouseUp must not leave the receiver polling forever. Give
            // AppKit time to deliver the drop before hiding its destination.
            if isRevealedForFileDrag {
                let deadline = fileDragReleaseGraceDeadline ?? (now + 0.15)
                fileDragReleaseGraceDeadline = deadline
                if now >= deadline {
                    resetFileDropState()
                    finishFileDragRevealIfNeeded()
                }
            }
        } else {
            fileDragReleaseGraceDeadline = nil
        }
        confirmOpeningPresentation(at: now)
        checkFullScreenSource(at: now)
        if settingsStore.triggerMode == .hover, now - lastTriggerProbe >= 0.1, isInTrigger(point) {
            lastTriggerProbe = now
            retireDisplacedDrawer()
        }
        let count = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        defer {
            previousDownCount = count
            previousPointer = point
            syncNotchIdleMonitoring()
        }
        if count != previousDownCount {
            recoverTriggerPress(at: point)
        }
        handleMouseLocation(point, pressedMouseButtons: buttons)
    }

    private func recoverTriggerPress(at point: NSPoint, release: TimeInterval? = nil) {
        guard settingsStore.triggerMode == .click, isInTrigger(point) else { return }
        let source = CGEventSourceStateID.combinedSessionState
        let now = ProcessInfo.processInfo.systemUptime
        let age = CGEventSource.secondsSinceLastEventType(source, eventType: .leftMouseDown)
        let timestamp = now - age
        guard age < 0.35, timestamp > max(lastOutsideDown, lastTriggerEvent) + 0.03,
              CGEventSource.secondsSinceLastEventType(source, eventType: .leftMouseDragged) >= age else { return }
        if let release {
            // This up was delivered at the notch, with no drag since this down.
            guard release + 0.03 >= timestamp else { return }
        } else {
            let moveAge = CGEventSource.secondsSinceLastEventType(source, eventType: .mouseMoved)
            let upAge = CGEventSource.secondsSinceLastEventType(source, eventType: .leftMouseUp)
            // WindowServer can send a mouseMoved while the button is down at
            // the same position during landing. Only motion after release can
            // place an unrelated completed click under the current pointer.
            guard previousPointer == point || moveAge >= min(upAge, age)
                    || CGEventSource.buttonState(source, button: .left) else { return }
        }
        if handleTriggerClick(at: point, timestamp: timestamp) { lastPolledDown = timestamp }
    }

    @objc private func menuTrackingDidBegin(_ notification: Notification) {
        activeMenuTrackingCount += 1
        cancelCollapse()
        slashPopupController.hide()
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        handleApplicationDidResignActive()
    }

    func handleApplicationDidResignActiveForTesting() {
        handleApplicationDidResignActive()
    }

    private func handleApplicationDidResignActive() {
        drawerState.highlightedNoteID = nil
        cancelPendingActivation()
        slashPopupController.hide()
        if isRightEdgeDocked {
            if rightEdgeMotion.isVisibleOnScreen,
               !isModalPanelActive,
               activeMenuTrackingCount == 0,
               dragSession == nil {
                hideEdgeDockedPanel(animated: true, returnFocus: false)
            }
            return
        }
        if isExpanded {
            handleMouseLocation(pointerLocationProvider(), pressedMouseButtons: pressedMouseButtonsProvider())
        }
    }

    @objc func menuTrackingDidEnd(_ notification: Notification) {
        activeMenuTrackingCount = max(0, activeMenuTrackingCount - 1)
        guard activeMenuTrackingCount == 0 else { return }
        schedulePointerReevaluation()
    }

    func handleMouseLocation(_ point: NSPoint, pressedMouseButtons: Int = NSEvent.pressedMouseButtons) {
        if isRightEdgeDocked {
            handleEdgeDockPointer(point, pressedMouseButtons: pressedMouseButtons)
            return
        }

        guard isExpanded || settingsStore.triggerMode != .menuBar else { return }

        if suppressHoverUntilExit {
            if isInTrigger(point) { return }
            suppressHoverUntilExit = false
        }
        if !isExpanded {
            let pointerDisplay = resolveDisplay(for: point)
            if settingsStore.displaySelection == .followPointer {
                syncHotPanel(to: pointerDisplay)
            }
            let pointerLayout = layout(for: pointerDisplay)

            if isFileDrag(at: point, on: pointerDisplay, layout: pointerLayout) {
                activeExpandedDisplayID = pointerDisplay?.displayID
                isHotPanelExpandedForFileDrop = true
                hotPanel.placeAtNotch(fileDropFrame(for: pointerLayout, on: pointerDisplay))
                hotPanel.orderFrontRegardless()
                handleFileDragTargeted(true)
                return
            }

            if settingsStore.triggerMode == .hover,
               pressedMouseButtons & 1 == 0,
               NotchGeometry.containsPoint(point, in: hotFrame(for: pointerLayout, on: pointerDisplay)) {
                expand(animated: true, activate: false, onDisplay: pointerDisplay)
            }
            return
        }

        if activeMenuTrackingCount > 0 || isModalPanelActive || isPinned {
            cancelCollapse()
            return
        }

        if editorInteractionState.isDraggingSelection {
            cancelCollapse()
            return
        }

        if workspaceState.isDraggingShelfItem {
            cancelCollapse()
            return
        }

        if workspaceState.isPreviewingShelfItem {
            cancelCollapse()
            return
        }

        // Only passive hover previews follow the pointer. An activated drawer
        // stays until it is dismissed; keying this off editor focus instead
        // let it collapse in the ~0.35s before activateEditor() lands focus.
        if settingsStore.triggerMode != .hover || isDrawerActivated {
            cancelCollapse()
            return
        }

        if isPointInExpandedStayRegion(point) {
            cancelCollapse()
        } else {
            scheduleCollapse()
        }
    }

    private func scheduleCollapse() {
        guard collapseTask == nil else { return }
        guard activeMenuTrackingCount == 0, !isModalPanelActive, !isPinned else { return }

        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseTask = nil
            guard self.activeMenuTrackingCount == 0, !self.isModalPanelActive, !self.isPinned else { return }
            guard !self.isDrawerActivated else { return }
            guard !self.isNoteSwipeActive else { return }
            guard !self.editorInteractionState.isDraggingSelection else { return }
            guard !self.workspaceState.isDraggingShelfItem else { return }
            guard !self.isPointInExpandedStayRegion(self.pointerLocationProvider()) else { return }
            self.collapse(animated: true)
        }

        collapseTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: task)
    }

    private func cancelCollapse() {
        collapseTask?.cancel()
        collapseTask = nil
    }

    private var isModalPanelActive: Bool {
        workspaceState.isPresentingModalPanel || NSApp.modalWindow != nil
    }

    private func activationFrame(on display: DisplayMetrics? = nil) -> NSRect {
        let resolvedDisplay = display ?? (isExpanded ? activeExpandedDisplay() : resolveDisplay())
        return hotFrame(for: layout(for: resolvedDisplay), on: resolvedDisplay)
    }

    private func isPointInStatusItem(_ point: NSPoint) -> Bool {
        statusItemFrameProvider?()?.contains(point) == true
    }

    private func isPointInExpandedStayRegion(_ point: NSPoint) -> Bool {
        let margin: CGFloat = 10
        if NotchGeometry.containsPoint(point, in: drawerPanel.frame.insetBy(dx: -margin, dy: -margin))
            || NotchGeometry.containsPoint(point, in: activationFrame(on: activeExpandedDisplay())) {
            return true
        }
        if let slashFrame = slashPopupController.visibleFrame,
           NotchGeometry.containsPoint(point, in: slashFrame.insetBy(dx: -margin, dy: -margin)) {
            return true
        }
        return false
    }

    private func receiveDroppedFiles(_ urls: [URL]) -> Bool {
        guard fileShelfStore.acceptDrop(urls) else {
            resetFileDropState()
            return false
        }

        resetFileDropState()

        // Do not replace the NSWindow that owns the active dragging destination
        // until AppKit has finished the drop callback and closed its tracking loop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isExpanded {
                self.finishFileDragRevealIfNeeded()
            } else {
                self.expand(animated: true, activate: false)
            }
        }
        return true
    }

    private func handleFileDragTargeted(_ isTargeted: Bool) {
        guard settingsStore.triggerMode != .menuBar else { return }

        if workspaceState.isShelfDropTargeted != isTargeted {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                workspaceState.isShelfDropTargeted = isTargeted
            }
        }

        if isTargeted {
            revealDrawerForFileDrag()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finishFileDragRevealIfNeeded()
            }
        }
    }

    private func resetFileDropState() {
        let hadDropState = workspaceState.isShelfDropTargeted || isHotPanelExpandedForFileDrop
        if workspaceState.isShelfDropTargeted {
            workspaceState.isShelfDropTargeted = false
        }
        guard hadDropState else { return }
        isHotPanelExpandedForFileDrop = false
        guard !isExpanded else { return }
        let display = resolveDisplay()
        let layout = layout(for: display)
        setActiveHotDisplay(display)
        rebuildHotContent(layout: layout)
        hotPanel.placeAtNotch(hotFrame(for: layout, on: display))
    }

    private func revealDrawerForFileDrag() {
        guard !isExpanded else { return }
        prepareDrawerIfNeeded()
        presentationGeneration += 1

        let display = activeExpandedDisplay() ?? resolveDisplay()
        activeExpandedDisplayID = display?.displayID
        let layout = layout(for: display)
        cancelCollapse()
        isExpanded = true
        fileDragReleaseGraceDeadline = nil
        isRevealedForFileDrag = true
        rebuildContent(layout: layout)
        drawerPanel.placeAtNotch(drawerFrame(for: layout, on: display))
        hostingView?.layoutSubtreeIfNeeded()
        hostingView?.displayIfNeeded()
        drawerPanel.orderFrontRegardless()
        hotPanel.orderFrontRegardless()
        setDrawerExpanded(true, animated: true)
        syncNotchIdleMonitoring()
    }

    private func finishFileDragRevealIfNeeded() {
        guard isRevealedForFileDrag else { return }
        isRevealedForFileDrag = false
        hotPanel.orderOut(nil)
        drawerPanel.orderFrontRegardless()
        syncNotchIdleMonitoring()
    }

    private func beginFileDragTracking(
        at location: NSPoint,
        pasteboardChangeCount: Int? = nil
    ) {
        fileDragTrackingState.mouseDown(
            at: location,
            pasteboardChangeCount: pasteboardChangeCount ?? dragPasteboardProvider().changeCount
        )
    }

    private func noteFileDragMouseDragged(at location: NSPoint) {
        fileDragTrackingState.mouseDragged(to: location)
    }

    private func endFileDragTracking() {
        fileDragTrackingState.mouseUp()
    }

    private func screenLocation(for event: NSEvent, fallbackWindow: NSWindow? = nil) -> NSPoint {
        guard let window = event.window ?? fallbackWindow else { return event.locationInWindow }
        return window.convertToScreen(
            NSRect(origin: event.locationInWindow, size: .zero)
        ).origin
    }

    func flush() {
        cancelActiveFloatingDrag()
        cancelEdgeHoverEnter()
        cancelEdgeCollapse()
        stopEdgeDisplayLink()
        stopSwipeDisplayLink()
        stopHeightDisplayLink()
        stopMousePolling()
        coalescedMouseMoveTask?.cancel()
        coalescedMouseMoveTask = nil
        pendingPointerReevaluationTask?.cancel()
        pendingPointerReevaluationTask = nil
        invalidatePendingFullScreenChecks()
        fullScreenRecoveryTimer?.invalidate()
        fullScreenRecoveryTimer = nil
        fullScreenSourceTimer?.invalidate()
        fullScreenSourceTimer = nil
        if let monitor = globalMouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseDownMonitor = nil
        }
        if let monitor = globalMouseDragMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseDragMonitor = nil
        }
        if let monitor = globalMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseUpMonitor = nil
        }
        if let monitor = edgeGlobalMouseMovedMonitor {
            NSEvent.removeMonitor(monitor)
            edgeGlobalMouseMovedMonitor = nil
        }
        if let monitor = edgeLocalMouseMovedMonitor {
            NSEvent.removeMonitor(monitor)
            edgeLocalMouseMovedMonitor = nil
        }
        if let monitor = notchGlobalMouseMovedMonitor {
            NSEvent.removeMonitor(monitor)
            notchGlobalMouseMovedMonitor = nil
        }
        if let monitor = notchLocalMouseMovedMonitor {
            NSEvent.removeMonitor(monitor)
            notchLocalMouseMovedMonitor = nil
        }
        ipcServer?.stop()
        ipcServer = nil
        printPreviewController.dismiss(animated: false)
        pinnedPaperManager.closeAllWindowsWithoutDeleting()
        drawerState.commitPendingTodayEditsIfNeeded()
        pinnedPaperStore.flush()
        goalStore.flush()
        hotPanel.orderOut(nil)
        edgeHandlePanel.orderOut(nil)
        store.flush(waitForDisk: true)
    }

    private func hasActiveEditorKeyboardFocus(requireActiveKeyWindow: Bool) -> Bool {
        if drawerState.isShowingGoalPage {
            return drawerState.hasGoalInputFocus(
                in: drawerPanel,
                requireActiveKeyWindow: requireActiveKeyWindow
            )
        }
        return editorInteractionState.hasKeyboardFocus(requireActiveKeyWindow: requireActiveKeyWindow)
    }

    private func activateEditor() {
        drawerPanel.allowsKeyActivation = true
        cancelCollapse()
        syncNotchIdleMonitoring()
        if drawerState.isShowingGoalPage {
            if startsEventMonitoring {
                rememberIfExternalRegularApp(NSWorkspace.shared.frontmostApplication)
                drawerPanel.makeKeyAndOrderFront(nil)
            }
            drawerState.requestGoalDefaultFocus()
            return
        }
        guard startsEventMonitoring else { return }
        rememberIfExternalRegularApp(NSWorkspace.shared.frontmostApplication)
        drawerPanel.makeKeyAndOrderFront(nil)
        editorInteractionState.restoreSelection(
            store.selectionRange(for: store.activeTabID),
            searchingIn: hostingView
        )
        editorInteractionState.requestLayoutRefresh(searchingIn: hostingView)
        editorInteractionState.requestFocus(searchingIn: hostingView)
    }

    private func currentLayout() -> NotchLayout {
        layout(for: isExpanded ? activeExpandedDisplay() : resolveDisplay())
    }

    private func layout(
        for display: DisplayMetrics?,
        sizePreference: DrawerSizePreference? = nil
    ) -> NotchLayout {
        let preference = sizePreference ?? settingsStore.drawerSizePreference
        if let display {
            return NotchGeometry.layout(
                screenFrame: display.frame,
                visibleFrame: display.visibleFrame,
                measuredNotchSize: display.measuredNotchSize,
                sizePreference: preference
            )
        }
        return NotchGeometry.layout(
            for: resolveScreen(),
            sizePreference: preference
        )
    }

    private func resolveDisplay(for point: NSPoint? = nil) -> DisplayMetrics? {
        let displays = currentDisplays()
        guard !displays.isEmpty else {
            return resolveScreen(for: point)?.displayMetrics
        }
        return NotchGeometry.resolveDisplay(
            in: displays,
            selection: settingsStore.displaySelection,
            pointerLocation: point ?? pointerLocationProvider()
        )
    }

    private func activeExpandedDisplay() -> DisplayMetrics? {
        let displays = currentDisplays()
        if let activeExpandedDisplayID,
           let matched = displays.first(where: { $0.displayID == activeExpandedDisplayID }) {
            return matched
        }
        return resolveDisplay()
    }

    private func displayForFloatingPanel() -> DisplayMetrics? {
        let displays = currentDisplays()
        guard !displays.isEmpty else {
            return drawerPanel.screen?.displayMetrics
        }
        if case .fixed = settingsStore.displaySelection {
            return NotchGeometry.resolveDisplay(
                in: displays,
                selection: settingsStore.displaySelection,
                pointerLocation: pointerLocationProvider()
            )
        }
        let center = NSPoint(x: drawerPanel.frame.midX, y: drawerPanel.frame.midY)
        return NotchGeometry.screenContaining(point: center, in: displays)
            ?? drawerPanel.screen?.displayMetrics
    }

    private func resolveScreen(for point: NSPoint? = nil) -> NSScreen? {
        NotchGeometry.targetScreen(
            selection: settingsStore.displaySelection,
            pointerLocation: point ?? pointerLocationProvider()
        )
    }

    private func activeExpandedScreen() -> NSScreen? {
        if let activeExpandedDisplayID,
           let matched = NSScreen.screens.first(where: { $0.displayID == activeExpandedDisplayID }) {
            return matched
        }
        return resolveScreen()
    }

    private func syncHotPanel(to display: DisplayMetrics?) {
        guard !isExpanded else { return }
        let targetID = display?.displayID
        let targetLayout = layout(for: display)
        let targetFrame = hotFrame(for: targetLayout, on: display)
        let shouldBeVisible = startsEventMonitoring && settingsStore.triggerMode != .menuBar
        guard activeHotDisplayID != targetID || hotPanel.frame != targetFrame || (shouldBeVisible && !hotPanel.isVisible) else { return }

        setActiveHotDisplay(display)
        rebuildHotContent(layout: targetLayout)
        hotPanel.placeAtNotch(targetFrame)
        if shouldBeVisible {
            hotPanel.orderFrontRegardless()
        }
    }

    private func hotFrame(for layout: NotchLayout, on display: DisplayMetrics? = nil, timing: Bool? = nil) -> NSRect {
        let frame = NotchGeometry.activationFrame(for: layout, in: displayFrame(for: display))
        return (timing ?? focusTimer.active) ? frame.insetBy(dx: -FocusTimer.wingWidth, dy: 0) : frame
    }

    private func fileDropFrame(for layout: NotchLayout, on display: DisplayMetrics? = nil) -> NSRect {
        NotchGeometry.fileDropFrame(for: layout, in: displayFrame(for: display))
    }

    private func drawerFrame(for layout: NotchLayout, on display: DisplayMetrics? = nil) -> NSRect {
        let frame = displayFrame(for: display)
        let topY = frame.maxY + layout.expandedTopOffset
        return NotchGeometry.topCenteredFrame(
            for: layout.expandedSize,
            topY: topY,
            in: frame
        )
    }

    private func displayFrame(for display: DisplayMetrics?) -> NSRect {
        (display ?? resolveDisplay())?.frame
            ?? resolveScreen()?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func isFileDrag(at point: NSPoint, on display: DisplayMetrics?, layout: NotchLayout) -> Bool {
        fileDragTrackingState.shouldTreatAsFileDrag(
            at: point,
            isLeftMouseButtonDown: pressedMouseButtonsProvider() & 1 == 1,
            pasteboard: dragPasteboardProvider(),
            fileDropFrame: fileDropFrame(for: layout, on: display)
        )
    }
}
