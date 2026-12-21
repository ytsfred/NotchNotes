import AppKit
import XCTest
@testable import NotchNotes

@MainActor
final class NotchGeometryTests: XCTestCase {
    func testFallbackActivationHeightDoesNotExtendBelowFallbackNotch() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let layout = NotchGeometry.layout(for: nil)

        let activationFrame = NotchGeometry.activationFrame(for: layout, in: screenFrame)

        XCTAssertEqual(layout.notchSize.height, 32)
        XCTAssertEqual(layout.compactSize.height, 32)
        XCTAssertEqual(activationFrame.height, layout.notchSize.height)
    }

    func testActivationFrameMatchesNotchInsteadOfExtendedDropTarget() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let layout = NotchLayout(
            notchSize: NSSize(width: 210, height: 32),
            compactSize: NSSize(width: 204, height: 34),
            expandedSize: NSSize(width: 480, height: 408),
            compactTopOffset: 0,
            expandedTopOffset: 0
        )

        let activationFrame = NotchGeometry.activationFrame(for: layout, in: screenFrame)
        let dropFrame = NotchGeometry.fileDropFrame(for: layout, in: screenFrame)

        XCTAssertEqual(activationFrame.width, 210)
        XCTAssertEqual(activationFrame.height, 32)
        XCTAssertEqual(activationFrame.midX, screenFrame.midX)
        XCTAssertEqual(activationFrame.maxY, screenFrame.maxY)
        XCTAssertEqual(dropFrame.maxY, activationFrame.maxY)
        XCTAssertEqual(
            dropFrame.height - activationFrame.height,
            NotchGeometry.fileDropTargetExtension
        )
    }

    func testWindowSizePresetsAndCustomDimensions() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = NSSize(width: 210, height: 32)

        let smallLayout = NotchGeometry.layout(
            screenFrame: screenFrame,
            measuredNotchSize: notch,
            sizePreference: DrawerSizePreference(preset: .small, customSize: NSSize(width: 480, height: 408))
        )
        XCTAssertEqual(smallLayout.expandedSize, NSSize(width: 420, height: 340))

        let mediumLayout = NotchGeometry.layout(
            screenFrame: screenFrame,
            measuredNotchSize: notch,
            sizePreference: DrawerSizePreference(preset: .medium, customSize: NSSize(width: 480, height: 408))
        )
        XCTAssertEqual(mediumLayout.expandedSize, NSSize(width: 480, height: 408))

        let largeLayout = NotchGeometry.layout(
            screenFrame: screenFrame,
            measuredNotchSize: notch,
            sizePreference: DrawerSizePreference(preset: .large, customSize: NSSize(width: 480, height: 408))
        )
        XCTAssertEqual(largeLayout.expandedSize, NSSize(width: 620, height: 540))

        let customLayout = NotchGeometry.layout(
            screenFrame: screenFrame,
            measuredNotchSize: notch,
            sizePreference: DrawerSizePreference(preset: .custom, customSize: NSSize(width: 720, height: 520))
        )
        XCTAssertEqual(customLayout.expandedSize, NSSize(width: 720, height: 520))
    }

    func testDrawerSizeClampsSafelyToSmallScreensAndVisibleDockFrame() {
        let smallScreenFrame = NSRect(x: 0, y: 0, width: 800, height: 520)
        // Simulate a 60pt Dock along the bottom edge.
        let visibleFrame = NSRect(x: 0, y: 60, width: 800, height: 436)

        let hugeCustom = DrawerSizePreference(
            preset: .custom,
            customSize: NSSize(width: 1180, height: 860)
        )
        let layout = NotchGeometry.layout(
            screenFrame: smallScreenFrame,
            visibleFrame: visibleFrame,
            measuredNotchSize: .zero,
            sizePreference: hugeCustom
        )

        XCTAssertLessThanOrEqual(layout.expandedSize.width, smallScreenFrame.width - 36)
        XCTAssertLessThanOrEqual(layout.expandedSize.height, smallScreenFrame.height - 84)
        XCTAssertLessThanOrEqual(layout.expandedSize.height, smallScreenFrame.maxY - visibleFrame.minY - 16)
        XCTAssertEqual(layout.expandedSize.width, 764)
        XCTAssertEqual(layout.expandedSize.height, 436)

        // Centered frame stays completely within the screen horizontally and top-anchored vertically.
        let frame = NotchGeometry.topCenteredFrame(
            for: layout.expandedSize,
            topY: smallScreenFrame.maxY,
            in: smallScreenFrame
        )
        XCTAssertGreaterThanOrEqual(frame.minX, smallScreenFrame.minX)
        XCTAssertLessThanOrEqual(frame.maxX, smallScreenFrame.maxX)
        XCTAssertGreaterThanOrEqual(frame.minY, visibleFrame.minY)
        XCTAssertEqual(frame.maxY, smallScreenFrame.maxY)
    }

    func testMultiDisplayAutoFollowResolvesPointerScreenIncludingTopEdge() {
        let builtIn = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let externalRight = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let displays = [builtIn, externalRight]

        // Pointer inside external display -> selects external display.
        let resolvedExternal = NotchGeometry.resolveDisplay(
            in: displays,
            selection: .followPointer,
            pointerLocation: NSPoint(x: 2800, y: 1420)
        )
        XCTAssertEqual(resolvedExternal?.displayID, 2)

        // Pointer pushed all the way to the exact top edge (y == frame.maxY) -> still selects external display.
        let resolvedTopEdge = NotchGeometry.resolveDisplay(
            in: displays,
            selection: .followPointer,
            pointerLocation: NSPoint(x: 2792, y: 1440)
        )
        XCTAssertEqual(resolvedTopEdge?.displayID, 2)

        // Activation frame top edge check accepts exact maxY pointer coordinates.
        let externalLayout = NotchGeometry.layout(screenFrame: externalRight.frame)
        let activation = NotchGeometry.activationFrame(for: externalLayout, in: externalRight.frame)
        XCTAssertTrue(NotchGeometry.containsPoint(NSPoint(x: activation.midX, y: externalRight.frame.maxY), in: activation))

        // Pointer on built-in display -> selects built-in display.
        let resolvedBuiltIn = NotchGeometry.resolveDisplay(
            in: displays,
            selection: .followPointer,
            pointerLocation: NSPoint(x: 756, y: 982)
        )
        XCTAssertEqual(resolvedBuiltIn?.displayID, 1)

        // Pointer in a coordinate gap outside both displays -> falls back to nearest display.
        let resolvedNearest = NotchGeometry.resolveDisplay(
            in: displays,
            selection: .followPointer,
            pointerLocation: NSPoint(x: 4200, y: 1500)
        )
        XCTAssertEqual(resolvedNearest?.displayID, 2)
    }

    func testPinnedDisplayIgnoresPointerAndFallsBackWhenDisconnected() {
        let builtIn = DisplayMetrics(
            displayID: 10,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: false
        )
        let external = DisplayMetrics(
            displayID: 20,
            frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: true
        )

        // Pinned to built-in display stays pinned even when pointer is on external display.
        let pinned = NotchGeometry.resolveDisplay(
            in: [builtIn, external],
            selection: .fixed(10),
            pointerLocation: NSPoint(x: 2500, y: 1200)
        )
        XCTAssertEqual(pinned?.displayID, 10)

        // Pinned to disconnected display ID 99 falls back cleanly to built-in display.
        let disconnectedFallback = NotchGeometry.resolveDisplay(
            in: [builtIn, external],
            selection: .fixed(99),
            pointerLocation: NSPoint(x: 2500, y: 1200)
        )
        XCTAssertEqual(disconnectedFallback?.displayID, 10)
    }

    func testSmallAndMinimumCustomHeightsFitWithFileShelfVisible() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let notchVariants = [
            NSSize.zero,                  // 32pt fallback compact height
            NSSize(width: 210, height: 38) // 38pt maximum compact height
        ]
        let sizePreferences = [
            DrawerSizePreference(preset: .small, customSize: NSSize(width: 480, height: 408)),
            DrawerSizePreference(
                preset: .custom,
                customSize: NSSize(width: DrawerSizeBounds.minWidth, height: DrawerSizeBounds.minHeight)
            )
        ]

        for notch in notchVariants {
            for preference in sizePreferences {
                let layout = NotchGeometry.layout(
                    screenFrame: screenFrame,
                    measuredNotchSize: notch,
                    sizePreference: preference
                )
                let metrics = NotebookContentLayoutMetrics(layout: layout, isFileShelfVisible: true)
                XCTAssertLessThanOrEqual(
                    metrics.totalRequiredHeight,
                    layout.expandedSize.height,
                    "Content overflowed drawer height for preset=\(preference.preset) notch=\(notch)"
                )
                XCTAssertGreaterThanOrEqual(
                    metrics.textEditorHeight,
                    NotebookContentLayoutMetrics.minimumTextEditorHeight
                )
            }
        }
    }

    func testDragDetachThresholdRequiresDownwardPull() {
        let start = NSPoint(x: 756, y: 960)
        XCTAssertFalse(NotchGeometry.shouldDetachFromNotch(startPointer: start, currentPointer: NSPoint(x: 756, y: 955)))
        XCTAssertFalse(NotchGeometry.shouldDetachFromNotch(startPointer: start, currentPointer: NSPoint(x: 820, y: 960)))
        XCTAssertFalse(NotchGeometry.shouldDetachFromNotch(startPointer: start, currentPointer: NSPoint(x: 756, y: 975)))
        XCTAssertTrue(NotchGeometry.shouldDetachFromNotch(startPointer: start, currentPointer: NSPoint(x: 756, y: 950)))
        XCTAssertTrue(NotchGeometry.shouldDetachFromNotch(startPointer: start, currentPointer: NSPoint(x: 780, y: 920)))
    }

    func testNotchSnapTargetResolvesAcrossDualDisplaysAndRespectsDisplaySelection() {
        let leftBuiltIn = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let rightExternal = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let displays = [leftBuiltIn, rightExternal]

        // Near Display 1 notch in followPointer mode -> targets Display 1.
        let nearLeft = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 756, y: 950),
            floatingFrame: NSRect(x: 576, y: 710, width: 360, height: 260),
            in: displays,
            selection: .followPointer
        )
        XCTAssertEqual(nearLeft?.displayID, 1)

        // Near Display 2 notch in followPointer mode -> targets Display 2.
        let nearRight = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 2792, y: 1405),
            floatingFrame: NSRect(x: 2612, y: 1150, width: 360, height: 260),
            in: displays,
            selection: .followPointer
        )
        XCTAssertEqual(nearRight?.displayID, 2)

        // Mid-screen away from notches -> nil.
        let midScreen = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 2792, y: 700),
            floatingFrame: NSRect(x: 2612, y: 440, width: 360, height: 260),
            in: displays,
            selection: .followPointer
        )
        XCTAssertNil(midScreen)

        // Hysteresis keeps Display 2 targeted slightly beyond the enter distance (78pt from top).
        let hysteresisExitCheck = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 2792, y: 1440 - 78),
            floatingFrame: NSRect(x: 2612, y: 1440 - 78 - 260, width: 360, height: 260),
            in: displays,
            selection: .followPointer,
            currentlyTargetedDisplayID: 2
        )
        XCTAssertEqual(hysteresisExitCheck?.displayID, 2)

        // Same point without prior targeting does NOT enter prematurely.
        let freshCheck = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 2792, y: 1440 - 78),
            floatingFrame: NSRect(x: 2612, y: 1440 - 78 - 260, width: 360, height: 260),
            in: displays,
            selection: .followPointer,
            currentlyTargetedDisplayID: nil
        )
        XCTAssertNil(freshCheck)

        // Fixed display selection only snaps to the fixed display.
        let fixedMismatch = NotchGeometry.notchSnapTarget(
            pointer: NSPoint(x: 2792, y: 1405),
            floatingFrame: NSRect(x: 2612, y: 1150, width: 360, height: 260),
            in: displays,
            selection: .fixed(1)
        )
        XCTAssertNil(fixedMismatch)

        // Snap hint frame expands horizontally and downward while keeping top attached.
        let layout = NotchGeometry.layout(screenFrame: leftBuiltIn.frame, measuredNotchSize: leftBuiltIn.measuredNotchSize)
        let base = NotchGeometry.activationFrame(for: layout, in: leftBuiltIn.frame)
        let hint = NotchGeometry.snapHintFrame(for: layout, in: leftBuiltIn.frame, timing: false)
        XCTAssertEqual(hint.maxY, base.maxY)
        XCTAssertGreaterThan(hint.width, base.width)
        XCTAssertGreaterThan(hint.height, base.height)
    }

    func testHasOuterRightEdgeFollowsActualDisplayArrangement() {
        let builtIn = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )

        // Single display -> outer right edge.
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(builtIn, in: [builtIn]))

        // External on LEFT, built-in on RIGHT (matches real dual-display setup).
        let externalLeft = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            visibleFrame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        XCTAssertFalse(NotchGeometry.hasOuterRightEdge(externalLeft, in: [externalLeft, builtIn]))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(builtIn, in: [externalLeft, builtIn]))

        // Built-in on LEFT, external on RIGHT.
        let externalRight = DisplayMetrics(
            displayID: 3,
            frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        XCTAssertFalse(NotchGeometry.hasOuterRightEdge(builtIn, in: [builtIn, externalRight]))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(externalRight, in: [builtIn, externalRight]))

        // Vertically stacked (top + bottom) -> BOTH right edges are outer.
        let topDisplay = DisplayMetrics(
            displayID: 4,
            frame: NSRect(x: -500, y: 982, width: 2560, height: 1440),
            visibleFrame: NSRect(x: -500, y: 982, width: 2560, height: 1415),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(builtIn, in: [builtIn, topDisplay]))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(topDisplay, in: [builtIn, topDisplay]))

        // Triple horizontal -> only rightmost has outer right edge.
        let triple = [externalLeft, builtIn, externalRight]
        XCTAssertFalse(NotchGeometry.hasOuterRightEdge(externalLeft, in: triple))
        XCTAssertFalse(NotchGeometry.hasOuterRightEdge(builtIn, in: triple))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(externalRight, in: triple))

        // L-shape: top-left adjoins top-right; bottom-left has nothing on its right.
        let lTopLeft = DisplayMetrics(
            displayID: 10,
            frame: NSRect(x: 0, y: 982, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 982, width: 1512, height: 950),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let lTopRight = DisplayMetrics(
            displayID: 11,
            frame: NSRect(x: 1512, y: 982, width: 1512, height: 982),
            visibleFrame: NSRect(x: 1512, y: 982, width: 1512, height: 950),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let lBottomLeft = builtIn
        let lLayout = [lTopLeft, lTopRight, lBottomLeft]
        XCTAssertFalse(NotchGeometry.hasOuterRightEdge(lTopLeft, in: lLayout))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(lTopRight, in: lLayout))
        XCTAssertTrue(NotchGeometry.hasOuterRightEdge(lBottomLeft, in: lLayout))
    }

    func testRightEdgeDockTargetRejectsInteriorSeamAndUsesHysteresisOnOuterEdge() {
        let externalLeft = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            visibleFrame: NSRect(x: -1680, y: -68, width: 1680, height: 1050),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let builtInRight = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949),
            measuredNotchSize: NSSize(width: 210, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let displays = [externalLeft, builtInRight]

        // Pointer right against left display's right edge (x = -4) -> interior seam -> nil.
        XCTAssertNil(
            NotchGeometry.rightEdgeDockTarget(
                pointer: NSPoint(x: -4, y: 500),
                floatingFrame: NSRect(x: -340, y: 360, width: 360, height: 260),
                in: displays
            )
        )

        // Window parked cleanly inside right display (12pt from edge) -> does not prematurely dock.
        XCTAssertNil(
            NotchGeometry.rightEdgeDockTarget(
                pointer: NSPoint(x: 1320, y: 500),
                floatingFrame: NSRect(x: 1140, y: 360, width: 360, height: 260),
                in: displays
            )
        )

        // Pointer pushed close to outer right edge (x = 1495) -> targets builtInRight.
        let byPointer = NotchGeometry.rightEdgeDockTarget(
            pointer: NSPoint(x: 1495, y: 500),
            floatingFrame: NSRect(x: 1315, y: 360, width: 360, height: 260),
            in: displays
        )
        XCTAssertEqual(byPointer?.displayID, 1)

        // Window pushed 20pt past outer right edge -> targets builtInRight even when pointer is near header center.
        let byOverhang = NotchGeometry.rightEdgeDockTarget(
            pointer: NSPoint(x: 1352, y: 500),
            floatingFrame: NSRect(x: 1172, y: 360, width: 360, height: 260),
            in: displays
        )
        XCTAssertEqual(byOverhang?.displayID, 1)

        // Hysteresis keeps target active at 36pt from right edge when already targeted.
        let hysteresisKeep = NotchGeometry.rightEdgeDockTarget(
            pointer: NSPoint(x: 1512 - 36, y: 500),
            floatingFrame: NSRect(x: 1512 - 36 - 360, y: 360, width: 360, height: 260),
            in: displays,
            currentlyTargetedDisplayID: 1
        )
        XCTAssertEqual(hysteresisKeep?.displayID, 1)

        // Same point without prior target does not enter.
        XCTAssertNil(
            NotchGeometry.rightEdgeDockTarget(
                pointer: NSPoint(x: 1512 - 36, y: 500),
                floatingFrame: NSRect(x: 1512 - 36 - 360, y: 360, width: 360, height: 260),
                in: displays,
                currentlyTargetedDisplayID: nil
            )
        )
    }

    func testFullScreenWindowDetectionAvoidsMaximizedDesktopFalsePositives() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let ownPID: pid_t = 999

        let menubar = NotchGeometry.WindowLayerSnapshot(
            layer: 24,
            ownerPID: 1,
            ownerName: "Window Server",
            name: "Menubar",
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 33)
        )

        // Normal maximized Chrome window below the menu bar on a desktop Space -> NOT full-screen.
        let maximizedBrowser = NotchGeometry.WindowLayerSnapshot(
            layer: 0,
            ownerPID: 500,
            ownerName: "Google Chrome",
            name: "Docs",
            bounds: CGRect(x: 0, y: 33, width: 1512, height: 949)
        )
        XCTAssertFalse(
            NotchGeometry.isDisplayOccupiedByFullScreenApp(
                windows: [menubar, maximizedBrowser],
                displayCGBounds: screen,
                safeAreaTop: 32,
                ownPID: ownPID
            )
        )

        // Full-screen video / Keynote covering 100% of display including menu bar -> IS full-screen.
        let fullScreenVideo = NotchGeometry.WindowLayerSnapshot(
            layer: 0,
            ownerPID: 600,
            ownerName: "IINA",
            name: "Movie.mp4",
            bounds: screen
        )
        XCTAssertTrue(
            NotchGeometry.isDisplayOccupiedByFullScreenApp(
                windows: [menubar, fullScreenVideo],
                displayCGBounds: screen,
                safeAreaTop: 32,
                ownPID: ownPID
            )
        )

        // Native full-screen Space reserving the notch camera strip (no Window Server Menubar) -> IS full-screen.
        let nativeFullScreen = NotchGeometry.WindowLayerSnapshot(
            layer: 0,
            ownerPID: 700,
            ownerName: "Keynote",
            name: "Deck",
            bounds: CGRect(x: 0, y: 32, width: 1512, height: 950)
        )
        XCTAssertTrue(
            NotchGeometry.isDisplayOccupiedByFullScreenApp(
                windows: [nativeFullScreen],
                displayCGBounds: screen,
                safeAreaTop: 32,
                ownPID: ownPID
            )
        )

        // Own app's full-screen rest overlay and Finder desktop window do not trigger false positive.
        let ownOverlay = NotchGeometry.WindowLayerSnapshot(
            layer: 1000,
            ownerPID: ownPID,
            ownerName: "NotchNotes",
            name: "",
            bounds: screen
        )
        let finderDesktop = NotchGeometry.WindowLayerSnapshot(
            layer: 0,
            ownerPID: 200,
            ownerName: "Finder",
            name: "",
            bounds: screen
        )
        XCTAssertFalse(
            NotchGeometry.isDisplayOccupiedByFullScreenApp(
                windows: [menubar, ownOverlay, finderDesktop],
                displayCGBounds: screen,
                safeAreaTop: 32,
                ownPID: ownPID
            )
        )
    }
}
