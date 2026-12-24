import AppKit
import Foundation
@testable import MarkdownEngine
import NotchNotesCore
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

@MainActor
@Suite(.serialized)
struct GoalReviewFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay() -> DisplayMetrics {
        DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    private func makeSettings(defaults: UserDefaults) -> AppSettingsStore {
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: ReviewFixLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese
        return settings
    }

    // MARK: - Item 1: First open via createNote must stay on new note and not consume daily goal open

    @Test func firstOpenViaCreateNoteStaysOnNewNoteWithoutConsumingDailyGoalOpenAcrossAllModes() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!

        func buildController(nowBox: @escaping () -> Date) throws -> (NotchPanelController, GoalStore, NoteStore, () -> Void) {
            let dir = try makeTempDir("GoalCreateNote")
            let suite = "NotchNotesTests.GoalCreateNote.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
            store.updateText("旧笔记")
            let settings = makeSettings(defaults: defaults)
            let goalStore = GoalStore(baseDirectoryURL: dir, calendar: cal, nowProvider: nowBox)
            goalStore.markOpenedTodayForTesting(now: day1)
            if let first = goalStore.appendTodo(text: "已完成项") {
                goalStore.completeTodo(id: first.id)
            }
            _ = goalStore.appendTodo(text: "未完成项")
            let display = makeDisplay()
            let controller = NotchPanelController(
                store: store,
                goalStore: goalStore,
                settingsStore: settings,
                fileShelfStore: FileShelfStore(defaults: defaults),
                startsIPCServer: false,
                startsEventMonitoring: false,
                displaysProvider: { [display] },
                fullScreenChecker: { _ in false },
                calendar: cal,
                nowProvider: nowBox,
                reduceMotionProvider: { false }
            )
            return (controller, goalStore, store, {
                controller.flush()
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            })
        }

        // 1A. Docked notch mode: Day 2 first open via createNote
        do {
            let currentNow = day2
            let (controller, goalStore, store, cleanup) = try buildController { currentNow }
            defer { cleanup() }

            controller.createNote()
            #expect(controller.isExpanded == true)
            #expect(controller.drawerState.isShowingGoalPage == false)
            #expect(store.tabs.count == 2)
            #expect(store.activeTabID == store.tabs.last?.id)

            // Cross-day cleanup happened once
            controller.collapse(animated: false)

            // Next ordinary open on Day 2 MUST still land on Today page!
            controller.expand(animated: false)
            #expect(controller.drawerState.isShowingGoalPage == true)
            #expect(goalStore.todos.map(\.text) == ["未完成项"])

            // Closing and opening a third time on Day 2 keeps state cleanly
            controller.collapse(animated: false)
            controller.expand(animated: false)
            #expect(goalStore.todos.map(\.text) == ["未完成项"])
        }

        // 1B. Floating mode: Day 2 first open via createNote, then pin floating -> stays on new note;
        // unpin/close then normal open -> still lands on Today page.
        do {
            let currentNow = day2
            let (controller, goalStore, store, cleanup) = try buildController { currentNow }
            defer { cleanup() }

            controller.createNote()
            controller.setPinned(true, animated: false)
            #expect(controller.isPinned == true)
            #expect(controller.drawerState.isShowingGoalPage == false)
            #expect(store.activeTabID == store.tabs.last?.id)

            controller.collapse(animated: false)
            controller.expand(animated: false)
            #expect(controller.drawerState.isShowingGoalPage == true)
            #expect(goalStore.todos.map(\.text) == ["未完成项"])
        }

        // 1C. Right-edge docked mode: dock on Day 1, collapse, advance to Day 2, createNote -> stays on new note;
        // hide edge drawer then ordinary reveal -> lands on Today page.
        do {
            var currentNow = day1
            let (controller, goalStore, store, cleanup) = try buildController { currentNow }
            defer { cleanup() }

            controller.expand(animated: false)
            controller.setPinned(true, animated: false)
            controller.dockFloatingWindowToRightEdge(displayID: 1, verticalCenterRatio: 0.5, animated: false)
            controller.hideEdgeDockedPanel(animated: false, returnFocus: false)
            #expect(controller.isRightEdgeDocked == true)
            #expect(controller.isRightEdgeRevealed == false)

            currentNow = day2
            controller.createNote()
            #expect(controller.isRightEdgeRevealed == true)
            #expect(controller.drawerState.isShowingGoalPage == false)
            #expect(store.activeTabID == store.tabs.last?.id)

            controller.hideEdgeDockedPanel(animated: false, returnFocus: false)
            controller.revealEdgeDockedPanel(animated: false, activate: true)
            #expect(controller.drawerState.isShowingGoalPage == true)
            #expect(goalStore.todos.map(\.text) == ["未完成项"])
        }
    }

    // MARK: - Item 3: Offline / missing storage directory protection & memory-only migration

    @Test func missingOrOfflineStorageDirectoryNeverRecreatesOverwritesOrDropsGoalData() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!

        // 3a. Custom directory offline at startup: must NOT recreate missing directory, and when drive returns
        // with an existing goal.json, must NOT overwrite it with empty state.
        let offlineParent = try makeTempDir("GoalOfflineParent")
        defer { try? FileManager.default.removeItem(at: offlineParent) }
        let offlineDir = offlineParent.appendingPathComponent("UnmountedExternalDrive", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: offlineDir.path))

        let offlineStore = GoalStore(baseDirectoryURL: offlineDir, calendar: cal, nowProvider: { day1 })
        _ = offlineStore.handlePanelOpening(now: day1)
        #expect(!FileManager.default.fileExists(atPath: offlineDir.path))

        // Simulate external drive reconnecting with real goal.json on disk
        try FileManager.default.createDirectory(at: offlineDir, withIntermediateDirectories: true)
        let realState = PersistedGoalState(
            version: 1,
            goal: "外接盘上真实的长期目标",
            todos: [GoalTodoItem(text: "外接盘真实待办", isDone: false)],
            lastOpenedDay: "2026-12-23",
            updatedAt: day1
        )
        let realBytes = try JSONEncoder().encode(realState)
        try realBytes.write(to: offlineDir.appendingPathComponent("goal.json"), options: .atomic)

        // Next open/persist on reconnected drive must read disk first and NEVER wipe real goal.json
        _ = offlineStore.handlePanelOpening(now: day2)
        #expect(offlineStore.heroTodo?.text == "外接盘上真实的长期目标")
        #expect(offlineStore.todos.contains(where: { $0.text == "外接盘真实待办" }))
        let verifyReconnected = GoalStore(baseDirectoryURL: offlineDir, calendar: cal, nowProvider: { day2 })
        #expect(verifyReconnected.heroTodo?.text == "外接盘上真实的长期目标")

        // 3b. allowMissingSource (memoryOnly) directory switch: source dir disappeared while running,
        // switching to a new empty folder must carry in-memory todos without recreating lost source dir!
        let sourceDir = try makeTempDir("GoalLostSource")
        let destDir = try makeTempDir("GoalMigratedDest")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }
        let suite = "NotchNotesTests.GoalMemoryMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: sourceDir.appendingPathComponent("notes.json"))
        noteStore.updateText("内存里的笔记")
        let settings = makeSettings(defaults: defaults)
        let goalStore = GoalStore(baseDirectoryURL: sourceDir, calendar: cal, nowProvider: { day1 })
        _ = goalStore.appendTodo(text: "不能丢失的内存待办")
        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [makeDisplay()] }
        )
        defer { controller.flush() }

        // Remove source directory while app is running (simulate disk disconnect)
        try FileManager.default.removeItem(at: sourceDir)
        #expect(!FileManager.default.fileExists(atPath: sourceDir.path))

        // Switch storage with allowMissingSource: true -> memoryOnly migration
        _ = try noteStore.switchStorageDirectory(to: destDir, allowMissingSource: true)
        #expect(!FileManager.default.fileExists(atPath: sourceDir.path))
        #expect(goalStore.todos.contains(where: { $0.text == "不能丢失的内存待办" }))
        let persistedAtDest = GoalStore(baseDirectoryURL: destDir)
        #expect(persistedAtDest.todos.contains(where: { $0.text == "不能丢失的内存待办" }))

        // 3c. Conflict rule: switching to a directory that already has an independent goal.json (without notes.json)
        // must fail and leave the destination's goal.json untouched!
        let conflictDest = try makeTempDir("GoalConflictDest")
        defer { try? FileManager.default.removeItem(at: conflictDest) }
        let existingGoalState = PersistedGoalState(goal: "", todos: [GoalTodoItem(text: "目标目录已有待办")], lastOpenedDay: "2026-12-24")
        let existingGoalBytes = try JSONEncoder().encode(existingGoalState)
        try existingGoalBytes.write(to: conflictDest.appendingPathComponent("goal.json"), options: .atomic)

        #expect(throws: (any Error).self) {
            _ = try noteStore.switchStorageDirectory(to: conflictDest)
        }
        let untouchedBytes = try Data(contentsOf: conflictDest.appendingPathComponent("goal.json"))
        #expect(untouchedBytes == existingGoalBytes)

        // 3d. Fresh first-time built-in default directory (does not exist yet) can still be created and saved cleanly.
        let freshParent = try makeTempDir("GoalFreshDefaultParent")
        defer { try? FileManager.default.removeItem(at: freshParent) }
        let freshBuiltInDir = freshParent.appendingPathComponent("NotchNotes", isDirectory: true)
        let freshStore = GoalStore(
            baseDirectoryURL: freshBuiltInDir,
            calendar: cal,
            nowProvider: { day1 },
            allowsCreatingMissingBaseDirectory: true
        )
        _ = freshStore.appendTodo(text: "全新用户第一条待办")
        #expect(FileManager.default.fileExists(atPath: freshBuiltInDir.appendingPathComponent("goal.json").path))
        let freshReload = GoalStore(baseDirectoryURL: freshBuiltInDir)
        #expect(freshReload.heroTodo?.text == "全新用户第一条待办")
    }

    @Test func briefExternalDriveDisconnectRewritesCleanlyAndTrueConflictPreservesBothWritable() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9))!

        // Case 1a + 1d: Normal save -> disconnect -> edit todo -> reconnect (disk untouched) -> edit again ->
        // both edits persisted, NO conflict file, NOT read-only!
        do {
            let root = try makeTempDir("GoalBriefDisconnect")
            defer { try? FileManager.default.removeItem(at: root) }
            let driveDir = root.appendingPathComponent("Drive", isDirectory: true)
            let parkedDir = root.appendingPathComponent("DriveParked", isDirectory: true)
            try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)

            let store = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            let todo1 = try #require(store.appendTodo(text: "初始待办"))
            store.flush()
            #expect(store.isWriteBlockedDueToLoadError == false)

            // Simulate drive disconnect by moving folder away
            try FileManager.default.moveItem(at: driveDir, to: parkedDir)
            #expect(!FileManager.default.fileExists(atPath: driveDir.path))

            // Edit while disconnected -> must NOT recreate driveDir
            store.updateTodoText("断盘期间改的待办", for: todo1.id)
            store.flush()
            #expect(!FileManager.default.fileExists(atPath: driveDir.path))
            #expect(store.todos[0].text == "断盘期间改的待办")

            // Reconnect drive (disk still holds our last synced snapshot)
            try FileManager.default.moveItem(at: parkedDir, to: driveDir)

            // Edit again -> should write cleanly with both edits, no conflict file, stays writable!
            _ = try #require(store.appendTodo(text: "插回后再加的待办"))
            store.flush()

            #expect(store.isWriteBlockedDueToLoadError == false)
            let files = try FileManager.default.contentsOfDirectory(atPath: driveDir.path)
            #expect(files.filter { $0.hasPrefix("goal.conflict-") }.isEmpty)

            let reloaded = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            #expect(reloaded.todos.map(\.text) == ["断盘期间改的待办", "插回后再加的待办"])
        }

        // Case 1b: True conflict — disk was edited elsewhere while disconnected AND memory has unsaved edits ->
        // memory copy written to goal.conflict-*.json, disk copy adopted, and store remains writable!
        do {
            let root = try makeTempDir("GoalTrueConflict")
            defer { try? FileManager.default.removeItem(at: root) }
            let driveDir = root.appendingPathComponent("Drive", isDirectory: true)
            let parkedDir = root.appendingPathComponent("DriveParked", isDirectory: true)
            try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)

            let store = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            let todo1 = try #require(store.appendTodo(text: "原始待办"))
            store.flush()

            // Disconnect
            try FileManager.default.moveItem(at: driveDir, to: parkedDir)

            // Edit in memory while offline
            store.updateTodoText("离线待办", for: todo1.id)
            store.flush()
            #expect(!FileManager.default.fileExists(atPath: driveDir.path))

            // Meanwhile, another machine/process modified goal.json on the drive
            let externalState = PersistedGoalState(
                goal: "",
                todos: [GoalTodoItem(text: "别处修改的磁盘待办", isDone: false)],
                lastOpenedDay: "2026-12-24",
                updatedAt: day1.addingTimeInterval(60)
            )
            try JSONEncoder().encode(externalState)
                .write(to: parkedDir.appendingPathComponent("goal.json"), options: .atomic)

            // Reconnect drive and trigger save/reconcile
            try FileManager.default.moveItem(at: parkedDir, to: driveDir)
            store.flush()

            // 1) Adopted disk state and stayed writable
            #expect(store.isWriteBlockedDueToLoadError == false)
            #expect(store.todos.map(\.text) == ["别处修改的磁盘待办"])

            // 2) Conflict file preserves the offline in-memory copy
            let files = try FileManager.default.contentsOfDirectory(atPath: driveDir.path)
            let conflicts = files.filter { $0.hasPrefix("goal.conflict-") }
            #expect(conflicts.count == 1)
            let conflictData = try Data(contentsOf: driveDir.appendingPathComponent(conflicts[0]))
            let conflictDecoded = try JSONDecoder().decode(PersistedGoalState.self, from: conflictData)
            #expect(conflictDecoded.todos.map(\.text) == ["离线待办"])

            // 3) Store stays writable for subsequent edits
            _ = try #require(store.appendTodo(text: "冲突解决后的新待办"))
            store.flush()
            let reloaded = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            #expect(reloaded.todos.map(\.text) == ["别处修改的磁盘待办", "冲突解决后的新待办"])
        }

        // Case 1b-fallback: Conflict file cannot be written (read-only drive) -> keep memory & refuse overwriting disk.
        do {
            let root = try makeTempDir("GoalConflictReadOnly")
            defer {
                let driveDir = root.appendingPathComponent("Drive", isDirectory: true)
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: driveDir.path)
                try? FileManager.default.removeItem(at: root)
            }
            let driveDir = root.appendingPathComponent("Drive", isDirectory: true)
            let parkedDir = root.appendingPathComponent("DriveParked", isDirectory: true)
            try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)

            let store = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            let todo1 = try #require(store.appendTodo(text: "旧待办"))
            store.flush()

            try FileManager.default.moveItem(at: driveDir, to: parkedDir)
            store.updateTodoText("离线新待办", for: todo1.id)
            store.flush()

            let externalState = PersistedGoalState(goal: "", todos: [GoalTodoItem(text: "外部磁盘待办")], lastOpenedDay: "2026-12-24")
            let externalBytes = try JSONEncoder().encode(externalState)
            try externalBytes.write(to: parkedDir.appendingPathComponent("goal.json"), options: .atomic)
            try FileManager.default.moveItem(at: parkedDir, to: driveDir)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: driveDir.path)

            #expect(store.persistNow() == false)
            #expect(store.isWriteBlockedDueToLoadError == true)
            #expect(store.todos.map(\.text) == ["离线新待办"])
            #expect(try Data(contentsOf: driveDir.appendingPathComponent("goal.json")) == externalBytes)
        }

        // Case 1c: No unsaved local changes -> reconnecting adopts external disk update cleanly.
        do {
            let root = try makeTempDir("GoalReconnectCleanAdopt")
            defer { try? FileManager.default.removeItem(at: root) }
            let driveDir = root.appendingPathComponent("Drive", isDirectory: true)
            let parkedDir = root.appendingPathComponent("DriveParked", isDirectory: true)
            try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)

            let store = GoalStore(baseDirectoryURL: driveDir, calendar: cal, nowProvider: { day1 })
            _ = store.appendTodo(text: "旧待办")
            store.flush()

            try FileManager.default.moveItem(at: driveDir, to: parkedDir)
            _ = store.persistNow() // marks sawDirectoryMissingSinceLoad without local edits

            let externalState = PersistedGoalState(
                goal: "",
                todos: [GoalTodoItem(text: "新待办", isDone: false)],
                lastOpenedDay: "2026-12-24"
            )
            try JSONEncoder().encode(externalState)
                .write(to: parkedDir.appendingPathComponent("goal.json"), options: .atomic)
            try FileManager.default.moveItem(at: parkedDir, to: driveDir)

            _ = store.handlePanelOpening(now: day1)
            #expect(store.todos.map(\.text) == ["新待办"])
            #expect(store.isWriteBlockedDueToLoadError == false)
            let files = try FileManager.default.contentsOfDirectory(atPath: driveDir.path)
            #expect(files.filter { $0.hasPrefix("goal.conflict-") }.isEmpty)
        }
    }

    // MARK: - Item 4: Real visual italic & bold-italic slant in rendered pixels

    @Test func handwrittenItalicAndBoldItalicVisuallySlantInBitmapAcrossChineseEnglishAndActiveEdit() throws {
        guard NSFont(name: "HannotateSC-W5", size: 15) != nil else { return }

        let resolved = EditorFontResolver.resolve(style: .handwritten)

        func renderCentroidShift(markdown: String, sampleSubstring: String, caretLocation: Int) throws -> (shift: Double, inkPixels: Int) {
            var text = markdown
            let wrapper = NativeTextViewWrapper(
                text: Binding(get: { text }, set: { text = $0 }),
                configuration: MarkdownEditorConfiguration(
                    theme: NotchTheme.light.editorTheme,
                    services: MarkdownEditorServices(syntaxHighlighter: NotchTheme.light.syntaxHighlighter),
                    scrollers: .vertical,
                    textInsets: TextInsets(horizontal: 12, vertical: 10)
                ),
                fontName: resolved.fontName,
                fontSize: resolved.fontSize,
                documentId: UUID().uuidString,
                isEditable: true
            )
            let host = NSHostingView(rootView: wrapper)
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 80)
            let window = NSWindow(
                contentRect: NSRect(x: -20000, y: -20000, width: 320, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))

            func findTV(_ v: NSView) -> NativeTextView? {
                if let tv = v as? NativeTextView { return tv }
                for s in v.subviews { if let f = findTV(s) { return f } }
                return nil
            }
            let tv = try #require(findTV(host))
            tv.drawsBackground = true
            tv.backgroundColor = NSColor.white
            tv.setSelectedRange(NSRange(location: caretLocation, length: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            tv.textLayoutManager?.ensureLayout(for: tv.textLayoutManager!.documentRange)

            let ns = tv.string as NSString
            let targetRange = ns.range(of: sampleSubstring)
            #expect(targetRange.location != NSNotFound)
            let tc = try #require(tv.textContainer)
            let bridge = try #require(tv.layoutBridge)
            let glyphRect = bridge.boundingRect(forCharacterRange: targetRange, in: tc)
            let viewRect = CGRect(
                x: glyphRect.minX + tv.textContainerOrigin.x,
                y: glyphRect.minY + tv.textContainerOrigin.y,
                width: glyphRect.width,
                height: glyphRect.height
            )

            let rep = try #require(tv.bitmapImageRepForCachingDisplay(in: tv.bounds))
            tv.cacheDisplay(in: tv.bounds, to: rep)
            window.contentView = nil

            let sx = CGFloat(rep.pixelsWide) / max(tv.bounds.width, 1)
            let sy = CGFloat(rep.pixelsHigh) / max(tv.bounds.height, 1)
            let x0 = max(0, Int(floor(viewRect.minX * sx)))
            let x1 = min(rep.pixelsWide - 1, Int(ceil(viewRect.maxX * sx)))
            let y0 = max(0, Int(floor(viewRect.minY * sy)))
            let y1 = min(rep.pixelsHigh - 1, Int(ceil(viewRect.maxY * sy)))

            var minY = y1
            var maxY = y0
            for y in y0...y1 {
                for x in x0...x1 {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(NSColorSpace.sRGB), c.brightnessComponent < 0.72 {
                        minY = min(minY, y)
                        maxY = max(maxY, y)
                    }
                }
            }
            let midY = (minY + maxY) / 2
            var topSum = 0.0, topCount = 0.0, botSum = 0.0, botCount = 0.0, total = 0
            for y in minY...max(minY, maxY) {
                for x in x0...x1 {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(NSColorSpace.sRGB), c.brightnessComponent < 0.72 {
                        total += 1
                        if y < midY {
                            topSum += Double(x); topCount += 1
                        } else if y > midY {
                            botSum += Double(x); botCount += 1
                        }
                    }
                }
            }
            let topX = topCount > 0 ? topSum / topCount : 0
            let botX = botCount > 0 ? botSum / botCount : 0
            return (topX - botX, total)
        }

        // Chinese: regular vs italic vs bold-italic (caret on preceding blank line -> inactive rendered form)
        let zhNormal = try renderCentroidShift(markdown: "\n斜体语气强调", sampleSubstring: "斜体语气强调", caretLocation: 0)
        let zhItalic = try renderCentroidShift(markdown: "\n*斜体语气强调*", sampleSubstring: "斜体语气强调", caretLocation: 0)
        let zhBoldItalic = try renderCentroidShift(markdown: "\n***斜体语气强调***", sampleSubstring: "斜体语气强调", caretLocation: 0)
        // Active edit inside *斜体语气强调* (caret inside content so * markers are visible)
        let zhItalicEditing = try renderCentroidShift(markdown: "\n*斜体语气强调*", sampleSubstring: "斜体语气强调", caretLocation: 4)

        #expect(zhItalic.shift - zhNormal.shift > 2.5)
        #expect(zhBoldItalic.shift - zhNormal.shift > 2.0)
        #expect(zhBoldItalic.inkPixels > zhItalic.inkPixels)
        #expect(zhItalicEditing.shift - zhNormal.shift > 2.0)

        // English: regular vs italic (W5) and bold vs bold-italic (W7)
        let enNormal = try renderCentroidShift(markdown: "\nHello World", sampleSubstring: "Hello World", caretLocation: 0)
        let enItalic = try renderCentroidShift(markdown: "\n*Hello World*", sampleSubstring: "Hello World", caretLocation: 0)
        let enBold = try renderCentroidShift(markdown: "\n**Hello World**", sampleSubstring: "Hello World", caretLocation: 0)
        let enBoldItalic = try renderCentroidShift(markdown: "\n***Hello World***", sampleSubstring: "Hello World", caretLocation: 0)
        let enBoldItalicEditing = try renderCentroidShift(markdown: "\n***Hello World***", sampleSubstring: "Hello World", caretLocation: 7)
        #expect(enItalic.shift - enNormal.shift > 1.2)
        #expect(enBoldItalic.shift - enBold.shift > 1.5)
        #expect(enBoldItalic.inkPixels > enItalic.inkPixels)
        #expect(enBoldItalicEditing.shift - enBold.shift > 1.2)
    }

    // MARK: - Item 5: Code block bottom border must be continuous beneath closing ```

    @Test func codeBlockBottomBorderIsContinuousBeneathClosingFence() throws {
        let markdown = """
        正文一行
        ```swift
        let focusHours = 2.5 // 保持等宽字体
        ```
        """
        for fontStyle in [EditorFontStyle.handwritten, EditorFontStyle.system] {
            let resolved = EditorFontResolver.resolve(style: fontStyle)
            var storageText = markdown
            let theme = NotchTheme.light
            let wrapper = NativeTextViewWrapper(
                text: Binding(get: { storageText }, set: { storageText = $0 }),
                configuration: MarkdownEditorConfiguration(
                    theme: theme.editorTheme,
                    services: MarkdownEditorServices(syntaxHighlighter: theme.syntaxHighlighter),
                    scrollers: .vertical,
                    textInsets: TextInsets(horizontal: 20, vertical: 14)
                ),
                fontName: resolved.fontName,
                fontSize: resolved.fontSize,
                documentId: UUID().uuidString,
                isEditable: true
            )
            let size = CGSize(width: 440, height: 220)
            let host = NSHostingView(rootView: wrapper)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: theme.appearanceName)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))

            func findTV(_ v: NSView) -> NativeTextView? {
                if let tv = v as? NativeTextView { return tv }
                for s in v.subviews { if let f = findTV(s) { return f } }
                return nil
            }
            let tv = try #require(findTV(host))
            tv.drawsBackground = true
            tv.backgroundColor = NSColor(hex: 0xF9F5EC)
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            tv.textLayoutManager?.ensureLayout(for: tv.textLayoutManager!.documentRange)

            let tlm = try #require(tv.textLayoutManager)
            let tcs = try #require(tlm.textContentManager as? NSTextContentStorage)
            let ns = tv.string as NSString
            let closeFenceLoc = ns.range(of: "```", options: .backwards).location
            var closingFrame: CGRect?
            tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
                let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
                let end = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.endLocation)
                if closeFenceLoc >= start && closeFenceLoc < end {
                    closingFrame = frag.layoutFragmentFrame
                }
                return true
            }
            let frame = try #require(closingFrame)

            let rep = try #require(tv.bitmapImageRepForCachingDisplay(in: tv.bounds))
            tv.cacheDisplay(in: tv.bounds, to: rep)
            window.contentView = nil

            let origin = tv.textContainerOrigin
            let borderY = origin.y + frame.maxY - 0.5
            let sx = CGFloat(rep.pixelsWide) / max(tv.bounds.width, 1)
            let sy = CGFloat(rep.pixelsHigh) / max(tv.bounds.height, 1)
            let py = min(max(Int((borderY * sy).rounded()), 0), rep.pixelsHigh - 1)

            // Reference border color sampled at x = 220pt (far from closing ```)
            let refX = min(max(Int((220.0 * sx).rounded()), 0), rep.pixelsWide - 1)
            let refColor = try #require(rep.colorAt(x: refX, y: py)?.usingColorSpace(.sRGB))

            // Sample every 2pt across the closing fence span (x = 28pt .. 120pt) and compare with refColor
            for xPt in stride(from: 28.0, through: 120.0, by: 2.0) {
                let px = min(max(Int((xPt * sx).rounded()), 0), rep.pixelsWide - 1)
                let c = try #require(rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB))
                let dist = abs(c.redComponent - refColor.redComponent)
                    + abs(c.greenComponent - refColor.greenComponent)
                    + abs(c.blueComponent - refColor.blueComponent)
                #expect(dist < 0.03, "Code block bottom border broke at x=\(xPt)pt for \(fontStyle)")
            }
        }
    }
}
