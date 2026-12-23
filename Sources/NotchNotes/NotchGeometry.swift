import AppKit
import CoreGraphics

struct NotchLayout: Equatable {
    let notchSize: NSSize
    let compactSize: NSSize
    let expandedSize: NSSize
    let compactTopOffset: CGFloat
    let expandedTopOffset: CGFloat
    let hasPhysicalNotch: Bool

    init(
        notchSize: NSSize,
        compactSize: NSSize,
        expandedSize: NSSize,
        compactTopOffset: CGFloat,
        expandedTopOffset: CGFloat,
        hasPhysicalNotch: Bool = true
    ) {
        self.notchSize = notchSize
        self.compactSize = compactSize
        self.expandedSize = expandedSize
        self.compactTopOffset = compactTopOffset
        self.expandedTopOffset = expandedTopOffset
        self.hasPhysicalNotch = hasPhysicalNotch
    }

    /// Top inset above the note dots bar when docked at the top of the screen.
    /// Screens with a physical notch reserve space below the notch strip;
    /// screens without a physical notch attach the dots bar flush to the top.
    var dockedTopInset: CGFloat {
        hasPhysicalNotch ? (compactSize.height + 2) : 0
    }
}

struct DisplayOption: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
}

struct DisplayMetrics: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let frame: NSRect
    let visibleFrame: NSRect
    let measuredNotchSize: NSSize
    let isBuiltIn: Bool
    let isMain: Bool
    let backingScaleFactor: CGFloat

    init(
        displayID: CGDirectDisplayID,
        frame: NSRect,
        visibleFrame: NSRect,
        measuredNotchSize: NSSize,
        isBuiltIn: Bool,
        isMain: Bool,
        backingScaleFactor: CGFloat = 2.0
    ) {
        self.displayID = displayID
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.measuredNotchSize = measuredNotchSize
        self.isBuiltIn = isBuiltIn
        self.isMain = isMain
        self.backingScaleFactor = max(backingScaleFactor, 1.0)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }

        return CGDirectDisplayID(number.uint32Value)
    }

    var isBuiltInDisplay: Bool {
        guard let displayID else { return false }
        return CGDisplayIsBuiltin(displayID) != 0
    }

    var measuredNotchSize: NSSize {
        guard #available(macOS 12.0, *), safeAreaInsets.top > 0 else {
            return .zero
        }

        guard let leftArea = auxiliaryTopLeftArea, let rightArea = auxiliaryTopRightArea else {
            return .zero
        }

        let notchWidth = frame.width - leftArea.width - rightArea.width
        guard notchWidth > 0, notchWidth < frame.width else {
            return .zero
        }

        return NSSize(width: notchWidth, height: safeAreaInsets.top)
    }

    var displayMetrics: DisplayMetrics? {
        guard let displayID else { return nil }
        return DisplayMetrics(
            displayID: displayID,
            frame: frame,
            visibleFrame: visibleFrame,
            measuredNotchSize: measuredNotchSize,
            isBuiltIn: isBuiltInDisplay,
            isMain: self == NSScreen.main,
            backingScaleFactor: backingScaleFactor
        )
    }
}

@MainActor
enum NotchGeometry {
    static let fileDropTargetExtension: CGFloat = 28
    static let snapHintHorizontalExtension: CGFloat = 22
    static let snapHintBottomExtension: CGFloat = 14
    static let dragDetachThreshold: CGFloat = 10
    static let edgeUndockPullThreshold: CGFloat = 24
    static let edgeHandleIdleSize = NSSize(width: 12, height: 76)
    static let edgeHandleTimingSize = NSSize(width: 58, height: 30)
    static let edgeHandlePreviewSize = NSSize(width: 16, height: 92)
    static let edgeHandleHoverMargin: CGFloat = 10
    static let edgeHandleHoverWidth: CGFloat = 24
    static let edgeHandleMinHoverHeight: CGFloat = 110
    static let edgeShadowInset: CGFloat = 32
    static let edgeShadowVerticalInset: CGFloat = 20
    static let edgeStayLeftMargin: CGFloat = 16
    static let edgeStayVerticalMargin: CGFloat = 12

    static func pixelAlignedFloor(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        let s = max(scale, 1)
        return floor(value * s) / s
    }

    static func pixelAlignedRound(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        let s = max(scale, 1)
        return (value * s).rounded() / s
    }

    static func containsPoint(
        _ point: NSPoint,
        in rect: NSRect,
        inclusiveMaxEdge: Bool = true
    ) -> Bool {
        if !inclusiveMaxEdge {
            return rect.contains(point)
        }
        return point.x >= rect.minX
            && point.x <= rect.maxX
            && point.y >= rect.minY
            && point.y <= rect.maxY
    }

    static func screenContaining(
        point: NSPoint,
        in displays: [DisplayMetrics]
    ) -> DisplayMetrics? {
        guard !displays.isEmpty else { return nil }

        if let strictMatch = displays.first(where: { $0.frame.contains(point) }) {
            return strictMatch
        }

        if let edgeMatch = displays.first(where: { containsPoint(point, in: $0.frame, inclusiveMaxEdge: true) }) {
            return edgeMatch
        }

        return displays.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.frame) < squaredDistance(from: point, to: rhs.frame)
        }
    }

    static func resolveDisplay(
        in displays: [DisplayMetrics],
        selection: DisplaySelection,
        pointerLocation: NSPoint? = nil
    ) -> DisplayMetrics? {
        guard !displays.isEmpty else { return nil }

        switch selection {
        case let .fixed(displayID):
            if let matched = displays.first(where: { $0.displayID == displayID }) {
                return matched
            }
            return displays.first(where: \.isBuiltIn)
                ?? displays.first(where: { $0.measuredNotchSize != .zero })
                ?? pointerLocation.flatMap { screenContaining(point: $0, in: displays) }
                ?? displays.first(where: \.isMain)
                ?? displays.first

        case .followPointer:
            if let pointerLocation,
               let pointerDisplay = screenContaining(point: pointerLocation, in: displays) {
                return pointerDisplay
            }
            return displays.first(where: \.isMain)
                ?? displays.first(where: \.isBuiltIn)
                ?? displays.first(where: { $0.measuredNotchSize != .zero })
                ?? displays.first
        }
    }

    static func targetScreen(
        selection: DisplaySelection,
        pointerLocation: NSPoint? = nil
    ) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return NSScreen.main }
        if screens.count == 1 {
            return screens[0]
        }

        switch selection {
        case .followPointer:
            let point = pointerLocation ?? NSEvent.mouseLocation
            if let direct = screens.first(where: { $0.frame.contains(point) }) {
                return direct
            }
            if let edge = screens.first(where: { containsPoint(point, in: $0.frame, inclusiveMaxEdge: true) }) {
                return edge
            }
        case let .fixed(displayID):
            if let matched = screens.first(where: { $0.displayID == displayID }) {
                return matched
            }
        }

        let metrics = screens.compactMap(\.displayMetrics)
        if let resolved = resolveDisplay(
            in: metrics,
            selection: selection,
            pointerLocation: pointerLocation ?? NSEvent.mouseLocation
        ), let matchedScreen = screens.first(where: { $0.displayID == resolved.displayID }) {
            return matchedScreen
        }

        return NSScreen.main ?? screens.first
    }

    static func targetScreen(
        preferredDisplayID: CGDirectDisplayID? = nil,
        pointerLocation: NSPoint? = nil
    ) -> NSScreen? {
        let selection: DisplaySelection = preferredDisplayID.map(DisplaySelection.fixed) ?? .followPointer
        return targetScreen(selection: selection, pointerLocation: pointerLocation)
    }

    static func displayOptions(language: AppLanguage = .english) -> [DisplayOption] {
        var nameCounts: [String: Int] = [:]
        let builtInName = AppStrings(language: language).builtInDisplay

        return NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else { return nil }

            let baseName = screen.isBuiltInDisplay
                ? builtInName
                : screen.localizedName
            let occurrence = nameCounts[baseName, default: 0] + 1
            nameCounts[baseName] = occurrence
            let name = occurrence == 1 ? baseName : "\(baseName) \(occurrence)"

            return DisplayOption(id: displayID, name: name)
        }
    }

    static func layout(
        for screen: NSScreen?,
        sizePreference: DrawerSizePreference = .defaultPreference
    ) -> NotchLayout {
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = screen?.visibleFrame ?? screenFrame
        let measured = screen?.measuredNotchSize ?? .zero
        return layout(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            measuredNotchSize: measured,
            sizePreference: sizePreference
        )
    }

    static let fallbackNoNotchWidth: CGFloat = 210
    static let fallbackNoNotchHeight: CGFloat = 24
    static let minNoNotchActivationHeight: CGFloat = 22
    static let maxActivationHeight: CGFloat = 38

    static func layout(
        screenFrame: NSRect,
        visibleFrame: NSRect? = nil,
        measuredNotchSize: NSSize = .zero,
        sizePreference: DrawerSizePreference = .defaultPreference
    ) -> NotchLayout {
        let effectiveVisibleFrame = visibleFrame ?? screenFrame
        let hasPhysicalNotch = measuredNotchSize.width > 0 && measuredNotchSize.height > 0

        let notch: NSSize
        let compactHeight: CGFloat
        if hasPhysicalNotch {
            notch = measuredNotchSize
            compactHeight = min(notch.height, maxActivationHeight)
        } else {
            let measuredMenuBarHeight = max(0, screenFrame.maxY - effectiveVisibleFrame.maxY)
            let resolvedHeight: CGFloat
            if measuredMenuBarHeight > 0 {
                resolvedHeight = min(max(measuredMenuBarHeight, minNoNotchActivationHeight), maxActivationHeight)
            } else {
                // Menu bar is auto-hidden (visibleFrame.maxY == screenFrame.maxY) or unavailable:
                // keep a usable minimum hot-zone/timer height rather than collapsing to 0.
                resolvedHeight = fallbackNoNotchHeight
            }
            notch = NSSize(width: fallbackNoNotchWidth, height: resolvedHeight)
            compactHeight = resolvedHeight
        }

        let compactWidth = min(max(notch.width - 6, 182), 238)

        let desiredWidth: CGFloat
        let desiredHeight: CGFloat
        switch sizePreference.preset {
        case .small:
            desiredWidth = DrawerSizePreset.small.referenceSize?.width ?? 420
            desiredHeight = DrawerSizePreset.small.referenceSize?.height ?? 340
        case .medium:
            desiredWidth = min(max(notch.width + 220, 480), 540)
            desiredHeight = max(notch.height + 374, 408)
        case .large:
            desiredWidth = DrawerSizePreset.large.referenceSize?.width ?? 620
            desiredHeight = DrawerSizePreset.large.referenceSize?.height ?? 540
        case .custom:
            desiredWidth = DrawerSizeBounds.clampWidth(sizePreference.customSize.width)
            desiredHeight = DrawerSizeBounds.clampHeight(sizePreference.customSize.height)
        }

        let maxAvailableWidth = max(screenFrame.width - 36, compactWidth)
        let heightAboveDock = screenFrame.maxY - effectiveVisibleFrame.minY - 16
        // Ensure the clamped floor can fit the tab bar, minimum editor area, and file shelf
        // without exceeding the physical screen height.
        let minimumContentHeight = min(compactHeight + 228, screenFrame.height)
        let maxAvailableHeight = max(
            min(screenFrame.height - 84, heightAboveDock),
            minimumContentHeight
        )

        let expandedWidth = min(desiredWidth, maxAvailableWidth)
        let expandedHeight = min(desiredHeight, maxAvailableHeight)

        return NotchLayout(
            notchSize: notch,
            compactSize: NSSize(width: compactWidth, height: compactHeight),
            expandedSize: NSSize(width: expandedWidth, height: expandedHeight),
            compactTopOffset: 0,
            expandedTopOffset: 0,
            hasPhysicalNotch: hasPhysicalNotch
        )
    }

    private static func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }

    static func activationFrame(for layout: NotchLayout, in screenFrame: NSRect) -> NSRect {
        let activationSize = NSSize(
            width: layout.notchSize.width,
            height: layout.notchSize.height
        )
        // AppKit rounds borderless window origins and sizes to whole points.
        // Give the window and the hit test identical whole-point bounds.
        var frame = topCenteredFrame(
            for: activationSize,
            topY: screenFrame.maxY + layout.compactTopOffset,
            in: screenFrame
        )
        let left = floor(frame.minX)
        let bottom = floor(frame.minY)
        frame.size.width = ceil(frame.maxX) - left
        frame.size.height = ceil(frame.maxY) - bottom
        frame.origin.x = left
        frame.origin.y = bottom
        return frame
    }

    static func fileDropFrame(for layout: NotchLayout, in screenFrame: NSRect) -> NSRect {
        var frame = activationFrame(for: layout, in: screenFrame)
        frame.origin.y -= fileDropTargetExtension
        frame.size.height += fileDropTargetExtension
        return frame
    }

    static func topCenteredFrame(
        for size: NSSize,
        topY: CGFloat,
        in screenFrame: NSRect
    ) -> NSRect {
        NSRect(
            x: screenFrame.midX - size.width / 2,
            y: topY - size.height,
            width: size.width,
            height: size.height
        )
    }

    static func shouldDetachFromNotch(
        startPointer: NSPoint,
        currentPointer: NSPoint
    ) -> Bool {
        let downwardPull = startPointer.y - currentPointer.y
        return downwardPull >= dragDetachThreshold
    }

    static func snapHintFrame(
        for layout: NotchLayout,
        in screenFrame: NSRect,
        timing: Bool = false
    ) -> NSRect {
        var frame = activationFrame(for: layout, in: screenFrame)
        let horizontalPad = timing
            ? max(FocusTimer.wingWidth, snapHintHorizontalExtension)
            : snapHintHorizontalExtension
        frame = frame.insetBy(dx: -horizontalPad, dy: 0)
        frame.origin.y -= snapHintBottomExtension
        frame.size.height += snapHintBottomExtension
        return frame
    }

    static func notchSnapTarget(
        pointer: NSPoint,
        floatingFrame: NSRect,
        in displays: [DisplayMetrics],
        selection: DisplaySelection,
        sizePreference: DrawerSizePreference = .defaultPreference,
        currentlyTargetedDisplayID: CGDirectDisplayID? = nil
    ) -> DisplayMetrics? {
        guard !displays.isEmpty else { return nil }

        let candidates: [DisplayMetrics]
        switch selection {
        case .followPointer:
            candidates = displays
        case .fixed:
            if let fixed = resolveDisplay(in: displays, selection: selection, pointerLocation: pointer) {
                candidates = [fixed]
            } else {
                candidates = []
            }
        }

        var bestMatch: (display: DisplayMetrics, score: CGFloat)?
        for display in candidates {
            let layout = layout(
                screenFrame: display.frame,
                visibleFrame: display.visibleFrame,
                measuredNotchSize: display.measuredNotchSize,
                sizePreference: sizePreference
            )
            let notch = activationFrame(for: layout, in: display.frame)
            let isCurrent = display.displayID == currentlyTargetedDisplayID

            let horizontalHalfSpan = max(
                notch.width * (isCurrent ? 0.95 : 0.80),
                isCurrent ? 180 : 150
            )
            let verticalPointerMax: CGFloat = isCurrent ? 88 : 68
            let verticalFrameTopMax: CGFloat = isCurrent ? 52 : 34

            let pointerNearTop = pointer.y >= display.frame.maxY - verticalPointerMax
                && pointer.y <= display.frame.maxY + 8
                && abs(pointer.x - notch.midX) <= horizontalHalfSpan

            let pointerInDisplayBand = pointer.x >= display.frame.minX - 60
                && pointer.x <= display.frame.maxX + 60
                && pointer.y >= display.frame.minY
                && pointer.y <= display.frame.maxY + 8
            let frameTopNearNotch = pointerInDisplayBand
                && floatingFrame.maxY >= display.frame.maxY - verticalFrameTopMax
                && floatingFrame.maxY <= display.frame.maxY + 48
                && abs(floatingFrame.midX - notch.midX) <= horizontalHalfSpan

            guard pointerNearTop || frameTopNearNotch else { continue }

            let notchAnchor = NSPoint(x: notch.midX, y: display.frame.maxY)
            let dx = pointer.x - notchAnchor.x
            let dy = pointer.y - notchAnchor.y
            let score = dx * dx + dy * dy
            if bestMatch == nil || score < bestMatch!.score {
                bestMatch = (display, score)
            }
        }

        return bestMatch?.display
    }

    // MARK: - Right-Edge Docking Geometry

    /// Returns true when `display`'s right edge does not adjoin another display
    /// along any positive vertical overlap.
    static func hasOuterRightEdge(
        _ display: DisplayMetrics,
        in displays: [DisplayMetrics],
        tolerance: CGFloat = 4
    ) -> Bool {
        let rightX = display.frame.maxX
        return !displays.contains { other in
            guard other.displayID != display.displayID else { return false }
            let touchesOrCrossesRightEdge = other.frame.minX <= rightX + tolerance
                && other.frame.maxX > rightX + tolerance
            let verticalOverlap = min(display.frame.maxY, other.frame.maxY)
                - max(display.frame.minY, other.frame.minY)
            return touchesOrCrossesRightEdge && verticalOverlap > 0
        }
    }

    static func rightEdgeDockTarget(
        pointer: NSPoint,
        floatingFrame: NSRect,
        in displays: [DisplayMetrics],
        currentlyTargetedDisplayID: CGDirectDisplayID? = nil
    ) -> DisplayMetrics? {
        guard !displays.isEmpty,
              let display = screenContaining(point: pointer, in: displays),
              hasOuterRightEdge(display, in: displays) else {
            return nil
        }

        guard pointer.y >= display.frame.minY - 8 && pointer.y <= display.frame.maxY + 8 else {
            return nil
        }

        let isCurrent = display.displayID == currentlyTargetedDisplayID
        let pointerDistanceFromRight = display.frame.maxX - pointer.x
        let frameRightOverhang = floatingFrame.maxX - display.frame.maxX

        let pointerThreshold: CGFloat = isCurrent ? 44 : 24
        let overhangThreshold: CGFloat = isCurrent ? -4 : 16
        let overhangPointerCap: CGFloat = isCurrent ? 280 : 260

        let pointerNearRightEdge = pointerDistanceFromRight <= pointerThreshold
            && pointerDistanceFromRight >= -40
        let windowPushedPastRightEdge = frameRightOverhang >= overhangThreshold
            && pointerDistanceFromRight <= overhangPointerCap

        return (pointerNearRightEdge || windowPushedPastRightEdge) ? display : nil
    }

    static func edgeDockedVerticalCenterRatio(
        for windowFrame: NSRect,
        in display: DisplayMetrics
    ) -> CGFloat {
        let span = max(display.visibleFrame.height, 1)
        let ratio = (windowFrame.midY - display.visibleFrame.minY) / span
        return min(max(ratio, 0.08), 0.92)
    }

    static func edgeHandleFrame(
        verticalCenterRatio: CGFloat,
        size: NSSize,
        in display: DisplayMetrics
    ) -> NSRect {
        let clampedRatio = min(max(verticalCenterRatio, 0), 1)
        let desiredCenterY = display.visibleFrame.minY + display.visibleFrame.height * clampedRatio
        let minCenterY = display.visibleFrame.minY + size.height / 2 + 16
        let maxCenterY = display.visibleFrame.maxY - size.height / 2 - 16
        let clampedCenterY: CGFloat
        if minCenterY <= maxCenterY {
            clampedCenterY = min(max(desiredCenterY, minCenterY), maxCenterY)
        } else {
            clampedCenterY = display.visibleFrame.midY
        }
        let originX = pixelAlignedFloor(display.frame.maxX - size.width, scale: display.backingScaleFactor)
        let originY = pixelAlignedFloor(clampedCenterY - size.height / 2, scale: display.backingScaleFactor)
        return NSRect(
            x: originX,
            y: originY,
            width: ceil(display.frame.maxX) - originX,
            height: ceil(size.height)
        )
    }

    /// Widened hover/tracking frame anchored flush to the display's outer right edge
    /// around the visual edge handle (avoids full-height edge trigger near scrollbars).
    static func edgeHandleHoverFrame(
        verticalCenterRatio: CGFloat,
        visualSize: NSSize,
        in display: DisplayMetrics
    ) -> NSRect {
        let visual = edgeHandleFrame(verticalCenterRatio: verticalCenterRatio, size: visualSize, in: display)
        let hoverWidth = max(visualSize.width + 8, edgeHandleHoverWidth)
        let hoverHeight = min(
            max(visualSize.height + 34, edgeHandleMinHoverHeight),
            max(display.visibleFrame.height - 16, visualSize.height)
        )
        let minCenterY = display.visibleFrame.minY + hoverHeight / 2 + 8
        let maxCenterY = display.visibleFrame.maxY - hoverHeight / 2 - 8
        let centerY: CGFloat
        if minCenterY <= maxCenterY {
            centerY = min(max(visual.midY, minCenterY), maxCenterY)
        } else {
            centerY = display.visibleFrame.midY
        }
        let originX = pixelAlignedFloor(display.frame.maxX - hoverWidth, scale: display.backingScaleFactor)
        let originY = pixelAlignedFloor(centerY - hoverHeight / 2, scale: display.backingScaleFactor)
        return NSRect(
            x: originX,
            y: originY,
            width: ceil(display.frame.maxX) - originX,
            height: ceil(hoverHeight)
        )
    }

    static func clampedEdgeDockedPanelSize(
        _ panelSize: NSSize,
        in display: DisplayMetrics,
        minSize: NSSize = NSSize(width: 420, height: 228)
    ) -> NSSize {
        let maxWidth = max(minSize.width, floor(display.visibleFrame.width - 24))
        let maxHeight = max(minSize.height, floor(display.visibleFrame.height - 24))
        return NSSize(
            width: min(max(panelSize.width, minSize.width), maxWidth),
            height: min(max(panelSize.height, minSize.height), maxHeight)
        )
    }

    static func edgeDockedPanelFrame(
        verticalCenterRatio: CGFloat,
        panelSize: NSSize,
        revealed: Bool,
        in display: DisplayMetrics
    ) -> NSRect {
        let clampedRatio = min(max(verticalCenterRatio, 0), 1)
        let desiredCenterY = display.visibleFrame.minY + display.visibleFrame.height * clampedRatio
        let minCenterY = display.visibleFrame.minY + panelSize.height / 2 + 12
        let maxCenterY = display.visibleFrame.maxY - panelSize.height / 2 - 12
        let clampedCenterY: CGFloat
        if minCenterY <= maxCenterY {
            clampedCenterY = min(max(desiredCenterY, minCenterY), maxCenterY)
        } else {
            // Keep the top drag bar within the display's visible top edge even on short displays.
            clampedCenterY = display.visibleFrame.maxY - 12 - panelSize.height / 2
        }
        let originX = revealed
            ? pixelAlignedFloor(display.frame.maxX - panelSize.width, scale: display.backingScaleFactor)
            : ceil(display.frame.maxX)
        let originY = pixelAlignedFloor(clampedCenterY - panelSize.height / 2, scale: display.backingScaleFactor)
        return NSRect(x: originX, y: originY, width: panelSize.width, height: panelSize.height)
    }

    /// Fixed right-edge host window frame: anchored flush to `display.frame.maxX`
    /// with extra transparent shadow padding on the left (`leadingShadowInset`) and
    /// top/bottom (`verticalShadowInset`) so the GPU content layer can slide smoothly
    /// behind the right-edge clip without ever calling `NSWindow.setFrame` per frame.
    static func edgeDockedHostFrame(
        verticalCenterRatio: CGFloat,
        panelSize: NSSize,
        leadingShadowInset: CGFloat = edgeShadowInset,
        verticalShadowInset: CGFloat = edgeShadowVerticalInset,
        in display: DisplayMetrics
    ) -> NSRect {
        let content = edgeDockedPanelFrame(
            verticalCenterRatio: verticalCenterRatio,
            panelSize: panelSize,
            revealed: true,
            in: display
        )
        let hostOriginX = pixelAlignedFloor(content.minX - leadingShadowInset, scale: display.backingScaleFactor)
        let hostOriginY = pixelAlignedFloor(content.minY - verticalShadowInset, scale: display.backingScaleFactor)
        return NSRect(
            x: hostOriginX,
            y: hostOriginY,
            width: ceil(display.frame.maxX) - hostOriginX,
            height: ceil(content.height + verticalShadowInset * 2)
        )
    }

    static func shouldUndockFromRightEdge(
        startPointer: NSPoint,
        currentPointer: NSPoint,
        panelFrame: NSRect,
        in display: DisplayMetrics
    ) -> Bool {
        let pulledLeft = startPointer.x - currentPointer.x
        let gapFromRight = display.frame.maxX - panelFrame.maxX
        return pulledLeft >= edgeUndockPullThreshold || gapFromRight >= edgeUndockPullThreshold
    }

    struct WindowLayerSnapshot: Equatable, Sendable {
        let layer: Int
        let ownerPID: pid_t
        let ownerName: String
        let name: String
        let bounds: CGRect
    }

    nonisolated private static let ignoredFullScreenOwners: Set<String> = [
        "Window Server",
        "Dock",
        "loginwindow",
        "Control Center",
        "控制中心",
        "Notification Center",
        "WindowManager",
        "Spotlight"
    ]

    /// Determines whether a display (in CoreGraphics top-left display coordinates)
    /// is currently occupied by a full-screen application, video, or presentation.
    nonisolated static func isDisplayOccupiedByFullScreenApp(
        windows: [WindowLayerSnapshot],
        displayCGBounds screen: CGRect,
        safeAreaTop: CGFloat,
        ownPID: pid_t
    ) -> Bool {
        let hasMenuBarOnDisplay = windows.contains { window in
            window.layer == 24
                && window.ownerName == "Window Server"
                && window.bounds.intersects(
                    CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: max(safeAreaTop, 40))
                )
        }

        for window in windows {
            guard window.ownerPID != ownPID else { continue }
            guard window.layer >= 0 && window.layer <= 1000 else { continue }
            guard !ignoredFullScreenOwners.contains(window.ownerName) else { continue }
            // Ignore Finder's Desktop backdrop window.
            if window.ownerName == "Finder" && window.name.isEmpty && window.layer == 0 {
                continue
            }

            let frame = window.bounds
            let matchesHorizontally = abs(frame.minX - screen.minX) <= 2
                && abs(frame.width - screen.width) <= 2
            let matchesBottom = abs(frame.maxY - screen.maxY) <= 2
            guard matchesHorizontally && matchesBottom else { continue }

            // Covers 100% of the display including the menu bar strip (presentations, full-screen video, games).
            if frame.minY <= screen.minY + 2 {
                return true
            }

            // Native full-screen Space reserving the notch camera strip: menu bar window is absent on this display.
            if !hasMenuBarOnDisplay
                && safeAreaTop > 0
                && frame.minY <= screen.minY + safeAreaTop + 2 {
                return true
            }
        }

        return false
    }
}
