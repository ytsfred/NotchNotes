import AppKit
import Foundation
import MarkdownEngine
import XCTest
@testable import NotchNotes

@MainActor
final class NoteStoreTests: XCTestCase {
    func testPersistsNotesSelectionAndReadableTitles() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("# Project log\nFirst entry")
        store.updateSelection(
            for: store.activeTabID,
            range: NSRange(location: 4, length: 3)
        )
        XCTAssertEqual(store.title(for: store.activeTabID), "Project log")

        let firstTabID = store.activeTabID
        store.addTab()
        store.updateText("- [ ] Follow up")
        store.flush()

        let restored = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        XCTAssertEqual(restored.tabs.count, 2)
        XCTAssertEqual(restored.text, "- [ ] Follow up")
        XCTAssertEqual(restored.title(for: firstTabID), "Project log")
        XCTAssertEqual(
            restored.selectionRange(for: firstTabID),
            NSRange(location: 4, length: 3)
        )
    }

    func testTerminationFlushPersistsEditsAfterTheRevocationAlert() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }
        let store = NoteStore(defaults: environment.defaults, archiveURL: environment.archiveURL)
        let settings = AppSettingsStore(defaults: environment.defaults, sleepDisabledState: { false })
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: environment.defaults),
            startsEventMonitoring: false,
            pointerLocationProvider: { .zero },
            pressedMouseButtonsProvider: { 0 }
        )
        store.updateText("Before permission change")
        settings.onRevocationNotice?()
        XCTAssertEqual(NoteStore(defaults: environment.defaults, archiveURL: environment.archiveURL).text, "Before permission change")
        store.updateText("Last edit before quit")
        controller.flush()
        XCTAssertEqual(NoteStore(defaults: environment.defaults, archiveURL: environment.archiveURL).text, "Last edit before quit")
    }

    func testDeletedNoteCanBeRestoredWithoutLosingContent() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("Keep this note")
        let originalID = store.activeTabID
        store.addTab()

        store.selectTab(originalID)
        store.removeActiveTab()
        XCTAssertTrue(store.canRestoreDeletedNote)
        XCTAssertFalse(store.tabs.contains(where: { $0.id == originalID }))

        store.restoreLastDeletedTab()
        XCTAssertFalse(store.canRestoreDeletedNote)
        XCTAssertEqual(store.activeTabID, originalID)
        XCTAssertEqual(store.text, "Keep this note")
    }

    func testDeletingInactiveNoteKeepsCurrentNoteActive() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        let firstID = store.activeTabID
        store.addTab()
        let activeID = store.activeTabID

        store.removeTab(firstID)

        XCTAssertEqual(store.activeTabID, activeID)
        XCTAssertFalse(store.tabs.contains(where: { $0.id == firstID }))
        XCTAssertTrue(store.canRestoreDeletedNote)
    }

    func testArchiveRecoversNotesWhenDefaultsDataIsMissing() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("Recovery copy")
        store.flush()

        environment.defaults.removeObject(forKey: "notchNotes.tabs.v1")
        environment.defaults.removeObject(forKey: "notchNotes.archive.v2")
        environment.defaults.removeObject(forKey: "notchNotes.activeTabID")

        let recovered = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        XCTAssertEqual(recovered.text, "Recovery copy")
    }

    func testTitlePrefersFirstATXHeaderAfterBodyAndSkipsCodeBlocks() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )

        store.updateText(
            """
            Quick scratchpad note before any heading
            ```python
            # Comment inside backtick code fence
            x = 42
            ```
            ~~~sh
            # Comment inside tilde code fence
            ~~~
            ## **Release** *Plan* `v2` [[Roadmap|550E8400-E29B-41D4-A716-446655440000]] ##
            Body line
            """
        )
        XCTAssertEqual(
            store.title(for: store.activeTabID),
            "Release Plan v2 [[Roadmap]]"
        )

        store.updateText("# Learn C#\nNotes on sharp")
        XCTAssertEqual(store.title(for: store.activeTabID), "Learn C#")

        store.updateText("#hashtag\n#### Deep Section")
        XCTAssertEqual(store.title(for: store.activeTabID), "Deep Section")
    }

    func testTitleFallsBackWhenNoATXHeaderOrWhenHeaderIsEmpty() throws {
        let environment = try makeEnvironment()
        defer { environment.cleanUp() }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )

        XCTAssertEqual(store.title(for: store.activeTabID), "Untitled 1")

        store.updateText("#   \n## ###\n")
        XCTAssertEqual(store.title(for: store.activeTabID), "Untitled 1")

        store.updateText("# \n1. Check [[Invoice|12345678-1234-1234-1234-1234567890AB]]")
        XCTAssertEqual(store.title(for: store.activeTabID), "Check [[Invoice]]")

        store.updateText(
            """
            ```
            # Ignored code comment
            ```
            > - [x] Ship universal CLI binary
            """
        )
        XCTAssertEqual(store.title(for: store.activeTabID), "Ship universal CLI binary")

        store.addTab()
        XCTAssertEqual(store.title(for: store.activeTabID), "Untitled 2")

        let longTitle = "# " + String(repeating: "A", count: 50)
        store.updateText(longTitle)
        let truncated = store.title(for: store.activeTabID)
        XCTAssertEqual(truncated.count, 42)
        XCTAssertTrue(truncated.hasSuffix("…"))
    }

    func testSwitchStorageDirectoryMigratesCurrentNotesAndResetRestoresDefaultSafely() throws {
        let environment = try makeEnvironment()
        let customDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesCustom-\(UUID().uuidString)", isDirectory: true)
        defer {
            environment.cleanUp()
            try? FileManager.default.removeItem(at: customDir)
        }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("# Original Location Note\nKeep safe")
        let firstID = store.activeTabID
        store.addTab(text: "# Second Note", select: false)
        store.flush()
        XCTAssertFalse(store.isUsingCustomStorageDirectory)

        // Switching to a brand-new folder migrates current notes and preserves original file.
        let migrateResult = try store.switchStorageDirectory(to: customDir)
        XCTAssertEqual(
            migrateResult,
            .migratedCurrentNotes(directoryURL: customDir.standardizedFileURL, noteCount: 2)
        )
        XCTAssertTrue(store.isUsingCustomStorageDirectory)
        XCTAssertEqual(store.storageDirectoryURL, customDir.standardizedFileURL)
        XCTAssertEqual(
            NoteStorage.customDataDirectoryURL(in: environment.defaults),
            customDir.standardizedFileURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: customDir.appendingPathComponent("notes.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: environment.archiveURL.path))

        // Edits now write to the custom directory.
        store.updateText("# Edited In Custom Folder", for: firstID)
        store.flush()

        // Re-initializing NoteStore with defaults only resolves the custom directory automatically.
        let relaunched = NoteStore(defaults: environment.defaults)
        XCTAssertTrue(relaunched.isUsingCustomStorageDirectory)
        XCTAssertEqual(relaunched.storageDirectoryURL, customDir.standardizedFileURL)
        XCTAssertEqual(relaunched.tabs.count, 2)
        XCTAssertEqual(relaunched.tabs.first(where: { $0.id == firstID })?.text, "# Edited In Custom Folder")

        // Switching to the same directory is a no-op.
        let unchanged = try relaunched.switchStorageDirectory(to: customDir)
        XCTAssertEqual(unchanged, .unchanged(directoryURL: customDir.standardizedFileURL))

        // Resetting to default loads existing notes in default directory without overwriting custom folder!
        let resetResult = try relaunched.resetStorageDirectoryToDefault(defaultDirectoryURL: environment.directory)
        XCTAssertEqual(
            resetResult,
            .loadedExistingNotes(
                directoryURL: environment.directory.standardizedFileURL,
                noteCount: 2,
                previousDirectoryURL: customDir.standardizedFileURL
            )
        )
        XCTAssertFalse(relaunched.isUsingCustomStorageDirectory)
        XCTAssertNil(NoteStorage.customDataDirectoryURL(in: environment.defaults))
        XCTAssertEqual(relaunched.tabs.first(where: { $0.id == firstID })?.text, "# Original Location Note\nKeep safe")

        // Verify custom folder's newer edits remained completely intact on disk.
        let customArchive = try NoteStorage.readArchiveSnapshot(at: customDir.appendingPathComponent("notes.json"))
        XCTAssertEqual(
            customArchive.tabs.first(where: { $0.id == firstID })?.text,
            "# Edited In Custom Folder"
        )
    }

    func testSwitchStorageDirectoryLoadsExistingNotesWithoutOverwritingNewerDefaultsSnapshot() throws {
        let environment = try makeEnvironment()
        let existingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesExisting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        defer {
            environment.cleanUp()
            try? FileManager.default.removeItem(at: existingDir)
        }

        // Seed existingDir with an older savedAt timestamp than the current store.
        let existingTab = NoteTab(text: "# Synced From Another Mac\nImportant")
        let olderDate = Date().addingTimeInterval(-3600)
        let existingSnapshot = PersistedNotes(tabs: [existingTab], activeTabID: existingTab.id, savedAt: olderDate)
        let existingData = try JSONEncoder().encode(existingSnapshot)
        let existingArchiveURL = existingDir.appendingPathComponent("notes.json")
        try existingData.write(to: existingArchiveURL, options: .atomic)

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("# Current Local Note")
        store.flush()

        let result = try store.switchStorageDirectory(to: existingDir)
        XCTAssertEqual(
            result,
            .loadedExistingNotes(
                directoryURL: existingDir.standardizedFileURL,
                noteCount: 1,
                previousDirectoryURL: environment.directory.standardizedFileURL
            )
        )
        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.text, "# Synced From Another Mac\nImportant")

        // Relaunching after switching must still load existingDir's notes, not stale local defaults.
        let relaunched = NoteStore(defaults: environment.defaults)
        XCTAssertEqual(relaunched.text, "# Synced From Another Mac\nImportant")

        // Original directory's notes remain safely saved on disk.
        let previousSnapshot = try NoteStorage.readArchiveSnapshot(at: environment.archiveURL)
        XCTAssertEqual(previousSnapshot.tabs.first?.text, "# Current Local Note")
    }

    func testSwitchStorageDirectoryRejectsInvalidUnwritableAndCorruptedTargetsWithoutDataLoss() throws {
        let environment = try makeEnvironment()
        let scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesErrors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        defer {
            // Restore permissions before cleanup.
            let readOnlyDir = scratchRoot.appendingPathComponent("readonly", isDirectory: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            environment.cleanUp()
            try? FileManager.default.removeItem(at: scratchRoot)
        }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        store.updateText("# Must Survive Errors")
        store.flush()

        // 1. Target path is a regular file, not a directory.
        let regularFile = scratchRoot.appendingPathComponent("not-a-folder.txt")
        try Data("hello".utf8).write(to: regularFile)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: regularFile)) { error in
            XCTAssertEqual(error as? StorageDirectoryError, .notADirectory(regularFile.standardizedFileURL.path))
        }
        XCTAssertEqual(store.storageDirectoryURL, environment.directory.standardizedFileURL)
        XCTAssertEqual(store.text, "# Must Survive Errors")

        // 2. Target directory is read-only (not writable).
        let readOnlyDir = scratchRoot.appendingPathComponent("readonly", isDirectory: true)
        try FileManager.default.createDirectory(
            at: readOnlyDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o555]
        )
        XCTAssertThrowsError(try store.switchStorageDirectory(to: readOnlyDir)) { error in
            XCTAssertEqual(error as? StorageDirectoryError, .notWritable(readOnlyDir.standardizedFileURL.path))
        }
        XCTAssertEqual(store.storageDirectoryURL, environment.directory.standardizedFileURL)
        XCTAssertFalse(store.isUsingCustomStorageDirectory)

        // 3. Target directory contains a corrupted notes.json -> must fail and NOT overwrite it.
        let corruptDir = scratchRoot.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptArchive = corruptDir.appendingPathComponent("notes.json")
        let corruptBytes = Data("{ not valid json".utf8)
        try corruptBytes.write(to: corruptArchive)

        XCTAssertThrowsError(try store.switchStorageDirectory(to: corruptDir)) { error in
            XCTAssertEqual(error as? StorageDirectoryError, .corruptedArchive(corruptArchive.standardizedFileURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: corruptArchive), corruptBytes)
        XCTAssertEqual(store.storageDirectoryURL, environment.directory.standardizedFileURL)
        XCTAssertEqual(store.text, "# Must Survive Errors")
    }

    func testSwitchStorageDirectoryMigratesImagesAcrossChainedCustomDirectoriesAndSurvivesRestart() throws {
        let environment = try makeEnvironment()
        let customA = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesImgA-\(UUID().uuidString)", isDirectory: true)
        let customB = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesImgB-\(UUID().uuidString)", isDirectory: true)
        defer {
            environment.cleanUp()
            try? FileManager.default.removeItem(at: customA)
            try? FileManager.default.removeItem(at: customB)
        }

        let store = NoteStore(
            defaults: environment.defaults,
            archiveURL: environment.archiveURL
        )
        let imageStore = LocalImageStore(baseDirectoryURL: environment.directory)
        store.onStorageDirectoryChanged = { newDir in
            imageStore.updateBaseDirectory(newDir)
        }

        // Default -> Custom A
        _ = try store.switchStorageDirectory(to: customA)

        // Create a valid 2x2 PNG and save it into Custom A/Images.
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let markdownRef = try XCTUnwrap(imageStore.saveImageData(pngData, name: "diagram"))

        // Extract UUID from "![[diagram|<uuid>]]".
        let uuidString = try XCTUnwrap(
            markdownRef.split(separator: "|").last?.replacingOccurrences(of: "]]", with: "")
        )
        store.updateText("# With Image\n\(markdownRef)")
        store.flush()

        // Custom A -> Custom B (empty): must migrate Images/ + manifest.json.
        let migrateResult = try store.switchStorageDirectory(to: customB)
        XCTAssertEqual(
            migrateResult,
            .migratedCurrentNotes(directoryURL: customB.standardizedFileURL, noteCount: 1)
        )

        // Simulate full app restart pointing only at Custom B.
        let restartedImageStore = LocalImageStore(baseDirectoryURL: customB)
        let request = EmbeddedImageRequest(name: "diagram", id: uuidString)
        let storedURL = try XCTUnwrap(restartedImageStore.storedFileURL(for: request))
        XCTAssertTrue(
            storedURL.resolvingSymlinksInPath().path.hasPrefix(
                customB.appendingPathComponent("Images", isDirectory: true).resolvingSymlinksInPath().path
            )
        )
        XCTAssertNotNil(restartedImageStore.image(for: request))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: customB.appendingPathComponent("Images/manifest.json").path
            )
        )
    }

    func testPinningReordersTabProtectsAgainstDeletionAndPersistsAcrossReload() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }

        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.updateText("# First")
        let second = store.addTab(text: "# Second", select: false)
        let third = store.addTab(text: "# Third", select: false)

        store.togglePinned(third.id)
        XCTAssertTrue(store.isPinned(third.id))
        XCTAssertEqual(store.tabs.first?.id, third.id)

        store.togglePinned(second.id)
        XCTAssertEqual(store.tabs.prefix(2).map(\.id), [third.id, second.id])

        // Pinned notes cannot be deleted accidentally via default removeTab.
        store.removeTab(third.id)
        XCTAssertEqual(store.tabs.count, 3)

        store.flush(waitForDisk: true)
        let reloaded = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        XCTAssertEqual(reloaded.tabs.prefix(2).map(\.id), [third.id, second.id])
        XCTAssertTrue(reloaded.isPinned(third.id))
        XCTAssertTrue(reloaded.isPinned(second.id))

        reloaded.setPinned(false, for: third.id)
        XCTAssertFalse(reloaded.isPinned(third.id))
        XCTAssertEqual(reloaded.tabs.first?.id, second.id)

        reloaded.removeTab(third.id)
        XCTAssertEqual(reloaded.tabs.count, 2)
    }

    func testLegacyNoteTabWithoutIsPinnedDecodesAsUnpinned() throws {
        let legacyJSON = """
        {"id":"11111111-1111-1111-1111-111111111111","text":"# Legacy","createdAt":0}
        """
        let decoded = try JSONDecoder().decode(NoteTab.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.text, "# Legacy")
        XCTAssertFalse(decoded.isPinned)
    }

    func testSwitchAbortsWhenSourceCannotSave() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let original = try Data(contentsOf: env.archiveURL)
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        store.updateText("unsaved")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: env.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: env.directory.path) }
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target, allowMissingSource: true))
        XCTAssertEqual(try Data(contentsOf: env.archiveURL), original)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: env.directory.path)
        store.flush()
        XCTAssertEqual(try NoteStorage.readArchiveSnapshot(at: env.archiveURL).tabs.first?.text, "unsaved")
    }

    func testMigrationRollsBackOnSecondImageConflict() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        for dir in [env.directory, target] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("Images"), withIntermediateDirectories: true)
        }
        let original = try Data(contentsOf: env.archiveURL)
        for name in ["a.png", "b.png"] {
            try Data(name.utf8).write(to: env.directory.appendingPathComponent("Images/" + name))
        }
        let existing = target.appendingPathComponent("Images/b.png")
        try Data("keep".utf8).write(to: existing)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: env.archiveURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("Images/a.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("notes.json").path))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
    }

    func testMigrationNotesWriteFailureAndRetryRefreshesPapers() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        let pins = PinnedPaperStore(baseDirectoryURL: env.directory)
        let paper = try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "old", style: .warm), origin: .zero, rotationDegrees: 0)
        let blocker = target.appendingPathComponent("notes.json")
        store.onWillMigrateStorageDirectory = { _, destination in
            try pins.prepareMigration(to: destination)
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        }
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("pinned-papers.json").path))
        try FileManager.default.removeItem(at: blocker)
        try pins.removeOrThrow(id: paper.id)
        try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "new", style: .warm), origin: .zero, rotationDegrees: 0)
        store.onWillMigrateStorageDirectory = { _, destination in try pins.prepareMigration(to: destination) }
        try store.switchStorageDirectory(to: target)
        XCTAssertEqual(PinnedPaperStore(baseDirectoryURL: target).papers.map(\.markdown), ["new"])
    }

    func testInterruptedMigrationBeforeCommitRetriesWithLatestPaper() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        let pins = PinnedPaperStore(baseDirectoryURL: env.directory)
        let paper = try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "old", style: .warm), origin: .zero, rotationDegrees: 0)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let migration = try StorageMigration(destination: target, defaults: env.defaults)
        try pins.prepareMigration(to: migration.staging)
        let path = "pinned-papers.json"
        try FileManager.default.linkItem(at: migration.staging.appendingPathComponent(path), to: target.appendingPathComponent(path))
        // Simulate process exit between publishing the paper and committing notes.json.
        try pins.removeOrThrow(id: paper.id)
        try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "new", style: .warm), origin: .zero, rotationDegrees: 0)
        let restarted = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        restarted.onWillMigrateStorageDirectory = { _, destination in try pins.prepareMigration(to: destination) }
        try restarted.switchStorageDirectory(to: target)
        XCTAssertEqual(PinnedPaperStore(baseDirectoryURL: target).papers.map(\.markdown), ["new"])
    }

    func testMigrationRejectsDamagedPaperArchiveEvenAfterLoading() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let pins = PinnedPaperStore(baseDirectoryURL: env.directory)
        let archive = env.directory.appendingPathComponent("pinned-papers.json")
        try Data("broken".utf8).write(to: archive)
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        store.onWillMigrateStorageDirectory = { _, stage in try pins.prepareMigration(to: stage) }
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target)) {
            XCTAssertTrue($0.localizedDescription.contains("pinned-papers.json"))
        }
        XCTAssertEqual(try Data(contentsOf: archive), Data("broken".utf8))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
    }

    func testMigrationImageReadFailureThenRetryWithMissingReference() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.updateText("![[missing.png]]")
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        let fm = FileManager.default
        let images = env.directory.appendingPathComponent("Images")
        try fm.createDirectory(at: images, withIntermediateDirectories: true)
        let second = images.appendingPathComponent("b.png")
        try Data([1]).write(to: images.appendingPathComponent("a.png"))
        try Data([2]).write(to: second)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: second.path)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("Images/a.png").path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: second.path)
        try store.switchStorageDirectory(to: target)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Images/b.png")), Data([2]))
        XCTAssertEqual(store.text, "![[missing.png]]")
    }

    func testSwitchPreservesExternallyChangedSource() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        let note = NoteTab(text: "external update")
        let external = PersistedNotes(tabs: [note], activeTabID: note.id, savedAt: Date().addingTimeInterval(10))
        let bytes = try JSONEncoder().encode(external)
        try bytes.write(to: env.archiveURL)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target)) {
            XCTAssertFalse($0.localizedDescription.contains("重新加载"))
        }
        store.flush()
        XCTAssertEqual(try Data(contentsOf: env.archiveURL), bytes)
    }

    func testActiveMigrationNeverRollsBackOnReturn() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let source = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        source.flush()
        let target = env.directory.appendingPathExtension("B")
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let migration = try StorageMigration(destination: target, defaults: env.defaults)
        let stage = migration.staging
        try FileManager.default.copyItem(at: env.archiveURL, to: stage.appendingPathComponent("notes.json"))
        let pins = PinnedPaperStore(baseDirectoryURL: stage)
        try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "keep", style: .warm), origin: .zero, rotationDegrees: 0)
        try FileManager.default.createDirectory(at: stage.appendingPathComponent("Images"), withIntermediateDirectories: true)
        try Data([42]).write(to: stage.appendingPathComponent("Images/a.png"))
        try migration.publish()
        NoteStorage.setCustomDataDirectoryURL(target, in: env.defaults, synchronize: true)
        // Relaunch after remembering B but before clearing the migration marker.
        let restarted = NoteStore(defaults: env.defaults)
        restarted.updateText("edited in B")
        restarted.flush()
        try restarted.switchStorageDirectory(to: env.directory)
        try restarted.switchStorageDirectory(to: target)
        XCTAssertEqual(restarted.text, "edited in B")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Images/a.png")), Data([42]))
        XCTAssertEqual(PinnedPaperStore(baseDirectoryURL: target).papers.first?.markdown, "keep")
    }

    func testRecoveryCannotUnpublishSelectedDirectory() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        let migration = try StorageMigration(destination: env.directory, defaults: env.defaults)
        let bytes = Data("selected".utf8)
        try bytes.write(to: migration.staging.appendingPathComponent("notes.json"))
        try migration.publish()
        NoteStorage.setCustomDataDirectoryURL(env.directory, in: env.defaults, synchronize: true)
        try StorageMigration.recover(in: env.directory, defaults: env.defaults)
        XCTAssertEqual(try Data(contentsOf: env.archiveURL), bytes)
    }

    func testExFATPublishRollbackAndRetry() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let fm = FileManager.default
        let root = ProcessInfo.processInfo.environment["NOTCH_MIGRATION_TEST_VOLUME"].map { URL(fileURLWithPath: $0) } ?? fm.temporaryDirectory
        let target = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: target) }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.updateText("portable")
        store.flush()
        let pins = PinnedPaperStore(baseDirectoryURL: env.directory)
        try pins.pinOrThrow(snapshot: PaperSnapshot(markdown: "slip", style: .warm), origin: .zero, rotationDegrees: 0)
        store.onWillMigrateStorageDirectory = { _, stage in try pins.prepareMigration(to: stage) }
        for dir in [env.directory, target] {
            try fm.createDirectory(at: dir.appendingPathComponent("Images"), withIntermediateDirectories: true)
        }
        for name in ["a.png", "b.png"] {
            try Data([1]).write(to: env.directory.appendingPathComponent("Images/" + name))
        }
        let existing = target.appendingPathComponent("Images/b.png")
        try Data([2]).write(to: existing)
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(try Data(contentsOf: existing), Data([2]))
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("Images/a.png").path))
        try fm.removeItem(at: existing)
        XCTAssertNoThrow(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(try NoteStorage.readArchiveSnapshot(at: target.appendingPathComponent("notes.json")).tabs.first?.text, "portable")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Images/a.png")), Data([1]))
        XCTAssertEqual(PinnedPaperStore(baseDirectoryURL: target).papers.first?.markdown, "slip")
    }

    func testHiddenImageMetadataIsIgnored() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        for dir in [env.directory, target] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("Images"), withIntermediateDirectories: true)
            try Data(dir.path.utf8).write(to: dir.appendingPathComponent("Images/.DS_Store"))
        }
        XCTAssertNoThrow(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Images/.DS_Store")), Data(target.path.utf8))
    }

    func testSymlinkedImageDirectoryMigrates() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        let actual = env.directory.appendingPathComponent("actual")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try Data([1]).write(to: actual.appendingPathComponent("a.png"))
        try FileManager.default.createSymbolicLink(at: env.directory.appendingPathComponent("Images"), withDestinationURL: actual)
        XCTAssertNoThrow(try store.switchStorageDirectory(to: target))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Images/a.png")), Data([1]))
    }

    func testMissingSourceRequiresConfirmation() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.removeItem(at: env.directory)
        store.updateText("memory")
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target)) {
            XCTAssertTrue($0 is MissingStorageDirectory)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.directory.path))
        XCTAssertEqual(store.archiveURL, env.archiveURL)
    }

    func testOfflineDestinationRetainsPendingRecovery() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let fm = FileManager.default
        try fm.createDirectory(at: env.directory, withIntermediateDirectories: true)
        let migration = try StorageMigration(destination: env.directory, defaults: env.defaults)
        let path = "pinned-papers.json"
        try Data("stale".utf8).write(to: migration.staging.appendingPathComponent(path))
        try fm.linkItem(at: migration.staging.appendingPathComponent(path), to: env.directory.appendingPathComponent(path))
        let offline = env.directory.appendingPathExtension("offline")
        defer { try? fm.removeItem(at: offline) }
        try fm.moveItem(at: env.directory, to: offline)
        try? StorageMigration.recover(in: env.directory, defaults: env.defaults)
        try fm.moveItem(at: offline, to: env.directory)
        try StorageMigration.recover(in: env.directory, defaults: env.defaults)
        XCTAssertFalse(fm.fileExists(atPath: env.directory.appendingPathComponent(path).path))
        XCTAssertFalse(fm.fileExists(atPath: migration.staging.path))
    }

    func testMissingSourceConfirmationSavesMemoryOnlyAndProtectsExistingNotes() throws {
        let env = try makeEnvironment()
        defer { env.cleanUp() }
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.flush()
        let target = env.directory.appendingPathExtension("new")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: target) }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let existing = target.appendingPathComponent("notes.json")
        try fm.copyItem(at: env.archiveURL, to: existing)
        let original = try Data(contentsOf: existing)
        try fm.removeItem(at: env.directory)
        store.updateText("recover this")
        store.onWillMigrateStorageDirectory = { _, _ in XCTFail("Do not read offline pinned papers") }
        XCTAssertThrowsError(try store.switchStorageDirectory(to: target, allowMissingSource: true))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(store.text, "recover this")
        try fm.removeItem(at: existing)
        try store.resetStorageDirectoryToDefault(defaultDirectoryURL: target, allowMissingSource: true)
        XCTAssertEqual(try NoteStorage.readArchiveSnapshot(at: existing).tabs.first?.text, "recover this")
        XCTAssertFalse(fm.fileExists(atPath: env.directory.path))
    }

    private func makeEnvironment() throws -> TestEnvironment {
        let suiteName = "NoteStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesTests-\(UUID().uuidString)", isDirectory: true)
        return TestEnvironment(
            suiteName: suiteName,
            defaults: defaults,
            directory: directory,
            archiveURL: directory.appendingPathComponent("notes.json")
        )
    }
}

private struct TestEnvironment {
    let suiteName: String
    let defaults: UserDefaults
    let directory: URL
    let archiveURL: URL

    func cleanUp() {
        defaults.removeTestSuiteAndPlist(named: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}
