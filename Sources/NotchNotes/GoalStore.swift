import CryptoKit
import Darwin
import Foundation
import NotchNotesCore

struct GoalTodoItem: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var text: String
    var isDone: Bool
    var completedDay: String?

    init(id: UUID = UUID(), text: String = "", isDone: Bool = false, completedDay: String? = nil) {
        self.id = id
        self.text = text
        self.isDone = isDone
        self.completedDay = completedDay
    }
}

struct PersistedGoalState: Codable, Equatable, Sendable {
    var version: Int
    var goal: String
    var todos: [GoalTodoItem]
    var lastOpenedDay: String?
    var lastCleanupDay: String?
    var updatedAt: Date

    init(
        version: Int = 1,
        goal: String = "",
        todos: [GoalTodoItem] = [],
        lastOpenedDay: String? = nil,
        lastCleanupDay: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.goal = goal
        self.todos = todos
        self.lastOpenedDay = lastOpenedDay
        self.lastCleanupDay = lastCleanupDay ?? lastOpenedDay
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, goal, todos, lastOpenedDay, lastCleanupDay, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        goal = try container.decodeIfPresent(String.self, forKey: .goal) ?? ""
        todos = try container.decode([GoalTodoItem].self, forKey: .todos)
        lastOpenedDay = try container.decodeIfPresent(String.self, forKey: .lastOpenedDay)
        lastCleanupDay = try container.decodeIfPresent(String.self, forKey: .lastCleanupDay) ?? lastOpenedDay
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

/// Normalized semantic view of a `goal.json` state (ignoring `updatedAt` timestamps and legacy `goal`).
struct GoalSemanticState: Codable, Equatable, Sendable {
    var todos: [GoalTodoItem]
    var lastOpenedDay: String?
    var lastCleanupDay: String?

    static let empty = GoalSemanticState(todos: [], lastOpenedDay: nil, lastCleanupDay: nil)
}

/// Recovery envelope persisted to isolated `UserDefaults` when writing `goal.json` fails.
/// Stores both the last synced disk baseline and the full local state so relaunch runs
/// the exact same 3-way merge function and clears the envelope only after disk write succeeds.
private struct GoalRecoveryEnvelope: Codable, Equatable, Sendable {
    var version: Int = 2
    var base: GoalSemanticState
    var local: GoalSemanticState
}

struct GoalOpenOutcome: Equatable, Sendable {
    let isFirstOpenToday: Bool
    let didCleanupCompletedTodos: Bool
    let shouldRouteToTodayPage: Bool
}

enum GoalStoreError: LocalizedError, Sendable {
    case archiveUnreadable
    case directoryUnavailable(String)
    case persistFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveUnreadable:
            return "Existing goal archive could not be read or backed up; refusing to overwrite."
        case let .directoryUnavailable(path):
            return "Storage directory is unavailable: \(path)"
        case let .persistFailed(reason):
            return "Failed to save to-do page: \(reason)"
        }
    }
}

@MainActor
final class GoalStore: ObservableObject {
    static let archiveFileName = "goal.json"

    @Published private(set) var todos: [GoalTodoItem] = []
    @Published private(set) var lastOpenedDay: String?
    @Published private(set) var lastCleanupDay: String?
    @Published private(set) var isWriteBlockedDueToLoadError = false
    @Published private(set) var lastLoadWarningMessage: String?
    @Published private(set) var lastSaveErrorMessage: String?
    @Published private(set) var baseDirectoryURL: URL
    /// Incremented whenever pre-switch persistence or migration fails so UI can restore focus.
    @Published private(set) var lastMigrationFailureCount: Int = 0

    private var archiveURL: URL
    private let calendar: Calendar
    private let nowProvider: () -> Date
    private let defaults: UserDefaults?
    private let isEphemeral: Bool
    private var allowsCreatingMissingBaseDirectory: Bool
    private var wasDirectoryMissingAtLoad = false
    private var sawDirectoryMissingSinceLoad = false
    /// Last normalized semantic content successfully loaded from or written to `archiveURL`.
    private var baseState: GoalSemanticState = .empty
    /// Tracks whether the archive was empty/corrupt so metadata-only opens never clobber it
    /// before a sync tool can restore a valid file.
    private var diskWasEmptyOrCorrupt = false
    private var lastBackedUpCorruptBytes: Data?
    /// True while in-memory edits have not yet been durably written to `archiveURL`.
    private var hasUnsavedLocalChanges = false
    private var pendingSave: DispatchWorkItem?
    private var pendingRetrySave: DispatchWorkItem?
    private struct DiskFileStat: Equatable {
        let dev: dev_t
        let ino: ino_t
        let mode: mode_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    private var lastKnownDiskStat: DiskFileStat?
    private var isDirty = false
    private(set) var diskArchiveDecodeCount = 0
    private static let saveDelay: TimeInterval = 0.25
    private static let retrySaveDelay: TimeInterval = 1.5

    init(
        baseDirectoryURL: URL? = nil,
        calendar: Calendar = .current,
        nowProvider: @escaping () -> Date = Date.init,
        isEphemeral: Bool = false,
        allowsCreatingMissingBaseDirectory: Bool? = nil,
        defaults: UserDefaults? = nil
    ) {
        let builtInDefault = NoteStorage.builtInDefaultDataDirectoryURL()?.standardizedFileURL
        let resolvedBase = (baseDirectoryURL
            ?? builtInDefault
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NotchNotes", isDirectory: true))
            .standardizedFileURL
        self.baseDirectoryURL = resolvedBase
        self.archiveURL = resolvedBase.appendingPathComponent(Self.archiveFileName)
        self.calendar = calendar
        self.nowProvider = nowProvider
        self.defaults = defaults
        self.isEphemeral = isEphemeral
        if let explicit = allowsCreatingMissingBaseDirectory {
            self.allowsCreatingMissingBaseDirectory = explicit
        } else if let builtInDefault {
            self.allowsCreatingMissingBaseDirectory = resolvedBase.resolvingSymlinksInPath().path
                == builtInDefault.resolvingSymlinksInPath().path
        } else {
            self.allowsCreatingMissingBaseDirectory = false
        }
        if !isEphemeral {
            loadFromCurrentArchive()
        }
    }

    static func ephemeral() -> GoalStore {
        GoalStore(
            baseDirectoryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("NotchNotes-ephemeral", isDirectory: true),
            isEphemeral: true
        )
    }

    var fileURL: URL {
        archiveURL
    }

    var undoneTodos: [GoalTodoItem] {
        todos.filter { !$0.isDone && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var doneTodos: [GoalTodoItem] {
        todos.filter { $0.isDone && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var heroTodo: GoalTodoItem? {
        undoneTodos.first
    }

    var secondaryUndoneTodos: [GoalTodoItem] {
        Array(undoneTodos.dropFirst())
    }

    var hasUndoneTodos: Bool {
        heroTodo != nil
    }

    var hasDoneTodos: Bool {
        !doneTodos.isEmpty
    }

    var hasAnyTodos: Bool {
        hasUndoneTodos || hasDoneTodos
    }

    static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    static func normalizedTodoText(_ rawText: String) -> String {
        rawText
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Deterministic UUID derived from legacy `goal` text via SHA-256 so re-running legacy
    /// migration after a failed write + restart produces the exact same ID and never duplicates.
    static func legacyMigratedTodoID(for normalizedGoalText: String) -> UUID {
        let digest = SHA256.hash(data: Data(("NotchNotes.LegacyGoal.v1:" + normalizedGoalText).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5 style
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    // MARK: - Unified Normalization & 3-Way Merge

    static func normalizePersistedState(_ state: PersistedGoalState) -> (semantic: GoalSemanticState, didMigrateLegacyGoal: Bool) {
        let migratedGoal = normalizedTodoText(state.goal)
        var cleaned = state.todos.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var didMigrate = false
        if !migratedGoal.isEmpty {
            // An older app can set the goal again after the previous migration succeeded.
            // Probe deterministically so retrying the same unwritten archive reuses the ID.
            let occupied = Set(cleaned.map(\.id))
            var legacyID = legacyMigratedTodoID(for: migratedGoal)
            while occupied.contains(legacyID) {
                legacyID = legacyMigratedTodoID(for: legacyID.uuidString + ":" + migratedGoal)
            }
            cleaned.insert(GoalTodoItem(id: legacyID, text: migratedGoal), at: 0)
            didMigrate = true
        }
        let semantic = GoalSemanticState(
            todos: cleaned,
            lastOpenedDay: state.lastOpenedDay,
            lastCleanupDay: state.lastCleanupDay ?? state.lastOpenedDay
        )
        return (semantic, didMigrate)
    }

    /// Pure 3-way merge of `disk` and `local` against common `base`:
    /// - If `disk == base`: disk unchanged -> `local` wins completely (edits, done, delete, order).
    /// - If `local == base`: local unchanged -> `disk` wins completely.
    /// - If both changed: merge by `UUID` against `base`:
    ///   - Single-sided edit, completion, or deletion wins.
    ///   - Both edited the same item's text differently -> keep both copies.
    ///   - Deletion on one side vs text edit on the other -> keep the edited version.
    ///   - `lastCleanupDay` takes the earlier non-nil day so late-restored old completed items
    ///     are never skipped during cross-day cleanup.
    static func threeWayMerge(
        base: GoalSemanticState,
        disk: GoalSemanticState,
        local: GoalSemanticState
    ) -> GoalSemanticState {
        if disk == base { return local }
        if local == base { return disk }

        let baseByID = Dictionary(uniqueKeysWithValues: base.todos.map { ($0.id, $0) })
        let diskByID = Dictionary(uniqueKeysWithValues: disk.todos.map { ($0.id, $0) })
        let localByID = Dictionary(uniqueKeysWithValues: local.todos.map { ($0.id, $0) })

        // Choose base ordering: prefer local order if local reordered surviving base items while disk did not.
        let baseSurvivingInLocal = local.todos.map(\.id).filter { baseByID[$0] != nil && diskByID[$0] != nil }
        let baseSurvivingInDisk = disk.todos.map(\.id).filter { baseByID[$0] != nil && localByID[$0] != nil }
        let baseOrderOfSurviving = base.todos.map(\.id).filter { diskByID[$0] != nil && localByID[$0] != nil }
        let localReordered = baseSurvivingInLocal != baseOrderOfSurviving && baseSurvivingInDisk == baseOrderOfSurviving

        var orderedIDs: [UUID] = []
        var seenIDs = Set<UUID>()
        let primaryList = localReordered ? local.todos : disk.todos
        let secondaryList = localReordered ? disk.todos : local.todos
        for item in primaryList where seenIDs.insert(item.id).inserted {
            orderedIDs.append(item.id)
        }
        for item in secondaryList where seenIDs.insert(item.id).inserted {
            orderedIDs.append(item.id)
        }

        // Cross-side deduplication only for brand-new additions when baseline had no todos (e.g. startup from empty/unreadable).
        var addedFromDiskSignatures = Set<String>()
        var addedFromLocalSignatures = Set<String>()
        func signature(for item: GoalTodoItem) -> String {
            "\(normalizedTodoText(item.text))|\(item.isDone)"
        }

        var mergedTodos: [GoalTodoItem] = []
        for id in orderedIDs {
            let b = baseByID[id]
            let d = diskByID[id]
            let l = localByID[id]

            switch (b, d, l) {
            case let (b?, d?, l?):
                let diskTextChanged = d.text != b.text
                let localTextChanged = l.text != b.text
                let diskDoneChanged = d.isDone != b.isDone || d.completedDay != b.completedDay
                let localDoneChanged = l.isDone != b.isDone || l.completedDay != b.completedDay

                if diskTextChanged && localTextChanged && d.text != l.text {
                    // Both sides edited the same item's text differently -> preserve BOTH copies.
                    // The active editor continues writing to the local ID.
                    mergedTodos.append(l)
                    var external = d
                    external.id = UUID()
                    mergedTodos.append(external)
                } else {
                    let text = localTextChanged ? l.text : d.text
                    let isDone: Bool
                    let completedDay: String?
                    if localDoneChanged && !diskDoneChanged {
                        isDone = l.isDone
                        completedDay = l.completedDay
                    } else if diskDoneChanged && !localDoneChanged {
                        isDone = d.isDone
                        completedDay = d.completedDay
                    } else if localDoneChanged && diskDoneChanged {
                        isDone = l.isDone || d.isDone
                        completedDay = isDone ? [l.completedDay, d.completedDay].compactMap { $0 }.max() : nil
                    } else {
                        isDone = b.isDone
                        completedDay = b.completedDay
                    }
                    mergedTodos.append(GoalTodoItem(
                        id: id,
                        text: text,
                        isDone: isDone,
                        completedDay: completedDay
                    ))
                }

            case let (b?, nil, l?):
                // Deleted on disk; keep ONLY if local edited its text.
                if l.text != b.text {
                    mergedTodos.append(l)
                }

            case let (b?, d?, nil):
                // Deleted locally; keep ONLY if disk edited its text.
                if d.text != b.text {
                    mergedTodos.append(d)
                }

            case (_?, nil, nil):
                // Deleted on both sides.
                break

            case let (nil, d?, nil):
                let sig = signature(for: d)
                if !(base.todos.isEmpty && addedFromLocalSignatures.contains(sig)) {
                    mergedTodos.append(d)
                    addedFromDiskSignatures.insert(sig)
                }

            case let (nil, nil, l?):
                let sig = signature(for: l)
                if !(base.todos.isEmpty && addedFromDiskSignatures.contains(sig)) {
                    mergedTodos.append(l)
                    addedFromLocalSignatures.insert(sig)
                }

            case let (nil, d?, l?):
                // Same UUID added on both sides (e.g. deterministic legacy goal ID).
                if d.text != l.text {
                    // The active editor continues writing to the local ID.
                    mergedTodos.append(l)
                    var external = d
                    external.id = UUID()
                    mergedTodos.append(external)
                } else {
                    let isDone = d.isDone || l.isDone
                    let completedDay = isDone ? [d.completedDay, l.completedDay].compactMap { $0 }.max() : nil
                    mergedTodos.append(GoalTodoItem(id: id, text: d.text, isDone: isDone, completedDay: completedDay))
                }

            case (nil, nil, nil):
                break
            }
        }

        // Cleanup day: always pick the EARLIER non-nil cleanup day so cross-day cleanup never skips
        // old completed items brought in by a late-restored or externally updated archive.
        let mergedCleanupDay: String? = {
            switch (disk.lastCleanupDay, local.lastCleanupDay) {
            case let (d?, l?): return min(d, l)
            case let (d?, nil): return d
            case let (nil, l?): return l
            case (nil, nil): return nil
            }
        }()

        let mergedOpenedDay: String? = {
            let localChanged = local.lastOpenedDay != base.lastOpenedDay
            let diskChanged = disk.lastOpenedDay != base.lastOpenedDay
            if localChanged && !diskChanged { return local.lastOpenedDay }
            if diskChanged && !localChanged { return disk.lastOpenedDay }
            return [disk.lastOpenedDay, local.lastOpenedDay].compactMap { $0 }.max()
        }()

        return GoalSemanticState(
            todos: mergedTodos,
            lastOpenedDay: mergedOpenedDay,
            lastCleanupDay: mergedCleanupDay
        )
    }

    // MARK: - Unified Cross-Day Cleanup & Panel Opening

    /// Runs cross-day cleanup in memory using `lastCleanupDay ?? lastOpenedDay`.
    /// Returns true if any completed todo was removed.
    @discardableResult
    private func applyCrossDayCleanupInMemory(now currentDate: Date) -> (didCleanup: Bool, didMutate: Bool) {
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        let effectiveLastCleanup = lastCleanupDay ?? lastOpenedDay

        guard effectiveLastCleanup != today else {
            return (false, false)
        }

        if effectiveLastCleanup != nil {
            let surviving = todos.filter { item in
                guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
                if !item.isDone { return true }
                return item.completedDay == today
            }
            let removedDone = todos.contains { item in
                item.isDone && item.completedDay != today
            }
            let changedList = surviving != todos
            todos = surviving
            lastCleanupDay = today
            return (removedDone, removedDone || changedList || lastCleanupDay != baseState.lastCleanupDay)
        } else {
            lastCleanupDay = today
            return (false, false)
        }
    }

    /// Performs cross-day cleanup at most once per local calendar day, without consuming
    /// today's first-open routing (`lastOpenedDay`).
    @discardableResult
    func performCrossDayCleanupIfNeeded(now: Date? = nil) -> Bool {
        let currentDate = now ?? nowProvider()
        _ = syncWithDisk(forWrite: false, now: currentDate)

        let (didCleanup, didMutate) = applyCrossDayCleanupInMemory(now: currentDate)
        if didMutate && !(diskWasEmptyOrCorrupt && persistedTodos.isEmpty) {
            hasUnsavedLocalChanges = true
            persistNow()
        }
        return didCleanup
    }

    /// Evaluates whether this ordinary panel open is the first open on the current local calendar day.
    /// - Never runs on a timer; only invoked when the panel opens so midnight rollover never
    ///   interrupts active typing.
    /// - Routes to the Today page ONLY if there is at least one undone todo after cross-day cleanup.
    @discardableResult
    func handlePanelOpening(now: Date? = nil) -> GoalOpenOutcome {
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        let syncOutcome = syncWithDisk(forWrite: false, now: currentDate)
        let (didCleanup, didCleanupMutate) = applyCrossDayCleanupInMemory(now: currentDate)

        guard lastOpenedDay != today else {
            if didCleanupMutate || (syncOutcome == .mergedNeedsWrite && hasUnsavedLocalChanges) {
                hasUnsavedLocalChanges = true
                persistNow()
            }
            return GoalOpenOutcome(
                isFirstOpenToday: false,
                didCleanupCompletedTodos: didCleanup,
                shouldRouteToTodayPage: false
            )
        }

        lastOpenedDay = today
        lastCleanupDay = today
        // If disk is currently empty/corrupt and user has no todos, avoid overwriting it with
        // an empty list so a later-restored valid archive can still be recovered cleanly.
        if diskWasEmptyOrCorrupt && persistedTodos.isEmpty {
            return GoalOpenOutcome(
                isFirstOpenToday: true,
                didCleanupCompletedTodos: didCleanup,
                shouldRouteToTodayPage: hasUndoneTodos
            )
        }
        // Only treat metadata-only open as an unsaved user edit if the directory is currently online;
        // if offline at launch, do not mark empty memory as conflicting with a later-reconnected disk.
        if directoryExistsOnDisk() || allowsCreatingMissingBaseDirectory {
            hasUnsavedLocalChanges = true
        }
        persistNow()

        return GoalOpenOutcome(
            isFirstOpenToday: true,
            didCleanupCompletedTodos: didCleanup,
            shouldRouteToTodayPage: hasUndoneTodos
        )
    }

    /// Marks today as already opened without mutating todos (useful for isolated tests that
    /// focus on note-tab features rather than daily first-open routing).
    func markOpenedTodayForTesting(now: Date? = nil) {
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        lastOpenedDay = today
        lastCleanupDay = today
        hasUnsavedLocalChanges = true
        persistNow()
    }

    // MARK: - Todo Mutations

    @discardableResult
    func appendTodo(text: String, isDone: Bool = false) -> GoalTodoItem? {
        _ = reconcileDiskIfDirectoryReturned()
        let normalized = Self.normalizedTodoText(text)
        guard !normalized.isEmpty else { return nil }
        let item = GoalTodoItem(text: normalized, isDone: isDone)
        todos.append(item)
        hasUnsavedLocalChanges = true
        persistNow()
        return item
    }

    func updateTodoText(_ text: String, for id: UUID, persistImmediately: Bool = false) {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        let flattened = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if flattened.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = removeTodo(id: id)
            return
        }
        let targetText = persistImmediately ? flattened.trimmingCharacters(in: .whitespacesAndNewlines) : flattened
        guard todos[index].text != targetText else {
            if persistImmediately && (isDirty || hasUnsavedLocalChanges) {
                persistNow()
            }
            return
        }
        todos[index].text = targetText
        hasUnsavedLocalChanges = true
        if persistImmediately {
            persistNow()
        } else {
            scheduleSave()
        }
    }

    /// Marks the todo done and persists immediately so closing, flipping pages, or quitting
    /// mid-animation never loses or mis-toggles data.
    /// Runs cross-day cleanup first and records `completedDay` so completions after midnight
    /// or after wake-from-sleep survive until the following day.
    @discardableResult
    func completeTodo(id: UUID) -> Bool {
        let currentDate = nowProvider()
        _ = reconcileDiskIfDirectoryReturned()
        _ = applyCrossDayCleanupInMemory(now: currentDate)
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return false }
        guard !todos[index].isDone else { return false }
        guard !todos[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        todos[index].isDone = true
        todos[index].completedDay = today
        lastCleanupDay = today
        hasUnsavedLocalChanges = true
        persistNow()
        return true
    }

    /// Restores a completed todo back to the end of the undone list and persists immediately.
    @discardableResult
    func restoreTodo(id: UUID) -> Bool {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return false }
        guard todos[index].isDone else { return false }
        var item = todos.remove(at: index)
        item.isDone = false
        item.completedDay = nil
        todos.append(item)
        hasUnsavedLocalChanges = true
        persistNow()
        return true
    }

    func toggleTodoDone(for id: UUID) {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        if todos[index].isDone {
            _ = restoreTodo(id: id)
        } else {
            _ = completeTodo(id: id)
        }
    }

    /// Removes the todo with `id` and persists immediately.
    /// Returns the ID of a neighboring undone item if available.
    @discardableResult
    func removeTodo(id: UUID) -> UUID? {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return nil }
        todos.remove(at: index)
        hasUnsavedLocalChanges = true
        persistNow()
        let focusIndex = max(0, index - 1)
        return todos.indices.contains(focusIndex) ? todos[focusIndex].id : nil
    }

    /// Reorders an undone todo to `destinationIndex` within `undoneTodos` (0 = Hero),
    /// preserving all completed todos in their relative order, and persists immediately.
    @discardableResult
    func moveUndoneTodo(id: UUID, toUndoneIndex destinationIndex: Int) -> Bool {
        _ = reconcileDiskIfDirectoryReturned()
        var undone = undoneTodos
        guard let sourceIndex = undone.firstIndex(where: { $0.id == id }) else { return false }
        let targetIndex = min(max(destinationIndex, 0), undone.count - 1)
        guard sourceIndex != targetIndex else { return false }
        let moved = undone.remove(at: sourceIndex)
        undone.insert(moved, at: targetIndex)
        let done = doneTodos
        todos = undone + done
        hasUnsavedLocalChanges = true
        persistNow()
        return true
    }

    @discardableResult
    func flush() -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        pendingRetrySave?.cancel()
        pendingRetrySave = nil
        if isDirty || hasUnsavedLocalChanges {
            return persistNow()
        }
        // The archive may have disappeared since the last successful save.
        if !isEphemeral, !todos.isEmpty, !FileManager.default.fileExists(atPath: archiveURL.path),
           directoryExistsOnDisk() {
            return persistNow()
        }
        return true
    }

    func rebind(to newBaseDirectoryURL: URL, flushPrevious: Bool = true) {
        let resolved = newBaseDirectoryURL.standardizedFileURL
        guard resolved != baseDirectoryURL else { return }
        pendingSave?.cancel()
        pendingSave = nil
        pendingRetrySave?.cancel()
        pendingRetrySave = nil
        if flushPrevious && directoryExistsOnDisk() {
            guard flush() else { return }
        }
        baseDirectoryURL = resolved
        archiveURL = resolved.appendingPathComponent(Self.archiveFileName)
        if let builtInDefault = NoteStorage.builtInDefaultDataDirectoryURL()?.standardizedFileURL {
            allowsCreatingMissingBaseDirectory = resolved.resolvingSymlinksInPath().path
                == builtInDefault.resolvingSymlinksInPath().path
        } else {
            allowsCreatingMissingBaseDirectory = false
        }
        isDirty = false
        hasUnsavedLocalChanges = false
        baseState = .empty
        lastKnownDiskStat = nil
        wasDirectoryMissingAtLoad = false
        sawDirectoryMissingSinceLoad = false
        diskWasEmptyOrCorrupt = false
        lastBackedUpCorruptBytes = nil
        loadFromCurrentArchive()
    }

    // MARK: - Migration & Pre-Switch Persistence (Unified for Empty & Existing-Notes Directories)

    static func checkedArchive(in directory: URL) throws -> PersistedGoalState? {
        let url = directory.appendingPathComponent(archiveFileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if isFileNotFoundError(error) { return nil }
            throw StorageDirectoryError.migrationFailed("无法读取 " + url.path)
        }
        guard let state = try? JSONDecoder().decode(PersistedGoalState.self, from: data) else {
            throw StorageDirectoryError.migrationFailed("待办页存档损坏 " + url.path)
        }
        return state
    }

    /// Runs the unified persistence/sync rules before switching directories (both existing-notes
    /// and empty destination directories). Never overwrites external disk updates when local is
    /// clean; aborts with `StorageDirectoryError.migrationFailed` if local edits cannot be persisted.
    func notifySwitchAborted() {
        lastMigrationFailureCount += 1
    }

    func ensurePersistedBeforeSwitch() throws {
        pendingSave?.cancel()
        pendingSave = nil
        pendingRetrySave?.cancel()
        pendingRetrySave = nil

        do {
            if isDirty || hasUnsavedLocalChanges {
                guard persistNow() else {
                    let detail = lastSaveErrorMessage.map { " \($0)" } ?? ""
                    throw StorageDirectoryError.migrationFailed("当前待办未能保存，仍在使用 " + archiveURL.path + detail)
                }
            } else {
                // Local is clean: sync with disk so external updates are adopted instead of overwritten.
                let outcome = syncWithDisk(forWrite: false, now: nowProvider())
                if outcome == .failed || isWriteBlockedDueToLoadError {
                    let detail = lastSaveErrorMessage.map { " \($0)" } ?? ""
                    throw StorageDirectoryError.migrationFailed("待办页存档不可读 " + archiveURL.path + detail)
                }
                if outcome == .mergedNeedsWrite || hasUnsavedLocalChanges {
                    guard persistNow() else {
                        let detail = lastSaveErrorMessage.map { " \($0)" } ?? ""
                        throw StorageDirectoryError.migrationFailed("当前待办未能保存，仍在使用 " + archiveURL.path + detail)
                    }
                }
            }
            guard !isWriteBlockedDueToLoadError else {
                throw StorageDirectoryError.migrationFailed("待办页存档不可读 " + archiveURL.path)
            }
        } catch {
            lastMigrationFailureCount += 1
            throw error
        }
    }

    func prepareMigration(to staging: URL, memoryOnly: Bool = false) throws {
        pendingSave?.cancel()
        pendingSave = nil
        pendingRetrySave?.cancel()
        pendingRetrySave = nil

        do {
            if memoryOnly {
                guard !isWriteBlockedDueToLoadError else {
                    throw StorageDirectoryError.migrationFailed("待办页存档不可读 " + archiveURL.path)
                }
                guard !todos.isEmpty || lastOpenedDay != nil || lastCleanupDay != nil else {
                    return
                }
                let snapshot = currentSnapshot()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(snapshot)
                let target = staging.appendingPathComponent(Self.archiveFileName)
                try data.write(to: target, options: .withoutOverwriting)
                guard try Self.checkedArchive(in: staging) == snapshot else {
                    throw StorageDirectoryError.migrationFailed("待办页存档校验失败 " + target.path)
                }
                return
            }

            try ensurePersistedBeforeSwitch()
            let saved = try Self.checkedArchive(in: baseDirectoryURL)
            guard let finalSaved = saved else { return }
            let data = try Data(contentsOf: archiveURL)
            let target = staging.appendingPathComponent(Self.archiveFileName)
            try data.write(to: target, options: .withoutOverwriting)
            guard try Self.checkedArchive(in: staging) == finalSaved else {
                throw StorageDirectoryError.migrationFailed("待办页存档校验失败 " + target.path)
            }
        } catch {
            lastMigrationFailureCount += 1
            throw error
        }
    }

    // MARK: - Unified Disk Read / Reconcile / Write Pipeline

    private enum DiskArchiveStatus {
        case missingDirectory
        case fileNotFound
        case unreadable(Error)
        case emptyOrCorrupt(Data)
        case valid(state: PersistedGoalState, semantic: GoalSemanticState, didMigrateLegacyGoal: Bool, fileStat: DiskFileStat?)
    }

    private enum DiskSyncOutcome {
        case noWriteNeeded
        case adoptedDisk
        case readyToWriteLocal
        case mergedNeedsWrite
        case failed
    }

    private var persistedTodos: [GoalTodoItem] {
        todos.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func currentSemanticState() -> GoalSemanticState {
        GoalSemanticState(
            todos: persistedTodos,
            lastOpenedDay: lastOpenedDay,
            lastCleanupDay: lastCleanupDay
        )
    }

    private func currentSnapshot() -> PersistedGoalState {
        PersistedGoalState(
            version: 1,
            goal: "",
            todos: persistedTodos,
            lastOpenedDay: lastOpenedDay,
            lastCleanupDay: lastCleanupDay,
            updatedAt: nowProvider()
        )
    }

    private func currentArchiveStat() -> DiskFileStat? {
        var st = stat()
        guard stat(archiveURL.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DiskFileStat(
            dev: st.st_dev,
            ino: st.st_ino,
            mode: st.st_mode,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec
        )
    }

    private func inspectDiskArchive() -> DiskArchiveStatus {
        guard directoryExistsOnDisk() else {
            return .missingDirectory
        }
        diskArchiveDecodeCount += 1
        let statBeforeRead = currentArchiveStat()
        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                return .fileNotFound
            }
            return .unreadable(error)
        }
        guard let decoded = try? JSONDecoder().decode(PersistedGoalState.self, from: rawData) else {
            return .emptyOrCorrupt(rawData)
        }
        let statAfterRead = currentArchiveStat()
        let stableStat = (statBeforeRead != nil && statBeforeRead == statAfterRead) ? statBeforeRead : nil
        let normalized = Self.normalizePersistedState(decoded)
        return .valid(
            state: decoded,
            semantic: normalized.semantic,
            didMigrateLegacyGoal: normalized.didMigrateLegacyGoal,
            fileStat: stableStat
        )
    }

    private func scheduleSave() {
        isDirty = true
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingSave = nil
            self?.persistNow()
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Evaluates disk against `baseState` and `hasUnsavedLocalChanges` using the single unified rule.
    private func syncWithDisk(forWrite: Bool, now currentDate: Date) -> DiskSyncOutcome {
        guard !isEphemeral else { return forWrite ? .readyToWriteLocal : .noWriteNeeded }

        let offlineResult = reconcileDiskIfDirectoryReturned()
        switch offlineResult {
        case .adoptedDiskWithoutConflict, .adoptedDiskAfterConflict:
            clearRecoveryEnvelopeFromDefaults()
            lastSaveErrorMessage = nil
            return .adoptedDisk
        case .blocked:
            isDirty = true
            lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
            if hasUnsavedLocalChanges {
                saveRecoveryEnvelopeToDefaults()
            }
            return .failed
        case .readyToWriteMemory, .none:
            break
        }

        // Fast-path: when archive metadata (dev/ino/mode/size/mtime/ctime) is unchanged since
        // our last synced baseline and the store has no error/offline flags, skip disk read + JSON decode.
        if !isWriteBlockedDueToLoadError,
           !diskWasEmptyOrCorrupt,
           !wasDirectoryMissingAtLoad,
           !sawDirectoryMissingSinceLoad,
           let cachedStat = lastKnownDiskStat,
           let liveStat = currentArchiveStat(),
           liveStat == cachedStat {
            if forWrite || hasUnsavedLocalChanges {
                return .readyToWriteLocal
            }
            return .noWriteNeeded
        }

        switch inspectDiskArchive() {
        case .missingDirectory:
            lastKnownDiskStat = nil
            if !forWrite {
                return .noWriteNeeded
            }
            if allowsCreatingMissingBaseDirectory {
                do {
                    try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
                    return .readyToWriteLocal
                } catch {
                    isDirty = true
                    lastSaveErrorMessage = GoalStoreError.persistFailed(error.localizedDescription).errorDescription
                    if hasUnsavedLocalChanges { saveRecoveryEnvelopeToDefaults() }
                    scheduleRetrySave()
                    return .failed
                }
            } else {
                sawDirectoryMissingSinceLoad = true
                isDirty = true
                lastSaveErrorMessage = GoalStoreError.directoryUnavailable(baseDirectoryURL.path).errorDescription
                if hasUnsavedLocalChanges { saveRecoveryEnvelopeToDefaults() }
                return .failed
            }

        case let .unreadable(error):
            lastKnownDiskStat = nil
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read goal.json (\(error.localizedDescription)); store kept read-only."
            lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
            if hasUnsavedLocalChanges {
                isDirty = true
                saveRecoveryEnvelopeToDefaults()
            }
            if forWrite { scheduleRetrySave() }
            return .failed

        case let .emptyOrCorrupt(rawData):
            lastKnownDiskStat = nil
            if lastBackedUpCorruptBytes != rawData {
                let backedUp = backupArchiveBytes(rawData, prefix: "goal.corrupt")
                if !backedUp {
                    isWriteBlockedDueToLoadError = true
                    lastLoadWarningMessage = "Corrupted goal.json could not be backed up; store kept read-only."
                    lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
                    if hasUnsavedLocalChanges {
                        isDirty = true
                        saveRecoveryEnvelopeToDefaults()
                    }
                    return .failed
                }
                lastBackedUpCorruptBytes = rawData
                lastLoadWarningMessage = "Corrupted goal.json was backed up before starting fresh."
            }
            isWriteBlockedDueToLoadError = false
            diskWasEmptyOrCorrupt = true
            if forWrite && hasUnsavedLocalChanges {
                return .readyToWriteLocal
            }
            return .noWriteNeeded

        case .fileNotFound:
            lastKnownDiskStat = nil
            isWriteBlockedDueToLoadError = false
            diskWasEmptyOrCorrupt = false
            lastBackedUpCorruptBytes = nil
            // An explicit deletion is a valid archive with an empty list, not a missing file.
            if !forWrite && !persistedTodos.isEmpty {
                hasUnsavedLocalChanges = true
                isDirty = true
                return .mergedNeedsWrite
            }
            return forWrite ? .readyToWriteLocal : .noWriteNeeded

        case let .valid(_, diskSemantic, didMigrateLegacyGoal, fileStat):
            isWriteBlockedDueToLoadError = false
            diskWasEmptyOrCorrupt = false
            lastBackedUpCorruptBytes = nil
            lastKnownDiskStat = didMigrateLegacyGoal ? nil : fileStat
            let localSemantic = currentSemanticState()

            if diskSemantic == baseState {
                // Disk unchanged -> local wins completely.
                if forWrite || hasUnsavedLocalChanges || didMigrateLegacyGoal {
                    return .readyToWriteLocal
                }
                return .noWriteNeeded
            }

            if !hasUnsavedLocalChanges {
                // Disk changed, local has no unsaved edits -> adopt disk without overwriting!
                let today = Self.localDayKey(for: currentDate, calendar: calendar)
                let hadOpenedTodayInMemory = (lastOpenedDay == today || lastCleanupDay == today)
                let mergedDayCleanup: String? = {
                    if hadOpenedTodayInMemory, let diskCleanup = diskSemantic.lastCleanupDay {
                        return min(diskCleanup, today)
                    }
                    return diskSemantic.lastCleanupDay
                }()
                todos = diskSemantic.todos
                lastOpenedDay = hadOpenedTodayInMemory ? max(diskSemantic.lastOpenedDay ?? today, today) : diskSemantic.lastOpenedDay
                lastCleanupDay = mergedDayCleanup
                baseState = diskSemantic
                if hadOpenedTodayInMemory {
                    let (_, didMutate) = applyCrossDayCleanupInMemory(now: currentDate)
                    if didMutate {
                        hasUnsavedLocalChanges = true
                        return .mergedNeedsWrite
                    }
                }
                if didMigrateLegacyGoal {
                    hasUnsavedLocalChanges = true
                    return .mergedNeedsWrite
                }
                return .adoptedDisk
            }

            // Both disk and local changed -> 3-way merge by ID against `baseState`.
            let today = Self.localDayKey(for: currentDate, calendar: calendar)
            let hadOpenedToday = (localSemantic.lastOpenedDay == today || localSemantic.lastCleanupDay == today)
            let merged = Self.threeWayMerge(base: baseState, disk: diskSemantic, local: localSemantic)
            todos = merged.todos
            lastOpenedDay = merged.lastOpenedDay
            lastCleanupDay = merged.lastCleanupDay
            baseState = diskSemantic
            if hadOpenedToday {
                _ = applyCrossDayCleanupInMemory(now: currentDate)
            }
            if currentSemanticState() == diskSemantic && !didMigrateLegacyGoal {
                hasUnsavedLocalChanges = false
                isDirty = false
                clearRecoveryEnvelopeFromDefaults()
                return .adoptedDisk
            }
            hasUnsavedLocalChanges = true
            isDirty = true
            return .mergedNeedsWrite
        }
    }

    @discardableResult
    func persistNow() -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        pendingRetrySave?.cancel()
        pendingRetrySave = nil
        if isEphemeral {
            baseState = currentSemanticState()
            isDirty = false
            hasUnsavedLocalChanges = false
            lastSaveErrorMessage = nil
            return true
        }

        let currentDate = nowProvider()
        let syncOutcome = syncWithDisk(forWrite: true, now: currentDate)
        switch syncOutcome {
        case .failed:
            return false
        case .noWriteNeeded, .adoptedDisk:
            isDirty = false
            hasUnsavedLocalChanges = false
            lastSaveErrorMessage = nil
            clearRecoveryEnvelopeFromDefaults()
            return true
        case .readyToWriteLocal, .mergedNeedsWrite:
            break
        }

        let snapshot = currentSnapshot()
        let semanticToWrite = currentSemanticState()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: archiveURL, options: .atomic)
            baseState = semanticToWrite
            lastKnownDiskStat = currentArchiveStat()
            isDirty = false
            hasUnsavedLocalChanges = false
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            diskWasEmptyOrCorrupt = false
            lastBackedUpCorruptBytes = nil
            lastSaveErrorMessage = nil
            clearRecoveryEnvelopeFromDefaults()
            return true
        } catch {
            // Preserve in-memory state on disk failure; save recovery envelope (base + local)
            // and schedule automatic retry.
            lastKnownDiskStat = nil
            isDirty = true
            hasUnsavedLocalChanges = true
            lastSaveErrorMessage = GoalStoreError.persistFailed(error.localizedDescription).errorDescription
            saveRecoveryEnvelopeToDefaults()
            scheduleRetrySave()
            return false
        }
    }

    private func scheduleRetrySave() {
        guard !isEphemeral else { return }
        pendingRetrySave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetrySave = nil
            guard self.isDirty || self.hasUnsavedLocalChanges else { return }
            _ = self.persistNow()
        }
        pendingRetrySave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retrySaveDelay, execute: work)
    }

    // MARK: - Recovery Envelope in Isolated UserDefaults

    private var recoveryDefaultsKey: String {
        "NotchNotes.GoalRecovery." + archiveURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func saveRecoveryEnvelopeToDefaults() {
        guard let defaults, !isEphemeral else { return }
        let envelope = GoalRecoveryEnvelope(
            version: 2,
            base: baseState,
            local: currentSemanticState()
        )
        if let data = try? JSONEncoder().encode(envelope) {
            defaults.set(data, forKey: recoveryDefaultsKey)
        }
    }

    private func loadRecoveryEnvelopeFromDefaults() -> GoalRecoveryEnvelope? {
        guard let defaults, !isEphemeral,
              let data = defaults.data(forKey: recoveryDefaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(GoalRecoveryEnvelope.self, from: data)
    }

    private func clearRecoveryEnvelopeFromDefaults() {
        guard let defaults, !isEphemeral else { return }
        defaults.removeObject(forKey: recoveryDefaultsKey)
    }

    // MARK: - Offline Drive Reconnect Reconciliation

    private func directoryExistsOnDisk() -> Bool {
        var info = stat()
        guard stat(baseDirectoryURL.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private enum ReconcileOutcome: Equatable {
        case none
        case readyToWriteMemory
        case adoptedDiskWithoutConflict
        case adoptedDiskAfterConflict
        case blocked
    }

    /// Reconciles memory with disk when a previously offline/missing storage directory returns:
    /// - Case c: No unsaved local changes -> adopt disk directly.
    /// - Case a: Disk matches `baseState` -> untouched externally, proceed writing memory directly.
    /// - Case b: Disk changed externally AND memory has unsaved changes -> write memory copy to
    ///   `goal.conflict-*.json` and adopt disk state while staying writable; only block writes if
    ///   writing the conflict copy fails.
    @discardableResult
    private func reconcileDiskIfDirectoryReturned() -> ReconcileOutcome {
        guard !isEphemeral, (wasDirectoryMissingAtLoad || sawDirectoryMissingSinceLoad) else {
            return .none
        }
        guard directoryExistsOnDisk() else {
            return .none
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                wasDirectoryMissingAtLoad = false
                sawDirectoryMissingSinceLoad = false
                isWriteBlockedDueToLoadError = false
                return .readyToWriteMemory
            }
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read reconnected goal.json (\(error.localizedDescription)); store kept read-only."
            return .blocked
        }

        let decoder = JSONDecoder()
        guard let diskState = try? decoder.decode(PersistedGoalState.self, from: rawData) else {
            let backedUp = backupArchiveBytes(rawData, prefix: "goal.corrupt")
            isWriteBlockedDueToLoadError = !backedUp
            lastLoadWarningMessage = backedUp
                ? "Corrupted goal.json was backed up after storage returned."
                : "Corrupted goal.json could not be backed up; store kept read-only."
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            return backedUp ? .readyToWriteMemory : .blocked
        }

        let normalized = Self.normalizePersistedState(diskState)
        let diskSemantic = normalized.semantic

        // Case c: No unsaved local edits -> adopt disk state cleanly.
        if !hasUnsavedLocalChanges {
            applyLoadedDiskSemantic(diskSemantic, didMigrateLegacyGoal: normalized.didMigrateLegacyGoal)
            return .adoptedDiskWithoutConflict
        }

        // Case a: Disk is identical to our last successfully synced baseline -> write memory cleanly.
        if diskSemantic == baseState {
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            isWriteBlockedDueToLoadError = false
            return .readyToWriteMemory
        }

        // If memory already matches disk semantically, adopt disk and clear dirty state.
        if currentSemanticState() == diskSemantic {
            applyLoadedDiskSemantic(diskSemantic, didMigrateLegacyGoal: normalized.didMigrateLegacyGoal)
            return .adoptedDiskWithoutConflict
        }

        // Case b: True offline-drive conflict -> preserve memory copy as goal.conflict-*.json,
        // then adopt disk and keep store writable.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let memoryBytes = try? encoder.encode(currentSnapshot()),
           backupArchiveBytes(memoryBytes, prefix: "goal.conflict") {
            applyLoadedDiskSemantic(diskSemantic, didMigrateLegacyGoal: normalized.didMigrateLegacyGoal)
            lastLoadWarningMessage = "Saved offline edits to goal.conflict-*.json and loaded updated goal.json from disk."
            return .adoptedDiskAfterConflict
        } else {
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not write goal.conflict backup; kept in-memory edits and blocked overwriting disk."
            return .blocked
        }
    }

    // MARK: - Initial Load (Unified with Recovery Envelope 3-Way Merge)

    private func applyLoadedDiskSemantic(
        _ semantic: GoalSemanticState,
        didMigrateLegacyGoal: Bool,
        fileStat: DiskFileStat? = nil
    ) {
        todos = semantic.todos
        lastOpenedDay = semantic.lastOpenedDay
        lastCleanupDay = semantic.lastCleanupDay
        baseState = semantic
        lastKnownDiskStat = didMigrateLegacyGoal ? nil : fileStat
        hasUnsavedLocalChanges = didMigrateLegacyGoal
        isDirty = didMigrateLegacyGoal
        isWriteBlockedDueToLoadError = false
        wasDirectoryMissingAtLoad = false
        sawDirectoryMissingSinceLoad = false
        diskWasEmptyOrCorrupt = false
        lastBackedUpCorruptBytes = nil
        if didMigrateLegacyGoal {
            persistNow()
        }
    }

    private func loadFromCurrentArchive() {
        lastLoadWarningMessage = nil
        lastSaveErrorMessage = nil
        diskWasEmptyOrCorrupt = false
        lastBackedUpCorruptBytes = nil
        lastKnownDiskStat = nil
        let recovery = loadRecoveryEnvelopeFromDefaults()

        switch inspectDiskArchive() {
        case .missingDirectory:
            todos = recovery?.local.todos ?? []
            lastOpenedDay = recovery?.local.lastOpenedDay
            lastCleanupDay = recovery?.local.lastCleanupDay
            baseState = recovery?.base ?? .empty
            hasUnsavedLocalChanges = recovery != nil
            isDirty = recovery != nil
            isWriteBlockedDueToLoadError = false
            wasDirectoryMissingAtLoad = !allowsCreatingMissingBaseDirectory
            sawDirectoryMissingSinceLoad = false

        case .fileNotFound:
            lastKnownDiskStat = nil
            isWriteBlockedDueToLoadError = false
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            if let recovery {
                todos = recovery.local.todos
                lastOpenedDay = recovery.local.lastOpenedDay
                lastCleanupDay = recovery.local.lastCleanupDay
                baseState = .empty
                hasUnsavedLocalChanges = true
                isDirty = true
                persistNow()
            } else {
                todos = []
                lastOpenedDay = nil
                lastCleanupDay = nil
                baseState = .empty
                hasUnsavedLocalChanges = false
                isDirty = false
            }

        case let .unreadable(error):
            todos = recovery?.local.todos ?? []
            lastOpenedDay = recovery?.local.lastOpenedDay
            lastCleanupDay = recovery?.local.lastCleanupDay
            baseState = recovery?.base ?? .empty
            hasUnsavedLocalChanges = recovery != nil
            isDirty = recovery != nil
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read goal.json (\(error.localizedDescription)); store kept read-only."
            if recovery != nil {
                lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
            }

        case let .emptyOrCorrupt(rawData):
            let backedUp = backupArchiveBytes(rawData, prefix: "goal.corrupt")
            diskWasEmptyOrCorrupt = true
            lastBackedUpCorruptBytes = backedUp ? rawData : nil
            isWriteBlockedDueToLoadError = !backedUp
            lastLoadWarningMessage = backedUp
                ? "Corrupted goal.json was backed up before starting fresh."
                : "Corrupted goal.json could not be backed up; store kept read-only."
            if let recovery {
                todos = recovery.local.todos
                lastOpenedDay = recovery.local.lastOpenedDay
                lastCleanupDay = recovery.local.lastCleanupDay
                baseState = recovery.base
                hasUnsavedLocalChanges = true
                isDirty = true
                if backedUp {
                    persistNow()
                }
            } else {
                todos = []
                lastOpenedDay = nil
                lastCleanupDay = nil
                baseState = .empty
                hasUnsavedLocalChanges = false
                isDirty = false
            }

        case let .valid(_, diskSemantic, didMigrateLegacyGoal, fileStat):
            if let recovery {
                // Run the exact same 3-way merge using the saved baseline and local state!
                let merged = Self.threeWayMerge(
                    base: recovery.base,
                    disk: diskSemantic,
                    local: recovery.local
                )
                todos = merged.todos
                lastOpenedDay = merged.lastOpenedDay
                lastCleanupDay = merged.lastCleanupDay
                baseState = diskSemantic
                lastKnownDiskStat = didMigrateLegacyGoal ? nil : fileStat
                isWriteBlockedDueToLoadError = false
                wasDirectoryMissingAtLoad = false
                sawDirectoryMissingSinceLoad = false

                let currentDate = nowProvider()
                let today = Self.localDayKey(for: currentDate, calendar: calendar)
                if recovery.local.lastOpenedDay == today || recovery.local.lastCleanupDay == today {
                    _ = applyCrossDayCleanupInMemory(now: currentDate)
                }

                let needsPersist = currentSemanticState() != diskSemantic || didMigrateLegacyGoal
                hasUnsavedLocalChanges = needsPersist
                isDirty = needsPersist
                if needsPersist {
                    // Only clears recovery envelope if persistNow() succeeds.
                    persistNow()
                } else {
                    clearRecoveryEnvelopeFromDefaults()
                }
            } else {
                applyLoadedDiskSemantic(
                    diskSemantic,
                    didMigrateLegacyGoal: didMigrateLegacyGoal,
                    fileStat: fileStat
                )
            }
        }
    }

    @discardableResult
    private func backupArchiveBytes(_ rawData: Data, prefix: String) -> Bool {
        let stamp = Int(nowProvider().timeIntervalSince1970)
        let backupURL = baseDirectoryURL.appendingPathComponent(
            "\(prefix)-\(stamp)-\(UUID().uuidString.prefix(4)).json"
        )
        do {
            try rawData.write(to: backupURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func isFileNotFoundError(_ error: Error) -> Bool {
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
