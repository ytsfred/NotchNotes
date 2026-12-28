import Foundation
import NotchNotesCore
import Testing
@testable import NotchNotes

@Suite(.serialized)
@MainActor
struct LegacyDataMigrationTests {
    private func makeTempEnv(initialNoteText: String = "# 现有笔记\n保留不动") throws -> (
        dir: URL,
        suite: String,
        defaults: UserDefaults,
        archiveURL: URL,
        store: NoteStore,
        cleanup: () -> Void
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LegacyMigration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let archiveURL = dir.appendingPathComponent("notes.json")
        let store = NoteStore(defaults: defaults, archiveURL: archiveURL)
        store.updateText(initialNoteText)
        store.flush(waitForDisk: true)
        return (dir, suite, defaults, archiveURL, store, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    private func writeGoalJSON(
        in dir: URL,
        goal: String = "",
        todos: [(id: UUID, text: String, isDone: Bool, completedDay: String?)]
    ) throws -> URL {
        let payload: [String: Any] = [
            "version": 1,
            "goal": goal,
            "todos": todos.map { item -> [String: Any] in
                var dict: [String: Any] = [
                    "id": item.id.uuidString,
                    "text": item.text,
                    "isDone": item.isDone
                ]
                if let completedDay = item.completedDay {
                    dict["completedDay"] = completedDay
                }
                return dict
            },
            "lastOpenedDay": "2026-12-27",
            "lastCleanupDay": "2026-12-27",
            "updatedAt": 1_766_880_000
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let url = dir.appendingPathComponent(LegacyDataMigrator.goalArchiveFileName)
        try data.write(to: url)
        return url
    }

    @Test func migratesUndoneDoneAndLegacyGoalIntoOrdinaryNoteAndKeepsBackup() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let goalURL = try writeGoalJSON(
            in: env.dir,
            goal: "把刘海笔记做回一张干净的纸",
            todos: [
                (UUID(), "砍掉待办专页", false, nil),
                (UUID(), "验证数据迁移不丢内容", true, "2026-12-27"),
                (UUID(), "收干净底栏", false, nil),
                (UUID(), "确认深浅两套截图", true, "2026-12-27")
            ]
        )
        let originalGoalBytes = try Data(contentsOf: goalURL)

        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )

        guard case let .migrated(tabID, backupURL) = outcome else {
            Issue.record("Expected .migrated outcome, got \(outcome)")
            return
        }

        // Original active note is preserved untouched.
        #expect(env.store.tabs.count == 2)
        #expect(env.store.tabs[0].text == "# 现有笔记\n保留不动")

        // Migrated note preserves goal, undone (- [ ]), and done (- [x]) in distinguishable form.
        let migrated = try #require(env.store.tabs.first(where: { $0.id == tabID }))
        #expect(migrated.text.contains("# 原待办"))
        #expect(migrated.text.contains("> 目标：把刘海笔记做回一张干净的纸"))
        #expect(migrated.text.contains("- [ ] 砍掉待办专页"))
        #expect(migrated.text.contains("- [ ] 收干净底栏"))
        #expect(migrated.text.contains("- [x] 验证数据迁移不丢内容"))
        #expect(migrated.text.contains("- [x] 确认深浅两套截图"))

        // Verified on disk in notes.json.
        let diskSnapshot = try NoteStorage.readArchiveSnapshot(at: env.archiveURL)
        #expect(diskSnapshot.tabs.contains(where: { $0.id == tabID && $0.text == migrated.text }))

        // Old goal.json retired to backup, not deleted, with identical bytes.
        #expect(!FileManager.default.fileExists(atPath: goalURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
        #expect(backupURL.lastPathComponent == "goal.json.migrated")
        #expect(try Data(contentsOf: backupURL) == originalGoalBytes)
    }

    @Test func migratesLegacyGoalTextEvenWhenTodosArrayIsEmpty() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        _ = try writeGoalJSON(in: env.dir, goal: "今年只专注做一件事", todos: [])

        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        guard case let .migrated(tabID, backupURL) = outcome else {
            Issue.record("Expected .migrated, got \(outcome)")
            return
        }
        let migrated = try #require(env.store.tabs.first(where: { $0.id == tabID }))
        #expect(migrated.text == "# 原待办\n\n> 目标：今年只专注做一件事")
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func repeatedLaunchesDoNotDuplicateMigratedNote() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        _ = try writeGoalJSON(
            in: env.dir,
            todos: [
                (UUID(), "第一条待办", false, nil),
                (UUID(), "已完成待办", true, "2026-12-27")
            ]
        )

        let first = LegacyDataMigrator.migrateLegacyGoalIfNeeded(in: env.dir, into: env.store, language: .chinese)
        guard case .migrated = first else {
            Issue.record("First migration should succeed")
            return
        }
        #expect(env.store.tabs.count == 2)

        // Second launch with reloaded store from same directory & defaults.
        let reloadedStore = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let second = LegacyDataMigrator.migrateLegacyGoalIfNeeded(in: env.dir, into: reloadedStore, language: .chinese)
        #expect(second == .notNeeded)
        #expect(reloadedStore.tabs.count == 2)
    }

    @Test func emptyGoalArchiveDoesNotCreateEmptyNote() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let goalURL = try writeGoalJSON(
            in: env.dir,
            goal: "   \n  ",
            todos: [
                (UUID(), "   ", false, nil)
            ]
        )

        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        guard case let .retiredEmpty(backupURL) = outcome else {
            Issue.record("Expected .retiredEmpty, got \(outcome)")
            return
        }
        #expect(env.store.tabs.count == 1)
        #expect(!FileManager.default.fileExists(atPath: goalURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func missingGoalArchiveIsNoOp() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        #expect(outcome == .notNeeded)
        #expect(env.store.tabs.count == 1)
    }

    @Test func failureBeforePersistKeepsGoalFileUntouchedAndNextLaunchSucceeds() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let goalURL = try writeGoalJSON(
            in: env.dir,
            todos: [(UUID(), "中断前写入失败的待办", false, nil)]
        )

        struct SimulatedWriteError: Error {}
        let failed = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese,
            persistMigratedTab: { _, _, _, _ in
                throw SimulatedWriteError()
            }
        )
        if case .failed = failed {
            // Expected
        } else {
            Issue.record("Expected .failed when persist fails, got \(failed)")
        }

        // Old goal.json MUST remain active and untouched; in-memory tab rolled back.
        #expect(FileManager.default.fileExists(atPath: goalURL.path))
        #expect(env.store.tabs.count == 1)

        // Next launch succeeds cleanly.
        let reloaded = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let retry = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: reloaded,
            language: .chinese
        )
        guard case let .migrated(tabID, backupURL) = retry else {
            Issue.record("Expected .migrated on retry, got \(retry)")
            return
        }
        #expect(reloaded.tabs.count == 2)
        #expect(reloaded.tabs.contains(where: { $0.id == tabID && $0.text.contains("- [ ] 中断前写入失败的待办") }))
        #expect(!FileManager.default.fileExists(atPath: goalURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func failureAfterPersistBeforeRetireResumesWithoutDuplicatingNote() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let goalURL = try writeGoalJSON(
            in: env.dir,
            todos: [
                (UUID(), "已落盘但未改名的待办", false, nil),
                (UUID(), "另一条已完成", true, "2026-12-27")
            ]
        )

        struct SimulatedRenameError: Error {}
        let interrupted = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese,
            fileMover: { _, _ in
                throw SimulatedRenameError()
            }
        )
        if case .failed = interrupted {
            // Expected: notes.json persisted & verified, rename failed.
        } else {
            Issue.record("Expected .failed when rename fails, got \(interrupted)")
        }

        // notes.json already has the migrated note; goal.json is still present.
        #expect(FileManager.default.fileExists(atPath: goalURL.path))
        let diskAfterInterrupt = try NoteStorage.readArchiveSnapshot(at: env.archiveURL)
        #expect(diskAfterInterrupt.tabs.count == 2)

        // Next launch reloads notes.json and sees goal.json still there -> resumes retirement with ZERO duplication!
        let reloaded = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let resumed = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: reloaded,
            language: .chinese
        )
        guard case let .resumedRetirement(tabID, backupURL) = resumed else {
            Issue.record("Expected .resumedRetirement, got \(resumed)")
            return
        }
        #expect(reloaded.tabs.count == 2)
        #expect(reloaded.tabs.filter { $0.id == tabID }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: goalURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func existingMigratedBackupIsNeverOverwritten() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let existingBackup = env.dir.appendingPathComponent("goal.json.migrated")
        try Data("older-backup".utf8).write(to: existingBackup)

        _ = try writeGoalJSON(
            in: env.dir,
            todos: [(UUID(), "新迁移的待办", false, nil)]
        )

        let outcome = LegacyDataMigrator.migrateLegacyGoalIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese,
            nowProvider: { Date(timeIntervalSince1970: 1_766_900_000) }
        )
        guard case let .migrated(_, backupURL) = outcome else {
            Issue.record("Expected .migrated, got \(outcome)")
            return
        }
        #expect(backupURL.lastPathComponent == "goal.json.migrated-1766900000")
        #expect(try Data(contentsOf: existingBackup) == Data("older-backup".utf8))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    // MARK: - Legacy Pinned Papers Migration

    private func writePinnedPapersJSON(
        in dir: URL,
        papers: [(id: UUID, markdown: String)],
        legacyArrayFormat: Bool = false
    ) throws -> URL {
        let items: [[String: Any]] = papers.map { item in
            [
                "id": item.id.uuidString,
                "markdown": item.markdown,
                "createdAt": 1_766_880_000,
                "style": "receipt",
                "originX": 120.0,
                "originY": 240.0,
                "rotationDegrees": 1.2,
                "scale": 0.88,
                "imageFiles": [String: String]()
            ]
        }
        let obj: Any = legacyArrayFormat ? items : ["version": 1, "papers": items]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        let url = dir.appendingPathComponent(LegacyDataMigrator.pinnedPapersArchiveFileName)
        try data.write(to: url)
        return url
    }

    @Test func migratesPinnedPapersIntoOrdinaryNoteAndKeepsBackup() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let paperURL = try writePinnedPapersJSON(
            in: env.dir,
            papers: [
                (UUID(), "# 桌面纸条一\n- [ ] 带伞\n- [x] 拿快递"),
                (UUID(), "第二张纸条的备忘内容")
            ]
        )
        let originalBytes = try Data(contentsOf: paperURL)

        let outcome = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        guard case let .migrated(tabID, backupURL) = outcome else {
            Issue.record("Expected .migrated, got \(outcome)")
            return
        }

        #expect(env.store.tabs.count == 2)
        let migrated = try #require(env.store.tabs.first(where: { $0.id == tabID }))
        #expect(migrated.text.contains("# 原桌面纸条"))
        #expect(migrated.text.contains("# 桌面纸条一\n- [ ] 带伞\n- [x] 拿快递"))
        #expect(migrated.text.contains("第二张纸条的备忘内容"))

        let diskSnapshot = try NoteStorage.readArchiveSnapshot(at: env.archiveURL)
        #expect(diskSnapshot.tabs.contains(where: { $0.id == tabID && $0.text == migrated.text }))

        #expect(!FileManager.default.fileExists(atPath: paperURL.path))
        #expect(backupURL.lastPathComponent == "pinned-papers.json.migrated")
        #expect(try Data(contentsOf: backupURL) == originalBytes)
    }

    @Test func migratesLegacyArrayFormatPinnedPapersAndPreventsDuplicatesOnRetry() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let paperURL = try writePinnedPapersJSON(
            in: env.dir,
            papers: [(UUID(), "旧数组格式的桌面钉纸")],
            legacyArrayFormat: true
        )

        struct SimulatedRenameError: Error {}
        let interrupted = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese,
            fileMover: { _, _ in throw SimulatedRenameError() }
        )
        if case .failed = interrupted {} else {
            Issue.record("Expected .failed when rename fails, got \(interrupted)")
        }
        #expect(FileManager.default.fileExists(atPath: paperURL.path))

        let reloaded = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let resumed = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
            in: env.dir,
            into: reloaded,
            language: .chinese
        )
        guard case let .resumedRetirement(tabID, backupURL) = resumed else {
            Issue.record("Expected .resumedRetirement, got \(resumed)")
            return
        }
        #expect(reloaded.tabs.count == 2)
        #expect(reloaded.tabs.filter { $0.id == tabID }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: paperURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func emptyPinnedPapersDoesNotCreateEmptyNote() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        let paperURL = try writePinnedPapersJSON(
            in: env.dir,
            papers: [(UUID(), "   \n  ")]
        )
        let outcome = LegacyDataMigrator.migrateLegacyPinnedPapersIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        guard case let .retiredEmpty(backupURL) = outcome else {
            Issue.record("Expected .retiredEmpty, got \(outcome)")
            return
        }
        #expect(env.store.tabs.count == 1)
        #expect(!FileManager.default.fileExists(atPath: paperURL.path))
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func migrateAllMigratesBothGoalAndPinnedPapersInOneLaunch() throws {
        let env = try makeTempEnv()
        defer { env.cleanup() }

        _ = try writeGoalJSON(in: env.dir, todos: [(UUID(), "旧待办条目", false, nil)])
        _ = try writePinnedPapersJSON(in: env.dir, papers: [(UUID(), "旧桌面纸条条目")])

        let batch = LegacyDataMigrator.migrateAllIfNeeded(
            in: env.dir,
            into: env.store,
            language: .chinese
        )
        if case .migrated = batch.goal {} else { Issue.record("Expected goal migrated") }
        if case .migrated = batch.pinnedPapers {} else { Issue.record("Expected pinned papers migrated") }
        #expect(env.store.tabs.count == 3)

        // Second call is completely idempotent.
        let reloaded = NoteStore(defaults: env.defaults, archiveURL: env.archiveURL)
        let second = LegacyDataMigrator.migrateAllIfNeeded(in: env.dir, into: reloaded, language: .chinese)
        #expect(second == LegacyDataMigrator.BatchOutcome(goal: .notNeeded, pinnedPapers: .notNeeded))
        #expect(reloaded.tabs.count == 3)
    }
}
