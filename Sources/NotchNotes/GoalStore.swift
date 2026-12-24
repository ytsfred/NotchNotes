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
    var updatedAt: Date

    init(
        version: Int = 1,
        goal: String = "",
        todos: [GoalTodoItem] = [],
        lastOpenedDay: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.goal = goal
        self.todos = todos
        self.lastOpenedDay = lastOpenedDay
        self.updatedAt = updatedAt
    }
}

struct GoalOpenOutcome: Equatable, Sendable {
    let isFirstOpenToday: Bool
    let didCleanupCompletedTodos: Bool
    let shouldAnimateGoal: Bool
}

enum GoalStoreError: LocalizedError, Sendable {
    case archiveUnreadable
    case persistFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveUnreadable:
            return "Existing goal archive could not be read or backed up; refusing to overwrite."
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
    @Published private(set) var isWriteBlockedDueToLoadError = false
    @Published private(set) var lastLoadWarningMessage: String?
    @Published private(set) var lastSaveErrorMessage: String?

    private(set) var baseDirectoryURL: URL
    private var archiveURL: URL
    private let calendar: Calendar
    private let nowProvider: () -> Date
    private let isEphemeral: Bool
    private var pendingSave: DispatchWorkItem?
    private var isDirty = false
    private static let saveDelay: TimeInterval = 0.25

    init(
        baseDirectoryURL: URL? = nil,
        calendar: Calendar = .current,
        nowProvider: @escaping () -> Date = Date.init,
        isEphemeral: Bool = false
    ) {
        let resolvedBase = (baseDirectoryURL
            ?? NoteStorage.builtInDefaultDataDirectoryURL()
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NotchNotes", isDirectory: true))
            .standardizedFileURL
        self.baseDirectoryURL = resolvedBase
        self.archiveURL = resolvedBase.appendingPathComponent(Self.archiveFileName)
        self.calendar = calendar
        self.nowProvider = nowProvider
        self.isEphemeral = isEphemeral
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

    /// Evaluates whether this panel open is the first open on the current local calendar day.
    /// - Never runs on a timer; only invoked when the panel opens so midnight rollover never
    ///   interrupts active typing.
    @discardableResult
    func handlePanelOpening(now: Date? = nil, reduceMotion: Bool = false) -> GoalOpenOutcome {
        let currentDate = now ?? nowProvider()
        let today = Self.localDayKey(for: currentDate, calendar: calendar)
        guard lastOpenedDay != today else {
            return GoalOpenOutcome(
                isFirstOpenToday: false,
                didCleanupCompletedTodos: false,
                shouldAnimateGoal: false
            )
        }

        let isCrossDay = lastOpenedDay != nil
        var didCleanup = false
        if isCrossDay {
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
        } else if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }

        lastOpenedDay = today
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
        lastOpenedDay = Self.localDayKey(for: currentDate, calendar: calendar)
        if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }
        persistNow()
    }

    func updateGoal(_ rawText: String) {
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
        if hasGoal {
            ensureTrailingEmptyTodoInMemory()
        }
        persistNow()
    }

    func updateTodoText(_ text: String, for id: UUID) {
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        guard todos[index].text != text else { return }
        todos[index].text = text
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && todos[index].isDone {
            todos[index].isDone = false
        }
        scheduleSave()
    }

    func toggleTodoDone(for id: UUID) {
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        guard !todos[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        todos[index].isDone.toggle()
        persistNow()
    }

    /// Inserts a new unchecked todo right after `id` (or at the end if not found) immediately
    /// so it renders on the same frame with zero delay.
    @discardableResult
    func insertTodo(after id: UUID?) -> GoalTodoItem {
        let newItem = GoalTodoItem(text: "", isDone: false)
        if let id, let index = todos.firstIndex(where: { $0.id == id }) {
            todos.insert(newItem, at: index + 1)
        } else {
            todos.append(newItem)
        }
        persistNow()
        return newItem
    }

    @discardableResult
    func appendTodo(text: String, isDone: Bool = false) -> GoalTodoItem {
        let item = GoalTodoItem(text: text, isDone: isDone)
        todos.append(item)
        persistNow()
        return item
    }

    /// Removes the todo with `id`, preserving at least one empty row when a goal exists.
    /// Returns the ID of the neighbor item that should receive focus next.
    @discardableResult
    func removeTodo(id: UUID) -> UUID? {
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return nil }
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
        pendingSave?.cancel()
        pendingSave = nil
        if isDirty {
            persistNow()
        }
    }

    func rebind(to newBaseDirectoryURL: URL) {
        let resolved = newBaseDirectoryURL.standardizedFileURL
        guard resolved != baseDirectoryURL else { return }
        flush()
        baseDirectoryURL = resolved
        archiveURL = resolved.appendingPathComponent(Self.archiveFileName)
        isDirty = false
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

    func prepareMigration(to staging: URL) throws {
        flush()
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
            return true
        }
        guard !isWriteBlockedDueToLoadError else {
            lastSaveErrorMessage = GoalStoreError.archiveUnreadable.errorDescription
            return false
        }
        let snapshot = PersistedGoalState(
            version: 1,
            goal: goal,
            todos: todos,
            lastOpenedDay: lastOpenedDay,
            updatedAt: nowProvider()
        )
        do {
            try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: archiveURL, options: .atomic)
            isDirty = false
            lastSaveErrorMessage = nil
            return true
        } catch {
            // Preserve in-memory state on disk failure; never discard user edits.
            isDirty = true
            lastSaveErrorMessage = GoalStoreError.persistFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    private func loadFromCurrentArchive() {
        lastLoadWarningMessage = nil
        lastSaveErrorMessage = nil

        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                goal = ""
                todos = []
                lastOpenedDay = nil
                isWriteBlockedDueToLoadError = false
                return
            }
            goal = ""
            todos = []
            lastOpenedDay = nil
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read goal.json (\(error.localizedDescription)); store kept read-only."
            return
        }

        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(PersistedGoalState.self, from: rawData) {
            goal = decoded.goal
            todos = decoded.todos
            lastOpenedDay = decoded.lastOpenedDay
            isWriteBlockedDueToLoadError = false
            return
        }

        // Archive is corrupted: back up original bytes before deciding whether writes are safe.
        let backedUp = backupCorruptArchive(rawData)
        goal = ""
        todos = []
        lastOpenedDay = nil
        isWriteBlockedDueToLoadError = !backedUp
        if backedUp {
            lastLoadWarningMessage = "Corrupted goal.json was backed up before starting fresh."
        } else {
            lastLoadWarningMessage = "Corrupted goal.json could not be backed up; store kept read-only."
        }
    }

    @discardableResult
    private func backupCorruptArchive(_ rawData: Data) -> Bool {
        let stamp = Int(nowProvider().timeIntervalSince1970)
        let backupURL = baseDirectoryURL.appendingPathComponent(
            "goal.corrupt-\(stamp)-\(UUID().uuidString.prefix(4)).json"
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
