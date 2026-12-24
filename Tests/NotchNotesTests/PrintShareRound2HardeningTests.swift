import AppKit
import CoreGraphics
import Foundation
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
private final class Round2SleepGuardStub: SystemSleepGuardControlling {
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

private final class Round2LaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct PrintShareRound2HardeningTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNG(colorHex: UInt32, width: Int = 64, height: Int = 48) throws -> Data {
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

    // MARK: - R2 #1: Backup failure on partial corruption stays read-only; permission error is NOT empty archive

    @Test func r2_item1_backupFailureKeepsReadOnlyAndUnreadableArchiveBlocksWrites() throws {
        let dir = try makeTempDir("R2Item1")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        // Case A: Partial corruption in a read-only directory -> backup fails -> MUST remain read-only!
        let validPaper = PinnedPaper(
            markdown: "# 好条目",
            createdAt: Date(timeIntervalSince1970: 1_798_092_300),
            style: .warm,
            origin: CGPoint(x: 100, y: 100),
            rotationDegrees: 1.0
        )
        let validJSON = String(data: try JSONEncoder().encode(validPaper), encoding: .utf8)!
        let mixedJSON = "{\"version\":1,\"papers\":[\(validJSON),{\"id\":\"bad\"}]}"
        let archiveURL = dir.appendingPathComponent("pinned-papers.json")
        try Data(mixedJSON.utf8).write(to: archiveURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)

        let store = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(store.papers.count == 1)
        #expect(store.isWriteBlockedDueToLoadError, "When backup cannot be written, store must stay read-only")
        #expect(store.lastLoadWarningMessage != nil)
        #expect(throws: Error.self) {
            try store.removeOrThrow(id: validPaper.id)
        }

        // Case B: Unreadable file (chmod 000) -> NOT treated as empty archive; writes blocked
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let sub = dir.appendingPathComponent("perm", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let permArchive = sub.appendingPathComponent("pinned-papers.json")
        try Data("[]".utf8).write(to: permArchive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: permArchive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: permArchive.path) }

        let permStore = PinnedPaperStore(baseDirectoryURL: sub)
        #expect(permStore.isWriteBlockedDueToLoadError)
        #expect(permStore.lastLoadWarningMessage != nil)
    }

    // MARK: - R2 #2: Symlinks resolved to real bytes; directories & non-images skipped (NEVER recursively copied!); written copy verified decodable

    @Test func r2_item2_symlinkResolvedToIndependentBytesAndDirectoryOrNonImageSkipped() throws {
        let dir = try makeTempDir("R2Item2")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a real image + symlink to it + a directory + a plain text file
        let realImg = dir.appendingPathComponent("real.png")
        try makePNG(colorHex: 0x2288AA).write(to: realImg)
        let symlinkImg = dir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symlinkImg, withDestinationURL: realImg)

        let folderTarget = dir.appendingPathComponent("FakeDocuments", isDirectory: true)
        try FileManager.default.createDirectory(at: folderTarget, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: folderTarget.appendingPathComponent("secret.txt"))

        let nonImageFile = dir.appendingPathComponent("not-an-image.png")
        try Data("definitely not png bytes".utf8).write(to: nonImageFile)

        let store = PinnedPaperStore(baseDirectoryURL: dir.appendingPathComponent("Store", isDirectory: true))
        let md = """
        # 安全图片测试
        ![sym](\(symlinkImg.path))
        ![folder](\(folderTarget.path))
        ![garbage](\(nonImageFile.path))
        """
        let paper = try store.pinOrThrow(
            snapshot: PaperSnapshot(markdown: md, style: .warm),
            origin: CGPoint(x: 100, y: 100),
            rotationDegrees: 0
        )

        // Only the symlinked real image should be copied, and as independent bytes (NOT a symlink!)
        #expect(paper.imageFiles.count == 1)
        let refs = PaperMarkdownParser.extractImageReferences(from: md)
        let symFilename = try #require(paper.imageFiles[refs[0].lookupKey])
        let copiedURL = store.imagesDirectoryURL(for: paper.id).appendingPathComponent(symFilename)
        let attrs = try FileManager.default.attributesOfItem(atPath: copiedURL.path)
        #expect((attrs[.type] as? FileAttributeType) == .typeRegular, "Snapshot must be an independent regular file, not a symlink")

        // Deleting both the original file AND the symlink must leave pinned paper's image intact!
        try FileManager.default.removeItem(at: symlinkImg)
        try FileManager.default.removeItem(at: realImg)
        #expect(store.imageResolver(for: paper)(refs[0]) != nil)

        // Directory and non-image must NOT have been copied and must resolve to nil
        #expect(store.imageResolver(for: paper)(refs[1]) == nil)
        #expect(store.imageResolver(for: paper)(refs[2]) == nil)
        let copiedItems = try FileManager.default.contentsOfDirectory(atPath: store.imagesDirectoryURL(for: paper.id).path)
        #expect(copiedItems.count == 1)
    }

    // MARK: - R2 #3: Transactional storage directory migration aborts cleanly on failure, preserves old binding & target data, completes incomplete image dirs

    @Test func r2_item3_migrationFailureKeepsOldDirectoryAndIncompleteTargetImageDirIsCompleted() throws {
        let dirA = try makeTempDir("R2Item3A")
        let dirB = try makeTempDir("R2Item3B")
        let dirC = try makeTempDir("R2Item3C")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dirB.path)
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: dirC)
        }
        let suite = "NotchNotesTests.R2Item3.\(UUID().uuidString)"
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
        noteStore.updateText("# 目录A笔记")
        noteStore.flush(waitForDisk: true)

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: Round2SleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: Round2LaunchAtLoginStub()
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
        defer { controller.flush() }

        // Save an image and pin a paper with it in dirA
        let imageStoreA = LocalImageStore(baseDirectoryURL: dirA)
        let token = try #require(imageStoreA.saveImageData(try makePNG(colorHex: 0x44BB77), name: "tree"))
        let pinned = try controller.pinnedPaperStore.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 带图钉纸\n\(token)", style: .warm),
            origin: CGPoint(x: 120, y: 120),
            rotationDegrees: 0,
            imageStore: imageStoreA
        )

        // Fault injection A: In dirB, pre-create a corrupt regular file at "PinnedPapers" so pinned image migration fails,
        // PLUS a pre-existing unrelated user file "keep-me.txt" that must NOT be deleted on rollback!
        let existingUserFile = dirB.appendingPathComponent("keep-me.txt")
        try Data("user-data".utf8).write(to: existingUserFile)
        try Data("blocker".utf8).write(to: dirB.appendingPathComponent("PinnedPapers"))

        #expect(throws: StorageDirectoryError.self) {
            _ = try noteStore.switchStorageDirectory(to: dirB, persistAsCustom: true)
        }
        // Must still be bound to dirA with original pinned paper intact, AND dirB's pre-existing file untouched, AND no notes.json left in dirB!
        #expect(noteStore.storageDirectoryURL == dirA.standardizedFileURL)
        #expect(controller.pinnedPaperStore.baseDirectoryURL == dirA.standardizedFileURL)
        #expect(controller.pinnedPaperStore.papers.count == 1)
        #expect(FileManager.default.fileExists(atPath: existingUserFile.path))
        #expect(!FileManager.default.fileExists(atPath: dirB.appendingPathComponent("notes.json").path))

        // Fault injection B: In dirC, pre-create an empty (incomplete) PinnedPapers/Images/<paperID>/ folder
        // with an unrelated file inside -> migration must COMPLETE the missing image inside it without deleting existing file!
        let preExistingPaperDir = dirC
            .appendingPathComponent("PinnedPapers/Images/\(pinned.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: preExistingPaperDir, withIntermediateDirectories: true)
        let marker = preExistingPaperDir.appendingPathComponent("keep-marker.txt")
        try Data("keep".utf8).write(to: marker)

        _ = try noteStore.switchStorageDirectory(to: dirC, persistAsCustom: true)
        #expect(controller.pinnedPaperStore.baseDirectoryURL == dirC.standardizedFileURL)
        #expect(controller.pinnedPaperStore.papers.count == 1)
        let ref = try #require(PaperMarkdownParser.extractImageReferences(from: pinned.markdown).first)
        #expect(controller.pinnedPaperStore.imageResolver(for: controller.pinnedPaperStore.papers[0])(ref) != nil)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - R2 #4: Disk write failure surfaces user-facing error on dismiss and move (and rolls back move!)

    @Test func r2_item4_dismissAndMovePersistFailuresSurfaceErrorAndPreserveState() throws {
        let dir = try makeTempDir("R2Item4")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let suite = "NotchNotesTests.R2Item4.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: Round2SleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: Round2LaunchAtLoginStub()
        )
        settings.language = .chinese
        let store = PinnedPaperStore(baseDirectoryURL: dir)
        let manager = PinnedPaperManager(
            store: store,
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
        let paper = try manager.pinOrThrow(
            snapshot: PaperSnapshot(markdown: "# 磁盘满测试", style: .receipt),
            on: display,
            allDisplays: [display]
        )
        let originalOrigin = paper.origin

        // Fault injection: make directory read-only
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        // 1. Dismiss fails -> paper stays in store AND error message recorded
        manager.dismiss(id: paper.id, animated: false)
        #expect(store.papers.count == 1)
        #expect(manager.lastErrorMessageForTesting == settings.strings.toastUnpinFailed)

        // 2. Drag move fails -> persisted origin unchanged AND error message recorded
        let movedOK = manager.commitDragOriginForTesting(id: paper.id, to: CGPoint(x: 777, y: 555))
        #expect(!movedOK)
        #expect(store.papers[0].origin == originalOrigin)
        #expect(manager.lastErrorMessageForTesting == settings.strings.toastMoveSaveFailed)
    }

    // MARK: - R2 #5: Typed image keys distinguish ![[a.png]] vs ![](a.png) while staying backward-compatible with legacy archives

    @Test func r2_item5_typedKeysDistinguishEmbedVsMarkdownPathAndLoadLegacyArchives() throws {
        let dir = try makeTempDir("R2Item5")
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageStore = LocalImageStore(baseDirectoryURL: dir)
        // Store a red image under "a.png" directly in Images/
        let redURL = dir.appendingPathComponent("Images/a.png")
        try FileManager.default.createDirectory(at: redURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makePNG(colorHex: 0xFF0000).write(to: redURL)

        // Store a blue image at a relative/separate file path whose path string is also "a.png" via temp file
        let blueFile = dir.appendingPathComponent("a.png")
        try makePNG(colorHex: 0x0000FF).write(to: blueFile)

        let embedRef = PaperImageReference(displayName: "a.png", assetID: nil, filePath: nil)
        let pathRef = PaperImageReference(displayName: "a.png", assetID: nil, filePath: "a.png")
        #expect(embedRef.lookupKey != pathRef.lookupKey)

        // Backward compatibility: legacy archive with untyped key "a.png" still resolves!
        let legacyPaperID = UUID()
        let legacyDir = dir.appendingPathComponent("PinnedPapers/Images/\(legacyPaperID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try makePNG(colorHex: 0x00FF00).write(to: legacyDir.appendingPathComponent("img-0.png"))
        let legacyPaper = PinnedPaper(
            id: legacyPaperID,
            markdown: "![[a.png]]",
            style: .receipt,
            origin: .zero,
            rotationDegrees: 0,
            imageFiles: ["a.png": "img-0.png"]
        )
        let store = PinnedPaperStore(baseDirectoryURL: dir)
        #expect(store.imageResolver(for: legacyPaper)(embedRef) != nil)
    }

    // MARK: - R2 #6: Per-share temp file tracking — 2nd share never deletes 1st share's in-flight file, late callback never deletes 2nd

    @Test func r2_item6_perShareTempFilesDoNotInterfereAcrossConsecutiveShares() throws {
        let dir = try makeTempDir("R2Item6")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.R2Item6.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: Round2SleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: Round2LaunchAtLoginStub()
        )
        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir),
            allowsWindowPresentation: false
        )

        let file1 = dir.appendingPathComponent("share-1.png")
        let file2 = dir.appendingPathComponent("share-2.png")
        try Data([1, 2, 3]).write(to: file1)
        try Data([4, 5, 6]).write(to: file2)

        let service1 = NSSharingService(title: "S1", image: NSImage(), alternateImage: nil, handler: {})
        let service2 = NSSharingService(title: "S2", image: NSImage(), alternateImage: nil, handler: {})

        // Share 1 opens picker and chooses service1 -> moves file1 to in-flight tracking
        preview.setActiveShareTempURLForTesting(file1)
        preview.sharingServicePicker(NSSharingServicePicker(items: [file1]), didChoose: service1)
        #expect(FileManager.default.fileExists(atPath: file1.path))

        // Share 2 starts while Share 1 is still in-flight -> MUST NOT delete file1!
        preview.setActiveShareTempURLForTesting(file2)
        preview.sharingServicePicker(NSSharingServicePicker(items: [file2]), didChoose: service2)
        #expect(FileManager.default.fileExists(atPath: file1.path))
        #expect(FileManager.default.fileExists(atPath: file2.path))

        // Late failure callback from service1 deletes ONLY file1, leaving file2 completely intact!
        preview.sharingService(service1, didFailToShareItems: [file1], error: NSError(domain: "test", code: 1))
        #expect(!FileManager.default.fileExists(atPath: file1.path))
        #expect(FileManager.default.fileExists(atPath: file2.path))
    }

    // MARK: - R2 #7: Revealing right-edge panel (hover/click handle) dismisses active print preview

    @Test func r2_item7_revealEdgeDockedPanelDismissesActivePreview() throws {
        let dir = try makeTempDir("R2Item7")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.R2Item7.\(UUID().uuidString)"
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
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 贴边展开取消预览")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: Round2SleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: Round2LaunchAtLoginStub()
        )
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { NSPoint(x: 1510, y: 500) },
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false }
        )
        controller.goalStore.markOpenedTodayForTesting()
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        controller.setPinned(true, animated: false)
        controller.dockFloatingWindowToRightEdge(displayID: display.displayID, verticalCenterRatio: 0.5, animated: false)
        controller.revealEdgeDockedPanel(animated: false, activate: true)
        controller.shareCurrentNote()
        #expect(controller.printPreviewController.isPresenting)

        // Hover/click handle -> revealEdgeDockedPanel must cancel print preview first!
        controller.revealEdgeDockedPanel(animated: false, activate: false)
        #expect(!controller.printPreviewController.isPresenting)
    }

    // MARK: - R2 #8: Immediate Esc after Share cancels in-flight export and prevents stale picker/toast

    @Test func r2_item8_dismissImmediatelyCancelsInFlightExportAndInvalidatesSession() async throws {
        let dir = try makeTempDir("R2Item8")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.R2Item8.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: Round2SleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: Round2LaunchAtLoginStub()
        )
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
        preview.present(markdown: "# 马上按Esc\n正文", on: display)
        let tokenBefore = preview.sessionTokenForTesting

        // Trigger async share export, then immediately dismiss (simulating Esc)
        preview.triggerShareExportForTesting()
        preview.dismiss(animated: true)

        #expect(preview.sessionTokenForTesting != tokenBefore)
        #expect(!preview.hasInFlightExportTaskForTesting)
        try await Task.sleep(for: .milliseconds(80))
        // Session remained dismissed and no stale toast/picker fired after Esc
        #expect(!preview.isPresenting)
        #expect(preview.lastToastMessageForTesting == nil)
    }
}
