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
        goal = try container.decode(String.self, forKey: .goal)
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
    let shouldAnimateGoal: Bool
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
            return "Failed to save goal page: \(reason)"
        }
    }
}

@MainActor
final class GoalStore: ObservableObject {
    static let archiveFileName = "goal.json"

    @Published private(set) var goal: String = ""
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
    /// In-memory-only trailing empty todo appended solely to receive default focus when opening
    /// Goal page; discarded without writing disk if the user closes before typing into it.
    private(set) var transientTrailingEmptyTodoID: UUID?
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

    var trimmedGoal: String {
        goal.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasGoal: Bool {
        !trimmedGoal.isEmpty
    }

    var fileURL: URL {
        archiveURL
    }

    static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Performs cross-day cleanup at most once per local calendar day, without consuming
    /// today's first-open Goal page routing (`lastOpenedDay`).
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
            var nextTodos = surviving
            if hasGoal {
                nextTodos.append(GoalTodoItem(text: "", isDone: false))
            }
            todos = nextTodos
            lastCleanupDay = today
            hasUnsavedLocalChanges = true
            persistNow()
        } else {
            lastCleanupDay = today
        }
        return didCleanup
    }

    /// Evaluates whether this ordinary panel open is the first Goal-page open on the current local calendar day.
    /// - Never runs on a timer; only invoked when the panel opens so midnight rollover never
    ///   interrupts active typing.
    @discardableResult
    func handlePanelOpening(now: Date? = nil, reduceMotion: Bool = false) -> GoalOpenOutcome {
        _ = reconcileDiskIfDirectoryReturned()
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        let didCleanup = performCrossDayCleanupIfNeeded(now: currentDate)

        guard lastOpenedDay != today else {
            return GoalOpenOutcome(
                isFirstOpenToday: false,
                didCleanupCompletedTodos: didCleanup,
                shouldAnimateGoal: false
            )
        }

        if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }

        lastOpenedDay = today
        lastCleanupDay = today
        // Only treat metadata-only open as an unsaved user edit if the directory is currently online;
        // if offline at launch, do not mark empty memory as conflicting with a later-reconnected disk.
        if directoryExistsOnDisk() || allowsCreatingMissingBaseDirectory {
            hasUnsavedLocalChanges = true
        }
        persistNow()

        let shouldAnimate = hasGoal && !reduceMotion
        return GoalOpenOutcome(
            isFirstOpenToday: true,
            didCleanupCompletedTodos: didCleanup,
            shouldAnimateGoal: shouldAnimate
        )
    }

    /// Marks today as already opened without mutating todos (useful for isolated tests that
    /// focus on note-tab features rather than daily first-open routing).
    func markOpenedTodayForTesting(now: Date? = nil) {
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        lastOpenedDay = today
        lastCleanupDay = today
        if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }
        hasUnsavedLocalChanges = true
        persistNow()
    }

    func updateGoal(_ rawText: String) {
        _ = reconcileDiskIfDirectoryReturned()
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard goal != normalized else {
            if hasGoal { ensureTrailingEmptyTodoInMemory() }
            return
        }
        goal = normalized
        hasUnsavedLocalChanges = true
        if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }
        persistNow()
    }

    func updateTodoText(_ text: String, for id: UUID) {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        guard todos[index].text != text else { return }
        if id == transientTrailingEmptyTodoID {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                todos[index].text = text
                return
            }
            transientTrailingEmptyTodoID = nil
        }
        todos[index].text = text
        hasUnsavedLocalChanges = true
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && todos[index].isDone {
            todos[index].isDone = false
        }
        scheduleSave()
    }

    func toggleTodoDone(for id: UUID) {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        guard !todos[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        todos[index].isDone.toggle()
        hasUnsavedLocalChanges = true
        persistNow()
    }

    /// Inserts a new unchecked todo right after `id` (or at the end if not found) immediately
    /// so it renders on the same frame with zero delay.
    @discardableResult
    func insertTodo(after id: UUID?, persist: Bool = true) -> GoalTodoItem {
        if persist {
            _ = reconcileDiskIfDirectoryReturned()
        }
        if persist, let id, id == transientTrailingEmptyTodoID {
            transientTrailingEmptyTodoID = nil
        }
        let newItem = GoalTodoItem(text: "", isDone: false)
        if let id, let index = todos.firstIndex(where: { $0.id == id }) {
            todos.insert(newItem, at: index + 1)
        } else {
            todos.append(newItem)
        }
        if persist {
            hasUnsavedLocalChanges = true
            persistNow()
        } else {
            transientTrailingEmptyTodoID = newItem.id
        }
        return newItem
    }

    /// Returns the existing trailing empty todo if present; otherwise appends an in-memory
    /// transient empty todo (without marking dirty or writing to disk) via `insertTodo`.
    @discardableResult
    func prepareTrailingEmptyTodoForFocus() -> GoalTodoItem? {
        guard hasGoal else { return nil }
        if let last = todos.last,
           last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return last
        }
        return insertTodo(after: todos.last?.id, persist: false)
    }

    /// Removes the transient focus-only trailing empty todo if the user never typed into it,
    /// without marking dirty or touching disk.
    func discardTransientTrailingEmptyTodoIfUntouched() {
        guard let id = transientTrailingEmptyTodoID else { return }
        transientTrailingEmptyTodoID = nil
        if let index = todos.firstIndex(where: { $0.id == id }),
           todos[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !todos[index].isDone {
            todos.remove(at: index)
        }
    }

    @discardableResult
    func appendTodo(text: String, isDone: Bool = false) -> GoalTodoItem {
        _ = reconcileDiskIfDirectoryReturned()
        let item = GoalTodoItem(text: text, isDone: isDone)
        todos.append(item)
        hasUnsavedLocalChanges = true
        persistNow()
        return item
    }

    /// Removes the todo with `id`, preserving at least one empty row when a goal exists.
    /// Returns the ID of the neighbor item that should receive focus next.
    @discardableResult
    func removeTodo(id: UUID) -> UUID? {
        _ = reconcileDiskIfDirectoryReturned()
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return nil }
        hasUnsavedLocalChanges = true
        if todos.count == 1 {
            todos[0].text = ""
            todos[0].isDone = false
            persistNow()
            return todos[0].id
        }
        todos.remove(at: index)
        let focusIndex = max(0, index - 1)
        persistNow()
        return todos.indices.contains(focusIndex) ? todos[focusIndex].id : nil
    }

    func ensureTrailingEmptyTodo() {
        guard hasGoal else { return }
        let before = todos
        ensureTrailingEmptyTodoInMemory()
        if todos != before {
            hasUnsavedLocalChanges = true
            persistNow()
        }
    }

    private func ensureTrailingEmptyTodoInMemory() {
        guard hasGoal else { return }
        if todos.isEmpty {
            todos.append(GoalTodoItem(text: "", isDone: false))
        }
    }

    func flush() {
        discardTransientTrailingEmptyTodoIfUntouched()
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
            throw StorageDirectoryError.migrationFailed("目标页存档损坏 " + url.path)
        }
        return state
    }

    func prepareMigration(to staging: URL, memoryOnly: Bool = false) throws {
        pendingSave?.cancel()
        pendingSave = nil

        if memoryOnly {
            guard !isWriteBlockedDueToLoadError else {
                throw StorageDirectoryError.migrationFailed("目标页存档不可读 " + archiveURL.path)
            }
            guard hasGoal || !todos.isEmpty || lastOpenedDay != nil || lastCleanupDay != nil else {
                return
            }
            let snapshot = currentSnapshot()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            let target = staging.appendingPathComponent(Self.archiveFileName)
            try data.write(to: target, options: .withoutOverwriting)
            guard try Self.checkedArchive(in: staging) == snapshot else {
                throw StorageDirectoryError.migrationFailed("目标页存档校验失败 " + target.path)
            }
            return
        }

        if isDirty || hasUnsavedLocalChanges {
            persistNow()
        }
        let saved = try Self.checkedArchive(in: baseDirectoryURL)
        guard !isWriteBlockedDueToLoadError else {
            throw StorageDirectoryError.migrationFailed("目标页存档不可读 " + archiveURL.path)
        }
        guard saved != nil else { return }
        let data = try Data(contentsOf: archiveURL)
        let target = staging.appendingPathComponent(Self.archiveFileName)
        try data.write(to: target, options: .withoutOverwriting)
        guard try Self.checkedArchive(in: staging) == saved else {
            throw StorageDirectoryError.migrationFailed("目标页存档校验失败 " + archiveURL.path)
        }
    }

    private var persistedTodos: [GoalTodoItem] {
        guard let transientID = transientTrailingEmptyTodoID else { return todos }
        return todos.filter { item in
            !(item.id == transientID
                && item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !item.isDone)
        }
    }

    private func currentSnapshot() -> PersistedGoalState {
        PersistedGoalState(
            version: 1,
            goal: goal,
            todos: persistedTodos,
            lastOpenedDay: lastOpenedDay,
            lastCleanupDay: lastCleanupDay,
            updatedAt: nowProvider()
        )
    }

    private func currentDiskContent() -> GoalDiskContent {
        GoalDiskContent(
            goal: goal,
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

    private func applyDiskState(_ state: PersistedGoalState, content: GoalDiskContent) {
        transientTrailingEmptyTodoID = nil
        goal = state.goal
        todos = state.todos
        lastOpenedDay = state.lastOpenedDay
        lastCleanupDay = state.lastCleanupDay
        lastSyncedDiskContent = content
        hasUnsavedLocalChanges = false
        isDirty = false
        isWriteBlockedDueToLoadError = false
        wasDirectoryMissingAtLoad = false
        sawDirectoryMissingSinceLoad = false
    }

    private func loadFromCurrentArchive() {
        lastLoadWarningMessage = nil
        lastSaveErrorMessage = nil

        if !directoryExistsOnDisk() {
            goal = ""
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
                goal = ""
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
            goal = ""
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
        goal = ""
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
