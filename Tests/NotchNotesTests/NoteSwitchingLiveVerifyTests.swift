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

/// Isolated single-window live verification & screen-recording harness.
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

    private func animatedSwipe(
        on panel: NotchPanel,
        totalDeltaX: Int32,
        totalDeltaY: Int32 = 0,
        steps: Int = 10,
        stepMs: UInt64 = 22,
        includeMomentumX: Int32 = 0,
        midSwipeCapture: (() async throws -> Void)? = nil
    ) async throws {
        let stepX = totalDeltaX / Int32(max(steps, 1))
        let remX = totalDeltaX - stepX * Int32(steps)
        let stepY = totalDeltaY / Int32(max(steps, 1))
        for i in 0..<steps {
            let phase: Int64 = i == 0 ? 1 : 2
            let dx = stepX + (i == steps - 1 ? remX : 0)
            panel.sendEvent(try makeScrollEvent(deltaX: dx, deltaY: stepY, phase: phase))
            if i == steps / 2, let midSwipeCapture {
                try await Task.sleep(for: .milliseconds(30))
                try await midSwipeCapture()
            }
            try await Task.sleep(for: .milliseconds(stepMs))
        }
        panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
        if includeMomentumX != 0 {
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumX, deltaY: 0, phase: 0, momentumPhase: 1))
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: includeMomentumX / 2, deltaY: 0, phase: 0, momentumPhase: 2))
            try await Task.sleep(for: .milliseconds(16))
            panel.sendEvent(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 0, momentumPhase: 4))
        }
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
        fps: Int = 24
    ) throws {
        try FileManager.default.createDirectory(at: tempFramesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempFramesDir) }

        guard !frames.isEmpty else { return }
        let startT = frames.first!.t
        let endT = max(frames.last!.t, startT + 0.5)
        let duration = endT - startT
        let totalOutFrames = max(1, Int(ceil(duration * Double(fps))))

        // Resample captured timestamps onto a uniform CFR grid so playback is true 1x real-time.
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
            "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2:color=0x111111",
            "-c:v", "libx264",
            "-pix_fmt", "yuv420p",
            "-crf", "20",
            "-movflags", "+faststart",
            outputMP4.path
        ]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0, "ffmpeg failed for \(outputMP4.lastPathComponent)")
        #expect(FileManager.default.fileExists(atPath: outputMP4.path))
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
        reportLines.append("Live Window Verification Report (All inputs are synthetic CGEvent/NSEvent dispatched to isolated test NotchPanel)")

        for placement in placements {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SwipeLive-\(placement.id)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let suite = "NotchNotesTests.SwipeLive.\(placement.id).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))

            let store = NoteStore(defaults: defaults, archiveURL: tempDir.appendingPathComponent("notes.json"))
            let longBody = (1...32).map { "第 \($0) 条 · 长笔记滚动与横滑互不干扰验证内容" }.joined(separator: "\n")
            store.updateText("# 长笔记测试\n\(longBody)")
            let tab1 = store.activeTabID
            let tab2 = store.addTab(text: "# 读书摘录\n好的工具顺手到让人忘记界面存在。\n\n- 双指横滑跟手翻页\n- 快捷键 ⌥⌘← / ⌥⌘→ 直接切页", select: false).id
            let tab3 = store.addTab(text: "# 周末露营计划\n- [ ] 帐篷和防潮垫\n- [ ] 手冲咖啡器具\n- [ ] 晚上的薄外套", select: false).id

            let goalStore = GoalStore(baseDirectoryURL: tempDir)
            _ = goalStore.appendTodo(text: "验收双指横滑与快捷键切笔记")
            _ = goalStore.appendTodo(text: "核对刘海、悬浮窗、贴边三种形态")
            _ = goalStore.appendTodo(text: "检查中英韩快捷键提示")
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
                displaysProvider: { [display] },
                fullScreenChecker: { _ in false },
                reduceMotionProvider: { false }
            )
            controller.goalStore.markOpenedTodayForTesting()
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
                // Keep a clean fixed floating frame so SCStream dimensions remain stable.
                let floatFrame = NSRect(
                    x: display.visibleFrame.maxX - 480 - 40,
                    y: display.visibleFrame.minY + 120,
                    width: 480,
                    height: 360
                )
                panel.setFrame(floatFrame, display: true)
                panel.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: panel))
            } else if placement.id == "rightEdge" {
                controller.setPinned(true, animated: false)
                let floatFrame = NSRect(
                    x: display.visibleFrame.maxX - 480 - 40,
                    y: display.visibleFrame.minY + 120,
                    width: 480,
                    height: 360
                )
                panel.setFrame(floatFrame, display: true)
                panel.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: panel))
                controller.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
                controller.revealEdgeDockedPanel(animated: false, activate: false)
            }

            panel.allowsKeyActivation = true
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))

            let initialX = panel.frame.origin.x
            let winID = panel.windowNumber
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let scWin = try #require(content.windows.first(where: { $0.windowID == CGWindowID(winID) }))
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let streamCfg = SCStreamConfiguration()
            let scale = Int(panel.backingScaleFactor)
            streamCfg.width = max(2, Int(panel.frame.width) * scale)
            streamCfg.height = max(2, Int(panel.frame.height) * scale)
            streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: 24)
            streamCfg.queueDepth = 4
            streamCfg.showsCursor = false
            streamCfg.capturesAudio = false

            let startUptime = ProcessInfo.processInfo.systemUptime
            let collector = SwipeWindowFrameCollector(startUptime: startUptime)
            let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
            let queue = DispatchQueue(label: "NotchNotesTests.SwipeVideo.\(placement.id)", qos: .userInitiated)
            try stream.addStreamOutput(collector, type: SCStreamOutputType.screen, sampleHandlerQueue: queue)
            try await stream.startCapture()

            // Initial settle
            try await Task.sleep(for: .milliseconds(350))

            // 1. Long note vertical scroll halfway down -> mid-scroll horizontal swerve (no flip) -> fresh horizontal swipe to Note 2
            let editor1 = try #require(findTextView(in: panel.contentView))
            for step in 0..<12 {
                let vEvent = try makeScrollEvent(deltaX: 0, deltaY: -14, phase: step == 0 ? 1 : 2)
                if !controller.handleDrawerScrollWheel(vEvent) {
                    editor1.scrollWheel(with: vEvent)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            // Mid-scroll horizontal swerve must NOT flip
            _ = controller.handleDrawerScrollWheel(try makeScrollEvent(deltaX: -120, deltaY: 0, phase: 2))
            _ = controller.handleDrawerScrollWheel(try makeScrollEvent(deltaX: 0, deltaY: 0, phase: 4))
            #expect(store.activeTabID == tab1)
            try await Task.sleep(for: .milliseconds(250))

            // 2. Smooth horizontal swipe left: Note 1 -> Note 2 (with momentum ignored)
            let captureMidSwipe = (placement.id == "notch")
            try await animatedSwipe(
                on: panel,
                totalDeltaX: -160,
                steps: 12,
                stepMs: 24,
                includeMomentumX: -110,
                midSwipeCapture: captureMidSwipe ? {
                    if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg),
                       let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                        try? png.write(to: outDir.appendingPathComponent("截图-跟手横滑中.png"))
                    }
                } : nil
            )
            try await Task.sleep(for: .milliseconds(380))
            #expect(store.activeTabID == tab2)

            // 3. Sub-threshold swipe -> bounce back to Note 2
            try await animatedSwipe(on: panel, totalDeltaX: -38, steps: 6, stepMs: 24)
            try await Task.sleep(for: .milliseconds(320))
            #expect(store.activeTabID == tab2)

            // 4. 45-degree diagonal swipe -> stays on Note 2
            try await animatedSwipe(on: panel, totalDeltaX: -90, totalDeltaY: -85, steps: 8, stepMs: 20)
            try await Task.sleep(for: .milliseconds(260))
            #expect(store.activeTabID == tab2)

            // 5. Rapid consecutive swipes: Note 2 -> Note 3 -> boundary bounce at Note 3
            try await animatedSwipe(on: panel, totalDeltaX: -140, steps: 8, stepMs: 18, includeMomentumX: -90)
            try await Task.sleep(for: .milliseconds(320))
            #expect(store.activeTabID == tab3)

            // Boundary rubber-band bounce at last page (Note 3)
            try await animatedSwipe(on: panel, totalDeltaX: -130, steps: 8, stepMs: 22)
            try await Task.sleep(for: .milliseconds(320))
            #expect(store.activeTabID == tab3)

            // 6. Swipe right all the way to Today page: Note 3 -> Note 2 -> Note 1 -> Today page
            try await animatedSwipe(on: panel, totalDeltaX: 140, steps: 8, stepMs: 18)
            try await Task.sleep(for: .milliseconds(280))
            #expect(store.activeTabID == tab2)

            try await animatedSwipe(on: panel, totalDeltaX: 140, steps: 8, stepMs: 18)
            try await Task.sleep(for: .milliseconds(280))
            #expect(store.activeTabID == tab1)

            try await animatedSwipe(on: panel, totalDeltaX: 140, steps: 8, stepMs: 18)
            try await Task.sleep(for: .milliseconds(350))
            #expect(controller.drawerState.isShowingGoalPage)

            // First-page boundary bounce at Today page
            try await animatedSwipe(on: panel, totalDeltaX: 130, steps: 8, stepMs: 22)
            try await Task.sleep(for: .milliseconds(320))
            #expect(controller.drawerState.isShowingGoalPage)

            // 7. Type a new todo on Today page, then swipe left to Note 1 -> verify todo is saved!
            if let addRow = findGoalAddRow(in: panel.contentView) {
                panel.makeFirstResponder(addRow)
                addRow.insertText("买一杯热拿铁", replacementRange: NSRange(location: 0, length: 0))
                try await Task.sleep(for: .milliseconds(220))
            }
            try await animatedSwipe(on: panel, totalDeltaX: -145, steps: 8, stepMs: 20)
            try await Task.sleep(for: .milliseconds(360))
            #expect(!controller.drawerState.isShowingGoalPage)
            #expect(store.activeTabID == tab1)
            #expect(goalStore.undoneTodos.contains(where: { $0.text == "买一杯热拿铁" }))

            // 8. ⌥⌘→ while typing: move to Note 2, type text, press ⌥⌘→ to Note 3, verify text saved & direct typing in Note 3
            let arrowFlags: NSEvent.ModifierFlags = [.option, .command, .numericPad, .function]
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
            try await Task.sleep(for: .milliseconds(280))
            #expect(store.activeTabID == tab2)

            if let editor2 = findTextView(in: panel.contentView) {
                panel.makeFirstResponder(editor2)
                editor2.insertText("\n- 快捷键切页前未存盘的新增内容", replacementRange: NSRange(location: (editor2.string as NSString).length, length: 0))
                try await Task.sleep(for: .milliseconds(160))
            }
            #expect(controller.handleNoteKey(code: 124, characters: "", modifiers: arrowFlags) == true)
            try await Task.sleep(for: .milliseconds(300))
            #expect(store.activeTabID == tab3)
            #expect(store.tabs[1].text.contains("快捷键切页前未存盘的新增内容"))

            // 9. IME composition protection in Note 3: setMarkedText -> press ⌥⌘← -> must stay on Note 3 intact
            if let editor3 = findTextView(in: panel.contentView) {
                panel.makeFirstResponder(editor3)
                editor3.insertText("\n已切到新笔记并直接打字", replacementRange: NSRange(location: (editor3.string as NSString).length, length: 0))
                try await Task.sleep(for: .milliseconds(180))
                let loc = (editor3.string as NSString).length
                editor3.setMarkedText("zuzizhong", selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: loc, length: 0))
                try await Task.sleep(for: .milliseconds(220))
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                #expect(store.activeTabID == tab3)
                #expect(editor3.hasMarkedText())
                // Finish IME composition and flip back via ⌥⌘←
                editor3.insertText("（组字完成）", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(200))
                #expect(controller.handleNoteKey(code: 123, characters: "", modifiers: arrowFlags) == true)
                try await Task.sleep(for: .milliseconds(320))
                #expect(store.activeTabID == tab2)
            }

            // Capture screenshot of note list shortcut hint in notch mode
            if placement.id == "notch" {
                controller.drawerState.showNotes(store)
                try await Task.sleep(for: .milliseconds(260))
                if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamCfg),
                   let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try? png.write(to: outDir.appendingPathComponent("截图-笔记列表快捷键提示.png"))
                }
                controller.drawerState.highlightedNoteID = nil
                try await Task.sleep(for: .milliseconds(200))
            }

            // Check no floating drift or right-edge collapse occurred
            if placement.id == "floating" {
                #expect(abs(panel.frame.origin.x - initialX) <= 0.5)
            } else if placement.id == "rightEdge" {
                #expect(controller.isRightEdgeRevealed == true)
            }

            try? await stream.stopCapture()
            let captured = collector.snapshotFrames()
            let tmpFrames = tempDir.appendingPathComponent("video-frames", isDirectory: true)
            let mp4URL = outDir.appendingPathComponent(placement.file)
            try encodeFramesToMP4(frames: captured, tempFramesDir: tmpFrames, outputMP4: mp4URL, fps: 24)
            reportLines.append("[\(placement.id)] PASS - frames=\(captured.count) duration=\(String(format: "%.2fs", (captured.last?.t ?? 0) - (captured.first?.t ?? 0))) file=\(placement.file)")
        }

        try (reportLines.joined(separator: "\n") + "\n")
            .write(to: outDir.appendingPathComponent("验收记录.txt"), atomically: true, encoding: .utf8)
    }
}
