import AppKit
import MarkdownEngine
import SwiftUI
import Testing
@testable import NotchNotes

private final class ReviewFixLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@Suite(.serialized)
@MainActor
struct ReviewFixesReproductionTests {
    private struct TempEnv {
        let dir: URL
        let archiveURL: URL
        let suite: String
        let defaults: UserDefaults
        let cleanup: () -> Void
    }

    private func makeTempEnv(prefix: String = "ReviewFixes") throws -> TempEnv {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.\(prefix).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return TempEnv(
            dir: dir,
            archiveURL: dir.appendingPathComponent("notes.json"),
            suite: suite,
            defaults: defaults,
            cleanup: {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }
        )
    }

    private func writeValidGoalJSON(in dir: URL, todo: String = "重要旧待办") throws -> URL {
        let payload: [String: Any] = [
            "version": 1,
            "goal": "保留目标",
            "todos": [
                ["id": UUID().uuidString, "text": todo, "isDone": false]
            ],
            "updatedAt": Date().timeIntervalSinceReferenceDate
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let url = dir.appendingPathComponent(LegacyDataMigrator.goalArchiveFileName)
        try data.write(to: url)
        return url
    }

    private func makeSolidPNGData(width: Int = 24, height: Int = 24) throws -> Data {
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
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - Review #1: Corrupted notes.json must NEVER be overwritten by migration or ordinary save without backup

    @Test func corruptedNotesArchiveBlocksMigrationAndOrdinarySavePreservesOriginalBackup() throws {
        let env = try makeTempEnv(prefix: "Review1")
        defer { env.cleanup() }

        // Real startup sequence:
        // 1. notes.json is truncated/corrupted but still contains recoverable "KEEP ME" bytes; defaults has no copy.
        let corruptedBytes = Data("{\"tabs\":[{\"id\":\"00000000-0000-0000-0000-000000000001\",\"text\":\"KEEP ME".utf8)
        try corruptedBytes.write(to: env.archiveURL)
        let goalURL = try writeValidGoalJSON(in: env.dir, todo: "不能丢的待办")

        // 2. App launches: NoteStore initializes, then NotchPanelController runs LegacyDataMigrator.migrateAllIfNeeded.
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let settings = AppSettingsStore(defaults: env.defaults, launchAtLoginController: ReviewFixLaunchAtLoginStub())
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: env.defaults),
            startsIPCServer: false,
            startsEventMonitoring: false
        )
        defer { controller.flush() }

        // Migration MUST NOT overwrite corrupted notes.json and MUST NOT rename goal.json.
        let afterMigrationBytes = try Data(contentsOf: env.archiveURL)
        #expect(afterMigrationBytes == corruptedBytes, "Corrupted notes.json must remain byte-for-byte intact after failed migration")
        #expect(FileManager.default.fileExists(atPath: goalURL.path), "goal.json must not be retired when notes.json is unreadable")
        #expect(!store.tabs.contains { $0.text.contains("不能丢的待办") }, "Failed migration must not leave migrated tab in memory")

        // 3. Later, user types something in the fallback blank page and triggers an ordinary save.
        store.updateText("用户随后写的新笔记")
        store.flush(waitForDisk: true)

        // The original corrupted bytes ("KEEP ME") MUST still be preserved on disk (either untouched or in a backup file).
        let filesInDir = try FileManager.default.contentsOfDirectory(at: env.dir, includingPropertiesForKeys: nil)
        let matchingBackup = filesInDir.first { url in
            url.lastPathComponent != "notes.json"
                && url.lastPathComponent.hasPrefix("notes.json.corrupted")
                && (try? Data(contentsOf: url)) == corruptedBytes
        }
        let archiveStillHasCorrupted = (try? Data(contentsOf: env.archiveURL)) == corruptedBytes
        #expect(
            matchingBackup != nil || archiveStillHasCorrupted,
            "Ordinary save overwrote corrupted notes.json without keeping an intact backup of the original bytes"
        )
    }

    // MARK: - Review #2: Migration must lock, re-read latest disk + defaults, merge, and never drop concurrent CLI writes

    @Test func migrationReReadsLatestDiskAndDefaultsUnderSameLockSoConcurrentCLIWriteIsPreserved() throws {
        let env = try makeTempEnv(prefix: "Review2")
        defer { env.cleanup() }

        // 1. Initial archive on disk has "first".
        let firstTab = NoteTab(text: "first")
        let initialSnapshot = PersistedNotes(
            tabs: [firstTab],
            activeTabID: firstTab.id,
            savedAt: Date(timeIntervalSince1970: 1_000)
        )
        let initialData = try JSONEncoder().encode(initialSnapshot)
        try NoteStorage.writeArchiveFileLocked(initialData, to: env.archiveURL)
        NoteStorage.writeDefaultsSnapshot(initialSnapshot, archiveData: initialData, defaults: env.defaults, synchronize: true)

        // 2. App starts and constructs NoteStore (reads ["first"]), BEFORE migration / IPC starts.
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        #expect(store.tabs.map(\.text) == ["first"])

        // 3. Before migration runs, offline CLI appends "CLI note" under exclusive file lock and syncs defaults.
        let cliTab = NoteTab(text: "CLI note")
        try NoteStorage.withExclusiveFileLock(for: env.archiveURL) {
            let latest = try NoteStorage.readArchiveSnapshot(at: env.archiveURL)
            let updated = PersistedNotes(
                tabs: latest.tabs + [cliTab],
                activeTabID: cliTab.id,
                savedAt: Date(timeIntervalSince1970: 1_010)
            )
            let updatedData = try JSONEncoder().encode(updated)
            try updatedData.write(to: env.archiveURL, options: .atomic)
            NoteStorage.writeDefaultsSnapshot(updated, archiveData: updatedData, defaults: env.defaults, synchronize: true)
        }

        // 4. Now migration runs (as in NotchPanelController.init right after NoteStore.init).
        _ = try writeValidGoalJSON(in: env.dir, todo: "迁入待办")
        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: store,
            language: .chinese
        )
        if case .migrated = outcome {} else {
            Issue.record("Expected .migrated, got \(outcome)")
        }

        // Verify disk, defaults, AND in-memory store ALL contain first + CLI note + migrated todo!
        let diskAfter = try NoteStorage.readArchiveSnapshot(at: env.archiveURL)
        #expect(diskAfter.tabs.contains { $0.text == "first" })
        #expect(diskAfter.tabs.contains { $0.text == "CLI note" }, "Concurrent CLI note was clobbered on disk by migration")
        #expect(diskAfter.tabs.contains { $0.text.contains("迁入待办") })

        let defaultsAfter = try #require(NoteStorage.loadLatestSnapshot(defaults: env.defaults, archiveURL: nil))
        #expect(defaultsAfter.tabs.contains { $0.text == "CLI note" }, "Concurrent CLI note was clobbered in defaults by migration")
        #expect(store.tabs.contains { $0.text == "CLI note" }, "In-memory store missed concurrent CLI note after migration")
    }

    // MARK: - Review #3: Legacy pinned paper snapshot-only images must display in migrated note, and fail safely if image missing

    @Test func migratedPinnedPaperRestoresSnapshotOnlyImageIntoImagesDirectoryAndFailsWhenSnapshotMissing() throws {
        // Case A: Snapshot exists ONLY in PinnedPapers/Images/<paperID>/x.png (absent from Images/)
        do {
            let env = try makeTempEnv(prefix: "Review3A")
            defer { env.cleanup() }

            let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
            store.flush(waitForDisk: true)

            let paperID = UUID()
            let assetUUID = UUID()
            let snapshotDir = env.dir
                .appendingPathComponent("PinnedPapers/Images/\(paperID.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
            let snapshotFile = snapshotDir.appendingPathComponent("snap.png")
            let pngBytes = try makeSolidPNGData()
            try pngBytes.write(to: snapshotFile)

            let paperMarkdown = "旧纸条里的图\n![[手绘|\(assetUUID.uuidString)]]"
            let payload: [String: Any] = [
                "version": 1,
                "papers": [[
                    "id": paperID.uuidString,
                    "markdown": paperMarkdown,
                    "imageFiles": ["id:\(assetUUID.uuidString)": "snap.png"]
                ]]
            ]
            let paperURL = env.dir.appendingPathComponent(LegacyDataMigrator.pinnedPapersArchiveFileName)
            try JSONSerialization.data(withJSONObject: payload).write(to: paperURL)

            let outcome = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
                in: env.dir,
                into: store,
                language: .chinese
            )
            if case .migrated = outcome {} else {
                Issue.record("Expected .migrated, got \(outcome)")
            }

            // Migrated note's image embed MUST resolve to a real NSImage in LocalImageStore!
            let imageStore = LocalImageStore(baseDirectoryURL: env.dir)
            let loaded = imageStore.image(for: EmbeddedImageRequest(name: "手绘", id: assetUUID.uuidString, requestedWidth: nil))
            #expect(loaded != nil, "Migrated pinned paper image failed to load from LocalImageStore")
            // Original snapshot must remain untouched as backup.
            #expect(FileManager.default.fileExists(atPath: snapshotFile.path))
        }

        // Case A2: Standard Markdown image ![alt](/deleted/path.png) + bare Obsidian embed ![[sketch.png]]
        do {
            let env = try makeTempEnv(prefix: "Review3A2")
            defer { env.cleanup() }

            let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
            store.flush(waitForDisk: true)

            let paperID = UUID()
            let snapshotDir = env.dir
                .appendingPathComponent("PinnedPapers/Images/\(paperID.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
            let snap1 = snapshotDir.appendingPathComponent("from-path.png")
            let snap2 = snapshotDir.appendingPathComponent("from-embed.png")
            let pngBytes = try makeSolidPNGData()
            try pngBytes.write(to: snap1)
            try pngBytes.write(to: snap2)

            let payload: [String: Any] = [
                "version": 1,
                "papers": [[
                    "id": paperID.uuidString,
                    "markdown": "![架构图](/deleted/arch.png)\n![[草图.png]]",
                    "imageFiles": [
                        "path:/deleted/arch.png": "from-path.png",
                        "embed:草图.png": "from-embed.png"
                    ]
                ]]
            ]
            let paperURL = env.dir.appendingPathComponent(LegacyDataMigrator.pinnedPapersArchiveFileName)
            try JSONSerialization.data(withJSONObject: payload).write(to: paperURL)

            let outcome = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
                in: env.dir,
                into: store,
                language: .chinese
            )
            guard case let .migrated(tabID, _) = outcome else {
                Issue.record("Expected .migrated, got \(outcome)")
                return
            }
            let migratedText = try #require(store.tabs.first { $0.id == tabID }?.text)
            let imageStore = LocalImageStore(baseDirectoryURL: env.dir)

            // Every rewritten ![[name|UUID]] embed in the migrated note must decode to a real NSImage!
            let regex = try NSRegularExpression(pattern: #"!\[\[([^\]\r\n]+)\]\]"#)
            let matches = regex.matches(in: migratedText, range: NSRange(location: 0, length: (migratedText as NSString).length))
            #expect(matches.count == 2)
            for match in matches {
                let inner = (migratedText as NSString).substring(with: match.range(at: 1))
                let ref = try #require(ImageEmbedReference(content: inner))
                #expect(ref.nodeID != nil)
                #expect(imageStore.image(for: ref.providerRequest) != nil, "Rewritten embed \(inner) did not resolve to NSImage")
            }
            #expect(FileManager.default.fileExists(atPath: snap1.path))
            #expect(FileManager.default.fileExists(atPath: snap2.path))
        }

        // Case B: Pinned paper declares an image snapshot whose file is missing/broken -> migration MUST fail and keep archive untouched
        do {
            let env = try makeTempEnv(prefix: "Review3B")
            defer { env.cleanup() }

            let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
            store.flush(waitForDisk: true)

            let paperID = UUID()
            let assetUUID = UUID()
            let payload: [String: Any] = [
                "version": 1,
                "papers": [[
                    "id": paperID.uuidString,
                    "markdown": "缺图纸条\n![[缺失图|\(assetUUID.uuidString)]]",
                    "imageFiles": ["id:\(assetUUID.uuidString)": "missing.png"]
                ]]
            ]
            let paperURL = env.dir.appendingPathComponent(LegacyDataMigrator.pinnedPapersArchiveFileName)
            try JSONSerialization.data(withJSONObject: payload).write(to: paperURL)

            let outcome = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
                in: env.dir,
                into: store,
                language: .chinese
            )
            if case .failed = outcome {} else {
                Issue.record("Expected .failed when snapshot image is missing, got \(outcome)")
            }
            #expect(FileManager.default.fileExists(atPath: paperURL.path), "pinned-papers.json must not be retired when image migration fails")
            #expect(!store.tabs.contains { $0.text.contains("缺图纸条") })
        }
    }

    // MARK: - Review #4: Bottom bar must not cover last line or steal clicks/drags/scroll/typing

    @Test func longNoteLastLineCanScrollAboveBottomBarAndRevealGateRespectsUserInteractions() throws {
        // Part A: Real MarkdownEditorPanel + NSTextView can scroll last line cleanly above the 34pt bottom bar.
        let env = try makeTempEnv(prefix: "Review4")
        defer { env.cleanup() }
        _ = NSApplication.shared

        let lines = (1...30).map { "第 \($0) 行测试正文内容" }.joined(separator: "\n")
        let store = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        store.updateText(lines)
        let settings = AppSettingsStore(defaults: env.defaults, launchAtLoginController: ReviewFixLaunchAtLoginStub())
        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1
        let editor = EditorInteractionState()
        let slash = SlashCommandSession()
        let size = CGSize(width: 480, height: 240)

        let panel = MarkdownEditorPanel(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: env.dir),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: editor,
            slashSession: slash,
            size: size,
            drawerSize: size
        )
        .frame(width: size.width, height: size.height)
        .notchTheme(settings.theme)

        let host = NSHostingView(rootView: panel)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }

        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()

        func findView<T: NSView>(in root: NSView) -> T? {
            if let match = root as? T { return match }
            for sub in root.subviews {
                if let found: T = findView(in: sub) { return found }
            }
            return nil
        }

        let textView: NSTextView = try #require(findView(in: host))
        let scrollView = try #require(textView.enclosingScrollView)
        // Drive the real ClampedScrollView scrollWheel path (refreshes TextKit 2 layout + overscroll).
        let cgScroll = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -2000,
            wheel2: 0,
            wheel3: 0
        ))
        let scrollEvent = try #require(NSEvent(cgEvent: cgScroll))
        scrollView.scrollWheel(with: scrollEvent)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let lastLineBottomInTextView: CGFloat
        if let tlm = textView.textLayoutManager {
            tlm.ensureLayout(for: tlm.documentRange)
            lastLineBottomInTextView = tlm.usageBoundsForTextContainer.maxY + textView.textContainerInset.height
        } else {
            let lm = try #require(textView.layoutManager)
            let tc = try #require(textView.textContainer)
            lm.ensureLayout(for: tc)
            lastLineBottomInTextView = lm.usedRect(for: tc).maxY + textView.textContainerInset.height
        }
        let visibleBottomInTextView = scrollView.contentView.bounds.maxY
        let clearanceBelowLastLine = visibleBottomInTextView - lastLineBottomInTextView
        let barHeight = NotebookContentLayoutMetrics.markdownToolbarHeight + NotebookContentLayoutMetrics.markdownSeparatorHeight
        #expect(
            clearanceBelowLastLine >= barHeight + 6,
            "Last line cannot scroll cleanly above the \(barHeight)pt bottom bar (only \(clearanceBelowLastLine)pt clearance)"
        )

        // Part B: BottomBarRevealGate dwell + drag/click/typing/scroll suppression.
        var now: TimeInterval = 100
        let gate = BottomBarRevealGate(now: { now }, usesScheduledTimers: false)
        #expect(!gate.isVisible)

        // Entering the outer bar zone (25..38pt) while hidden must NOT even start dwell.
        gate.handlePointerEnteredOrMoved(inEntryZone: false, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now += 1.0
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible, "Hovering above the 24pt entry edge must not trigger bottom bar")

        // Entering the 24pt edge must NOT immediately reveal (prevents hijacking clicks on bottom text).
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        #expect(!gate.isVisible, "Bottom bar must wait for dwell delay")

        // Clicking in editor before dwell completes cancels reveal.
        gate.handlePrimaryMouseDownInEditor()
        now += BottomBarRevealMetrics.showDelaySeconds + 0.05
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible, "Click in editor must cancel pending bottom bar reveal")

        // Dragging with primary button held never reveals the bar.
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: true)
        now += BottomBarRevealMetrics.showDelaySeconds + 0.1
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible, "Mouse drag-selection must never reveal bottom bar")

        // Deliberate idle dwell reveals the bar.
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now += BottomBarRevealMetrics.showDelaySeconds + 0.02
        gate.evaluateTimersForTesting()
        #expect(gate.isVisible, "Idle dwell at bottom edge should reveal bottom bar")

        // Typing immediately hides the bar and suppresses reveal during cooldown.
        gate.recordUserTyping(hasMarkedText: false)
        #expect(!gate.isVisible, "Typing must immediately hide bottom bar")
        now += BottomBarRevealMetrics.showDelaySeconds + 0.05
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible, "Bottom bar must remain suppressed shortly after typing")

        // After typing cooldown, deliberate dwell reveals again; scrolling immediately hides it.
        now += BottomBarRevealMetrics.typingSuppressSeconds + 0.1
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now += BottomBarRevealMetrics.showDelaySeconds + 0.02
        gate.evaluateTimersForTesting()
        #expect(gate.isVisible)

        gate.recordUserScrolling()
        #expect(!gate.isVisible, "Scrolling must immediately hide bottom bar")
    }

    @Test func bottomBarRevealsAutomaticallyAfterTypingOrScrollCooldownWhenPointerStaysAtBottom() {
        var now: TimeInterval = 100
        let gate = BottomBarRevealGate(now: { now }, usesScheduledTimers: false)

        // Case A: User finishes typing, then moves pointer to bottom 24pt at +0.2s and stops moving.
        gate.recordUserTyping(hasMarkedText: false)
        now += 0.2
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        #expect(!gate.isVisible)

        // Still inside 1.2s typing suppression -> stays hidden.
        now = 101.0
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible)

        // Suppression expires at 101.2 -> without moving the mouse again, bar must reveal automatically.
        now = 101.25
        gate.evaluateTimersForTesting()
        #expect(gate.isVisible, "Bottom bar must reveal after typing cooldown without extra mouse movement")

        // Case B: User finishes scrolling, moves pointer to bottom 24pt at +0.1s and stops moving.
        now = 200
        gate.recordUserScrolling()
        #expect(!gate.isVisible)
        now = 200.1
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now = 200.3
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible)
        now = 200.5
        gate.evaluateTimersForTesting()
        #expect(gate.isVisible, "Bottom bar must reveal after scroll cooldown without extra mouse movement")

        // Case C: Pointer leaves before cooldown ends -> must NOT reveal after cooldown.
        now = 300
        gate.recordUserScrolling()
        now = 300.1
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now = 300.2
        gate.handlePointerExited()
        now = 301.0
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible)

        // Case D: User starts clicking/dragging before cooldown ends -> cancels pending reveal.
        now = 400
        gate.recordUserScrolling()
        now = 400.1
        gate.handlePointerEnteredOrMoved(inEntryZone: true, inKeepOpenZone: true, isPrimaryMouseDown: false)
        now = 400.2
        gate.handlePrimaryMouseDownInEditor()
        now = 401.0
        gate.evaluateTimersForTesting()
        #expect(!gate.isVisible)
    }

    // MARK: - Review #5: Menu must hide ⌃⌥T when hotkey registration fails, while still allowing menu click to start Pomodoro

    @Test func failedHotkeyRegistrationHidesShortcutInMenuWhileKeepingMenuStartWorking() throws {
        let env = try makeTempEnv(prefix: "Review5")
        defer { env.cleanup() }

        let settings = AppSettingsStore(
            defaults: env.defaults,
            launchAtLoginController: ReviewFixLaunchAtLoginStub()
        )
        settings.language = .chinese

        let timer = FocusTimer(chime: {})
        defer { timer.stop() }

        // 1. Simulate OS refusing RegisterEventHotKey (-9878 / conflict).
        let failingStore = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let failingController = NotchPanelController(
            store: failingStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: env.defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            focusTimer: timer,
            focusHotkeyRegisterBackend: { _, _ in .failed(-9878) }
        )
        defer { failingController.flush() }

        let failingHotkey = try #require(failingController.focusHotkeyControllerForTesting)
        #expect(!failingHotkey.register())
        #expect(!failingHotkey.isRegistered)
        #expect(failingHotkey.registrationFailed)
        #expect(!failingController.isFocusHotkeyAvailable)

        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = settings
        appDelegate.panelControllerOverrideForTesting = failingController

        let menu = appDelegate.makeStatusContextMenu(language: .chinese)
        let startItem = try #require(menu.items.first { $0.title == "开始番茄钟（25 分钟）" })
        #expect(startItem.keyEquivalent.isEmpty, "Menu must not advertise ⌃⌥T when hotkey registration failed")
        #expect(startItem.keyEquivalentModifierMask.isEmpty)
        #expect(startItem.isEnabled)

        // Clicking Start in the menu MUST still work even when hotkey failed!
        NSApp.sendAction(startItem.action!, to: startItem.target, from: startItem)
        #expect(timer.active && timer.clock == "25:00")

        // After refresh to End state, shortcut remains hidden while menu stop still works.
        appDelegate.menuNeedsUpdate(menu)
        #expect(startItem.title == "结束番茄钟")
        #expect(startItem.keyEquivalent.isEmpty)
        NSApp.sendAction(startItem.action!, to: startItem.target, from: startItem)
        #expect(!timer.active)

        // 2. Contrast: when hotkey registration succeeds, ⌃⌥T IS shown in the menu.
        var unregisteredCount = 0
        let okController = NotchPanelController(
            store: failingStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: env.defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            focusTimer: timer,
            focusHotkeyRegisterBackend: { _, _ in .registered({ unregisteredCount += 1 }) }
        )
        let okHotkey = try #require(okController.focusHotkeyControllerForTesting)
        #expect(okHotkey.register())
        #expect(okController.isFocusHotkeyAvailable)

        appDelegate.panelControllerOverrideForTesting = okController
        appDelegate.menuNeedsUpdate(menu)
        #expect(startItem.keyEquivalent == FocusHotkeySpec.defaultToggle.keyEquivalent)
        #expect(startItem.keyEquivalentModifierMask == FocusHotkeySpec.defaultToggle.cocoaModifiers)

        okController.flush()
        #expect(unregisteredCount == 1)
    }
}
