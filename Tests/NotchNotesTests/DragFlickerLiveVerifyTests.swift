import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import ScreenCaptureKit
import Testing
@testable import NotchNotes

private final class DragDiagLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Isolated live diagnostic & before/after capture harness for drag-flicker investigation.
/// Never runs during normal `swift test` (only when `NOTCH_DRAG_FLICKER_DIR` is set).
/// Never touches real app data, real preferences, real mouse cursor, or steals focus.
/// Captures ONLY our own test windows via ScreenCaptureKit window/display-filtered capture.
@Suite(.serialized)
@MainActor
struct DragFlickerLiveVerifyTests {
    nonisolated private static let outputDir = ProcessInfo.processInfo.environment["NOTCH_DRAG_FLICKER_DIR"]

    private static let sampleMarkdown = """
    # 拖动测试便签
    - [x] 检查跨屏渲染与缩放切换
    - [ ] 检查右侧贴边提示与阴影
    - [ ] 检查拖拽跟手性与位置保存

    这是一张用于验证双屏拖动与右侧拖动稳定性的测试便签。
    """

    private struct WindowPixelMetrics {
        let nonClearPixels: Int
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        let width: Int
        let height: Int
    }

    private static func analyzeImage(_ cgImage: CGImage) -> WindowPixelMetrics {
        let w = cgImage.width
        let h = cgImage.height
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.bitmapData else {
            return WindowPixelMetrics(nonClearPixels: 0, minX: -1, maxX: -1, minY: -1, maxY: -1, width: w, height: h)
        }
        let bpr = rep.bytesPerRow
        let bpp = max(rep.bitsPerPixel / 8, 4)
        var count = 0
        var minX = w
        var maxX = -1
        var minY = h
        var maxY = -1
        // Sample every 2 pixels for speed
        for y in stride(from: 0, to: h, by: 2) {
            let rowOffset = y * bpr
            for x in stride(from: 0, to: w, by: 2) {
                let alpha = data[rowOffset + x * bpp + 3]
                if alpha > 10 {
                    count += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        if count == 0 {
            minX = -1; maxX = -1; minY = -1; maxY = -1
        }
        return WindowPixelMetrics(nonClearPixels: count, minX: minX, maxX: maxX, minY: minY, maxY: maxY, width: w, height: h)
    }

    private static func savePNG(_ cgImage: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
    }

    /// Creates a composite side-by-side image showing left external display strip (near seam)
    /// and right built-in display strip (near seam) for a single frame, using ONLY our window(s).
    private static func captureDualDisplaySeamComposite(
        scDisplays: [SCDisplay],
        scWindows: [SCWindow],
        seamHalfWidthPt: CGFloat = 360,
        bandTopYRatio: CGFloat = 0.25,
        bandHeightPt: CGFloat = 560
    ) async -> (image: CGImage?, leftPx: Int, rightPx: Int) {
        guard scDisplays.count >= 2 else { return (nil, 0, 0) }
        // Sort left-to-right by CGDisplayBounds.minX
        let sorted = scDisplays.sorted { CGDisplayBounds($0.displayID).minX < CGDisplayBounds($1.displayID).minX }
        let leftDisp = sorted[0]
        let rightDisp = sorted[1]
        let leftBounds = CGDisplayBounds(leftDisp.displayID)
        let rightBounds = CGDisplayBounds(rightDisp.displayID)

        let clearColor = CGColor.clear

        let leftFilter = SCContentFilter(display: leftDisp, including: scWindows)
        let leftCropW = min(seamHalfWidthPt, leftBounds.width)
        let leftCropH = min(bandHeightPt, leftBounds.height)
        let leftCropY = max(0, min(leftBounds.height - leftCropH, leftBounds.height * bandTopYRatio))
        let leftCountCfg = SCStreamConfiguration()
        leftCountCfg.sourceRect = CGRect(x: leftBounds.width - leftCropW, y: leftCropY, width: leftCropW, height: leftCropH)
        leftCountCfg.width = Int(leftCropW)
        leftCountCfg.height = Int(leftCropH)
        leftCountCfg.showsCursor = false
        leftCountCfg.capturesAudio = false
        leftCountCfg.backgroundColor = clearColor

        let rightFilter = SCContentFilter(display: rightDisp, including: scWindows)
        let rightCropW = min(seamHalfWidthPt, rightBounds.width)
        let rightCropH = min(bandHeightPt, rightBounds.height)
        let rightCropY = max(0, min(rightBounds.height - rightCropH, rightBounds.height * bandTopYRatio))
        let rightCountCfg = SCStreamConfiguration()
        rightCountCfg.sourceRect = CGRect(x: 0, y: rightCropY, width: rightCropW, height: rightCropH)
        rightCountCfg.width = Int(rightCropW)
        rightCountCfg.height = Int(rightCropH)
        rightCountCfg.showsCursor = false
        rightCountCfg.capturesAudio = false
        rightCountCfg.backgroundColor = clearColor

        let leftImg = try? await SCScreenshotManager.captureImage(contentFilter: leftFilter, configuration: leftCountCfg)
        let rightImg = try? await SCScreenshotManager.captureImage(contentFilter: rightFilter, configuration: rightCountCfg)

        let leftMetrics = leftImg.map(analyzeImage)
        let rightMetrics = rightImg.map(analyzeImage)

        let totalW = Int(leftCropW) + 2 + Int(rightCropW)
        let totalH = max(Int(leftCropH), Int(rightCropH))
        guard let ctx = CGContext(
            data: nil,
            width: totalW,
            height: totalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (nil, leftMetrics?.nonClearPixels ?? 0, rightMetrics?.nonClearPixels ?? 0)
        }

        // Draw dark neutral canvas (left slightly cooler, right slightly warmer) + red seam line
        ctx.setFillColor(CGColor(red: 0.12, green: 0.14, blue: 0.17, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: Int(leftCropW), height: totalH))
        ctx.setFillColor(CGColor(red: 0.17, green: 0.18, blue: 0.21, alpha: 1))
        ctx.fill(CGRect(x: Int(leftCropW) + 2, y: 0, width: Int(rightCropW), height: totalH))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.30, blue: 0.25, alpha: 0.9))
        ctx.fill(CGRect(x: Int(leftCropW), y: 0, width: 2, height: totalH))

        if let leftImg {
            ctx.draw(leftImg, in: CGRect(x: 0, y: 0, width: Int(leftCropW), height: Int(leftCropH)))
        }
        if let rightImg {
            ctx.draw(rightImg, in: CGRect(x: Int(leftCropW) + 2, y: 0, width: Int(rightCropW), height: Int(rightCropH)))
        }

        return (ctx.makeImage(), leftMetrics?.nonClearPixels ?? 0, rightMetrics?.nonClearPixels ?? 0)
    }

    private static func captureRightEdgeRegion(
        scDisplay: SCDisplay,
        scWindows: [SCWindow],
        stripWidthPt: CGFloat = 560,
        bandTopYRatio: CGFloat = 0.15,
        bandHeightPt: CGFloat = 620
    ) async -> (image: CGImage?, visiblePx: Int) {
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let cropW = min(stripWidthPt, bounds.width)
        let cropH = min(bandHeightPt, bounds.height)
        let cropY = max(0, min(bounds.height - cropH, bounds.height * bandTopYRatio))

        let filter = SCContentFilter(display: scDisplay, including: scWindows)
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = CGRect(x: bounds.width - cropW, y: cropY, width: cropW, height: cropH)
        cfg.width = Int(cropW)
        cfg.height = Int(cropH)
        cfg.showsCursor = false
        cfg.capturesAudio = false
        cfg.backgroundColor = CGColor.clear

        guard let fg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else {
            return (nil, 0)
        }
        let metrics = analyzeImage(fg)

        guard let ctx = CGContext(
            data: nil,
            width: Int(cropW),
            height: Int(cropH),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (fg, metrics.nonClearPixels)
        }
        ctx.setFillColor(CGColor(red: 0.16, green: 0.17, blue: 0.20, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: Int(cropW), height: Int(cropH)))
        // Mark display right edge (2px line at far right)
        ctx.setFillColor(CGColor(red: 0.95, green: 0.65, blue: 0.20, alpha: 0.85))
        ctx.fill(CGRect(x: Int(cropW) - 2, y: 0, width: 2, height: Int(cropH)))
        ctx.draw(fg, in: CGRect(x: 0, y: 0, width: Int(cropW), height: Int(cropH)))
        return (ctx.makeImage(), metrics.nonClearPixels)
    }

    private static func buildContactSheet(frames: [(label: String, image: CGImage)], columns: Int = 5) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        let thumbW = 320
        let first = frames[0].image
        let aspect = CGFloat(first.height) / max(CGFloat(first.width), 1)
        let thumbH = max(120, Int((CGFloat(thumbW) * aspect).rounded()))
        let labelH = 24
        let pad = 8
        let cols = min(columns, frames.count)
        let rows = (frames.count + cols - 1) / cols
        let totalW = cols * thumbW + (cols + 1) * pad
        let totalH = rows * (thumbH + labelH) + (rows + 1) * pad

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: totalW,
            pixelsHigh: totalH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let cg = nsCtx.cgContext
        cg.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]

        for (i, item) in frames.enumerated() {
            let col = i % cols
            let row = i / cols
            let x = pad + col * (thumbW + pad)
            // Bottom-up AppKit coords
            let cellBottomY = totalH - pad - (row + 1) * (thumbH + labelH) - row * pad
            let imgRect = CGRect(x: x, y: cellBottomY, width: thumbW, height: thumbH)
            cg.draw(item.image, in: imgRect)
            let textPoint = NSPoint(x: x + 4, y: cellBottomY + thumbH + 4)
            (item.label as NSString).draw(at: textPoint, withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    @Test(.enabled(if: outputDir != nil))
    func diagnoseBothWindowsAndScenariosLive() async throws {
        guard let outputDir = Self.outputDir else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DragFlickerDiag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.DragDiag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: DragDiagLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt
        settings.appearanceMode = .dark

        let displays = NSScreen.screens.compactMap(\.displayMetrics)
        var log: [String] = []
        log.append("=== Display Topology ===")
        for d in displays {
            log.append("Display id=\(d.displayID) frame=\(d.frame) visible=\(d.visibleFrame) scale=\(d.backingScaleFactor) builtIn=\(d.isBuiltIn) main=\(d.isMain)")
        }
        let sortedDisplays = displays.sorted { $0.frame.minX < $1.frame.minX }
        let rightDisplay = sortedDisplays.last ?? displays[0]
        let hasDualDisplays = sortedDisplays.count >= 2
        let seamX = rightDisplay.frame.minX

        // ============================================================
        // PART 1: PinnedPaperPanel (钉在桌面的纸)
        // ============================================================
        log.append("\n=== PART 1: PinnedPaperPanel ===")
        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)
        let pinnedStore = PinnedPaperStore(baseDirectoryURL: tempDir)
        let paperManager = PinnedPaperManager(
            store: pinnedStore,
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true
        )

        let paper = paperManager.pin(
            snapshot: PaperSnapshot(markdown: Self.sampleMarkdown, style: .receipt),
            on: rightDisplay,
            suggestedScreenOrigin: CGPoint(x: seamX + 180, y: rightDisplay.visibleFrame.midY - 120),
            allDisplays: displays
        )
        defer { paperManager.dismiss(id: paper.id, animated: false) }

        try await Task.sleep(for: .milliseconds(120))
        let paperPanel = try #require(paperManager.panelForTesting(id: paper.id))
        let paperWinID = CGWindowID(paperPanel.windowNumber)
        log.append("PinnedPaperPanel winID=\(paperWinID) initialFrame=\(paperPanel.frame) scale=\(paperPanel.backingScaleFactor) collectionBehavior=\(paperPanel.collectionBehavior.rawValue)")

        let scContent1 = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let scDisplays = scContent1?.displays ?? []
        let scPaperWin = scContent1?.windows.first { $0.windowID == paperWinID }
        let scRightDisplay = scDisplays.first { $0.displayID == rightDisplay.displayID }
        log.append("ScreenCaptureKit: displays=\(scDisplays.count), foundPaperWindow=\(scPaperWin != nil)")

        // 1A: PinnedPaperPanel Cross-Display Drag (seamX + 140 -> seamX - 360)
        if hasDualDisplays, let scPaperWin {
            log.append("\n--- 1A: PinnedPaperPanel Cross-Display (Right 2x -> Left 1x) ---")
            var seamFrames: [(String, CGImage)] = []
            let startY = round(rightDisplay.visibleFrame.midY - paperPanel.frame.height / 2)
            let steps = 15
            let startX = seamX + 80
            let endX = seamX - paperPanel.frame.width - 80
            var prevScale = paperPanel.backingScaleFactor
            var scaleSwitches = 0
            var singleScreenClippedSteps = 0

            for i in 0...steps {
                let frac = CGFloat(i) / CGFloat(steps)
                let x = round(startX + (endX - startX) * frac)
                paperPanel.setFrameOrigin(NSPoint(x: x, y: startY))
                try await Task.sleep(for: .milliseconds(45))

                let scale = paperPanel.backingScaleFactor
                if scale != prevScale {
                    scaleSwitches += 1
                    prevScale = scale
                }
                let screenID = paperPanel.screen?.displayID ?? 0
                let straddlesSeam = paperPanel.frame.minX < seamX && paperPanel.frame.maxX > seamX
                let (img, leftPx, rightPx) = await Self.captureDualDisplaySeamComposite(
                    scDisplays: scDisplays,
                    scWindows: [scPaperWin]
                )
                if straddlesSeam && (leftPx == 0 || rightPx == 0) {
                    singleScreenClippedSteps += 1
                }
                let label = String(format: "#%02d x=%.0f s=%.0fx L=%d R=%d", i, x, scale, leftPx, rightPx)
                log.append("  \(label) screenID=\(screenID) straddle=\(straddlesSeam) frame=\(paperPanel.frame)")
                if let img {
                    seamFrames.append((label, img))
                }
            }
            log.append("Summary 1A: scaleSwitches=\(scaleSwitches) straddleStepsClippedToOneScreen=\(singleScreenClippedSteps)")
            if let sheet = Self.buildContactSheet(frames: seamFrames, columns: 4) {
                Self.savePNG(sheet, to: outURL.appendingPathComponent("paper-cross-display-sheet.png"))
            }
        }

        // 1B: PinnedPaperPanel Right-Edge Drag (near rightDisplay.frame.maxX)
        if let scRightDisplay, let scPaperWin {
            log.append("\n--- 1B: PinnedPaperPanel Right-Edge Drag ---")
            var rightFrames: [(String, CGImage)] = []
            let startY = round(rightDisplay.visibleFrame.midY - paperPanel.frame.height / 2)
            let steps = 11
            let startX = rightDisplay.frame.maxX - paperPanel.frame.width - 120
            let endX = rightDisplay.frame.maxX - paperPanel.frame.width * 0.45

            for i in 0...steps {
                let frac = CGFloat(i) / CGFloat(steps)
                let x = round(startX + (endX - startX) * frac)
                let y = round(startY + sin(frac * .pi * 2) * 35)
                paperPanel.setFrameOrigin(NSPoint(x: x, y: y))
                try await Task.sleep(for: .milliseconds(45))

                let (img, visPx) = await Self.captureRightEdgeRegion(
                    scDisplay: scRightDisplay,
                    scWindows: [scPaperWin]
                )
                let overhang = paperPanel.frame.maxX - rightDisplay.frame.maxX
                let label = String(format: "#%02d x=%.0f ov=%.0f px=%d", i, x, overhang, visPx)
                log.append("  \(label) scale=\(paperPanel.backingScaleFactor) frame=\(paperPanel.frame)")
                if let img {
                    rightFrames.append((label, img))
                }
            }
            if let sheet = Self.buildContactSheet(frames: rightFrames, columns: 4) {
                Self.savePNG(sheet, to: outURL.appendingPathComponent("paper-right-edge-sheet.png"))
            }
        }

        paperManager.dismiss(id: paper.id, animated: false)
        try await Task.sleep(for: .milliseconds(80))

        // ============================================================
        // PART 2: Floating NotchPanel (悬浮笔记窗)
        // ============================================================
        log.append("\n=== PART 2: Floating NotchPanel ===")
        let noteStore = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
        noteStore.updateText(Self.sampleMarkdown)
        var simulatedPointer = NSPoint(x: rightDisplay.frame.midX, y: rightDisplay.frame.midY)
        var simulatedLeftButtonDown = false

        let controller = NotchPanelController(
            store: noteStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { simulatedPointer },
            pressedMouseButtonsProvider: { simulatedLeftButtonDown ? 1 : 0 },
            displaysProvider: { displays },
            fullScreenChecker: { _ in false }
        )
        defer {
            controller.drawerPanel.orderOut(nil)
            controller.edgeHandlePanelForTesting.orderOut(nil)
            controller.hotPanelForTesting.orderOut(nil)
            controller.flush()
        }

        controller.expand(animated: false, activate: false)
        controller.setPinned(true, animated: false)
        let drawerPanel = controller.drawerPanel
        drawerPanel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(140))

        let drawerWinID = CGWindowID(drawerPanel.windowNumber)
        let edgeWinID = CGWindowID(controller.edgeHandlePanelForTesting.windowNumber)
        log.append("Floating drawerPanel winID=\(drawerWinID) frame=\(drawerPanel.frame) scale=\(drawerPanel.backingScaleFactor) isMovableByBg=\(drawerPanel.isMovableByWindowBackground)")

        let scContent2 = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let scDrawerWins = (scContent2?.windows ?? []).filter { $0.windowID == drawerWinID || $0.windowID == edgeWinID }
        log.append("SC matched drawer/edge windows: \(scDrawerWins.count)")

        // Helper to inject a REAL mouse event sequence into drawerPanel.sendEvent
        // simulating dragging the top bar (NoteTopBarRegion) + 60Hz mousePollingTick!
        func sendDrawerMouseEvent(type: NSEvent.EventType, screenPoint: NSPoint, clickCount: Int = 1) {
            simulatedPointer = screenPoint
            let winPoint = drawerPanel.convertPoint(fromScreen: screenPoint)
            guard let event = NSEvent.mouseEvent(
                with: type,
                location: winPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: drawerPanel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: clickCount,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else { return }
            drawerPanel.sendEvent(event)
        }

        // 2A: Floating Window Cross-Display Drag via real sendEvent + mousePollingTick!
        if hasDualDisplays, !scDrawerWins.isEmpty {
            log.append("\n--- 2A: Floating Window Cross-Display Drag (real sendEvent + poll tick) ---")
            let startOrigin = NSPoint(x: seamX + 60, y: round(rightDisplay.visibleFrame.midY - drawerPanel.frame.height / 2))
            drawerPanel.setFrameOrigin(startOrigin)
            try await Task.sleep(for: .milliseconds(60))

            // Grab top bar blank area (avoiding dots at center and plus at right)
            let grabOffsetX: CGFloat = 48
            let grabOffsetY: CGFloat = drawerPanel.frame.height - 12
            let grabStart = NSPoint(x: startOrigin.x + grabOffsetX, y: startOrigin.y + grabOffsetY)

            simulatedLeftButtonDown = true
            sendDrawerMouseEvent(type: .leftMouseDown, screenPoint: grabStart)
            // Initial small drag to exceed TopBarPressTracker threshold (4pt)
            sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: NSPoint(x: grabStart.x - 10, y: grabStart.y))

            var seamFrames: [(String, CGImage)] = []
            var originOscillations = 0
            var maxOvershoot: CGFloat = 0
            var straddleClipped = 0

            let steps = 14
            let stepDx: CGFloat = -48
            for i in 1...steps {
                let targetPointer = NSPoint(x: grabStart.x - 10 + CGFloat(i) * stepDx, y: grabStart.y)
                let expectedOriginX = targetPointer.x - grabOffsetX

                // 1) Deliver real NSEvent.leftMouseDragged through drawerPanel.sendEvent
                sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: targetPointer)
                let afterEventX = drawerPanel.frame.origin.x
                let overshoot = abs(afterEventX - expectedOriginX)
                maxOvershoot = max(maxOvershoot, overshoot)

                // Capture right after sendEvent (shows overshoot frame!)
                let straddle = drawerPanel.frame.minX < seamX && drawerPanel.frame.maxX > seamX
                let (img1, lPx1, rPx1) = await Self.captureDualDisplaySeamComposite(
                    scDisplays: scDisplays,
                    scWindows: scDrawerWins
                )
                if straddle && (lPx1 == 0 || rPx1 == 0) { straddleClipped += 1 }

                // 2) Now run mousePollingTick (simulating 60Hz timer firing right after!)
                controller.mousePollingTick(Timer())
                let afterPollX = drawerPanel.frame.origin.x
                let jumpBack = abs(afterPollX - afterEventX)
                if jumpBack > 2.0 {
                    originOscillations += 1
                }

                let label = String(format: "#%02d evX=%.0f pX=%.0f d=%.0f L=%d R=%d", i, afterEventX, afterPollX, afterEventX - afterPollX, lPx1, rPx1)
                log.append("  \(label) expectedX=\(String(format: "%.0f", expectedOriginX)) scale=\(drawerPanel.backingScaleFactor) straddle=\(straddle)")
                if let img1 {
                    seamFrames.append((label, img1))
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            simulatedLeftButtonDown = false
            let endPt = NSPoint(x: grabStart.x - 10 + CGFloat(steps) * stepDx, y: grabStart.y)
            sendDrawerMouseEvent(type: .leftMouseUp, screenPoint: endPt)
            log.append("Summary 2A: originOscillations=\(originOscillations) maxOvershoot=\(String(format: "%.1f", maxOvershoot))pt straddleClipped=\(straddleClipped)")

            if let sheet = Self.buildContactSheet(frames: seamFrames, columns: 4) {
                Self.savePNG(sheet, to: outURL.appendingPathComponent("floating-cross-display-sheet.png"))
            }
        }

        // 2B: Floating Window Right-Edge Drag via real sendEvent + mousePollingTick!
        if let scRightDisplay, !scDrawerWins.isEmpty {
            log.append("\n--- 2B: Floating Window Right-Edge Drag (real sendEvent + poll tick) ---")
            // Reset to normal floating position near right side of built-in display
            if controller.isRightEdgeDocked {
                controller.setPinned(false, animated: false)
                controller.setPinned(true, animated: false)
            }
            let startOrigin = NSPoint(
                x: rightDisplay.frame.maxX - drawerPanel.frame.width - 130,
                y: round(rightDisplay.visibleFrame.midY - drawerPanel.frame.height / 2)
            )
            drawerPanel.setFrameOrigin(startOrigin)
            drawerPanel.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(80))

            // 2B: Grab near center-right (grabOffsetX = 260) like a real user dragging toward the right edge,
            // so overhang & pointer proximity actually cross the right-edge dock threshold!
            let grabOffsetX: CGFloat = 260
            let grabOffsetY: CGFloat = drawerPanel.frame.height - 12
            let grabStart = NSPoint(x: startOrigin.x + grabOffsetX, y: startOrigin.y + grabOffsetY)

            simulatedLeftButtonDown = true
            sendDrawerMouseEvent(type: .leftMouseDown, screenPoint: grabStart)
            sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: NSPoint(x: grabStart.x + 10, y: grabStart.y))

            var rightFrames: [(String, CGImage)] = []
            var targetFlipCount = 0
            var prevTargeted = controller.drawerState.isRightEdgeDockTargeted
            var rightOscillations = 0
            var maxRightOvershoot: CGFloat = 0

            // Drag right into the right-edge dock zone and wiggle near the threshold!
            let pointerOffsets: [(CGFloat, CGFloat)] = [
                (50, 0), (100, 0), (135, 0), (150, 0), (158, 12),
                (144, 24), (162, 36), (140, 20), (165, 10), (138, -10),
                (160, -20), (120, -30)
            ]

            for (idx, (dx, dy)) in pointerOffsets.enumerated() {
                let pt = NSPoint(x: grabStart.x + dx, y: grabStart.y + dy)
                let expectedX = pt.x - grabOffsetX

                sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: pt)
                let evX = drawerPanel.frame.origin.x
                let evTargeted = controller.drawerState.isRightEdgeDockTargeted
                if evTargeted != prevTargeted {
                    targetFlipCount += 1
                    prevTargeted = evTargeted
                }
                maxRightOvershoot = max(maxRightOvershoot, abs(evX - expectedX))

                // Capture after sendEvent
                let (img1, px1) = await Self.captureRightEdgeRegion(scDisplay: scRightDisplay, scWindows: scDrawerWins)
                let label1 = String(format: "#%02da evX=%.0f tgt=%d px=%d", idx + 1, evX, evTargeted ? 1 : 0, px1)
                if let img1 { rightFrames.append((label1, img1)) }

                // Now fire 60Hz mousePollingTick
                controller.mousePollingTick(Timer())
                let pollX = drawerPanel.frame.origin.x
                let pollTargeted = controller.drawerState.isRightEdgeDockTargeted
                if pollTargeted != prevTargeted {
                    targetFlipCount += 1
                    prevTargeted = pollTargeted
                }
                if abs(pollX - evX) > 2.0 {
                    rightOscillations += 1
                }

                // Capture after poll tick if there was a jump or target flip
                if abs(pollX - evX) > 2.0 || pollTargeted != evTargeted {
                    let (img2, px2) = await Self.captureRightEdgeRegion(scDisplay: scRightDisplay, scWindows: scDrawerWins)
                    let label2 = String(format: "#%02db pX=%.0f tgt=%d px=%d", idx + 1, pollX, pollTargeted ? 1 : 0, px2)
                    if let img2 { rightFrames.append((label2, img2)) }
                }

                log.append(String(
                    format: "  step %02d expectedX=%.0f evX=%.0f(tgt=%@) pollX=%.0f(tgt=%@) jump=%.1f edgeHandleVis=%@",
                    idx + 1, expectedX, evX, "\(evTargeted)", pollX, "\(pollTargeted)", evX - pollX,
                    "\(controller.edgeHandlePanelForTesting.isVisible)"
                ))
                try await Task.sleep(for: .milliseconds(30))
            }

            simulatedLeftButtonDown = false
            sendDrawerMouseEvent(type: .leftMouseUp, screenPoint: NSPoint(x: grabStart.x + 120, y: grabStart.y - 30))
            log.append("Summary 2B: rightOscillations=\(rightOscillations) maxRightOvershoot=\(String(format: "%.1f", maxRightOvershoot))pt targetFlipCount=\(targetFlipCount)")

            if let sheet = Self.buildContactSheet(frames: rightFrames, columns: 4) {
                Self.savePNG(sheet, to: outURL.appendingPathComponent("floating-right-edge-sheet.png"))
            }

            // 2C: Right-edge docked window vertical drag + peel & undock
            log.append("\n--- 2C: Right-Edge Docked Vertical Drag + Undock ---")
            controller.dockFloatingWindowToRightEdge(displayID: rightDisplay.displayID, verticalCenterRatio: 0.5, animated: false)
            controller.revealEdgeDockedPanel(animated: false, activate: false)
            drawerPanel.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(80))

            let contentRect = controller.currentDrawerFrame
            let edgeGrab = NSPoint(x: contentRect.midX, y: contentRect.maxY - 12)
            simulatedLeftButtonDown = true
            sendDrawerMouseEvent(type: .leftMouseDown, screenPoint: edgeGrab)
            sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: NSPoint(x: edgeGrab.x, y: edgeGrab.y - 10))

            var edgeDragOscillations = 0
            let edgeSteps: [(CGFloat, CGFloat)] = [
                (0, -35), (-8, -65), (-16, -90), (-22, -100), (-30, -100), (-60, -100), (-100, -100)
            ]
            for (idx, (dx, dy)) in edgeSteps.enumerated() {
                let pt = NSPoint(x: edgeGrab.x + dx, y: edgeGrab.y + dy)
                sendDrawerMouseEvent(type: .leftMouseDragged, screenPoint: pt)
                let afterEvFrame = drawerPanel.frame
                let afterEvDocked = controller.isRightEdgeDocked
                controller.mousePollingTick(Timer())
                let afterPollFrame = drawerPanel.frame
                let jumpY = abs(afterPollFrame.origin.y - afterEvFrame.origin.y)
                let jumpX = abs(afterPollFrame.origin.x - afterEvFrame.origin.x)
                if jumpY > 2.0 || jumpX > 2.0 { edgeDragOscillations += 1 }
                log.append(String(
                    format: "  2C step %02d dx=%.0f dy=%.0f docked=%@ evOrigin=(%.0f,%.0f) pollOrigin=(%.0f,%.0f) jump=(%.1f,%.1f) tx=%.1f",
                    idx + 1, dx, dy, "\(afterEvDocked)",
                    afterEvFrame.origin.x, afterEvFrame.origin.y,
                    afterPollFrame.origin.x, afterPollFrame.origin.y,
                    afterEvFrame.origin.x - afterPollFrame.origin.x,
                    afterEvFrame.origin.y - afterPollFrame.origin.y,
                    controller.currentEdgeSlideTranslationX
                ))
            }
            simulatedLeftButtonDown = false
            sendDrawerMouseEvent(type: .leftMouseUp, screenPoint: NSPoint(x: edgeGrab.x - 100, y: edgeGrab.y - 100))
            log.append("Summary 2C: edgeDragOscillations=\(edgeDragOscillations)")
        }

        let report = log.joined(separator: "\n") + "\n"
        try report.write(to: outURL.appendingPathComponent("diag-log.txt"), atomically: true, encoding: .utf8)
        print(report)
    }
}
