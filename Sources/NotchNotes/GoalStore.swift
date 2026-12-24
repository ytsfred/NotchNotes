import Darwin
import Foundation
import NotchNotesCore

struct GoalTodoItem: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var text: String
    var isDone: Bool

    init(id: UUID = UUID(), text: String = "", isDone: Bool = false) {
        self.id = id
        self.text = text
        self.isDone = isDone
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

/// Semantic equality view of `PersistedGoalState` ignoring `updatedAt` timestamps.
private struct GoalDiskContent: Equatable {
    let goal: String
    let todos: [GoalTodoItem]
    let lastOpenedDay: String?
    let lastCleanupDay: String?

    init(from state: PersistedGoalState) {
        self.goal = state.goal
        self.todos = state.todos
        self.lastOpenedDay = state.lastOpenedDay
        self.lastCleanupDay = state.lastCleanupDay
    }

    init(goal: String, todos: [GoalTodoItem], lastOpenedDay: String?, lastCleanupDay: String?) {
        self.goal = goal
        self.todos = todos
        self.lastOpenedDay = lastOpenedDay
        self.lastCleanupDay = lastCleanupDay
    }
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

    private(set) var baseDirectoryURL: URL
    private var archiveURL: URL
    private let calendar: Calendar
    private let nowProvider: () -> Date
    private let isEphemeral: Bool
    private var allowsCreatingMissingBaseDirectory: Bool
    private var wasDirectoryMissingAtLoad = false
    private var sawDirectoryMissingSinceLoad = false
    /// Last semantic content successfully loaded from or written to `archiveURL`.
    private var lastSyncedDiskContent: GoalDiskContent?
    /// True only while in-memory edits have not yet been durably written to `archiveURL`.
    private var hasUnsavedLocalChanges = false
    private var pendingSave: DispatchWorkItem?
    private var isDirty = false
    private static let saveDelay: TimeInterval = 0.25

    init(
        baseDirectoryURL: URL? = nil,
        calendar: Calendar = .current,
        nowProvider: @escaping () -> Date = Date.init,
        isEphemeral: Bool = false,
        allowsCreatingMissingBaseDirectory: Bool? = nil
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

    /// Performs cross-day cleanup at most once per local calendar day, without consuming
    /// today's first-open routing (`lastOpenedDay`).
    @discardableResult
    func performCrossDayCleanupIfNeeded(now: Date? = nil) -> Bool {
        _ = reconcileDiskIfDirectoryReturned()
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        let effectiveLastCleanup = lastCleanupDay ?? lastOpenedDay

        guard effectiveLastCleanup != today else {
            return false
        }

        var didCleanup = false
        if effectiveLastCleanup != nil {
            let hadDone = todos.contains(where: \.isDone)
            let surviving = todos.filter {
                !$0.isDone && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if hadDone || surviving.count != todos.count {
                didCleanup = hadDone
            }
            todos = surviving
            lastCleanupDay = today
            hasUnsavedLocalChanges = true
            persistNow()
        } else {
            lastCleanupDay = today
        }
        return didCleanup
    }

    /// Evaluates whether this ordinary panel open is the first open on the current local calendar day.
    /// - Never runs on a timer; only invoked when the panel opens so midnight rollover never
    ///   interrupts active typing.
    /// - Routes to the Today page ONLY if there is at least one undone todo after cross-day cleanup.
    @discardableResult
    func handlePanelOpening(now: Date? = nil) -> GoalOpenOutcome {
        _ = reconcileDiskIfDirectoryReturned()
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        let didCleanup = performCrossDayCleanupIfNeeded(now: currentDate)

        guard lastOpenedDay != today else {
            return GoalOpenOutcome(
                isFirstOpenToday: false,
                didCleanupCompletedTodos: didCleanup,
                shouldRouteToTodayPage: false
            )
        }

        lastOpenedDay = today
        lastCleanupDay = today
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
    @discardableResult
    func completeTodo(id: UUID) -> Bool {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return false }
        guard !todos[index].isDone else { return false }
        guard !todos[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        todos[index].isDone = true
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

    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        if isDirty || hasUnsavedLocalChanges {
            persistNow()
        }
    }

    func rebind(to newBaseDirectoryURL: URL, flushPrevious: Bool = true) {
        let resolved = newBaseDirectoryURL.standardizedFileURL
        guard resolved != baseDirectoryURL else { return }
        pendingSave?.cancel()
        pendingSave = nil
        if flushPrevious && directoryExistsOnDisk() {
            flush()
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
        lastSyncedDiskContent = nil
        wasDirectoryMissingAtLoad = false
        sawDirectoryMissingSinceLoad = false
        loadFromCurrentArchive()
    }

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

    func prepareMigration(to staging: URL, memoryOnly: Bool = false) throws {
        pendingSave?.cancel()
        pendingSave = nil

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

        if isDirty || hasUnsavedLocalChanges {
            persistNow()
        }
        let saved = try Self.checkedArchive(in: baseDirectoryURL)
        guard !isWriteBlockedDueToLoadError else {
            throw StorageDirectoryError.migrationFailed("待办页存档不可读 " + archiveURL.path)
        }
        guard saved != nil else { return }
        let data = try Data(contentsOf: archiveURL)
        let target = staging.appendingPathComponent(Self.archiveFileName)
        try data.write(to: target, options: .withoutOverwriting)
        guard try Self.checkedArchive(in: staging) == saved else {
            throw StorageDirectoryError.migrationFailed("待办页存档校验失败 " + target.path)
        }
    }

    private var persistedTodos: [GoalTodoItem] {
        todos.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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

    private func currentDiskContent() -> GoalDiskContent {
        GoalDiskContent(
            goal: "",
            todos: persistedTodos,
            lastOpenedDay: lastOpenedDay,
            lastCleanupDay: lastCleanupDay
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

    @discardableResult
    func persistNow() -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        if isEphemeral {
            isDirty = false
            hasUnsavedLocalChanges = false
            return true
        }
        let reconcileResult = reconcileDiskIfDirectoryReturned()
        if reconcileResult == .adoptedDiskAfterConflict || reconcileResult == .adoptedDiskWithoutConflict {
            // Reconcile already adopted disk state (and backed up memory edits on conflict);
            // avoid needlessly overwriting disk.
            return true
        }
        guard !isWriteBlockedDueToLoadError else {
            lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
            return false
        }

        if !directoryExistsOnDisk() {
            if allowsCreatingMissingBaseDirectory {
                do {
                    try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
                } catch {
                    isDirty = true
                    lastSaveErrorMessage = GoalStoreError.persistFailed(error.localizedDescription).errorDescription
                    return false
                }
            } else {
                // Directory is offline or missing (e.g. unmounted external drive):
                // never recreate it and never discard in-memory edits.
                sawDirectoryMissingSinceLoad = true
                isDirty = true
                lastSaveErrorMessage = GoalStoreError.directoryUnavailable(baseDirectoryURL.path).errorDescription
                return false
            }
        }

        let snapshot = currentSnapshot()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: archiveURL, options: .atomic)
            isDirty = false
            hasUnsavedLocalChanges = false
            lastSyncedDiskContent = GoalDiskContent(from: snapshot)
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            lastSaveErrorMessage = nil
            return true
        } catch {
            // Preserve in-memory state on disk failure; never discard user edits.
            isDirty = true
            lastSaveErrorMessage = GoalStoreError.persistFailed(error.localizedDescription).errorDescription
            return false
        }
    }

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
    /// - Case a: Disk matches `lastSyncedDiskContent` -> untouched externally, proceed writing memory directly.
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

        let diskContent = GoalDiskContent(from: diskState)

        // Case c: No unsaved local edits -> adopt disk state cleanly.
        if !hasUnsavedLocalChanges {
            applyDiskState(diskState, content: diskContent)
            return .adoptedDiskWithoutConflict
        }

        // Case a: Disk is identical to our last successfully synced snapshot -> nobody else edited it;
        // write our newer in-memory edits cleanly with no conflict file and no read-only lock.
        if let lastSyncedDiskContent, diskContent == lastSyncedDiskContent {
            wasDirectoryMissingAtLoad = false
            sawDirectoryMissingSinceLoad = false
            isWriteBlockedDueToLoadError = false
            return .readyToWriteMemory
        }

        // If memory already matches disk semantically, just adopt disk and clear dirty state.
        if currentDiskContent() == diskContent {
            applyDiskState(diskState, content: diskContent)
            return .adoptedDiskWithoutConflict
        }

        // Case b: True conflict — disk was edited elsewhere AND memory has unsaved local edits.
        // Preserve memory copy as goal.conflict-*.json, then adopt disk and keep store writable.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let memoryBytes = try? encoder.encode(currentSnapshot()),
           backupArchiveBytes(memoryBytes, prefix: "goal.conflict") {
            applyDiskState(diskState, content: diskContent)
            lastLoadWarningMessage = "Saved offline edits to goal.conflict-*.json and loaded updated goal.json from disk."
            return .adoptedDiskAfterConflict
        } else {
            // Conflict file could not be written: preserve in-memory data and refuse to overwrite disk.
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not write goal.conflict backup; kept in-memory edits and blocked overwriting disk."
            return .blocked
        }
    }

    private func normalizeLoadedState(_ state: PersistedGoalState) -> (todos: [GoalTodoItem], didMigrateLegacyGoal: Bool) {
        let migratedGoal = Self.normalizedTodoText(state.goal)
        var cleaned = state.todos.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !migratedGoal.isEmpty {
            cleaned.insert(GoalTodoItem(text: migratedGoal, isDone: false), at: 0)
            return (cleaned, true)
        }
        return (cleaned, false)
    }

    private func applyDiskState(_ state: PersistedGoalState, content: GoalDiskContent) {
        let normalized = normalizeLoadedState(state)
        todos = normalized.todos
        lastOpenedDay = state.lastOpenedDay
        lastCleanupDay = state.lastCleanupDay
        lastSyncedDiskContent = content
        hasUnsavedLocalChanges = normalized.didMigrateLegacyGoal
        isDirty = normalized.didMigrateLegacyGoal
        isWriteBlockedDueToLoadError = false
        wasDirectoryMissingAtLoad = false
        sawDirectoryMissingSinceLoad = false
        if normalized.didMigrateLegacyGoal {
            // Persist immediately so legacy goal.json migration happens once and never duplicates.
            persistNow()
        }
    }

    private func loadFromCurrentArchive() {
        lastLoadWarningMessage = nil
        lastSaveErrorMessage = nil

        if !directoryExistsOnDisk() {
            todos = []
            lastOpenedDay = nil
            lastCleanupDay = nil
            lastSyncedDiskContent = nil
            hasUnsavedLocalChanges = false
            isDirty = false
            isWriteBlockedDueToLoadError = false
            wasDirectoryMissingAtLoad = !allowsCreatingMissingBaseDirectory
            sawDirectoryMissingSinceLoad = false
            return
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                todos = []
                lastOpenedDay = nil
                lastCleanupDay = nil
                lastSyncedDiskContent = nil
                hasUnsavedLocalChanges = false
                isDirty = false
                isWriteBlockedDueToLoadError = false
                wasDirectoryMissingAtLoad = false
                sawDirectoryMissingSinceLoad = false
                return
            }
            todos = []
            lastOpenedDay = nil
            lastCleanupDay = nil
            lastSyncedDiskContent = nil
            hasUnsavedLocalChanges = false
            isDirty = false
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read goal.json (\(error.localizedDescription)); store kept read-only."
            return
        }

        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(PersistedGoalState.self, from: rawData) {
            applyDiskState(decoded, content: GoalDiskContent(from: decoded))
            return
        }

        // Archive is corrupted: back up original bytes before deciding whether writes are safe.
        let backedUp = backupArchiveBytes(rawData, prefix: "goal.corrupt")
        todos = []
        lastOpenedDay = nil
        lastCleanupDay = nil
        lastSyncedDiskContent = nil
        hasUnsavedLocalChanges = false
        isDirty = false
        isWriteBlockedDueToLoadError = !backedUp
        if backedUp {
            lastLoadWarningMessage = "Corrupted goal.json was backed up before starting fresh."
        } else {
            lastLoadWarningMessage = "Corrupted goal.json could not be backed up; store kept read-only."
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
