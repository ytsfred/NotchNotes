import AppKit
import CryptoKit
import Darwin
import Foundation
import MarkdownEngine
import NotchNotesCore

enum LegacyMigrationOutcome: Equatable, Sendable {
    case notNeeded
    case retiredEmpty(backupURL: URL)
    case migrated(tabID: UUID, backupURL: URL)
    case resumedRetirement(tabID: UUID, backupURL: URL)
    case failed(String)
}

private struct LegacyGoalTodoItem: Codable, Equatable, Sendable {
    var id: UUID
    var text: String
    var isDone: Bool
    var completedDay: String?
}

private struct LegacyGoalState: Codable, Equatable, Sendable {
    var version: Int
    var goal: String
    var todos: [LegacyGoalTodoItem]
    var lastOpenedDay: String?
    var lastCleanupDay: String?
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case version, goal, todos, lastOpenedDay, lastCleanupDay, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        goal = try container.decodeIfPresent(String.self, forKey: .goal) ?? ""
        todos = try container.decodeIfPresent([LegacyGoalTodoItem].self, forKey: .todos) ?? []
        lastOpenedDay = try container.decodeIfPresent(String.self, forKey: .lastOpenedDay)
        lastCleanupDay = try container.decodeIfPresent(String.self, forKey: .lastCleanupDay) ?? lastOpenedDay
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

private struct LegacyPinnedPaper: Codable, Equatable, Sendable {
    var id: UUID
    var markdown: String
    var createdAt: Date?
    var imageFiles: [String: String]?
}

private struct LegacyPersistedPinnedPapers: Codable, Equatable, Sendable {
    var version: Int?
    var papers: [LegacyPinnedPaper]
}

/// Migrates legacy `goal.json` (removed Today to-do page) and `pinned-papers.json`
/// (removed desktop pinned papers) into ordinary Markdown notes.
/// Guarantees:
/// - Writes and verifies `notes.json` on disk BEFORE retiring legacy files.
/// - Never deletes legacy files; renames them to `*.migrated` as backups.
/// - Uses deterministic note IDs so crashes mid-migration resume cleanly without duplicating notes.
/// - Never creates an empty note when no content was written.
@MainActor
enum LegacyDataMigrator {
    static let goalArchiveFileName = "goal.json"
    static let pinnedPapersArchiveFileName = "pinned-papers.json"

    typealias FileMover = (_ source: URL, _ destination: URL) throws -> Void
    typealias PersistMigratedTabHandler = (
        _ store: NoteStore,
        _ tabID: UUID,
        _ text: String,
        _ createdAt: Date
    ) throws -> Bool

    struct BatchOutcome: Equatable, Sendable {
        let goal: LegacyMigrationOutcome
        let pinnedPapers: LegacyMigrationOutcome
    }

    @discardableResult
    static func migrateAllIfNeeded(
        in directoryURL: URL?,
        into store: NoteStore,
        language: AppLanguage = .chinese,
        imageStore: LocalImageStore? = nil
    ) -> BatchOutcome {
        guard let directoryURL else {
            return BatchOutcome(goal: .notNeeded, pinnedPapers: .notNeeded)
        }
        let goalOutcome = migrateLegacyGoalIfNeeded(
            in: directoryURL,
            into: store,
            language: language
        )
        let pinnedOutcome = migrateLegacyPinnedPapersIfNeeded(
            in: directoryURL,
            into: store,
            language: language,
            imageStore: imageStore
        )
        return BatchOutcome(goal: goalOutcome, pinnedPapers: pinnedOutcome)
    }

    @discardableResult
    static func migrateLegacyPinnedPapersIfNeeded(
        in directoryURL: URL,
        into store: NoteStore,
        language: AppLanguage = .chinese,
        imageStore: LocalImageStore? = nil,
        nowProvider: () -> Date = Date.init,
        persistMigratedTab: PersistMigratedTabHandler = { store, tabID, text, createdAt in
            try store.mergeAndPersistMigratedTabSynchronously(
                id: tabID,
                text: text,
                createdAt: createdAt
            )
        },
        fileMover: FileMover = { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    ) -> LegacyMigrationOutcome {
        let sourceURL = directoryURL.appendingPathComponent(pinnedPapersArchiveFileName)
        let rawData: Data
        do {
            rawData = try Data(contentsOf: sourceURL)
        } catch {
            if isFileNotFoundError(error) {
                return .notNeeded
            }
            return .failed("Could not read \(sourceURL.path): \(error.localizedDescription)")
        }

        let decoder = JSONDecoder()
        let rawPapers: [LegacyPinnedPaper]
        if let wrapped = try? decoder.decode(LegacyPersistedPinnedPapers.self, from: rawData) {
            rawPapers = wrapped.papers
        } else if let legacyArray = try? decoder.decode([LegacyPinnedPaper].self, from: rawData) {
            rawPapers = legacyArray
        } else {
            return .failed("Could not decode \(sourceURL.path)")
        }

        let nonEmptyPapers = rawPapers.filter {
            !$0.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        if nonEmptyPapers.isEmpty {
            do {
                try store.ensureArchiveReadableForMigration()
                let backupURL = try retireFileToBackup(
                    sourceURL,
                    in: directoryURL,
                    now: nowProvider(),
                    fileMover: fileMover
                )
                return .retiredEmpty(backupURL: backupURL)
            } catch {
                return .failed("Could not retire empty \(sourceURL.path): \(error.localizedDescription)")
            }
        }

        do {
            try store.ensureArchiveReadableForMigration()
        } catch {
            return .failed("Primary notes archive is unreadable: \(error.localizedDescription)")
        }

        let targetImageStore = imageStore ?? LocalImageStore(baseDirectoryURL: directoryURL)
        let preparedBodies: [String]
        do {
            preparedBodies = try nonEmptyPapers.map { paper in
                try migratePinnedPaperImages(
                    for: paper,
                    in: directoryURL,
                    imageStore: targetImageStore
                )
            }
        } catch {
            return .failed("Failed to migrate pinned paper images: \(error.localizedDescription)")
        }

        let tabID = deterministicPinnedPapersMigrationID(papers: nonEmptyPapers)
        let markdown = formatMigratedPinnedPapersMarkdown(
            bodies: preparedBodies,
            language: language
        )
        let createdAt = nonEmptyPapers.compactMap(\.createdAt).max() ?? nowProvider()

        let didInsert: Bool
        do {
            didInsert = try persistMigratedTab(store, tabID, markdown, createdAt)
        } catch {
            return .failed("Failed to persist migrated pinned papers: \(error.localizedDescription)")
        }

        targetImageStore.reloadFromDisk()

        do {
            let backupURL = try retireFileToBackup(
                sourceURL,
                in: directoryURL,
                now: nowProvider(),
                fileMover: fileMover
            )
            return didInsert
                ? .migrated(tabID: tabID, backupURL: backupURL)
                : .resumedRetirement(tabID: tabID, backupURL: backupURL)
        } catch {
            return .failed("Migrated pinned notes saved, but failed to retire \(sourceURL.path): \(error.localizedDescription)")
        }
    }

    private static let obsidianImageRegex = try! NSRegularExpression(pattern: #"!\[\[([^\]\r\n]+)\]\]"#)
    private static let markdownImageRegex = try! NSRegularExpression(pattern: #"!\[([^\]\r\n]*)\]\(([^\)\r\n]+)\)"#)

    /// Copies every snapshot image declared in a legacy pinned paper into `Images/` so the
    /// migrated ordinary note resolves and renders every image via `LocalImageStore`.
    /// Never modifies or deletes `PinnedPapers/Images/<paperID>/`.
    /// Throws if any snapshot image is missing, unreadable, or fails verification in `LocalImageStore`.
    private static func migratePinnedPaperImages(
        for paper: LegacyPinnedPaper,
        in directoryURL: URL,
        imageStore: LocalImageStore
    ) throws -> String {
        let trimmedMarkdown = paper.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let imageFiles = paper.imageFiles ?? [:]
        guard !imageFiles.isEmpty else {
            return trimmedMarkdown
        }

        let snapshotsDir = directoryURL
            .appendingPathComponent("PinnedPapers", isDirectory: true)
            .appendingPathComponent("Images", isDirectory: true)
            .appendingPathComponent(paper.id.uuidString, isDirectory: true)
        let hasTypedKeys = imageFiles.keys.contains(where: {
            $0.hasPrefix("id:") || $0.hasPrefix("path:") || $0.hasPrefix("embed:")
        })

        func resolveSnapshotFilename(typedKey: String, legacyKey: String) -> String? {
            if let typed = imageFiles[typedKey] {
                return typed
            }
            if !hasTypedKeys, let legacy = imageFiles[legacyKey] {
                return legacy
            }
            return nil
        }

        struct Replacement {
            let range: NSRange
            let text: String
        }

        let nsText = trimmedMarkdown as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var obsidianRanges: [NSRange] = []
        var replacements: [Replacement] = []
        var handledKeys = Set<String>()

        // 1. Obsidian embeds: ![[name|optional-UUID|optional-width]]
        for match in obsidianImageRegex.matches(in: trimmedMarkdown, options: [], range: fullRange) {
            let matchRange = match.range(at: 0)
            obsidianRanges.append(matchRange)
            let rawInner = nsText.substring(with: match.range(at: 1))
            let parts = rawInner
                .split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let displayName = (parts.first?.isEmpty == false) ? parts[0] : "image"
            var parsedUUIDString: String?
            var parsedWidthToken: String?
            for part in parts.dropFirst() where !part.isEmpty {
                if parsedUUIDString == nil, UUID(uuidString: part) != nil {
                    parsedUUIDString = part
                } else if parsedWidthToken == nil, let value = Double(part), value > 0 {
                    parsedWidthToken = part
                }
            }

            let typedKey = parsedUUIDString.map { "id:\($0)" } ?? "embed:\(displayName)"
            let legacyKey = parsedUUIDString ?? displayName
            guard let snapshotFilename = resolveSnapshotFilename(typedKey: typedKey, legacyKey: legacyKey) else {
                continue
            }
            handledKeys.insert(typedKey)
            handledKeys.insert(legacyKey)

            let resolvedID: String
            if let existingID = parsedUUIDString {
                resolvedID = existingID
            } else {
                resolvedID = deterministicUUID(
                    namespace: "NotchNotes.LegacyPinnedPaperImage.v1",
                    payload: "\(paper.id.uuidString)|\(typedKey)|\(snapshotFilename)"
                ).uuidString
            }

            let request = EmbeddedImageRequest(name: displayName, id: resolvedID, requestedWidth: nil)
            if imageStore.image(for: request) == nil {
                let snapshotURL = snapshotsDir.appendingPathComponent(snapshotFilename)
                try imageStore.importImageFilePreservingID(
                    from: snapshotURL,
                    assetID: resolvedID,
                    displayName: displayName
                )
            }
            guard imageStore.image(for: request) != nil else {
                throw StorageDirectoryError.migrationFailed("Migrated image \(resolvedID) could not be read back")
            }

            if parsedUUIDString == nil {
                var embedParts = [displayName, resolvedID]
                if let width = parsedWidthToken {
                    embedParts.append(width)
                }
                replacements.append(Replacement(range: matchRange, text: "![[\(embedParts.joined(separator: "|"))]]"))
            }
        }

        // 2. Standard Markdown images: ![alt](path) -> rewrite to ![[name|deterministicUUID]]
        for match in markdownImageRegex.matches(in: trimmedMarkdown, options: [], range: fullRange) {
            let matchRange = match.range(at: 0)
            if obsidianRanges.contains(where: { NSIntersectionRange($0, matchRange).length > 0 }) {
                continue
            }
            let alt = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let path = nsText.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            let typedKey = "path:\(path)"
            guard let snapshotFilename = resolveSnapshotFilename(typedKey: typedKey, legacyKey: path) else {
                continue
            }
            handledKeys.insert(typedKey)
            handledKeys.insert(path)

            let fallbackName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let displayName = alt.isEmpty ? (fallbackName.isEmpty ? "image" : fallbackName) : alt
            let resolvedID = deterministicUUID(
                namespace: "NotchNotes.LegacyPinnedPaperImage.v1",
                payload: "\(paper.id.uuidString)|\(typedKey)|\(snapshotFilename)"
            ).uuidString

            let request = EmbeddedImageRequest(name: displayName, id: resolvedID, requestedWidth: nil)
            if imageStore.image(for: request) == nil {
                let snapshotURL = snapshotsDir.appendingPathComponent(snapshotFilename)
                try imageStore.importImageFilePreservingID(
                    from: snapshotURL,
                    assetID: resolvedID,
                    displayName: displayName
                )
            }
            guard imageStore.image(for: request) != nil else {
                throw StorageDirectoryError.migrationFailed("Migrated image \(resolvedID) could not be read back")
            }

            replacements.append(Replacement(range: matchRange, text: "![[\(displayName)|\(resolvedID)]]"))
        }

        // 3. Any remaining declared `id:` snapshot entry not directly rewritten above must also be ready.
        for (key, snapshotFilename) in imageFiles.sorted(by: { $0.key < $1.key }) where !handledKeys.contains(key) {
            let assetID: String
            let displayName: String
            if key.hasPrefix("id:") {
                assetID = String(key.dropFirst(3))
                displayName = URL(fileURLWithPath: snapshotFilename).deletingPathExtension().lastPathComponent
            } else if UUID(uuidString: key) != nil {
                assetID = key
                displayName = URL(fileURLWithPath: snapshotFilename).deletingPathExtension().lastPathComponent
            } else {
                continue
            }
            let request = EmbeddedImageRequest(name: displayName, id: assetID, requestedWidth: nil)
            if imageStore.image(for: request) == nil {
                let snapshotURL = snapshotsDir.appendingPathComponent(snapshotFilename)
                try imageStore.importImageFilePreservingID(
                    from: snapshotURL,
                    assetID: assetID,
                    displayName: displayName
                )
            }
            guard imageStore.image(for: request) != nil else {
                throw StorageDirectoryError.migrationFailed("Migrated image \(assetID) could not be read back")
            }
        }

        guard !replacements.isEmpty else {
            return trimmedMarkdown
        }

        let mutable = NSMutableString(string: trimmedMarkdown)
        for item in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: item.range, with: item.text)
        }
        return mutable as String
    }

    private static func formatMigratedPinnedPapersMarkdown(
        bodies: [String],
        language: AppLanguage
    ) -> String {
        let heading: String
        switch language {
        case .chinese:
            heading = "# 原桌面纸条"
        case .english:
            heading = "# Migrated Pinned Notes"
        case .korean:
            heading = "# 기존 고정 메모"
        }

        return heading + "\n\n" + bodies.joined(separator: "\n\n---\n\n")
    }

    private static func deterministicPinnedPapersMigrationID(
        papers: [LegacyPinnedPaper]
    ) -> UUID {
        let payload = papers.map { "\($0.id.uuidString)|\($0.markdown)" }
            .joined(separator: "\n---\n")
        return deterministicUUID(
            namespace: "NotchNotes.LegacyPinnedPapersMigration.v1",
            payload: payload
        )
    }

    @discardableResult
    static func migrateLegacyGoalIfNeeded(
        in directoryURL: URL,
        into store: NoteStore,
        language: AppLanguage = .chinese,
        nowProvider: () -> Date = Date.init,
        persistMigratedTab: PersistMigratedTabHandler = { store, tabID, text, createdAt in
            try store.mergeAndPersistMigratedTabSynchronously(
                id: tabID,
                text: text,
                createdAt: createdAt
            )
        },
        fileMover: FileMover = { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    ) -> LegacyMigrationOutcome {
        let sourceURL = directoryURL.appendingPathComponent(goalArchiveFileName)
        let rawData: Data
        do {
            rawData = try Data(contentsOf: sourceURL)
        } catch {
            if isFileNotFoundError(error) {
                return .notNeeded
            }
            return .failed("Could not read \(sourceURL.path): \(error.localizedDescription)")
        }

        let state: LegacyGoalState
        do {
            state = try JSONDecoder().decode(LegacyGoalState.self, from: rawData)
        } catch {
            return .failed("Could not decode \(sourceURL.path): \(error.localizedDescription)")
        }

        let normalizedGoal = normalizeSingleLine(state.goal)
        let cleanedTodos = state.todos.compactMap { item -> LegacyGoalTodoItem? in
            let text = normalizeSingleLine(item.text)
            guard !text.isEmpty else { return nil }
            var copy = item
            copy.text = text
            return copy
        }
        let undone = cleanedTodos.filter { !$0.isDone }
        let done = cleanedTodos.filter { $0.isDone }

        if normalizedGoal.isEmpty && undone.isEmpty && done.isEmpty {
            do {
                try store.ensureArchiveReadableForMigration()
                let backupURL = try retireFileToBackup(
                    sourceURL,
                    in: directoryURL,
                    now: nowProvider(),
                    fileMover: fileMover
                )
                return .retiredEmpty(backupURL: backupURL)
            } catch {
                return .failed("Could not retire empty \(sourceURL.path): \(error.localizedDescription)")
            }
        }

        let tabID = deterministicGoalMigrationID(goal: normalizedGoal, todos: cleanedTodos)
        let markdown = formatMigratedGoalMarkdown(
            goal: normalizedGoal,
            undone: undone,
            done: done,
            language: language
        )

        let didInsert: Bool
        do {
            didInsert = try persistMigratedTab(store, tabID, markdown, state.updatedAt)
        } catch {
            return .failed("Failed to persist migrated to-dos: \(error.localizedDescription)")
        }

        do {
            let backupURL = try retireFileToBackup(
                sourceURL,
                in: directoryURL,
                now: nowProvider(),
                fileMover: fileMover
            )
            return didInsert
                ? .migrated(tabID: tabID, backupURL: backupURL)
                : .resumedRetirement(tabID: tabID, backupURL: backupURL)
        } catch {
            return .failed("Migrated note saved, but failed to retire \(sourceURL.path): \(error.localizedDescription)")
        }
    }

    static func formatMigratedGoalMarkdown(
        goal: String,
        undone: [String],
        done: [String],
        language: AppLanguage = .chinese
    ) -> String {
        let undoneItems = undone.map { LegacyGoalTodoItem(id: UUID(), text: $0, isDone: false) }
        let doneItems = done.map { LegacyGoalTodoItem(id: UUID(), text: $0, isDone: true) }
        return formatMigratedGoalMarkdown(
            goal: normalizeSingleLine(goal),
            undone: undoneItems,
            done: doneItems,
            language: language
        )
    }

    private static func formatMigratedGoalMarkdown(
        goal: String,
        undone: [LegacyGoalTodoItem],
        done: [LegacyGoalTodoItem],
        language: AppLanguage
    ) -> String {
        let heading: String
        let goalPrefix: String
        switch language {
        case .chinese:
            heading = "# 原待办"
            goalPrefix = "> 目标："
        case .english:
            heading = "# Migrated To-Dos"
            goalPrefix = "> Goal: "
        case .korean:
            heading = "# 기존 할 일"
            goalPrefix = "> 목표: "
        }

        var sections: [String] = [heading]
        if !goal.isEmpty {
            sections.append(goalPrefix + goal)
        }

        var lines: [String] = []
        lines.reserveCapacity(undone.count + done.count)
        for item in undone {
            lines.append("- [ ] \(item.text)")
        }
        for item in done {
            lines.append("- [x] \(item.text)")
        }
        if !lines.isEmpty {
            sections.append(lines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    static func deterministicUUID(namespace: String, payload: String) -> UUID {
        let digest = SHA256.hash(data: Data((namespace + ":" + payload).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func deterministicGoalMigrationID(
        goal: String,
        todos: [LegacyGoalTodoItem]
    ) -> UUID {
        let todoPart = todos.map { "\($0.id.uuidString)|\($0.isDone ? 1 : 0)|\($0.text)" }
            .joined(separator: "\n")
        return deterministicUUID(
            namespace: "NotchNotes.LegacyGoalMigration.v1",
            payload: "\(goal)\n---\n\(todoPart)"
        )
    }

    static func normalizeSingleLine(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func retireFileToBackup(
        _ sourceURL: URL,
        in directoryURL: URL,
        now: Date,
        fileMover: FileMover
    ) throws -> URL {
        let fm = FileManager.default
        let baseName = sourceURL.lastPathComponent + ".migrated"
        var candidate = directoryURL.appendingPathComponent(baseName)
        if fm.fileExists(atPath: candidate.path) {
            let stamp = Int(now.timeIntervalSince1970)
            var suffix = 0
            repeat {
                let name = suffix == 0
                    ? "\(baseName)-\(stamp)"
                    : "\(baseName)-\(stamp)-\(suffix)"
                candidate = directoryURL.appendingPathComponent(name)
                suffix += 1
            } while fm.fileExists(atPath: candidate.path)
        }
        try fileMover(sourceURL, candidate)
        return candidate
    }

    static func isFileNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isFileNotFoundError(underlying)
        }
        return false
    }
}
