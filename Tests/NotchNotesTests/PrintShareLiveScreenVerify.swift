import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import ScreenCaptureKit
import Testing
@testable import NotchNotes

private final class SingleWindowFrameCollector: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let startUptime: TimeInterval
    private var frames: [(t: TimeInterval, image: CGImage)] = []
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(startUptime: TimeInterval) {
        self.startUptime = startUptime
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime - startUptime
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }
        lock.lock()
        frames.append((t: now, image: cgImage))
        lock.unlock()
    }

    func snapshotFrames() -> [(t: TimeInterval, image: CGImage)] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

private final class LiveVerifyLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Minimal live-screen verification harness (NEVER compiled into the app binary or release bundle).
/// Only runs when NOTCH_LIVE_SCREEN_VERIFY_DIR is explicitly set.
/// Instantiates ONLY PrintPreviewController + PinnedPaperManager with an isolated temporary directory,
/// captures ONLY our own windows by CGWindowID (never captures the full screen), and closes immediately.
@Suite(.serialized)
@MainActor
struct PrintShareLiveScreenVerify {
    nonisolated private static let outputDir = ProcessInfo.processInfo.environment["NOTCH_LIVE_SCREEN_VERIFY_DIR"]
    nonisolated private static let diagDir = ProcessInfo.processInfo.environment["NOTCH_LIVE_DIAG_DIR"]
    nonisolated private static let deliveryWorkDir = ProcessInfo.processInfo.environment["NOTCH_LIVE_DELIVERY_WORK_DIR"]

    private static let sampleMarkdown = """
    # 周末露营清单
    - [x] 帐篷和地钉
    - [x] 炉头、气罐
    - [ ] 冰袋提前一晚冻上
    - [ ] 驱蚊液、头灯

    周六 9 点出发，东西先放后备箱左边，到了先搭帐篷再生火。
    """

    private nonisolated static func captureWindowAsync(windowNumber: Int, to url: URL) async -> Bool {
        guard windowNumber > 0 else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-o", "-l", "\(windowNumber)", url.path]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let ok = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
                    continuation.resume(returning: ok)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    @Test(.enabled(if: outputDir != nil))
    func runLiveScreenVerificationAndShadowHitCheck() async throws {
        guard let outputDir = Self.outputDir else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LivePrintVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveVerify.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt

        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)
        let display = try #require(NSScreen.main?.displayMetrics ?? NSScreen.screens.first?.displayMetrics)

        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            reduceMotionProvider: { false }
        )
        defer { preview.dismiss(animated: false) }

        var reportLines: [String] = []
        reportLines.append("Display: id=\(display.displayID) frame=\(display.frame) hasPhysicalNotch=\(display.measuredNotchSize.width > 0)")

        // 1. Present PrintPreviewController on real screen and capture continuous frames asynchronously
        // so DispatchQueue.main and CADisplayLink run freely without main-thread stalls.
        let startWall = ProcessInfo.processInfo.systemUptime
        preview.present(markdown: Self.sampleMarkdown, on: display, initialDelay: 0.02)

        try await Task.sleep(for: .milliseconds(60))
        let previewWinID = try #require(preview.previewWindowNumberForTesting)
        reportLines.append("Preview windowNumber=\(previewWinID)")

        var frameCount = 0
        var lastTickTime = ProcessInfo.processInfo.systemUptime
        var maxSampleInterval: TimeInterval = 0
        var feedYValues: [CGFloat] = []
        var monotonicViolations = 0
        var settledWallTime: TimeInterval?

        let deadline = startWall + 5.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = now - lastTickTime
            if frameCount > 0 {
                maxSampleInterval = max(maxSampleInterval, dt)
            }
            lastTickTime = now

            let phase = preview.motion?.phase ?? .idle
            let transY = preview.motion?.paperTranslationY ?? 0
            let slotH = preview.slotPillFrameForTesting?.height ?? 0
            if phase == .feeding || phase == .pauseBeforeTear {
                if let prev = feedYValues.last, transY < prev - 0.5 {
                    monotonicViolations += 1
                }
                feedYValues.append(transY)
            }

            if frameCount < 22 {
                let filename = String(format: "frame-%02d-%@.png", frameCount + 1, "\(phase)")
                let captured = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent(filename))
                reportLines.append(String(format: "  frame %02d t=%.3fs dt=%.3fs phase=%@ y=%.1f slotH=%.1f captured=%@",
                                          frameCount + 1, now - startWall, dt, "\(phase)", transY, slotH, "\(captured)"))
                frameCount += 1
            }

            if phase == .settled && preview.isActionBarVisibleForTesting {
                settledWallTime = now - startWall
                try await Task.sleep(for: .milliseconds(320))
                _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-01-settled-receipt.png"))
                break
            }

            try await Task.sleep(for: .milliseconds(160))
        }

        let totalElapsed = settledWallTime ?? (ProcessInfo.processInfo.systemUptime - startWall)
        reportLines.append(String(format: "Total settled duration: %.3fs, frames captured: %d, max sample interval: %.3fs, feed monotonic violations: %d",
                                  totalElapsed, frameCount, maxSampleInterval, monotonicViolations))

        // 2. Switch paper styles on live window
        preview.switchStyle(to: .warm)
        try await Task.sleep(for: .milliseconds(160))
        _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-02-switched-warm.png"))

        preview.switchStyle(to: .ink)
        try await Task.sleep(for: .milliseconds(160))
        _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-03-switched-ink.png"))

        preview.dismiss(animated: false)
        try await Task.sleep(for: .milliseconds(80))

        // 3. Pin a paper on real screen, capture normal & hover-close states, AND verify Item #11 click-through
        let pinnedStore = PinnedPaperStore(baseDirectoryURL: tempDir)
        let manager = PinnedPaperManager(
            store: pinnedStore,
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true
        )
        let pinned = manager.pin(
            snapshot: PaperSnapshot(markdown: Self.sampleMarkdown, style: .receipt),
            on: display,
            suggestedScreenOrigin: CGPoint(x: display.visibleFrame.midX - 120, y: display.visibleFrame.midY - 120),
            allDisplays: [display]
        )
        defer { manager.dismiss(id: pinned.id, animated: false) }

        try await Task.sleep(for: .milliseconds(160))
        let pinnedPanel = try #require(manager.panelForTesting(id: pinned.id))
        let pinnedWinID = pinnedPanel.windowNumber
        _ = await Self.captureWindowAsync(windowNumber: pinnedWinID, to: outURL.appendingPathComponent("live-04-pinned-normal.png"))

        manager.setHoverCloseVisibleForTesting(id: pinned.id, visible: true)
        try await Task.sleep(for: .milliseconds(220))
        _ = await Self.captureWindowAsync(windowNumber: pinnedWinID, to: outURL.appendingPathComponent("live-05-pinned-hover-close.png"))

        // Item #11 live WindowServer hit-test across multiple shadow-margin points
        let backingWindow = NSWindow(
            contentRect: pinnedPanel.frame.insetBy(dx: -40, dy: -40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backingWindow.isOpaque = true
        backingWindow.backgroundColor = NSColor(hex: 0x336699)
        backingWindow.level = .floating - 1
        backingWindow.isReleasedWhenClosed = false
        backingWindow.orderFrontRegardless()
        pinnedPanel.orderFrontRegardless()
        defer {
            backingWindow.orderOut(nil)
            backingWindow.close()
        }
        try await Task.sleep(for: .milliseconds(120))

        let pFrame = pinnedPanel.frame
        let centerPt = NSPoint(x: pFrame.midX, y: pFrame.minY + pFrame.height * 0.5)
        // Paper bottom edge is at pFrame.minY + 30 (shadowPadBottom = 30). Test 2pt, 8pt, and 20pt below paper bottom edge!
        let shadow2pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 28)
        let shadow8pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 22)
        let shadow20pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 10)
        let farCorner = NSPoint(x: pFrame.minX + 2, y: pFrame.minY + 2)

        let backingWinID = backingWindow.windowNumber
        let hits: [(String, NSPoint)] = [
            ("centerPt (inside paper)", centerPt),
            ("shadow2pt (2pt below paper bottom)", shadow2pt),
            ("shadow8pt (8pt below paper bottom)", shadow8pt),
            ("shadow20pt (20pt below paper bottom)", shadow20pt),
            ("farCorner (2pt inside window corner)", farCorner)
        ]
        reportLines.append("Item #11 WindowServer hit-test (pinnedWinID=\(pinnedWinID), backingWinID=\(backingWinID)):")
        for (label, pt) in hits {
            let hit = NSWindow.windowNumber(at: pt, belowWindowWithWindowNumber: 0)
            reportLines.append("  \(label) -> hitWindow=\(hit) (blocks=\(hit == pinnedWinID), passesToBacking=\(hit == backingWinID))")
        }

        let reportText = reportLines.joined(separator: "\n") + "\n"
        try reportText.write(to: outURL.appendingPathComponent("live-verify-report.txt"), atomically: true, encoding: .utf8)

        #expect(frameCount >= 12)
        #expect(monotonicViolations == 0)
        #expect(settledWallTime != nil)
    }

    /// Runs the full print animation WITHOUT calling screencapture so CADisplayLink runs
    /// at full native refresh rate. Measures BOTH the built-in notched display (if online)
    /// and any external display, recording exact refresh rate, frame count, max interval,
    /// and dropped frames (>1.5x frame duration).
    @Test(.enabled(if: outputDir != nil))
    func measureLiveDisplayLinkSmoothness() async throws {
        guard let outputDir = Self.outputDir else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveFPSVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveFPS.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt
        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)

        let displays = NSScreen.screens.compactMap(\.displayMetrics)
        // Test built-in notched display first (if online) and one non-notched display (if online)
        var targets: [DisplayMetrics] = []
        if let notchedBuiltIn = displays.first(where: { $0.isBuiltIn && $0.measuredNotchSize.width > 0 }) {
            targets.append(notchedBuiltIn)
        }
        if let external = displays.first(where: { !$0.isBuiltIn }) {
            targets.append(external)
        }
        if targets.isEmpty, let first = displays.first {
            targets.append(first)
        }

        var lines: [String] = []
        for display in targets {
            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }

            preview.present(markdown: Self.sampleMarkdown, on: display, initialDelay: 0.02)
            let deadline = ProcessInfo.processInfo.systemUptime + 5.0
            while ProcessInfo.processInfo.systemUptime < deadline {
                if preview.motion?.phase == .settled && preview.isActionBarVisibleForTesting {
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            let telemetry = try #require(preview.frameTelemetryForTesting())
            let label = display.isBuiltIn ? "Built-in(notched=\(telemetry.hasPhysicalNotch))" : "External(notched=\(telemetry.hasPhysicalNotch))"
            let summary = String(
                format: "[LiveFPS] %@ id=%u refresh=%.0fHz expectedDt=%.2fms frames=%d total=%.3fs maxInterval=%.2fms droppedOver1.5x=%d",
                label,
                telemetry.displayID,
                telemetry.refreshRateHz,
                telemetry.expectedFrameDuration * 1000,
                telemetry.frameCount,
                telemetry.totalDuration,
                telemetry.maxFrameInterval * 1000,
                telemetry.droppedOver1_5xCount
            )
            print(summary)
            lines.append(summary)
            preview.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(80))
        }

        try (lines.joined(separator: "\n") + "\n")
            .write(to: outURL.appendingPathComponent("live-fps-telemetry.txt"), atomically: true, encoding: .utf8)
    }

    @Test(.enabled(if: diagDir != nil))
    func diagnoseFirstHalfSecondLive() async throws {
        guard let diagDir = Self.diagDir else { return }
        let outURL = URL(fileURLWithPath: diagDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveDiag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveDiag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt

        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)
        let displays = NSScreen.screens.compactMap(\.displayMetrics)
        let display = try #require(
            displays.first(where: { $0.isBuiltIn && $0.measuredNotchSize.width > 0 })
            ?? NSScreen.main?.displayMetrics
            ?? displays.first
        )

        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            reduceMotionProvider: { false }
        )
        defer { preview.dismiss(animated: false) }

        var log: [String] = []
        log.append("Display: id=\(display.displayID) frame=\(display.frame) notch=\(display.measuredNotchSize)")

        func dumpLayerTree(_ view: NSView, indent: String = "") {
            let layerDesc: String
            if let l = view.layer {
                let pFrame = l.presentation()?.frame ?? .zero
                let t = l.transform
                let pt = l.presentation()?.transform ?? CATransform3DIdentity
                layerDesc = "layer(frame=\(l.frame), pFrame=\(pFrame), flipped=\(l.isGeometryFlipped), masks=\(l.masksToBounds), opacity=\(l.opacity), ty=\(String(format: "%.1f", t.m42)), pty=\(String(format: "%.1f", pt.m42)), shadowOp=\(l.shadowOpacity))"
            } else {
                layerDesc = "layer=nil"
            }
            log.append("\(indent)\(type(of: view)) frame=\(view.frame) flipped=\(view.isFlipped) clips=\(view.clipsToBounds) hidden=\(view.isHidden) alpha=\(view.alphaValue) \(layerDesc)")
            for sub in view.subviews {
                dumpLayerTree(sub, indent: indent + "  ")
            }
        }

        // Match real docked-at-notch initialDelay: 0.24s!
        let start = ProcessInfo.processInfo.systemUptime
        preview.present(markdown: Self.sampleMarkdown, on: display, initialDelay: 0.24)
        let panel = try #require(preview.previewPanelForTesting)
        let winID = panel.windowNumber
        log.append(String(format: "t=%.3fs after present() winID=%d panelFrame=%@ isVisible=%@",
                          ProcessInfo.processInfo.systemUptime - start, winID, "\(panel.frame)", "\(panel.isVisible)"))
        if let root = panel.contentView {
            log.append("--- Layer Tree at t=0 (right after present) ---")
            dumpLayerTree(root)
        }

        // Capture using SCScreenshotManager (fast, single-window only) with screencapture fallback
        var scFilter: SCContentFilter?
        var scConfig: SCStreamConfiguration?
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
           let scWin = content.windows.first(where: { $0.windowID == CGWindowID(winID) }) {
            scFilter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            let scale = Int(panel.backingScaleFactor)
            cfg.width = max(1, Int(panel.frame.width) * scale)
            cfg.height = max(1, Int(panel.frame.height) * scale)
            cfg.showsCursor = false
            cfg.capturesAudio = false
            scConfig = cfg
            log.append("Using ScreenCaptureKit single-window capture (\(cfg.width)x\(cfg.height))")
        } else {
            log.append("SCShareableContent unavailable; falling back to screencapture -l")
        }

        func captureOne(index: Int, t: TimeInterval) async {
            let phase = preview.motion?.phase ?? .idle
            let ty = preview.motion?.paperTranslationY ?? 0
            let filename = String(format: "pre-%02d-t%04dms-%@.png", index, Int(t * 1000), "\(phase)")
            let url = outURL.appendingPathComponent(filename)
            var ok = false
            var nonClearInLane = 0
            var laneBottomMostY = -1
            if let filter = scFilter, let cfg = scConfig,
               let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                let rep = NSBitmapImageRep(cgImage: cgImage)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: url)
                    ok = true
                }
                // Count visible non-clear pixels below the slot (y > 48pt * scale)
                let scale = max(1, Int(round(CGFloat(cgImage.width) / max(panel.frame.width, 1))))
                let laneStartPx = 48 * scale
                let w = rep.pixelsWide
                let h = rep.pixelsHigh
                if let data = rep.bitmapData {
                    let bpr = rep.bytesPerRow
                    let bpp = rep.bitsPerPixel / 8
                    for py in stride(from: laneStartPx, to: h, by: 2) {
                        for px in stride(from: 0, to: w, by: 2) {
                            let alpha = data[py * bpr + px * bpp + 3]
                            if alpha > 8 {
                                nonClearInLane += 1
                                if py > laneBottomMostY { laneBottomMostY = py }
                            }
                        }
                    }
                }
            } else {
                ok = await Self.captureWindowAsync(windowNumber: winID, to: url)
            }
            log.append(String(format: "frame %02d t=%.3fs phase=%@ modelTy=%.1f ok=%@ visiblePxBelowSlot=%d bottomMostPx=%d",
                              index, t, "\(phase)", ty, "\(ok)", nonClearInLane, laneBottomMostY))
        }

        // Sample densely over first 0.90s (~25ms apart)
        var idx = 0
        var dumpedMid = false
        while ProcessInfo.processInfo.systemUptime - start < 0.90 {
            let t = ProcessInfo.processInfo.systemUptime - start
            await captureOne(index: idx, t: t)
            idx += 1
            if !dumpedMid && t >= 0.30, let root = panel.contentView {
                dumpedMid = true
                log.append(String(format: "--- Layer Tree at t=%.3fs ---", t))
                dumpLayerTree(root)
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        if let root = panel.contentView {
            log.append("--- Layer Tree at t=0.90s ---")
            dumpLayerTree(root)
        }

        try (log.joined(separator: "\n") + "\n")
            .write(to: outURL.appendingPathComponent("diag-report.txt"), atomically: true, encoding: .utf8)
    }

    @Test(.enabled(if: deliveryWorkDir != nil))
    func verifyAllScenariosAndCaptureDeliverables() async throws {
        guard let workDir = Self.deliveryWorkDir else { return }
        let rootURL = URL(fileURLWithPath: workDir, isDirectory: true)
        let fontsURL = rootURL.appendingPathComponent("fonts", isDirectory: true)
        let scenariosURL = rootURL.appendingPathComponent("scenarios", isDirectory: true)
        let videoFramesURL = rootURL.appendingPathComponent("video-frames", isDirectory: true)
        for u in [rootURL, fontsURL, scenariosURL, videoFramesURL] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveDelivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveDelivery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)

        // 1. Export full paper sheets for font comparison (self-written everyday example)
        let fixedDate = Date(timeIntervalSince1970: 1_798_178_400) // 2026.12.25 14:00 (+08)
        let fontCompareMarkdown = """
        # 周六买菜与浇花清单
        ## 上午顺路采购
        - [x] 西红柿 4 个、土鸡蛋 1 盒
        - [x] 一把小香葱和两根黄瓜
        - [ ] **牛腩 500g**，让老板切块

        1. 回来先把绿萝、龟背竹浇透水
        2. 下午 3:30 收阳台晒好的帐篷外帐

        > 人多的时候早点出门，*菜市场 9 点后* 停车位很紧张，记得带 ***折叠布袋***。

        顺手记个小工具命令 `brew upgrade` 备忘：
        ```bash
        echo "camping ready 2026"
        ```
        """

        for (fontStyle, label) in [(EditorFontStyle.handwritten, "手札体"), (EditorFontStyle.system, "系统字体")] {
            for (paperStyle, paperLabel) in [(PaperStyle.receipt, "receipt"), (PaperStyle.warm, "warm"), (PaperStyle.ink, "ink")] {
                let snap = PaperSnapshot(markdown: fontCompareMarkdown, createdAt: fixedDate, style: paperStyle, fontStyle: fontStyle)
                let exp = try #require(PrintPaperExporter.renderExport(snapshot: snap))
                try exp.pngData.write(to: fontsURL.appendingPathComponent("\(paperLabel)-\(label).png"))
            }
        }

        // Long note (>7998px tiled) for visual seam & last-line check
        let longBody = (1...170).map { i in
            i.isMultiple(of: 12)
                ? "## 第 \(i / 12) 组阳台与露营备忘"
                : "- [\(i.isMultiple(of: 3) ? "x" : " ")] 第 \(i) 项：收好地钉、一壶温水、人手一把小铲子 (`item_\(i)`)"
        }.joined(separator: "\n")
        let longTiledMarkdown = "# 超长日常准备清单\n\(longBody)\n最后一行收尾：出门前关好阳台窗户和水龙头。"
        for (fontStyle, label) in [(EditorFontStyle.handwritten, "handwritten"), (EditorFontStyle.system, "system")] {
            let snap = PaperSnapshot(markdown: longTiledMarkdown, createdAt: fixedDate, style: .receipt, fontStyle: fontStyle)
            let exp = try #require(PrintPaperExporter.renderExport(snapshot: snap))
            try exp.pngData.write(to: fontsURL.appendingPathComponent("long-tiled-\(label).png"))
        }

        // 2. Real-screen multi-scenario first-0.5s verification (non-key, single-window SCK capture only)
        let displays = NSScreen.screens.compactMap(\.displayMetrics)
        let notchedDisplay = try #require(
            displays.first(where: { $0.isBuiltIn && $0.measuredNotchSize.width > 0 })
            ?? displays.first
        )
        let noNotchDisplay = displays.first(where: { $0.measuredNotchSize.width == 0 })

        let shortMarkdown = """
        # 周末露营清单
        - [x] 帐篷、地钉和防潮垫
        - [x] 卡式炉、气罐
        - [ ] 冰袋提前一晚冻上
        - [ ] 驱蚊液、头灯

        周六 9 点出发，东西放后备箱左边，到了先搭帐篷再生火。
        """

        let scrollableLongMarkdown = """
        # 秋季露营与买菜总清单
        > 东西分两箱装，食材放保温箱，工具放收纳箱。
        ## 食材采购
        - [x] 番茄 4 个、青椒 3 个
        - [x] 鸡翅中 1 斤提前腌好
        - [ ] 玉米 4 根、吐司 1 袋
        - [ ] 牛奶 2 盒、苹果 6 个
        ## 露营装备
        - [x] 主帐篷和天幕杆
        - [x] 折叠椅 2 把、蛋卷桌
        - [ ] 头灯充电并备 4 节电池
        - [ ] 睡袋两只、保暖毯一条
        ## 出发前检查
        1. 给阳台绿萝和多肉浇水
        2. 关燃气总阀和卧室窗户
        3. 检查车胎气压与充气泵
        4. 带上垃圾袋和湿纸巾
        5. 手机下好离线地图
        6. 保温壶灌满热水
        7. 确认营地入园预约码
        8. 晚上温差大，多带一件抓绒衣
        最后一步：确认钥匙和身份证都放进随身小包。
        """

        var summaryLines: [String] = []
        summaryLines.append("Notched display: id=\(notchedDisplay.displayID) frame=\(notchedDisplay.frame) notch=\(notchedDisplay.measuredNotchSize)")
        if let nd = noNotchDisplay {
            summaryLines.append("No-notch display: id=\(nd.displayID) frame=\(nd.frame) notch=\(nd.measuredNotchSize)")
        } else {
            summaryLines.append("No-notch display: NONE ONLINE")
        }

        func countPixelsBelowSlot(cgImage: CGImage, panelWidth: CGFloat, slotBottomPt: CGFloat) -> (count: Int, bottomMostPx: Int) {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            let scale = max(1, Int(round(CGFloat(cgImage.width) / max(panelWidth, 1))))
            // Leave 8pt below slot bottom for slot's own subtle black lip shadow when expanded
            let startY = Int((slotBottomPt + 12) * CGFloat(scale))
            let w = rep.pixelsWide
            let h = rep.pixelsHigh
            guard startY < h, let data = rep.bitmapData else { return (0, -1) }
            let bpr = rep.bytesPerRow
            let bpp = rep.bitsPerPixel / 8
            var count = 0
            var bottomMost = -1
            for py in stride(from: startY, to: h, by: 2) {
                for px in stride(from: 0, to: w, by: 2) {
                    if data[py * bpr + px * bpp + 3] > 10 {
                        count += 1
                        if py > bottomMost { bottomMost = py }
                    }
                }
            }
            return (count, bottomMost)
        }

        func captureScenario(
            name: String,
            display: DisplayMetrics,
            paperStyle: PaperStyle,
            appearance: AppearanceMode,
            markdown: String,
            doubleClick: Bool = false,
            dismissMidFeedAndReprint: Bool = false
        ) async throws {
            let dir = scenariosURL.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            settings.appearanceMode = appearance
            settings.printPaperStyle = paperStyle
            settings.editorFontStyle = .handwritten

            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                allowsKeyFocus: false,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }

            if dismissMidFeedAndReprint {
                preview.present(markdown: markdown, on: display, initialDelay: 0.05)
                try await Task.sleep(for: .milliseconds(900))
                preview.dismiss(animated: true)
                try await Task.sleep(for: .milliseconds(80))
            } else if doubleClick {
                preview.present(markdown: markdown, on: display, initialDelay: 0.24)
                try await Task.sleep(for: .milliseconds(150))
            }

            let start = ProcessInfo.processInfo.systemUptime
            preview.present(markdown: markdown, on: display, initialDelay: 0.24)
            let panel = try #require(preview.previewPanelForTesting)
            let winID = panel.windowNumber
            let slot = PrintSlotGeometry.resolve(for: display)

            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let scWin = try #require(content.windows.first(where: { $0.windowID == CGWindowID(winID) }))
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            let scale = Int(panel.backingScaleFactor)
            cfg.width = max(1, Int(panel.frame.width) * scale)
            cfg.height = max(1, Int(panel.frame.height) * scale)
            cfg.showsCursor = false
            cfg.capturesAudio = false

            var idleLeakFrames = 0
            var prevBottomMost = -1
            var monotonicViolations = 0
            var frameIdx = 0
            var scenarioLines: [String] = ["Scenario: \(name) display=\(display.displayID) notch=\(display.measuredNotchSize) style=\(paperStyle) appearance=\(appearance)"]

            while ProcessInfo.processInfo.systemUptime - start < 0.95 {
                let t = ProcessInfo.processInfo.systemUptime - start
                let phase = preview.motion?.phase ?? .idle
                let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let (pxCount, bottomMost) = countPixelsBelowSlot(cgImage: cg, panelWidth: panel.frame.width, slotBottomPt: slot.expandedHeight)
                if phase == .idle && pxCount > 0 {
                    idleLeakFrames += 1
                }
                if phase == .feeding && bottomMost >= 0 {
                    if prevBottomMost >= 0 && bottomMost < prevBottomMost - 2 {
                        monotonicViolations += 1
                    }
                    prevBottomMost = max(prevBottomMost, bottomMost)
                }
                let rep = NSBitmapImageRep(cgImage: cg)
                if let png = rep.representation(using: .png, properties: [:]) {
                    let fname = String(format: "f%02d-t%04dms-%@.png", frameIdx, Int(t * 1000), "\(phase)")
                    try png.write(to: dir.appendingPathComponent(fname))
                }
                scenarioLines.append(String(format: "  f%02d t=%.3fs phase=%@ pxBelowSlot=%d bottomMostPx=%d hidden=%@",
                                            frameIdx, t, "\(phase)", pxCount, bottomMost, "\(preview.isSheetHiddenForTesting)"))
                frameIdx += 1
                try await Task.sleep(for: .milliseconds(35))
            }

            let summary = "\(name): frames=\(frameIdx) idleLeakFrames=\(idleLeakFrames) monotonicViolations=\(monotonicViolations) maxBottomPx=\(prevBottomMost)"
            summaryLines.append(summary)
            try (scenarioLines.joined(separator: "\n") + "\n")
                .write(to: dir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)

            #expect(idleLeakFrames == 0, "Scenario \(name) leaked paper/shadow pixels during idle!")
            #expect(monotonicViolations == 0, "Scenario \(name) had non-monotonic growth!")
            preview.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(80))
        }

        try await captureScenario(name: "01-notched-light-short", display: notchedDisplay, paperStyle: .receipt, appearance: .light, markdown: shortMarkdown)
        if let nd = noNotchDisplay {
            try await captureScenario(name: "02-nonotch-light-short", display: nd, paperStyle: .receipt, appearance: .light, markdown: shortMarkdown)
        }
        try await captureScenario(name: "03-notched-dark-ink", display: notchedDisplay, paperStyle: .ink, appearance: .dark, markdown: shortMarkdown)
        try await captureScenario(name: "04-notched-long-scrollable", display: notchedDisplay, paperStyle: .warm, appearance: .light, markdown: scrollableLongMarkdown)
        try await captureScenario(name: "05-double-click", display: notchedDisplay, paperStyle: .receipt, appearance: .light, markdown: shortMarkdown, doubleClick: true)
        try await captureScenario(name: "06-dismiss-midfeed-reprint", display: notchedDisplay, paperStyle: .receipt, appearance: .light, markdown: shortMarkdown, dismissMidFeedAndReprint: true)

        // 3. Full 1x real-time SCStream video recording (click -> feed -> tear -> settle) on notched display
        settings.appearanceMode = .light
        settings.printPaperStyle = .receipt
        settings.editorFontStyle = .handwritten

        let videoPreview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            allowsKeyFocus: false,
            reduceMotionProvider: { false }
        )
        defer { videoPreview.dismiss(animated: false) }

        let videoStart = ProcessInfo.processInfo.systemUptime
        videoPreview.present(markdown: shortMarkdown, createdAt: fixedDate, on: notchedDisplay, initialDelay: 0.24)
        let videoPanel = try #require(videoPreview.previewPanelForTesting)
        let videoWinID = videoPanel.windowNumber

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let scWin = try #require(content.windows.first(where: { $0.windowID == CGWindowID(videoWinID) }))
        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let streamCfg = SCStreamConfiguration()
        let scale = Int(videoPanel.backingScaleFactor)
        streamCfg.width = max(1, Int(videoPanel.frame.width) * scale)
        streamCfg.height = max(1, Int(videoPanel.frame.height) * scale)
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        streamCfg.queueDepth = 4
        streamCfg.showsCursor = false
        streamCfg.capturesAudio = false

        // Grab an immediate t≈0 frame first so the very first millisecond after click is included
        var capturedFrames: [(t: TimeInterval, image: CGImage)] = []
        if let t0Img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg) {
            capturedFrames.append((t: ProcessInfo.processInfo.systemUptime - videoStart, image: t0Img))
        }

        let collector = SingleWindowFrameCollector(startUptime: videoStart)
        let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
        let queue = DispatchQueue(label: "NotchNotesTests.VideoCapture", qos: .userInitiated)
        try stream.addStreamOutput(collector, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()

        let videoDeadline = videoStart + 5.2
        var settledAt: TimeInterval?
        while ProcessInfo.processInfo.systemUptime < videoDeadline {
            if videoPreview.motion?.phase == .settled && videoPreview.isActionBarVisibleForTesting {
                if settledAt == nil {
                    settledAt = ProcessInfo.processInfo.systemUptime
                } else if ProcessInfo.processInfo.systemUptime - settledAt! >= 0.75 {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(30))
        }

        try? await stream.stopCapture()
        videoPreview.dismiss(animated: false)

        capturedFrames.append(contentsOf: collector.snapshotFrames())
        var manifest: [[String: Any]] = []
        for (i, item) in capturedFrames.enumerated() {
            let fname = String(format: "vframe-%04d.png", i)
            let rep = NSBitmapImageRep(cgImage: item.image)
            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: videoFramesURL.appendingPathComponent(fname))
                manifest.append(["file": fname, "t": item.t])
            }
        }
        let manifestData = try JSONSerialization.data(withJSONObject: [
            "panelWidth": Double(videoPanel.frame.width),
            "panelHeight": Double(videoPanel.frame.height),
            "scale": scale,
            "frames": manifest
        ], options: [.prettyPrinted])
        try manifestData.write(to: rootURL.appendingPathComponent("video-manifest.json"))
        summaryLines.append("Full video captured frames=\(manifest.count) duration=\(String(format: "%.3fs", capturedFrames.last?.t ?? 0))")

        try (summaryLines.joined(separator: "\n") + "\n")
            .write(to: rootURL.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        #expect(manifest.count >= 40)
    }
}
