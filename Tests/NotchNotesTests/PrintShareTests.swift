import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import NotchNotes

private final class PrintTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct PrintShareTests {
    @Test func cancelledExportStopsBeforeLayout() async {
        var resolutions = 0
        let task = Task { @MainActor in
            await PrintPaperExporter.renderExportAsync(
                snapshot: PaperSnapshot(markdown: "![[test]]", style: .warm),
                imageResolver: { _ in resolutions += 1; return nil }
            )
        }
        task.cancel()
        let export = await task.value
        #expect(export == nil)
        #expect(resolutions == 0)
    }

    @Test func longExportYieldsAndCancelsBetweenBands() async {
        let markdown = "![[test]]\n" + String(repeating: "- item\n", count: 500)
        var task: Task<PrintPaperExporter.RenderedExport?, Never>?
        var resolutions = 0
        var atCancel = 0
        task = Task { @MainActor in
            await PrintPaperExporter.renderExportAsync(
                snapshot: PaperSnapshot(markdown: markdown, style: .warm),
                imageResolver: { _ in
                    resolutions += 1
                    if resolutions == 1 {
                        Task { @MainActor in
                            atCancel = resolutions
                            task?.cancel()
                        }
                    }
                    return nil
                }
            )
        }
        let result = await task?.value
        #expect(atCancel > 0)
        #expect(resolutions == atCancel)
        #expect(result == nil)
    }

    @Test func asyncExportsDoNotOverlap() async {
        var firstFinished = false
        var overlapped = false
        let snapshot = PaperSnapshot(markdown: "![[test]]\n" + String(repeating: "- item\n", count: 200), style: .warm)
        let first = Task { @MainActor in
            let result = await PrintPaperExporter.renderExportAsync(snapshot: snapshot)
            firstFinished = true
            return result
        }
        let second = Task { @MainActor in
            await PrintPaperExporter.renderExportAsync(snapshot: snapshot, imageResolver: { _ in
                if !firstFinished { overlapped = true }
                return nil
            })
        }
        let a = await first.value
        let b = await second.value
        #expect(a != nil && b != nil)
        #expect(!overlapped)
    }

    private func makeTempDir(_ prefix: String = "PrintShareTest") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 240, height: Int = 140) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(hex: 0x3D6B5E).setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
        NSColor(hex: 0xF3D08B).setFill()
        NSBezierPath(ovalIn: NSRect(x: 40, y: 30, width: 80, height: 80)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - 1. PaperStyle Setting Persistence

    @Test func paperStyleDefaultsToReceiptAndPersistsAcrossReloads() {
        let suite = "NotchNotesTests.PaperStyle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        #expect(store.printPaperStyle == .receipt)

        store.printPaperStyle = .warm
        let reloadedWarm = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        #expect(reloadedWarm.printPaperStyle == .warm)

        reloadedWarm.printPaperStyle = .ink
        let reloadedInk = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        #expect(reloadedInk.printPaperStyle == .ink)

        // Corrupted value falls back cleanly to receipt
        defaults.set("unknown-style", forKey: "notchNotes.printPaperStyle")
        let recovered = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        #expect(recovered.printPaperStyle == .receipt)
    }

    // MARK: - 2. Markdown Parsing

    @Test func markdownParserHandlesAllRequiredFormattingAndImages() {
        let md = """
        # 周末露营清单
        ## 准备事项
        - [x] **帐篷**和~~旧地钉~~
        - [ ] 冰袋提前一晚冻上 [路线](https://example.com/map)
          - 子项 *斜体* 和 `行内代码`
        1. 周六 9 点出发
        > 先搭帐篷再生火
        > 晚上看星星
        ---
        ![[营地照片|11111111-2222-3333-4444-555555555555]]
        ```swift
        let camp = true
        ```
        """

        let blocks = PaperMarkdownParser.parseBlocks(md)
        #expect(blocks.count == 10)
        #expect(blocks[0] == .heading(level: 1, runs: [.text("周末露营清单")]))
        #expect(blocks[1] == .heading(level: 2, runs: [.text("准备事项")]))
        #expect(blocks[2] == .todo(checked: true, indent: 0, runs: [
            .bold("帐篷"), .text("和"), .strikethrough("旧地钉")
        ]))
        #expect(blocks[3] == .todo(checked: false, indent: 0, runs: [
            .text("冰袋提前一晚冻上 "), .link(label: "路线", destination: "https://example.com/map")
        ]))
        #expect(blocks[4] == .bullet(indent: 1, runs: [
            .text("子项 "), .italic("斜体"), .text(" 和 "), .code("行内代码")
        ]))
        #expect(blocks[5] == .numbered(marker: "1.", indent: 0, runs: [.text("周六 9 点出发")]))
        #expect(blocks[6] == .quote(runs: [.text("先搭帐篷再生火\n晚上看星星")]))
        #expect(blocks[7] == .horizontalRule)
        #expect(blocks[8] == .image(PaperImageReference(
            displayName: "营地照片",
            assetID: "11111111-2222-3333-4444-555555555555",
            filePath: nil
        )))
        #expect(blocks[9] == .codeBlock(language: "swift", code: "let camp = true"))
    }

    // MARK: - 3. 2x Full-Length Rendering, Opaque WeChat-Safe Margin & Embedded Image

    @Test func exporterRenders2xOpaqueImagesForAllThreeStylesWithoutBlackBorderRisk() throws {
        let md = """
        # 周末露营清单
        - [x] 帐篷和地钉
        - [ ] 冰袋提前一晚冻上

        周六 9 点出发，到了先搭帐篷再生火。
        """

        for style in PaperStyle.allCases {
            let snapshot = PaperSnapshot(markdown: md, createdAt: Date(timeIntervalSince1970: 1_798_092_300), style: style)
            let export = try #require(PrintPaperExporter.renderExport(snapshot: snapshot))

            // Exact 2x pixel scale
            #expect(Int(export.pixelSize.width) == Int(export.pointSize.width * 2))
            #expect(Int(export.pixelSize.height) == Int(export.pointSize.height * 2))
            #expect(!export.pngData.isEmpty)

            // Verify exported PNG is fully opaque (no alpha=0 transparent pixels that WeChat turns black)
            let rep = try #require(NSBitmapImageRep(data: export.pngData))
            #expect(rep.pixelsWide == Int(export.pixelSize.width))
            #expect(rep.pixelsHigh == Int(export.pixelSize.height))

            let cornerSamples = [
                (2, 2),
                (rep.pixelsWide - 3, 2),
                (2, rep.pixelsHigh - 3),
                (rep.pixelsWide - 3, rep.pixelsHigh - 3)
            ]
            for (x, y) in cornerSamples {
                let color = try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                #expect(color.alphaComponent >= 0.99, "Corner (\(x),\(y)) for \(style) must be opaque")
                // Warm matte backdrop luminance must never be pure black
                let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                #expect(luminance > 0.70, "Corner backdrop for \(style) should be bright warm matte, got luminance \(luminance)")
            }
        }
    }

    @Test func longNoteRendersCompletelyWithoutTruncationAt2x() throws {
        let shortSnapshot = PaperSnapshot(markdown: "# 短笔记\n只有一行。", style: .receipt)
        let longLines = (1...75).map { idx in
            idx.isMultiple(of: 5)
                ? "## 第 \(idx) 节总结"
                : "- [\(idx.isMultiple(of: 2) ? "x" : " ")] 第 \(idx) 条待办：核对长笔记导出时整篇完整渲染不被截断"
        }.joined(separator: "\n")
        let longSnapshot = PaperSnapshot(markdown: "# 超长笔记测试\n\(longLines)", style: .receipt)

        let shortExport = try #require(PrintPaperExporter.renderExport(snapshot: shortSnapshot))
        let longExport = try #require(PrintPaperExporter.renderExport(snapshot: longSnapshot))

        #expect(longExport.pointSize.height > 1800)
        #expect(longExport.pointSize.height > shortExport.pointSize.height * 6)
        #expect(Int(longExport.pixelSize.height) == Int(longExport.pointSize.height * 2))
        #expect(Int(longExport.pixelSize.width) == Int(longExport.pointSize.width * 2))
    }

    @Test func embeddedImageRendersInPaperAndIncreasesHeight() throws {
        let dir = try makeTempDir("PrintImage")
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let png = try makeSamplePNGData(width: 300, height: 180)
        let embedToken = try #require(imageStore.saveImageData(png, name: "camp-photo"))

        let textOnly = PaperSnapshot(markdown: "# 露营\n记录一下", style: .warm)
        let withImage = PaperSnapshot(markdown: "# 露营\n记录一下\n\(embedToken)", style: .warm)
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)

        let hText = PrintPaperExporter.measurePaperHeight(snapshot: textOnly, imageResolver: resolver)
        let hImage = PrintPaperExporter.measurePaperHeight(snapshot: withImage, imageResolver: resolver)
        #expect(hImage > hText + 80)

        let export = try #require(PrintPaperExporter.renderExport(snapshot: withImage, imageResolver: resolver))
        #expect(Int(export.pixelSize.height) > Int(hText * 2) + 150)
    }

    @Test func copyToPasteboardWritesPNGAndTIFF() throws {
        let snapshot = PaperSnapshot(markdown: "# 复制测试\n正文内容", style: .receipt)
        let export = try #require(PrintPaperExporter.renderExport(snapshot: snapshot))
        let pb = NSPasteboard(name: NSPasteboard.Name("NotchNotesTests.Copy.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let ok = PrintPaperExporter.copyToPasteboard(export, pasteboard: pb)
        #expect(ok)
        #expect(pb.data(forType: .png) == export.pngData)
        #expect(pb.data(forType: .tiff) != nil)
    }

    // MARK: - 4. Print Feed Motion & Reduced Motion

    @Test func printFeedMotionAdvancesLineByLineAndSettlesCleanly() {
        var motion = PrintFeedMotion(paperHeight: 280, reduceMotion: false)
        motion.start()

        #expect(motion.phase == .feeding)
        #expect(motion.isClippingTopEdge)
        #expect(motion.isSlotExpanded)
        #expect(!motion.isActionBarVisible)
        #expect(motion.paperTranslationY < -200)

        var previousProgress: CGFloat = 0
        var elapsed: TimeInterval = 0
        var sawPause = false
        var sawTearing = false

        while motion.phase != .settled && elapsed < 5.0 {
            motion.step(dt: 1.0 / 60.0)
            elapsed += 1.0 / 60.0
            #expect(motion.feedProgress >= previousProgress - 0.0001)
            previousProgress = motion.feedProgress
            if motion.phase == .pauseBeforeTear { sawPause = true }
            if motion.phase == .tearing {
                sawTearing = true
                #expect(!motion.isClippingTopEdge)
                #expect(!motion.isSlotExpanded)
            }
        }

        #expect(sawPause)
        #expect(sawTearing)
        #expect(motion.phase == .settled)
        #expect(motion.isActionBarVisible)
        #expect(motion.feedProgress == 1)
        #expect(motion.tearDropY == PrintFeedMotion.settledDropY)
        #expect(motion.rotationDegrees == PrintFeedMotion.settledRotationDegrees)
        // Total duration ~2.5 + 0.18 + 0.55 = ~3.23s
        #expect(elapsed > 3.0 && elapsed < 3.6)
    }

    @Test func printFeedMotionUnderReduceMotionSkipsFeedAndSettlesImmediately() {
        var motion = PrintFeedMotion(paperHeight: 280, reduceMotion: true)
        motion.start()
        #expect(motion.phase == .settled)
        #expect(motion.feedProgress == 1)
        #expect(motion.tearDropY == PrintFeedMotion.settledDropY)
        #expect(motion.rotationDegrees == PrintFeedMotion.settledRotationDegrees)
        #expect(motion.isActionBarVisible)
        #expect(!motion.isClippingTopEdge)
    }

    @Test func slotGeometryHandlesPhysicalNotchAndNoNotchScreens() {
        let notched = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let noNotch = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 1512, y: 0, width: 1920, height: 1056),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )

        let notchedSlot = PrintSlotGeometry.resolve(for: notched)
        #expect(notchedSlot.hasPhysicalNotch)
        #expect(notchedSlot.idleWidth == 185)
        #expect(notchedSlot.idleHeight == 32)
        #expect(notchedSlot.expandedWidth >= 308)
        #expect(notchedSlot.expandedHeight >= 40)

        let flatSlot = PrintSlotGeometry.resolve(for: noNotch)
        #expect(!flatSlot.hasPhysicalNotch)
        #expect(flatSlot.idleHeight == 0)
        #expect(flatSlot.expandedWidth == 308)
        #expect(flatSlot.expandedHeight > 0)
    }

    // MARK: - 5. PinnedPaperStore Independent Persistence & Note Isolation

    @Test func pinnedPaperStorePersistsIndependentlyAndSurvivesOriginalNoteEditAndDelete() throws {
        let dir = try makeTempDir("PinnedStore")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.PinnedStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let notesURL = dir.appendingPathComponent("notes.json")
        let noteStore = NoteStore(defaults: defaults, archiveURL: notesURL)
        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let png = try makeSamplePNGData()
        let embed = try #require(imageStore.saveImageData(png, name: "poster"))

        noteStore.updateText("# 原笔记\n内容 A\n\(embed)")
        noteStore.addTab(text: "# 第二篇", select: false)
        noteStore.flush(waitForDisk: true)
        let notesDataBefore = try Data(contentsOf: notesURL)

        let pinnedStore = PinnedPaperStore(baseDirectoryURL: dir)
        let snapshot = PaperSnapshot(markdown: noteStore.text, style: .warm)
        let pinned1 = pinnedStore.pin(
            snapshot: snapshot,
            origin: CGPoint(x: 320, y: 240),
            rotationDegrees: 1.4,
            imageStore: imageStore
        )
        let pinned2 = pinnedStore.pin(
            snapshot: PaperSnapshot(markdown: "# 第二张纸\n夜墨风格", style: .ink),
            origin: CGPoint(x: 640, y: 310),
            rotationDegrees: -1.2
        )

        // Pinning must NEVER modify notes.json!
        let notesDataAfterPin = try Data(contentsOf: notesURL)
        #expect(notesDataBefore == notesDataAfterPin)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pinned-papers.json").path))

        // Mutate & delete the original note AND delete the original Images/ folder
        let originalID = noteStore.activeTabID
        noteStore.updateText("# 改过之后的笔记\n完全不同的内容")
        noteStore.removeTab(originalID)
        noteStore.flush(waitForDisk: true)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("Images"))

        // Update position of pinned1 (simulating desktop drag)
        pinnedStore.updateOrigin(id: pinned1.id, to: CGPoint(x: 500, y: 420))

        // Reload from disk (simulating app restart)
        let reloaded = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(reloaded.papers.count == 2)
        let restored1 = try #require(reloaded.papers.first(where: { $0.id == pinned1.id }))
        let restored2 = try #require(reloaded.papers.first(where: { $0.id == pinned2.id }))

        #expect(restored1.markdown.contains("内容 A"))
        #expect(!restored1.markdown.contains("完全不同的内容"))
        #expect(restored1.style == .warm)
        #expect(restored1.origin == CGPoint(x: 500, y: 420))
        #expect(restored2.style == .ink)
        #expect(restored2.origin == CGPoint(x: 640, y: 310))

        // Copied embedded image is still resolvable even though original Images/ was deleted!
        let imageRefs = PaperMarkdownParser.extractImageReferences(from: restored1.markdown)
        #expect(imageRefs.count == 1)
        let resolver = reloaded.imageResolver(for: restored1)
        #expect(resolver(imageRefs[0]) != nil)

        // Removing pinned1 cleans up its JSON entry and copied image folder
        reloaded.remove(id: pinned1.id)
        #expect(reloaded.papers.count == 1)
        #expect(!FileManager.default.fileExists(atPath: reloaded.imagesDirectoryURL(for: pinned1.id).path))
    }

    @Test func pinnedPaperOriginClampsBackOntoMainDisplayWhenExternalDisplayDisconnected() {
        let mainDisplay = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let windowSize = CGSize(width: 292, height: 340)

        // Saved on a disconnected monitor at x = 2200
        let clamped = PinnedPaperStore.clampedOrigin(
            CGPoint(x: 2200, y: 400),
            windowSize: windowSize,
            in: [mainDisplay]
        )
        #expect(clamped.x >= mainDisplay.visibleFrame.minX)
        #expect(clamped.x + windowSize.width <= mainDisplay.visibleFrame.maxX)
        #expect(clamped.y >= mainDisplay.visibleFrame.minY)
    }

    // MARK: - 6. Multi-Screen, Floating & Right-Edge Share Integration

    private func makeController(
        displays: [DisplayMetrics],
        pointer: NSPoint,
        text: String
    ) throws -> (NotchPanelController, () -> Void) {
        let dir = try makeTempDir("PrintController")
        let suite = "NotchNotesTests.PrintCtrl.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { pointer },
            displaysProvider: { displays },
            fullScreenChecker: { _ in false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        return (controller, {
            controller.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    @Test func emptyNoteDoesNotTriggerSharePreview() throws {
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let (controller, cleanup) = try makeController(displays: [display], pointer: NSPoint(x: 756, y: 970), text: "   \n  ")
        defer { cleanup() }

        controller.expand(animated: false, activate: true)
        controller.shareCurrentNote()
        #expect(!controller.printPreviewController.isPresenting)
    }

    @Test func dualScreenSharePrintsOnTriggeringDisplayAndPreservesFloatingAndRightEdgeStates() throws {
        let display1 = DisplayMetrics(
            displayID: 101,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let display2 = DisplayMetrics(
            displayID: 202,
            frame: NSRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 1512, y: 0, width: 1920, height: 1056),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )

        // Case A: Docked on Display 2 (no-notch secondary monitor)
        do {
            let (controller, cleanup) = try makeController(
                displays: [display1, display2],
                pointer: NSPoint(x: 2472, y: 1070),
                text: "# 外接屏笔记\n从副屏吐纸"
            )
            defer { cleanup() }

            controller.expand(animated: false, activate: true)
            #expect(controller.currentExpandedDisplayID == display2.displayID)

            controller.shareCurrentNote()
            #expect(!controller.isExpanded) // Notch drawer collapsed
            #expect(controller.printPreviewController.isPresenting)
            #expect(controller.printPreviewController.currentDisplay?.displayID == display2.displayID)

            // Esc closes the preview
            #expect(controller.handleDrawerEscape())
            #expect(!controller.printPreviewController.isPresenting)
        }

        // Case B: Floating window on Display 2 — must NOT unpin or lose floating window!
        do {
            let (controller, cleanup) = try makeController(
                displays: [display1, display2],
                pointer: NSPoint(x: 2200, y: 600),
                text: "# 悬浮窗笔记\n不能弄丢悬浮窗"
            )
            defer { cleanup() }

            controller.expand(animated: false, activate: true)
            controller.setPinned(true, animated: false)
            let savedFrame = controller.drawerPanel.frame
            #expect(controller.isPinned)

            controller.shareCurrentNote()
            #expect(controller.isPinned)
            #expect(controller.isExpanded)
            #expect(controller.drawerPanel.frame == savedFrame)
            #expect(controller.printPreviewController.isPresenting)
            #expect(controller.printPreviewController.currentDisplay?.displayID == display2.displayID)
        }

        // Case C: Right-edge docked on Display 2 — must stay right-edge docked!
        do {
            let (controller, cleanup) = try makeController(
                displays: [display1, display2],
                pointer: NSPoint(x: 3420, y: 540),
                text: "# 贴边笔记\n保持贴边态"
            )
            defer { cleanup() }

            controller.expand(animated: false, activate: true)
            controller.setPinned(true, animated: false)
            controller.dockFloatingWindowToRightEdge(displayID: display2.displayID, verticalCenterRatio: 0.5, animated: false)
            controller.revealEdgeDockedPanel(animated: false, activate: true)
            #expect(controller.isRightEdgeDocked)
            #expect(controller.isRightEdgeRevealed)

            controller.shareCurrentNote()
            #expect(controller.isRightEdgeDocked)
            #expect(controller.dockedEdgeDisplayID == display2.displayID)
            #expect(!controller.isRightEdgeRevealed) // Slid neatly back to right edge
            #expect(controller.printPreviewController.isPresenting)
            #expect(controller.printPreviewController.currentDisplay?.displayID == display2.displayID)
        }
    }

    @Test func pinnedPaperPanelNeverStealsFocusOrTriggersDockTargets() {
        let panel = PinnedPaperPanel(
            contentRect: NSRect(x: 100, y: 100, width: 292, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
    }

    // MARK: - 7. Downward Shadow Offsets & Slot Retraction After Tear-Off

    @Test func allCALayerShadowsPointDownwardInMacOSCoordinates() throws {
        let dir = try makeTempDir("ShadowTest")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.Shadows.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: -4000, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: -4000, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )

        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            reduceMotionProvider: { true }
        )
        defer { preview.dismiss(animated: false) }
        preview.present(markdown: "# 阴影测试\n验证阴影向下", on: display)

        // Inside isFlipped == true views (layer.isGeometryFlipped == true), macOS WindowServer
        // casts CALayer.shadowOffset downward when height > 0 (verified on real screen capture).
        let slotOffset = try #require(preview.slotShadowOffsetForTesting)
        let sheetOffset = try #require(preview.sheetShadowOffsetForTesting)
        #expect(slotOffset.height > 0, "Slot CALayer shadow must cast downward in flipped layer (+y), got \(slotOffset)")
        #expect(sheetOffset.height > 0, "Preview sheet CALayer shadow must cast downward in flipped layer (+y), got \(sheetOffset)")

        let pinnedStore = PinnedPaperStore(baseDirectoryURL: dir)
        let manager = PinnedPaperManager(
            store: pinnedStore,
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true
        )
        let pinned = manager.pin(
            snapshot: PaperSnapshot(markdown: "# 钉纸阴影\n检查向下偏移", style: .warm),
            on: display,
            allDisplays: [display]
        )
        defer { manager.dismiss(id: pinned.id, animated: false) }

        let offsets = try #require(manager.shadowOffsetsForTesting(id: pinned.id))
        #expect(offsets.paper.height > 0, "Pinned paper CALayer shadow must cast downward in flipped layer (+y), got \(offsets.paper)")
        #expect(offsets.closeButton.height > 0, "Close button CALayer shadow must cast downward in flipped layer (+y), got \(offsets.closeButton)")
    }

    @Test func slotRetractsCompletelyOnNoNotchAndRestoresWidthOnNotchedAfterTearOff() throws {
        let dir = try makeTempDir("SlotRetract")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.SlotRetract.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        let imageStore = LocalImageStore(baseDirectoryURL: dir)

        let noNotch = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: -5000, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: -5000, y: 0, width: 1920, height: 1056),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        let notched = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: -5000, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: -5000, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )

        // No-notch screen: after settling, slot must retract to height 0 and opacity 0
        do {
            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }
            preview.present(markdown: "# 无刘海屏\n落定后出纸口应完全收走", on: noNotch, initialDelay: 60)
            // Step full feed + pause + tear
            preview.stepMotionForTesting(dt: 0) // ensure idle before start
            var steps = 0
            while preview.motion?.phase != .settled && steps < 400 {
                if preview.motion?.phase == .idle {
                    preview.startMotionForTesting()
                }
                preview.stepMotionForTesting(dt: 1.0 / 60.0)
                steps += 1
            }
            #expect(preview.motion?.phase == .settled)
            #expect(preview.isActionBarVisibleForTesting)
            let pillFrame = try #require(preview.slotPillFrameForTesting)
            let pillOpacity = try #require(preview.slotPillOpacityForTesting)
            #expect(pillFrame.height == 0)
            #expect(pillOpacity == 0)
        }

        // Notched screen: after settling, slot restores original physical notch width & height
        do {
            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }
            preview.present(markdown: "# 刘海屏\n落定后出纸口恢复原宽", on: notched, initialDelay: 60)
            var steps = 0
            while preview.motion?.phase != .settled && steps < 400 {
                if preview.motion?.phase == .idle {
                    preview.startMotionForTesting()
                }
                preview.stepMotionForTesting(dt: 1.0 / 60.0)
                steps += 1
            }
            #expect(preview.motion?.phase == .settled)
            #expect(preview.isActionBarVisibleForTesting)
            let pillFrame = try #require(preview.slotPillFrameForTesting)
            #expect(pillFrame.width == 185)
            #expect(pillFrame.height == 32)
        }
    }

    // MARK: - 8. Paper Font Follows Editor Setting, Legacy Pinned Isolation & First-Frame Feed Invariants

    @Test func paperFontSetMatchesEditorFontStyleAndFallbackRulesAcrossAllThreePaperStyles() throws {
        let sysRegularName = NSFont.systemFont(ofSize: EditorFontResolver.systemBodySize).fontName
        let sysBoldName = NSFont.systemFont(ofSize: EditorFontResolver.systemBodySize, weight: .bold).fontName
        let sysMonoDigitName = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular).fontName

        for style in PaperStyle.allCases {
            // 1. System font mode: never monospace for receipt body, code stays monospaced
            let sysSnap = PaperSnapshot(markdown: "# 买菜清单\n土豆 2 斤 `npm test`", style: style, fontStyle: .system)
            let sysFonts = PaperFontSet(snapshot: sysSnap)
            #expect(!sysFonts.isHandwrittenActive)
            #expect(!sysFonts.usesLegacyMonospace)
            #expect(sysFonts.bodyNSFont.fontName == sysRegularName)
            #expect(sysFonts.boldBodyNSFont.fontName == sysBoldName)
            #expect(sysFonts.headingNSFont(level: 1).fontName == sysBoldName)
            #expect(sysFonts.footerNSFont.fontName == sysMonoDigitName)
            #expect(!sysFonts.bodyNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(!sysFonts.footerNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(sysFonts.italicBodyNSFont.fontDescriptor.symbolicTraits.contains(.italic))
            #expect(sysFonts.inlineCodeNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(sysFonts.codeBlockNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))

            // 2. Handwritten font mode when Hannotate SC is installed
            if NSFont(name: "HannotateSC-W5", size: 15) != nil {
                let hwSnap = PaperSnapshot(markdown: "# 买菜清单\n土豆 2 斤 `npm test`", style: style, fontStyle: .handwritten)
                let hwFonts = PaperFontSet(snapshot: hwSnap)
                #expect(hwFonts.isHandwrittenActive)
                #expect(hwFonts.bodyNSFont.fontName == "HannotateSC-W5")
                #expect(hwFonts.bodyNSFont.pointSize == EditorFontResolver.handwrittenBodySize)
                #expect(hwFonts.footerNSFont.fontName == "HannotateSC-W5")
                #expect(hwFonts.numberedMarkerNSFont.fontName == "HannotateSC-W5")
                let expectedBoldName = NSFont(name: "HannotateSC-W7", size: 15) != nil ? "HannotateSC-W7" : "HannotateSC-W5"
                #expect(hwFonts.boldBodyNSFont.fontName == expectedBoldName)
                #expect(hwFonts.headingNSFont(level: 1).fontName == expectedBoldName)
                // Synthesized italic slant matrix matches editor
                #expect(hwFonts.italicBodyNSFont.fontName == "HannotateSC-W5")
                #expect(hwFonts.italicBodyNSFont.matrix[2] > 1.0)
                #expect(hwFonts.boldItalicBodyNSFont.fontName == expectedBoldName)
                #expect(hwFonts.boldItalicBodyNSFont.matrix[2] > 1.0)
                // Inline code & code block stay monospaced
                #expect(hwFonts.inlineCodeNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
                #expect(hwFonts.codeBlockNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            }

            // 3. Handwritten font unavailable -> uses EditorFontResolver fallback to system font
            let fallbackSnap = PaperSnapshot(markdown: "# 浇花记录", style: style, fontStyle: .handwritten)
            let fallbackFonts = PaperFontSet(snapshot: fallbackSnap, fontLookup: { _, _ in nil })
            #expect(!fallbackFonts.isHandwrittenActive)
            #expect(fallbackFonts.bodyNSFont.fontName == sysRegularName)
            #expect(fallbackFonts.bodyNSFont.pointSize == EditorFontResolver.systemBodySize)
            #expect(fallbackFonts.footerNSFont.fontName == sysMonoDigitName)
        }
    }

    @Test func switchingEditorFontStyleUpdatesNextPrintWhileKeepingPinnedAndLegacyPapersUnchanged() throws {
        let dir = try makeTempDir("FontSwitchAndLegacyPin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.FontSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: -5000, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: -5000, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )

        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: false,
            reduceMotionProvider: { false }
        )

        let fixedDate = Date(timeIntervalSince1970: 1_798_092_300)
        let note = "# 浇花备忘\n- [ ] 阳台的绿萝和龟背竹\n周三傍晚 6 点浇水。"

        // Print under handwritten
        settings.editorFontStyle = .handwritten
        preview.present(markdown: note, createdAt: fixedDate, on: display)
        let snap1 = try #require(preview.currentSnapshot)
        #expect(snap1.fontStyle == .handwritten)
        // Switching paper style preserves frozen fontStyle
        preview.switchStyle(to: .warm)
        #expect(preview.currentSnapshot?.fontStyle == .handwritten)

        // Pin snap1 to desktop
        let pinnedStore = PinnedPaperStore(baseDirectoryURL: dir)
        let pinnedHandwritten = try pinnedStore.pinOrThrow(
            snapshot: snap1,
            origin: CGPoint(x: 200, y: 200),
            rotationDegrees: 1.4,
            imageStore: imageStore
        )
        #expect(pinnedHandwritten.fontStyle == .handwritten)

        // Switch setting to system and print again -> new print follows system font!
        settings.editorFontStyle = .system
        preview.present(markdown: note, createdAt: fixedDate, on: display)
        let snap2 = try #require(preview.currentSnapshot)
        #expect(snap2.fontStyle == .system)

        if NSFont(name: "HannotateSC-W5", size: 15) != nil {
            let exp1 = try #require(PrintPaperExporter.renderExport(snapshot: snap1.withStyle(.receipt)))
            let exp2 = try #require(PrintPaperExporter.renderExport(snapshot: snap2.withStyle(.receipt)))
            #expect(exp1.pngData != exp2.pngData)
        }

        // Already-pinned paper stays handwritten even after setting changed & reloaded from disk!
        let reloadedStore = PinnedPaperStore(baseDirectoryURL: dir)
        let restored = try #require(reloadedStore.papers.first(where: { $0.id == pinnedHandwritten.id }))
        #expect(restored.fontStyle == .handwritten)
        #expect(restored.snapshot.fontStyle == .handwritten)

        // Legacy pinned-papers.json (missing "fontStyle" key) decodes cleanly and preserves legacy receipt monospace look
        let legacyDir = try makeTempDir("LegacyPinnedArchive")
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        let legacyID = UUID()
        let legacyJSON = """
        {
          "version": 1,
          "papers": [
            {
              "id": "\(legacyID.uuidString)",
              "markdown": "# 旧钉纸\\n保持原样",
              "createdAt": 1798092300,
              "style": "receipt",
              "originX": 180,
              "originY": 240,
              "rotationDegrees": 1.4,
              "scale": 0.88,
              "imageFiles": {}
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: legacyDir.appendingPathComponent("pinned-papers.json"))
        let legacyStore = PinnedPaperStore(baseDirectoryURL: legacyDir)
        #expect(!legacyStore.isWriteBlockedDueToLoadError)
        #expect(legacyStore.papers.count == 1)
        let legacyPaper = legacyStore.papers[0]
        #expect(legacyPaper.id == legacyID)
        #expect(legacyPaper.fontStyle == nil)
        let legacyFonts = PaperFontSet(snapshot: legacyPaper.snapshot)
        #expect(legacyFonts.usesLegacyMonospace)
        #expect(legacyFonts.bodyNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
        #expect(PrintPaperExporter.renderExport(snapshot: legacyPaper.snapshot) != nil)
    }

    @Test func firstFeedFrameHidesPaperAndShadowAndExposedHeightGrowsMonotonically() throws {
        let dir = try makeTempDir("FeedFirstFrame")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.FeedFirstFrame.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: PrintTestLaunchAtLoginStub()
        )
        let imageStore = LocalImageStore(baseDirectoryURL: dir)

        let displays = [
            DisplayMetrics(
                displayID: 1,
                frame: NSRect(x: -5000, y: 0, width: 1512, height: 982),
                visibleFrame: NSRect(x: -5000, y: 40, width: 1512, height: 910),
                measuredNotchSize: NSSize(width: 185, height: 32),
                isBuiltIn: true,
                isMain: true
            ),
            DisplayMetrics(
                displayID: 2,
                frame: NSRect(x: -5000, y: 0, width: 1920, height: 1080),
                visibleFrame: NSRect(x: -5000, y: 0, width: 1920, height: 1056),
                measuredNotchSize: .zero,
                isBuiltIn: false,
                isMain: false
            )
        ]

        for display in displays {
            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }

            preview.present(markdown: "# 买菜清单\n- [ ] 西红柿 4 个\n- [ ] 鸡蛋一盒\n顺路买把香葱。", on: display, initialDelay: 60)

            // Frame 0 (right after present, before feed starts): paper AND shadow must both be invisible!
            #expect(preview.isSheetHiddenForTesting)
            #expect((preview.sheetShadowOpacityForTesting ?? -1) == 0)
            #expect(preview.sheetVisibleHeightBelowSlotForTesting == 0)

            // Even after forcing a layout pass on the window's contentView, paper & shadow remain invisible!
            preview.previewPanelForTesting?.contentView?.needsLayout = true
            preview.previewPanelForTesting?.contentView?.layoutSubtreeIfNeeded()
            #expect(preview.isSheetHiddenForTesting)
            #expect((preview.sheetShadowOpacityForTesting ?? -1) == 0)
            #expect(preview.sheetVisibleHeightBelowSlotForTesting == 0)

            // Start feeding: very first moment (dt = 0) still has zero exposed height & zero shadow
            preview.startMotionForTesting()
            #expect(preview.isSheetHiddenForTesting)
            #expect((preview.sheetShadowOpacityForTesting ?? -1) == 0)
            #expect(preview.sheetVisibleHeightBelowSlotForTesting == 0)

            // Advance frame by frame through entire feed phase: exposed height must be monotonically non-decreasing
            var previousExposed: CGFloat = 0
            var sawPositiveExposure = false
            var steps = 0
            while let phase = preview.motion?.phase, phase != .settled, steps < 400 {
                preview.stepMotionForTesting(dt: 1.0 / 60.0)
                steps += 1
                let exposed = preview.sheetVisibleHeightBelowSlotForTesting
                if preview.motion?.phase == .feeding || preview.motion?.phase == .pauseBeforeTear {
                    #expect(exposed >= previousExposed - 0.01, "Exposed paper height decreased from \(previousExposed) to \(exposed)")
                    if exposed > 10 { sawPositiveExposure = true }
                    previousExposed = exposed
                }
            }
            #expect(sawPositiveExposure)
            #expect(preview.motion?.phase == .settled)
            #expect(!preview.isSheetHiddenForTesting)
            #expect((preview.sheetShadowOpacityForTesting ?? 0) > 0.20)
        }
    }

    @Test func longTiledExportUnderBothFontsPreservesLastLineAndHasSeamlessTileBoundary() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_798_092_300)
        // ~170 lines -> > 4200pt -> > 8400px at 2x, crossing maxTilePixelHeight (7998px) so multi-band tiling executes!
        let items = (1...170).map { i in
            i.isMultiple(of: 10)
                ? "## 第 \(i / 10) 组露营准备"
                : "- [\(i.isMultiple(of: 3) ? "x" : " ")] 第 \(i) 项：收好帐篷、一瓶水、人手一个手电筒 (`item_\(i)`)"
        }.joined(separator: "\n")
        let md = "# 超长露营总清单\n\(items)\n最后一行收尾：回家前把营地垃圾全部带走。"

        for fontStyle in [EditorFontStyle.handwritten, EditorFontStyle.system] {
            let snap = PaperSnapshot(markdown: md, createdAt: fixedDate, style: .receipt, fontStyle: fontStyle)
            let export = try #require(PrintPaperExporter.renderExport(snapshot: snap))
            // Confirm it actually crossed the 7998px multi-band tiling threshold
            #expect(Int(export.pixelSize.height) > PrintPaperExporter.maxTilePixelHeight + 200)

            let rep = try #require(NSBitmapImageRep(data: export.pngData))
            let paperBg = PaperStyle.receipt.paperBackgroundNSColor.usingColorSpace(.sRGB)!

            // 1. Check tile seam around y = 7998px: paper interior columns must remain paper/ink (no backdrop gap!)
            let centerX = rep.pixelsWide / 2
            var sawPaperOrInkAboveSeam = false
            var sawPaperOrInkBelowSeam = false
            for dy in -4...(-1) {
                let c = try #require(rep.colorAt(x: centerX, y: PrintPaperExporter.maxTilePixelHeight + dy)?.usingColorSpace(.sRGB))
                // Paper interior is bright warm white (~0.99) or dark ink, NOT the darker matte backdrop (~0.92)
                if abs(c.redComponent - paperBg.redComponent) < 0.03 || c.redComponent < 0.5 {
                    sawPaperOrInkAboveSeam = true
                }
            }
            for dy in 0...3 {
                let c = try #require(rep.colorAt(x: centerX, y: PrintPaperExporter.maxTilePixelHeight + dy)?.usingColorSpace(.sRGB))
                if abs(c.redComponent - paperBg.redComponent) < 0.03 || c.redComponent < 0.5 {
                    sawPaperOrInkBelowSeam = true
                }
            }
            #expect(sawPaperOrInkAboveSeam && sawPaperOrInkBelowSeam)

            // 2. Check bottom region contains dark ink pixels (last line + footer date/time not clipped!)
            let marginPx = Int(PrintPaperExporter.exportMargin * 2)
            let bottomCheckTop = max(0, rep.pixelsHigh - marginPx - 140)
            let bottomCheckBottom = max(bottomCheckTop, rep.pixelsHigh - marginPx - 20)
            var darkInkCount = 0
            for py in stride(from: bottomCheckTop, to: bottomCheckBottom, by: 2) {
                for px in stride(from: marginPx + 30, to: rep.pixelsWide - marginPx - 30, by: 2) {
                    if let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) {
                        let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                        if lum < 0.65 { darkInkCount += 1 }
                    }
                }
            }
            #expect(darkInkCount > 30, "Footer / last line ink must be rendered and unclipped for \(fontStyle), got \(darkInkCount)")
        }
    }
}
