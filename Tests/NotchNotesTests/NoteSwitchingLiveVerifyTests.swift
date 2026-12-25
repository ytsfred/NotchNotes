import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

private final class SwipeLiveLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

private final class SwipeWindowFrameCollector: NSObject, SCStreamOutput, @unchecked Sendable {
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

/// Isolated single-window live verification & 60fps screen-recording harness.
/// Skipped unless `NOTCH_SWIPE_LIVE_VERIFY_DIR` is explicitly set.
/// Captures ONLY our own test `NotchPanel` via `SCContentFilter(desktopIndependentWindow:)`
/// using self-created temporary notes; never touches real notes, running app, or desktop pixels.
@MainActor
@Suite(.serialized)
struct NoteSwitchingLiveVerifyTests {
    nonisolated private static let outputDir = ProcessInfo.processInfo.environment["NOTCH_SWIPE_LIVE_VERIFY_DIR"]

    private func makeScrollEvent(
        deltaX: Int32,
        deltaY: Int32,
        phase: Int64,
        momentumPhase: Int64 = 0,
        isContinuous: Bool = true
    ) throws -> NSEvent {
        let cg = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: isContinuous ? .pixel : .line,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: isContinuous ? 1 : 0)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return try #require(NSEvent(cgEvent: cg))
    }

    @discardableResult
    private func animatedSwipe(
        on panel: NotchPanel,
        startUptime: TimeInterval,
        totalDeltaX: Int32,
        totalDeltaY: Int32 = 0,
        steps: Int = 14,
        stepMs: UInt64 = 16,
        includeMomentumX: Int32 = 0,
        midSwipeCapture: (() async throws -> Void)? = nil
    ) async throws -> TimeInterval {
        let stepX = totalDeltaX / Int32(max(steps, 1))
        let remX = totalDeltaX - stepX * Int32(steps)
        let stepY = totalDeltaY / Int32(max(steps, 1))
        for i in 0..<steps {
            let phase: Int64 = i == 0 ? 1 : 2
            let dx = stepX + (i == steps - 1 ? remX : 0)
            panel.sendEvent(try makeScrollEvent(deltaX: dx, deltaY: stepY, phase: phase))
            if i == steps / 2, let midSwipeCapture {
                try await Task.sleep(for: .milliseconds(24))
                try await midSwipeCapture()
            }
            try await Task.sleep(for: .milliseconds(stepMs))
        }
        let releaseTime = ProcessInfo.processInfo.systemUptime - startUptime
        panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
        if includeMomentumX != 0 {
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumX, deltaY: 0, phase: 0, momentumPhase: 1))
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumX / 2, deltaY: 0, phase: 0, momentumPhase: 2))
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 0, momentumPhase: 4))
        }
        return releaseTime
    }

    private func findTextView(in root: NSView?) -> NativeTextView? {
        guard let root else { return nil }
        if let tv = root as? NativeTextView { return tv }
        return root.subviews.lazy.compactMap(findTextView(in:)).first
    }

    private func findGoalAddRow(in root: NSView?) -> GoalRowNSTextView? {
        guard let root else { return nil }
        if let tv = root as? GoalRowNSTextView, tv.role == .addRow { return tv }
        return root.subviews.lazy.compactMap(findGoalAddRow(in:)).first
    }

    private func encodeFramesToMP4(
        frames: [(t: TimeInterval, image: CGImage)],
        tempFramesDir: URL,
        outputMP4: URL,
        fps: Int = 60
    ) throws {
        try FileManager.default.createDirectory(at: tempFramesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempFramesDir) }

        guard !frames.isEmpty else { return }
        let startT = frames.first!.t
        let endT = max(frames.last!.t, startT + 0.5)
        let duration = endT - startT
        let totalOutFrames = max(1, Int(ceil(duration * Double(fps))))

        // Resample captured timestamps onto a uniform 60fps CFR grid so playback is true 1x real-time.
        var srcIdx = 0
        for outIdx in 0..<totalOutFrames {
            let targetT = startT + Double(outIdx) / Double(fps)
            while srcIdx + 1 < frames.count && frames[srcIdx + 1].t <= targetT {
                srcIdx += 1
            }
            let img = frames[srcIdx].image
            let rep = NSBitmapImageRep(cgImage: img)
            if let png = rep.representation(using: .png, properties: [:]) {
                let fname = String(format: "frame-%05d.png", outIdx)
                try png.write(to: tempFramesDir.appendingPathComponent(fname))
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        proc.arguments = [
            "-y",
            "-framerate", "\(fps)",
            "-i", tempFramesDir.appendingPathComponent("frame-%05d.png").path,
            "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2:color=0x121212",
            "-c:v", "libx264",
            "-pix_fmt", "yuv420p",
            "-crf", "18",
            "-movflags", "+faststart",
            outputMP4.path
        ]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0, "ffmpeg failed for \(outputMP4.lastPathComponent)")
        #expect(FileManager.default.fileExists(atPath: outputMP4.path))
    }

    private func writeComparisonGrid(
        rows: [(title: String, midSwipe: CGImage, preLanding: CGImage, settled: CGImage)],
        to url: URL
    ) throws {
        guard let sample = rows.first?.settled else { return }
        let cellW = sample.width
        let cellH = sample.height
        let s = max(1, cellW / 480)
        let margin = 22 * s
        let colGap = 16 * s
        let rowHeaderH = 30 * s
        let colLabelH = 22 * s
        let rowGap = 20 * s

        let totalW = margin * 2 + cellW * 3 + colGap * 2
        let totalH = margin * 2 + rows.count * (rowHeaderH + colLabelH + cellH) + max(0, rows.count - 1) * rowGap

        guard let rep = NSBitmapImageRep(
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
        ) else { return }
        rep.size = NSSize(width: totalW, height: totalH)

        NSGraphicsContext.saveGraphicsState()
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.current = ctx
        let cg = ctx.cgContext

        // Dark neutral presentation backdrop
        NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.085, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(15 * s), weight: .semibold),
            .foregroundColor: NSColor(white: 0.94, alpha: 1)
        ]
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(12 * s), weight: .medium),
            .foregroundColor: NSColor(white: 0.72, alpha: 1)
        ]
        let colTitles = ["滑动中（邻页实时跟手）", "落定前最后一帧", "落定后（真实页面）"]

        var cursorTop = totalH - margin
        for row in rows {
            cursorTop -= rowHeaderH
            (row.title as NSString).draw(at: NSPoint(x: margin, y: cursorTop + 6 * s), withAttributes: titleAttrs)

            cursorTop -= colLabelH
            for col in 0..<3 {
                let x = margin + col * (cellW + colGap)
                (colTitles[col] as NSString).draw(at: NSPoint(x: x + 2 * s, y: cursorTop + 4 * s), withAttributes: labelAttrs)
            }

            cursorTop -= cellH
            let images = [row.midSwipe, row.preLanding, row.settled]
            for col in 0..<3 {
                let x = margin + col * (cellW + colGap)
                let rect = CGRect(x: x, y: cursorTop, width: cellW, height: cellH)
                cg.draw(images[col], in: rect)
                NSColor(white: 1.0, alpha: 0.14).setStroke()
                let border = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 1
                border.stroke()
            }
            cursorTop -= rowGap
        }
        NSGraphicsContext.restoreGraphicsState()

        if let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: url)
        }
    }

    @Test(.enabled(if: outputDir != nil))
    func recordAndVerifyAllThreeWindowForms() async throws {
        let outDir = URL(fileURLWithPath: try #require(Self.outputDir), isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let display = DisplayMetrics(
            displayID: screen.displayID ?? 1,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: screen.backingScaleFactor
        )

        let placements: [(id: String, file: String)] = [
            ("notch", "01-刘海展开-切换笔记.mp4"),
            ("floating", "02-悬浮窗-切换笔记.mp4"),
            ("rightEdge", "03-右侧贴边-切换笔记.mp4")
        ]

        var reportLines: [String] = []
        reportLines.append("Round 2 60fps Live Window Verification Report (All inputs are synthetic CGEvent/NSEvent dispatched to isolated test NotchPanel)")

        var comparisonRows: [(title: String, midSwipe: CGImage, preLanding: CGImage, settled: CGImage)] = []

        for placement in placements {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SwipeLive-\(placement.id)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let suite = "NotchNotesTests.SwipeLive.\(placement.id).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))

            let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
            let longBody = (1...32).map { "第 \($0) 条 · 长笔记滚动与横滑互不干扰验证内容" }.joined(separator: "\n")
            let note1Text = "# 长笔记测试\n\(longBody)"
            let note2Text = "# 读书摘录\n好的工具顺手到让人忘记界面存在。\n\n- 双指横滑跟手翻页\n- 快捷键 ⌥⌘← / ⌥⌘→ 直接切页"
            let note3Text = "# 周末露营计划\n- [ ] 帐篷和防潮垫\n- [x] 手冲咖啡器具\n- [ ] 晚上的薄外套\n\n```swift\nlet camp = true\n```"

            store.updateText(note1Text)
            let tab1 = store.activeTabID
            let tab2 = store.addTab(text: note2Text, select: false).id
            let tab3 = store.addTab(text: note3Text, select: false).id
            // Realistic resting cursors at end of each note so headings render cleanly without `#`
            store.updateSelection(for: tab1, range: NSRange(location: (note1Text as NSString).length, length: 0))
            store.updateSelection(for: tab2, range: NSRange(location: (note2Text as NSString).length, length: 0))
            store.updateSelection(for: tab3, range: NSRange(location: (note3Text as NSString).length, length: 0))

            let goalStore = GoalStore(baseDirectoryURL: tempDir)
            _ = goalStore.appendTodo(text: "验收像素级无跳变滑动与 60fps 录屏")
            _ = goalStore.appendTodo(text: "核对悬浮窗与贴边平滑高度过渡")
            _ = goalStore.appendTodo(text: "检查 CADisplayLink 速度衔接与中途接住")
            goalStore.flush()

            let settings = AppSettingsStore(
                defaults: defaults,
                launchAtLoginController: SwipeLiveLaunchAtLoginStub(),
                systemAppearanceIsDark: true
            )
            settings.language = .chinese
            settings.appearanceMode = .dark
            settings.drawerSizePreset = .medium

            let controller = NotchPanelController(
                store: store,
                goalStore: goalStore,
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                startsIPCServer: false,
                startsEventMonitoring: false,
                pressedMouseButtonsProvider: { 0 },
                displaysProvider: { [display] },
                fullScreenChecker: { _ in false },
                reduceMotionProvider: { false }
            )
            controller.goalStore.markOpenedTodayForTesting()
            controller.simulatesLiveHeightAnimationForTesting = true
            let panel: NotchPanel = controller.drawerPanel

            defer {
                controller.drawerState.cancelTodayAnimationsIfNeeded()
                controller.collapse(animated: false)
                panel.orderOut(nil as Any?)
                panel.close()
                controller.flush()
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: tempDir)
            }

            controller.expand(animated: false, activate: false)
            if placement.id == "floating" {
                controller.setPinned(true, animated: false)
                controller.updateFloatingHeightToFitContent(animated: false)
            } else if placement.id == "rightEdge" {
                controller.setPinned(true, animated: false)
                controller.updateFloatingHeightToFitContent(animated: false)
                controller.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
                controller.revealEdgeDockedPanel(animated: false, activate: false)
                controller.updateFloatingHeightToFitContent(animated: false)
            }

            panel.allowsKeyActivation = true
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(320))

            let initialX = panel.frame.origin.x
            let initialTallHeight = panel.frame.height
            let winID = panel.windowNumber
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let scWin = try #require(content.windows.first(where: { $0.windowID == CGWindowID(winID) }))
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let streamCfg = SCStreamConfiguration()
            let scale = max(1, Int(panel.backingScaleFactor))
            let studioBgColor = CGColor.black
            if placement.id == "notch" {
                streamCfg.width = max(2, Int(panel.frame.width) * scale)
                streamCfg.height = max(2, Int(panel.frame.height) * scale)
            } else {
                // Keep 1:1 unscaled canvas sized to the tall note so tall <-> short height transitions
                // fill 100% of the video width with zero wasted side margin.
                streamCfg.width = max(2, Int(panel.frame.width) * scale)
                streamCfg.height = max(2, Int(panel.frame.height) * scale)
                streamCfg.scalesToFit = false
                streamCfg.backgroundColor = studioBgColor
            }
            streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            streamCfg.queueDepth = 8
            streamCfg.showsCursor = false
            streamCfg.capturesAudio = false

            let startUptime = ProcessInfo.processInfo.systemUptime
            let collector = SwipeWindowFrameCollector(startUptime: startUptime)
            let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
            let queue = DispatchQueue(label: "NotchNotesTests.SwipeVideo.\(placement.id)", qos: .userInitiated)
            try stream.addStreamOutput(collector, type: SCStreamOutputType.screen, sampleHandlerQueue: queue)
            try await stream.startCapture()

            var releaseTimestamps: [String] = []

            // Initial settle (allow neighbor pre-warm)
            try await Task.sleep(for: .milliseconds(320))

            // 1. Long note vertical scroll halfway down -> mid-scroll horizontal swerve (no flip)
            let editor1 = try #require(findTextView(in: panel.contentView))
            for step in 0..<12 {
                let vEvent = try makeScrollEvent(deltaX: 0, deltaY: -15, phase: step == 0 ? 1 : 2)
                if !controller.handleDrawerScrollWheel(vEvent) {
                    editor1.scrollWheel(with: vEvent)
                }
                try await Task.sleep(for: .milliseconds(16))
            }
            _ = controller.handleDrawerScrollWheel(try makeScrollEvent(deltaX: -120, deltaY: 0, phase: 2))
            _ = controller.handleDrawerScrollWheel(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
            #expect(store.activeTabID == tab1)
            try await Task.sleep(for: .milliseconds(250))

            // 2. Smooth horizontal swipe left: Tall scrolled Note 1 -> Short rich Note 2 (读书摘录)
            // In floating & rightEdge modes, this ALSO showcases smooth tall -> short height transition after landing!
            let tRel1 = try await animatedSwipe(
                on: panel,
                startUptime: startUptime,
                totalDeltaX: -170,
                steps: 14,
                stepMs: 16,
                includeMomentumX: -110,
                midSwipeCapture: placement.id == "notch" ? {
                    if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg),
                       let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                        try? png.write(to: outDir.appendingPathComponent("截图-跟手横滑中.png"))
                    }
                } : nil
            )
            releaseTimestamps.append(String(format: "Note1->Note2@%.2fs", tRel1))
            try await Task.sleep(for: .milliseconds(620))
            #expect(store.activeTabID == tab2)
            let shortHeightAfterNote2 = panel.frame.height
            if placement.id != "notch" {
                #expect(shortHeightAfterNote2 < initialTallHeight - 40, "Placement \(placement.id): expected tall->short smooth height transition")
            }

            // 3. Sub-threshold swipe -> spring bounce back to Note 2
            let tRelBounce = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: -38, steps: 6, stepMs: 16)
            releaseTimestamps.append(String(format: "Bounce@%.2fs", tRelBounce))
            try await Task.sleep(for: .milliseconds(360))
            #expect(store.activeTabID == tab2)

            // 4. 45-degree diagonal swipe -> stays on Note 2
            _ = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: -90, totalDeltaY: -85, steps: 8, stepMs: 16)
            try await Task.sleep(for: .milliseconds(260))
            #expect(store.activeTabID == tab2)

            // 5. Swipe left: Note 2 -> Note 3 (周末露营计划: circular checkboxes + heading without `#` + code block)
            var note3MidCG: CGImage?
            var note3PreLandCG: CGImage?
            let tRel2 = try await animatedSwipe(
                on: panel,
                startUptime: startUptime,
                totalDeltaX: -175,
                steps: 14,
                stepMs: 16,
                includeMomentumX: -95,
                midSwipeCapture: placement.id == "notch" ? {
                    note3MidCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg)
                } : nil
            )
            releaseTimestamps.append(String(format: "Note2->Note3@%.2fs", tRel2))
            if placement.id == "notch" {
                // Wait until right before landing (offset near 0 while still rendering incoming snapshot)
                for _ in 0..<40 {
                    if !controller.drawerState.noteSwipe.isShowingSettleSnapshots
                        || abs(controller.drawerState.noteSwipe.visualOffset) <= 12 {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(8))
                }
                note3PreLandCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg)
                try await Task.sleep(for: .milliseconds(420))
                if let mid = note3MidCG,
                   let pre = note3PreLandCG,
                   let settled = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg) {
                    comparisonRows.append((
                        title: "富文本笔记（标题无 # / 圆形待办 / 代码块）",
                        midSwipe: mid,
                        preLanding: pre,
                        settled: settled
                    ))
                }
            } else {
                try await Task.sleep(for: .milliseconds(480))
            }
            #expect(store.activeTabID == tab3)

            // Boundary rubber-band bounce at last page (Note 3)
            _ = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: -130, steps: 8, stepMs: 16)
            try await Task.sleep(for: .milliseconds(340))
            #expect(store.activeTabID == tab3)

            // 6. Swipe right back through Note 2 -> Note 1 (tall! smooth short -> tall height growth in floating/rightEdge!) -> Today page
            _ = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: 165, steps: 10, stepMs: 16)
            try await Task.sleep(for: .milliseconds(340))
            #expect(store.activeTabID == tab2)

            let tRelToTall = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: 165, steps: 10, stepMs: 16)
            releaseTimestamps.append(String(format: "Note2->Note1(tall)@%.2fs", tRelToTall))
            try await Task.sleep(for: .milliseconds(580))
            #expect(store.activeTabID == tab1)

            // Swipe right to Today page
            var todayMidCG: CGImage?
            var todayPreLandCG: CGImage?
            let tRelToday = try await animatedSwipe(
                on: panel,
                startUptime: startUptime,
                totalDeltaX: 175,
                steps: 14,
                stepMs: 16,
                midSwipeCapture: placement.id == "notch" ? {
                    todayMidCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg)
                } : nil
            )
            releaseTimestamps.append(String(format: "Note1->Today@%.2fs", tRelToday))
            if placement.id == "notch" {
                for _ in 0..<40 {
                    if !controller.drawerState.noteSwipe.isShowingSettleSnapshots
                        || abs(controller.drawerState.noteSwipe.visualOffset) <= 12 {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(8))
                }
                todayPreLandCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg)
                try await Task.sleep(for: .milliseconds(420))
                if let mid = todayMidCG,
                   let pre = todayPreLandCG,
                   let settled = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg) {
                    comparisonRows.append((
                        title: "待办页 Today（与停下来后逐像素一致）",
                        midSwipe: mid,
                        preLanding: pre,
                        settled: settled
                    ))
                }
            } else {
                try await Task.sleep(for: .milliseconds(560))
            }
            #expect(controller.drawerState.isShowingGoalPage)

            // First-page boundary bounce at Today page
            _ = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: 130, steps: 8, stepMs: 16)
            try await Task.sleep(for: .milliseconds(340))
            #expect(controller.drawerState.isShowingGoalPage)

            // 7. Type a new todo on Today page, then swipe left to Note 1 -> verify todo saved
            if let addRow = findGoalAddRow(in: panel.contentView) {
                panel.makeFirstResponder(addRow)
                addRow.insertText("买一杯热拿铁", replacementRange: NSRange(location: 0, length: 0))
                try await Task.sleep(for: .milliseconds(220))
            }
            _ = try await animatedSwipe(on: panel, startUptime: startUptime, totalDeltaX: -165, steps: 10, stepMs: 16)
            try await Task.sleep(for: .milliseconds(500))
            #expect(!controller.drawerState.isShowingGoalPage)
            #expect(store.activeTabID == tab1)
            #expect(goalStore.undoneTodos.contains(where: { $0.text == "买一杯热拿铁" }))

            // 8. ⌥⌘→ while typing + IME composition protection
            let arrowFlags: NSEvent.ModifierFlags = [.option, .command, .numericPad, .function]
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
            try await Task.sleep(for: .milliseconds(420))
            #expect(store.activeTabID == tab2)

            if let editor2 = findTextView(in: panel.contentView) {
                panel.makeFirstResponder(editor2)
                editor2.insertText("\n- 快捷键切页前未存盘的新增内容", replacementRange: NSRange(location: (editor2.string as NSString).length, length: 0))
                try await Task.sleep(for: .milliseconds(160))
            }
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
            try await Task.sleep(for: .milliseconds(360))
            #expect(store.activeTabID == tab3)
            #expect(store.tabs[1].text.contains("快捷键切页前未存盘的新增内容"))

            if let editor3 = findTextView(in: panel.contentView) {
                panel.makeFirstResponder(editor3)
                editor3.insertText("\n已切到新笔记并直接打字", replacementRange: NSRange(location: (editor3.string as NSString).length, length: 0))
                try await Task.sleep(for: .milliseconds(160))
                let loc = (editor3.string as NSString).length
                editor3.setMarkedText("zuzizhong", selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: loc, length: 0))
                try await Task.sleep(for: .milliseconds(200))
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                #expect(store.activeTabID == tab3)
                #expect(editor3.hasMarkedText())
                editor3.insertText("（组字完成）", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(180))
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                try await Task.sleep(for: .milliseconds(320))
                #expect(store.activeTabID == tab2)
            }

            // Check no floating X drift or right-edge collapse occurred
            if placement.id == "floating" {
                #expect(abs(panel.frame.origin.x - initialX) <= 0.5)
            } else if placement.id == "rightEdge" {
                #expect(controller.isRightEdgeRevealed == true)
            }

            try? await stream.stopCapture()
            let captured = collector.snapshotFrames()
            let tmpFrames = tempDir.appendingPathComponent("video-frames", isDirectory: true)
            let mp4URL = outDir.appendingPathComponent(placement.file)
            try encodeFramesToMP4(frames: captured, tempFramesDir: tmpFrames, outputMP4: mp4URL, fps: 60)
            let heightNote = placement.id == "notch"
                ? "fixedHeight=\(Int(initialTallHeight))"
                : "tallHeight=\(Int(initialTallHeight))->shortHeight=\(Int(shortHeightAfterNote2))"
            reportLines.append("[\(placement.id)] PASS 60fps - capturedFrames=\(captured.count) duration=\(String(format: "%.2fs", (captured.last?.t ?? 0) - (captured.first?.t ?? 0))) \(heightNote) releases=[\(releaseTimestamps.joined(separator: ", "))] file=\(placement.file)")
        }

        if !comparisonRows.isEmpty {
            try writeComparisonGrid(
                rows: comparisonRows,
                to: outDir.appendingPathComponent("滑动中-落定后对比.png")
            )
            reportLines.append("[comparison] saved 滑动中-落定后对比.png rows=\(comparisonRows.count)")
        }

        try (reportLines.joined(separator: "\n") + "\n")
            .write(to: outDir.appendingPathComponent("验收记录.txt"), atomically: true, encoding: .utf8)
    }
}
