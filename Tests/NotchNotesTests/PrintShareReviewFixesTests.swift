import AppKit
import CoreGraphics
import Foundation
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
private final class ReviewTestSleepGuardStub: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    func start() throws {}
    func waitUntilReady() async throws {}
    func requestStop() {}
    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool { true }
}

private final class ReviewTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct PrintShareReviewFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNG(colorHex: UInt32, width: Int = 80, height: Int = 60) throws -> Data {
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
        NSColor(hex: colorHex).setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - Item #1: Corrupted / unreadable archive must NOT be wiped on flush; partial corruption skips only bad entry and backs up raw file

    @Test func item1_corruptedArchivePreservesOriginalFileAndNeverOverwritesOnFlush() throws {
        let dir = try makeTempDir("ReviewItem1")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("pinned-papers.json")
        let corruptBytes = Data("{ not valid json !!!".utf8)
        try corruptBytes.write(to: archiveURL)

        let store = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(store.papers.isEmpty)
        #expect(store.isWriteBlockedDueToLoadError)

        // Normal quit flush must NOT wipe the unreadable file!
        store.flush()
        let afterFlush = try Data(contentsOf: archiveURL)
        #expect(afterFlush == corruptBytes)
    }

    @Test func item1_singleCorruptedEntrySkipsOnlyBadEntryAndBacksUpRawFile() throws {
        let dir = try makeTempDir("ReviewItem1Partial")
        defer { try? FileManager.default.removeItem(at: dir) }

        let validPaper = PinnedPaper(
            markdown: "# 完好的纸\n不能丢",
            createdAt: Date(timeIntervalSince1970: 1_798_092_300),
            style: .warm,
            origin: CGPoint(x: 120, y: 220),
            rotationDegrees: 1.4
        )
        let validJSON = String(data: try JSONEncoder().encode(validPaper), encoding: .utf8)!
        let mixedJSON = """
        {
          "version": 1,
          "papers": [
            \(validJSON),
            { "id": "not-a-uuid", "broken": true }
          ]
        }
        """
        let archiveURL = dir.appendingPathComponent("pinned-papers.json")
        try Data(mixedJSON.utf8).write(to: archiveURL)

        let store = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(store.papers.count == 1)
        #expect(store.papers[0].id == validPaper.id)
        #expect(!store.isWriteBlockedDueToLoadError)

        // Raw backup file must exist in dir
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains(where: { $0.hasPrefix("pinned-papers.corrupt-") && $0.hasSuffix(".json") }))
    }

    // MARK: - Item #2: Write failure rolls back pin and preserves images on remove failure

    @Test func item2_pinWriteFailureThrowsAndRollsBackAndRemoveFailureKeepsImages() throws {
        let dir = try makeTempDir("ReviewItem2")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let embed = try #require(imageStore.saveImageData(try makePNG(colorHex: 0x33AA66), name: "leaf"))
        let store = PinnedPaperStore(baseDirectoryURL: dir)
        let paper = try store.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 保留\n\(embed)", style: .warm),
            origin: CGPoint(x: 100, y: 100),
            rotationDegrees: 1.0,
            imageStore: imageStore
        )
        let imgDir = store.imagesDirectoryURL(for: paper.id)
        #expect(FileManager.default.fileExists(atPath: imgDir.path))

        // Make base dir read-only so writing pinned-papers.json fails
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        // Removing must fail AND keep paper in memory AND keep images on disk!
        #expect(throws: Error.self) {
            try store.removeOrThrow(id: paper.id)
        }
        #expect(store.papers.count == 1)
        #expect(FileManager.default.fileExists(atPath: imgDir.path))

        // Pinning a second paper must fail AND roll back papers count!
        #expect(throws: Error.self) {
            _ = try store.pinOrThrow(
                snapshot: PaperSnapshot(markdown: "# 会失败", style: .ink),
                origin: CGPoint(x: 200, y: 200),
                rotationDegrees: -1.0
            )
        }
        #expect(store.papers.count == 1)
    }

    // MARK: - Item #3: Missing original image does not block pinning; pinned paper only reads its own snapshot; image copy failure aborts pin

    @Test func item3_missingOriginalImageAllowedAndPinnedPaperNeverReadsExternalPath() throws {
        let dir = try makeTempDir("ReviewItem3")
        defer { try? FileManager.default.removeItem(at: dir) }

        let externalImgURL = dir.appendingPathComponent("external.png")
        try makePNG(colorHex: 0xCC4433).write(to: externalImgURL)

        let store = PinnedPaperStore(baseDirectoryURL: dir)

        // 1. Missing image in original note does NOT block pinning
        let missingPaper = try store.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 缺图笔记\n![[ghost|00000000-0000-0000-0000-000000000000]]", style: .receipt),
            origin: CGPoint(x: 50, y: 50),
            rotationDegrees: 0
        )
        #expect(missingPaper.imageFiles.isEmpty)

        // 2. Existing external image is copied to own snapshot; deleting own snapshot must NOT fall back to externalImgURL!
        let extPaper = try store.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 外链图\n![ext](\(externalImgURL.path))", style: .warm),
            origin: CGPoint(x: 80, y: 80),
            rotationDegrees: 0
        )
        let ref = try #require(PaperMarkdownParser.extractImageReferences(from: extPaper.markdown).first)
        #expect(store.imageResolver(for: extPaper)(ref) != nil)

        // Remove snapshot copy while externalImgURL still exists on disk -> pinned paper must NOT read externalImgURL!
        try FileManager.default.removeItem(at: store.imagesDirectoryURL(for: extPaper.id))
        #expect(store.imageResolver(for: extPaper)(ref) == nil)

        // 3. When copying an existing image fails (unwritable PinnedPapers/Images dir), pin must fail & roll back!
        let imagesRoot = dir.appendingPathComponent("PinnedPapers/Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: imagesRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: imagesRoot.path) }

        let countBefore = store.papers.count
        #expect(throws: Error.self) {
            _ = try store.pinOrThrow(
                snapshot: PaperSnapshot(markdown: "# 拷贝失败\n![ext](\(externalImgURL.path))", style: .warm),
                origin: CGPoint(x: 90, y: 90),
                rotationDegrees: 0
            )
        }
        #expect(store.papers.count == countBefore)
    }

    // MARK: - Item #4: Same displayName images with different IDs must never cross-match

    @Test func item4_sameDisplayNameImagesWithDifferentIDsNeverCrossMatch() throws {
        let dir = try makeTempDir("ReviewItem4")
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        let token1 = try #require(imageStore.saveImageData(try makePNG(colorHex: 0xFF0000), name: "pasted-image"))
        let missingID = UUID().uuidString
        let markdown = "# 同名图测试\n\(token1)\n![[pasted-image|\(missingID)]]"

        let store = PinnedPaperStore(baseDirectoryURL: dir)
        let paper = try store.pinOrThrow(
            snapshot: PaperSnapshot(markdown: markdown, style: .warm),
            origin: CGPoint(x: 100, y: 100),
            rotationDegrees: 0,
            imageStore: imageStore
        )

        let refs = PaperMarkdownParser.extractImageReferences(from: markdown)
        #expect(refs.count == 2)

        // In live exporter resolver: ref[0] resolves, ref[1] (missing ID with same displayName) must be nil!
        let liveResolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        #expect(liveResolver(refs[0]) != nil)
        #expect(liveResolver(refs[1]) == nil)

        // In pinned paper resolver: ref[0] resolves, ref[1] must be nil (NOT ref[0]!)
        let pinnedResolver = store.imageResolver(for: paper)
        #expect(pinnedResolver(refs[0]) != nil)
        #expect(pinnedResolver(refs[1]) == nil)
    }

    // MARK: - Item #5: Switching note storage directory migrates/rebinds pinned papers and closes preview

    @Test func item5_switchingStorageDirectoryMigratesAndRebindsPinnedPapers() throws {
        let dirA = try makeTempDir("ReviewItem5A")
        let dirB = try makeTempDir("ReviewItem5B")
        let dirC = try makeTempDir("ReviewItem5C")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: dirC)
        }
        let suite = "NotchNotesTests.ReviewItem5.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let noteStore = NoteStore(defaults: defaults, archiveURL: dirA.appendingPathComponent("notes.json"))
        noteStore.updateText("# 目录 A 笔记")
        noteStore.flush(waitForDisk: true)

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ReviewTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ReviewTestLaunchAtLoginStub()
        )
        let controller = NotchPanelController(
            store: noteStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: 756, y: 970) },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        defer { controller.flush() }

        // Pin a paper in dirA and open a preview
        _ = try controller.pinnedPaperManager.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# A 的钉纸", style: .receipt),
            on: display,
            allDisplays: [display]
        )
        controller.expand(animated: false, activate: true)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting)

        // Switch to empty dirB -> migrates notes AND pinned papers, closes preview!
        _ = try noteStore.switchStorageDirectory(to: dirB, persistAsCustom: true)
        #expect(!controller.printPreviewController.isPresenting)
        #expect(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("pinned-papers.json").path))
        #expect(controller.pinnedPaperStore.papers.count == 1)
        #expect(controller.pinnedPaperStore.papers[0].markdown == "# A 的钉纸")
        // Original dirA pinned-papers.json still preserved!
        #expect(FileManager.default.fileExists(atPath: dirA.appendingPathComponent("pinned-papers.json").path))

        // Prepare dirC with existing notes + its own pinned paper -> switching loads dirC's pinned papers!
        let cNotes = PersistedNotes(tabs: [NoteTab(text: "# C 笔记")], activeTabID: UUID(), savedAt: Date())
        let cFixed = PersistedNotes(tabs: cNotes.tabs, activeTabID: cNotes.tabs[0].id, savedAt: cNotes.savedAt)
        try JSONEncoder().encode(cFixed).write(to: dirC.appendingPathComponent("notes.json"))
        let storeC = PinnedPaperStore(baseDirectoryURL: dirC)
        _ = try storeC.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# C 的钉纸", style: .ink),
            origin: CGPoint(x: 300, y: 300),
            rotationDegrees: -1.2
        )

        _ = try noteStore.switchStorageDirectory(to: dirC, persistAsCustom: true)
        #expect(controller.pinnedPaperStore.papers.count == 1)
        #expect(controller.pinnedPaperStore.papers[0].markdown == "# C 的钉纸")
    }

    // MARK: - Item #6: Pixel budget downscales ultra-long notes without truncation + background encoding

    private static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    @Test func item6_ultraLongNoteRespectsPixelBudgetWithoutTruncatingContent() async throws {
        // 320 lines (~13,900pt tall): ordinary long note must stay crisp at 2x (width >= 636px, NEVER blurry 0.86x),
        // seamlessly stitched without truncation, and extreme length beyond 1.5x budget must fail explicitly.
        let giantMarkdown = "# 超长压力测试\n" + (1...320).map { i in
            "- [\(i.isMultiple(of: 3) ? "x" : " ")] 第 \(i) 行内容：测试像素预算下整篇导出清晰不糊不截断"
        }.joined(separator: "\n")
        let snapshot = PaperSnapshot(markdown: giantMarkdown, style: .receipt)

        let memBefore = Self.currentFootprintBytes()
        let start = ProcessInfo.processInfo.systemUptime
        let result = await PrintPaperExporter.renderExportResultAsync(snapshot: snapshot)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let memAfter = Self.currentFootprintBytes()

        guard case let .success(export) = result else {
            Issue.record("Expected 320-line note to export cleanly at 2x, got \(result)")
            return
        }

        let deltaMB = Double(Int64(memAfter) - Int64(memBefore)) / (1024 * 1024)
        let peakMB = Double(max(memBefore, memAfter)) / (1024 * 1024)
        let effectiveScale = export.pixelSize.width / export.pointSize.width
        if let outPath = ProcessInfo.processInfo.environment["NOTCH_ULTRA_LONG_EXPORT_PATH"] {
            try export.pngData.write(to: URL(fileURLWithPath: outPath))
        }
        print(String(format: "[Item6Benchmark] pointSize=%.0fx%.0f pixelSize=%.0fx%.0f scale=%.2fx pngKB=%.1f elapsed=%.3fs memDelta=%.1fMB peakFootprint=%.1fMB",
                     export.pointSize.width, export.pointSize.height,
                     export.pixelSize.width, export.pixelSize.height,
                     effectiveScale, Double(export.pngData.count) / 1024.0,
                     elapsed, deltaMB, peakMB))

        // Ordinary long note (~300 lines) MUST stay at full 2.0x (~636px wide) and NEVER drop below 1.5x!
        #expect(export.pointSize.height > 10_000)
        #expect(effectiveScale >= 1.99)
        #expect(export.pixelSize.width >= 630)
        #expect(Int(export.pixelSize.height) == Int(round(export.pointSize.height * 2.0)))

        // Verify stitched PNG has real rendered content near top, across tile seam (y~8000px), AND near bottom (no blank/truncated tail!)
        let rep = try #require(NSBitmapImageRep(data: export.pngData))
        let midX = rep.pixelsWide / 2
        let sampleBands: [(String, Int)] = [
            ("top", 200),
            ("seam", min(rep.pixelsHigh - 200, PrintPaperExporter.maxTilePixelHeight)),
            ("bottom", rep.pixelsHigh - 200)
        ]
        for (label, centerY) in sampleBands {
            var nonBackdropPixels = 0
            for y in max(0, centerY - 120)..<min(rep.pixelsHigh, centerY + 120) {
                if let c = rep.colorAt(x: midX, y: y)?.usingColorSpace(.sRGB) {
                    // Ink text is dark (<0.5 luminance) while receipt paper is near white (>0.95)
                    let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                    if lum < 0.65 { nonBackdropPixels += 1 }
                }
            }
            #expect(nonBackdropPixels > 10, "Expected dark text ink around \(label) (y=\(centerY)), got \(nonBackdropPixels) pixels")
        }

        // Scale calculation must NEVER drop below 1.5x; extreme length beyond 1.5x budget must return .exceedsBudget!
        let mediumExtremeSize = CGSize(width: 318, height: 30_000)
        let scaled = PrintPaperExporter.resolvedScale(for: mediumExtremeSize)
        #expect(scaled != nil && scaled! >= 1.5 && scaled! < 2.0)

        let extremeSize = CGSize(width: 318, height: 80_000)
        #expect(PrintPaperExporter.resolvedScale(for: extremeSize) == nil)
    }

    // MARK: - Item #7: Copy / Save failure shows error toast instead of success

    @Test func item7_copyAndSaveFailuresShowErrorToastInsteadOfSuccess() async throws {
        let dir = try makeTempDir("ReviewItem7")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.ReviewItem7.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ReviewTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ReviewTestLaunchAtLoginStub()
        )
        settings.language = .chinese
        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir),
            allowsWindowPresentation: false
        )
        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        preview.present(markdown: "# 失败提示测试\n正文", on: display)

        let pb = NSPasteboard(name: NSPasteboard.Name("NotchNotesTests.Item7.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let copyFailed = await preview.copyImageForTesting(pasteboard: pb, simulatePasteboardFailure: true)
        #expect(!copyFailed)
        #expect(preview.lastToastMessageForTesting == settings.strings.toastCopyFailed)
        #expect(preview.lastToastMessageForTesting != settings.strings.toastImageCopied)

        // Saving to a nonexistent unwritable nested path must show toastSaveFailed
        let badDest = dir.appendingPathComponent("no-such-dir/sub/out.png")
        let export = try #require(PrintPaperExporter.renderExport(snapshot: PaperSnapshot(markdown: "# 存图", style: .receipt)))
        let saveFailed = preview.saveImageToURLForTesting(badDest, export: export)
        #expect(!saveFailed)
        #expect(preview.lastToastMessageForTesting == settings.strings.toastSaveFailed)
    }

    // MARK: - Item #8: Stale temporary share PNG cleanup

    @Test func item8_cleanupStaleTemporarySharesRemovesOnlyExpiredFiles() throws {
        let tempDir = try makeTempDir("ReviewItem8Shares")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let oldFile = tempDir.appendingPathComponent("NotchNotes-old.png")
        let freshFile = tempDir.appendingPathComponent("NotchNotes-fresh.png")
        try Data([0x89, 0x50]).write(to: oldFile)
        try Data([0x89, 0x50]).write(to: freshFile)

        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldFile.path)

        PrintPaperExporter.cleanupStaleTemporaryShares(olderThan: 3600, in: tempDir)

        #expect(!FileManager.default.fileExists(atPath: oldFile.path))
        #expect(FileManager.default.fileExists(atPath: freshFile.path))

        // Cancel & failure callbacks immediately remove active share temp PNG
        let suite = "NotchNotesTests.Item8.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ReviewTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ReviewTestLaunchAtLoginStub()
        )
        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: tempDir),
            allowsWindowPresentation: false
        )

        let cancelTemp = tempDir.appendingPathComponent("cancel-share.png")
        try Data([0x89, 0x50]).write(to: cancelTemp)
        preview.setActiveShareTempURLForTesting(cancelTemp)
        preview.sharingServicePicker(NSSharingServicePicker(items: [cancelTemp]), didChoose: nil)
        #expect(!FileManager.default.fileExists(atPath: cancelTemp.path))

        let failTemp = tempDir.appendingPathComponent("fail-share.png")
        try Data([0x89, 0x50]).write(to: failTemp)
        preview.setActiveShareTempURLForTesting(failTemp)
        let dummyService = NSSharingService(title: "Dummy", image: NSImage(), alternateImage: nil, handler: {})
        preview.sharingServicePicker(NSSharingServicePicker(items: [failTemp]), didChoose: dummyService)
        preview.sharingService(dummyService, didFailToShareItems: [failTemp], error: NSError(domain: "test", code: 1))
        #expect(!FileManager.default.fileExists(atPath: failTemp.path))
        #expect(preview.lastToastMessageForTesting == settings.strings.toastShareFailed)
    }

    // MARK: - Item #9 & #10: Menu bar toggle / Shift+Cmd+P dismisses preview; display change dismisses stale preview & reclamps pinned papers

    @Test func item9And10_toggleAndPinDismissPreviewAndDisplayChangeReclamps() throws {
        let dir = try makeTempDir("ReviewItem9_10")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.Review9_10.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let display1 = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        let display2 = DisplayMetrics(
            displayID: 2,
            frame: NSRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 1512, y: 0, width: 1920, height: 1056),
            measuredNotchSize: .zero,
            isBuiltIn: false,
            isMain: false
        )
        var activeDisplays = [display1, display2]

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        noteStore.updateText("# 多屏切换测试")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ReviewTestSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ReviewTestLaunchAtLoginStub()
        )
        let controller = NotchPanelController(
            store: noteStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: 2200, y: 600) },
            displaysProvider: { activeDisplays },
            fullScreenChecker: { _ in false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        defer { controller.flush() }

        // Item #9a: Floating + active preview -> Shift+Cmd+P (togglePinned) must dismiss preview
        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting)

        controller.togglePinned(animated: false)
        #expect(!controller.printPreviewController.isPresenting)

        // Item #9b: Expanded + active preview -> menu bar toggle() must dismiss preview
        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting)

        controller.toggle(animated: false)
        #expect(!controller.printPreviewController.isPresenting)

        // Item #10: Preview & pinned paper on display2 -> disconnect display2 -> preview dismissed & pinned paper reclamped onto display1!
        let pinnedOn2 = try controller.pinnedPaperManager.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 副屏钉纸", style: .warm),
            on: display2,
            suggestedScreenOrigin: CGPoint(x: 2400, y: 500),
            allDisplays: activeDisplays
        )
        #expect(pinnedOn2.origin.x >= 1512)

        controller.expand(animated: false, activate: true)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting)
        #expect(controller.printPreviewController.currentDisplay?.displayID == display2.displayID)

        activeDisplays = [display1]
        controller.handleScreenParametersChangedForTesting()

        #expect(!controller.printPreviewController.isPresenting)
        let moved = try #require(controller.pinnedPaperStore.papers.first(where: { $0.id == pinnedOn2.id }))
        #expect(moved.origin.x < display1.visibleFrame.maxX)
        #expect(moved.origin.x >= display1.visibleFrame.minX)
    }
}
