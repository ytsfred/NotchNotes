import Combine
import Foundation
@_exported import NotchNotesCore

@MainActor
final class NoteStore: ObservableObject {
    @Published private(set) var tabs: [NoteTab]
    @Published private(set) var activeTabID: UUID
    @Published private(set) var storageDirectoryURL: URL?
    @Published private(set) var isUsingCustomStorageDirectory: Bool

    var onStorageDirectoryChanged: ((URL) -> Void)?
    var onWillMigrateStorageDirectory: ((_ from: URL?, _ to: URL) throws -> Void)?
    var onStorageDirectorySwitched: ((StorageDirectorySwitchResult, URL?) -> Void)?

    private static let saveDelay: TimeInterval = 0.35

    private struct TitleCacheEntry {
        let text: String
        let index: Int
        let language: AppLanguage
        let title: String
    }

    private var titleCache: [UUID: TitleCacheEntry] = [:]

    private struct DeletedNote {
        let tab: NoteTab
        let index: Int
    }

    private let defaults: UserDefaults
    private(set) var archiveURL: URL?
    private let persistenceQueue = DispatchQueue(label: "io.github.oiloil.NotchNotes.persistence")
    private var pendingSave: DispatchWorkItem?
    private var isDirty = false
    private var recentlyDeletedNote: DeletedNote?

    init(
        defaults: UserDefaults = NoteStore.defaultUserDefaults(),
        archiveURL: URL? = nil
    ) {
        let resolvedArchiveURL = archiveURL ?? NoteStorage.activeArchiveURL(defaults: defaults)
        self.defaults = defaults
        self.archiveURL = resolvedArchiveURL
        self.storageDirectoryURL = resolvedArchiveURL?.deletingLastPathComponent().standardizedFileURL
        self.isUsingCustomStorageDirectory = NoteStorage.customDataDirectoryURL(in: defaults) != nil

        let initialState = Self.loadStateSynchronized(defaults: defaults, archiveURL: resolvedArchiveURL)
        tabs = initialState.tabs
        activeTabID = initialState.activeTabID

        if resolvedArchiveURL == nil || !FileManager.default.fileExists(atPath: resolvedArchiveURL!.path) {
            persistNow()
        }
    }

    var displayStoragePath: String {
        guard let path = storageDirectoryURL?.path, !path.isEmpty else {
            return ""
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    var text: String {
        tabs[activeIndex].text
    }

    func updateText(_ nextText: String) {
        guard tabs[activeIndex].text != nextText else { return }
        tabs[activeIndex].text = nextText
        clampSelection(for: tabs[activeIndex].id)
        scheduleSave()
    }

    @discardableResult
    func updateText(_ nextText: String, for id: UUID) -> NoteTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        if tabs[index].text != nextText {
            tabs[index].text = nextText
            clampSelection(for: id)
            scheduleSave()
        }
        return tabs[index]
    }

    @discardableResult
    func appendText(_ appendedText: String, to id: UUID, insertNewlineIfNeeded: Bool = true) -> NoteTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let current = tabs[index].text
        let needsNewline = insertNewlineIfNeeded && !current.isEmpty && !current.hasSuffix("\n")
        let nextText = needsNewline ? current + "\n" + appendedText : current + appendedText
        return updateText(nextText, for: id)
    }

    func clear() {
        updateText("")
        updateSelection(for: activeTabID, range: NSRange(location: 0, length: 0))
    }

    func addTab() {
        _ = addTab(text: "", select: true)
    }

    @discardableResult
    func addTab(text: String, select: Bool) -> NoteTab {
        let tab = NoteTab(text: text)
        tabs.append(tab)
        if select {
            activeTabID = tab.id
        }
        scheduleSave()
        return tab
    }

    func removeActiveTab() {
        removeTab(activeTabID)
    }

    func removeTab(_ id: UUID, allowPinned: Bool = false) {
        guard tabs.count > 1,
              let removedIndex = tabs.firstIndex(where: { $0.id == id }) else {
            return
        }
        if tabs[removedIndex].isPinned && !allowPinned {
            return
        }

        let wasActive = id == activeTabID
        recentlyDeletedNote = DeletedNote(tab: tabs.remove(at: removedIndex), index: removedIndex)
        if wasActive {
            let nextIndex = min(removedIndex, tabs.count - 1)
            activeTabID = tabs[nextIndex].id
        }
        scheduleSave()
    }

    func isPinned(_ id: UUID) -> Bool {
        tabs.first(where: { $0.id == id })?.isPinned == true
    }

    func togglePinned(_ id: UUID) {
        guard let current = tabs.first(where: { $0.id == id }) else { return }
        setPinned(!current.isPinned, for: id)
    }

    func setPinned(_ pinned: Bool, for id: UUID) {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard tabs[currentIndex].isPinned != pinned else { return }

        var tab = tabs.remove(at: currentIndex)
        tab.isPinned = pinned

        let pinnedCount = tabs.prefix(while: { $0.isPinned }).count
        tabs.insert(tab, at: pinnedCount)
        scheduleSave()
    }

    func restoreLastDeletedTab() {
        guard let recentlyDeletedNote else { return }
        let pinnedCount = tabs.prefix(while: { $0.isPinned }).count
        let insertionIndex: Int
        if recentlyDeletedNote.tab.isPinned {
            insertionIndex = min(max(recentlyDeletedNote.index, 0), pinnedCount)
        } else {
            insertionIndex = min(max(recentlyDeletedNote.index, pinnedCount), tabs.count)
        }
        tabs.insert(recentlyDeletedNote.tab, at: insertionIndex)
        activeTabID = recentlyDeletedNote.tab.id
        self.recentlyDeletedNote = nil
        scheduleSave()
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        guard activeTabID != id else { return }
        activeTabID = id
        scheduleSave()
    }

    func updateSelection(for id: UUID, range: NSRange) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let clamped = clampedRange(range, text: tabs[index].text)
        guard tabs[index].selectionLocation != clamped.location
                || tabs[index].selectionLength != clamped.length else {
            return
        }
        tabs[index].selectionLocation = clamped.location
        tabs[index].selectionLength = clamped.length
        scheduleSave()
    }

    func selectionRange(for id: UUID) -> NSRange {
        guard let tab = tabs.first(where: { $0.id == id }) else {
            return NSRange(location: 0, length: 0)
        }

        return clampedRange(
            NSRange(location: tab.selectionLocation ?? 0, length: tab.selectionLength ?? 0),
            text: tab.text
        )
    }

    func title(for id: UUID, language: AppLanguage = .english) -> String {
        let untitled = AppStrings(language: language).untitledNote
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return untitled
        }

        let currentText = tabs[index].text
        if let cached = titleCache[id],
           cached.index == index,
           cached.language == language,
           cached.text == currentText {
            return cached.title
        }

        let computed = NoteTitleExtractor.title(
            for: currentText,
            index: index,
            untitledPrefix: untitled
        )
        titleCache[id] = TitleCacheEntry(
            text: currentText,
            index: index,
            language: language,
            title: computed
        )
        return computed
    }

    var canRestoreDeletedNote: Bool {
        recentlyDeletedNote != nil
    }

    func flush(waitForDisk: Bool = true) {
        pendingSave?.cancel()
        pendingSave = nil
        if isDirty {
            persistNow()
        }
        if waitForDisk {
            persistenceQueue.sync {}
        }
    }

    func flushAsync() async {
        pendingSave?.cancel()
        pendingSave = nil
        guard isDirty else {
            await withCheckedContinuation { continuation in
                persistenceQueue.async {
                    continuation.resume()
                }
            }
            return
        }

        let savedAt = Date()
        let snapshot = PersistedNotes(tabs: tabs, activeTabID: activeTabID, savedAt: savedAt)
        isDirty = false

        guard let archiveData = try? JSONEncoder().encode(snapshot) else { return }
        NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: archiveData, defaults: defaults)

        guard let targetArchiveURL = archiveURL else { return }
        await withCheckedContinuation { continuation in
            persistenceQueue.async {
                do {
                    try NoteStorage.writeArchiveFileLocked(archiveData, to: targetArchiveURL)
                } catch {
                    // UserDefaults remains the compatible recovery copy.
                }
                continuation.resume()
            }
        }
    }

    @discardableResult
    func switchStorageDirectory(
        to destinationDirectoryURL: URL,
        persistAsCustom: Bool = true
    ) throws -> StorageDirectorySwitchResult {
        let standardizedDestination = destinationDirectoryURL.standardizedFileURL
        let builtInDefault = NoteStorage.builtInDefaultDataDirectoryURL()?.standardizedFileURL
        let resolvedDestination = standardizedDestination.resolvingSymlinksInPath().standardizedFileURL
        let resolvedBuiltInDefault = builtInDefault?.resolvingSymlinksInPath().standardizedFileURL
        let shouldPersistCustom = persistAsCustom && resolvedDestination != resolvedBuiltInDefault

        if let currentDirectory = storageDirectoryURL?.standardizedFileURL,
           currentDirectory.resolvingSymlinksInPath().standardizedFileURL == resolvedDestination {
            NoteStorage.setCustomDataDirectoryURL(
                shouldPersistCustom ? standardizedDestination : nil,
                in: defaults,
                synchronize: true
            )
            isUsingCustomStorageDirectory = shouldPersistCustom
            return .unchanged(directoryURL: standardizedDestination)
        }

        // Validate destination before flushing or mutating any state.
        let validatedDirectory = try NoteStorage.validateWritableDirectory(standardizedDestination)

        // Ensure the current directory has the latest notes persisted on disk
        // so previous data is never lost regardless of switch outcome.
        flush(waitForDisk: true)
        let previousDirectoryURL = storageDirectoryURL?.standardizedFileURL
        let targetArchiveURL = validatedDirectory.appendingPathComponent("notes.json")

        let switchResult: StorageDirectorySwitchResult = try NoteStorage.withExclusiveFileLock(
            for: targetArchiveURL
        ) {
            if FileManager.default.fileExists(atPath: targetArchiveURL.path) {
                let existingSnapshot = try NoteStorage.readArchiveSnapshot(at: targetArchiveURL)
                let resolvedActiveID = existingSnapshot.tabs.contains(where: { $0.id == existingSnapshot.activeTabID })
                    ? existingSnapshot.activeTabID
                    : existingSnapshot.tabs[0].id
                let normalizedSnapshot = PersistedNotes(
                    tabs: existingSnapshot.tabs,
                    activeTabID: resolvedActiveID,
                    savedAt: existingSnapshot.savedAt
                )
                let archiveData: Data
                do {
                    archiveData = try JSONEncoder().encode(normalizedSnapshot)
                } catch {
                    throw StorageDirectoryError.migrationFailed(error.localizedDescription)
                }

                pendingSave?.cancel()
                pendingSave = nil
                isDirty = false
                recentlyDeletedNote = nil
                archiveURL = targetArchiveURL
                storageDirectoryURL = validatedDirectory
                tabs = normalizedSnapshot.tabs
                activeTabID = resolvedActiveID

                NoteStorage.writeDefaultsSnapshot(
                    normalizedSnapshot,
                    archiveData: archiveData,
                    defaults: defaults,
                    synchronize: true
                )
                NoteStorage.setCustomDataDirectoryURL(
                    shouldPersistCustom ? validatedDirectory : nil,
                    in: defaults,
                    synchronize: true
                )
                isUsingCustomStorageDirectory = shouldPersistCustom
                return .loadedExistingNotes(
                    directoryURL: validatedDirectory,
                    noteCount: normalizedSnapshot.tabs.count,
                    previousDirectoryURL: previousDirectoryURL
                )
            } else {
                // Run pre-commit migration hooks (e.g., pinned papers) BEFORE writing notes.json
                // or mutating NoteStore state so any failure aborts cleanly while staying on the old directory.
                if let onWillMigrateStorageDirectory {
                    do {
                        try onWillMigrateStorageDirectory(previousDirectoryURL, validatedDirectory)
                    } catch let storageError as StorageDirectoryError {
                        throw storageError
                    } catch {
                        throw StorageDirectoryError.migrationFailed(error.localizedDescription)
                    }
                }

                let snapshot = PersistedNotes(tabs: tabs, activeTabID: activeTabID, savedAt: Date())
                let archiveData: Data
                do {
                    archiveData = try JSONEncoder().encode(snapshot)
                    try archiveData.write(to: targetArchiveURL, options: .atomic)
                } catch {
                    throw StorageDirectoryError.migrationFailed(error.localizedDescription)
                }

                pendingSave?.cancel()
                pendingSave = nil
                isDirty = false
                archiveURL = targetArchiveURL
                storageDirectoryURL = validatedDirectory

                Self.migrateImagesDirectoryIfNeeded(
                    from: previousDirectoryURL,
                    to: validatedDirectory
                )

                NoteStorage.writeDefaultsSnapshot(
                    snapshot,
                    archiveData: archiveData,
                    defaults: defaults,
                    synchronize: true
                )
                NoteStorage.setCustomDataDirectoryURL(
                    shouldPersistCustom ? validatedDirectory : nil,
                    in: defaults,
                    synchronize: true
                )
                isUsingCustomStorageDirectory = shouldPersistCustom
                return .migratedCurrentNotes(
                    directoryURL: validatedDirectory,
                    noteCount: tabs.count
                )
            }
        }

        onStorageDirectoryChanged?(validatedDirectory)
        onStorageDirectorySwitched?(switchResult, previousDirectoryURL)
        return switchResult
    }

    private static func migrateImagesDirectoryIfNeeded(
        from sourceBaseURL: URL?,
        to destinationBaseURL: URL
    ) {
        guard let sourceBaseURL else { return }
        let fileManager = FileManager.default
        let sourceImagesURL = sourceBaseURL
            .appendingPathComponent("Images", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let destinationImagesURL = destinationBaseURL
            .appendingPathComponent("Images", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard sourceImagesURL != destinationImagesURL else { return }
        // Guard against recursive nesting if destination lies inside source Images/.
        guard !destinationImagesURL.path.hasPrefix(sourceImagesURL.path + "/") else { return }

        var sourceIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceImagesURL.path, isDirectory: &sourceIsDirectory),
              sourceIsDirectory.boolValue else {
            return
        }

        guard let contents = try? fileManager.contentsOfDirectory(
            at: sourceImagesURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ), !contents.isEmpty else {
            return
        }

        do {
            try fileManager.createDirectory(at: destinationImagesURL, withIntermediateDirectories: true)
        } catch {
            return
        }

        for itemURL in contents {
            let values = try? itemURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let targetURL = destinationImagesURL.appendingPathComponent(itemURL.lastPathComponent)
            guard !fileManager.fileExists(atPath: targetURL.path) else { continue }
            try? fileManager.copyItem(at: itemURL, to: targetURL)
        }
    }

    @discardableResult
    func resetStorageDirectoryToDefault(
        defaultDirectoryURL: URL? = nil
    ) throws -> StorageDirectorySwitchResult {
        guard let target = defaultDirectoryURL ?? NoteStorage.defaultDataDirectoryURL() else {
            throw StorageDirectoryError.defaultDirectoryUnavailable
        }
        return try switchStorageDirectory(to: target, persistAsCustom: false)
    }

    func reloadFromDiskIfClean() {
        guard !isDirty, pendingSave == nil else { return }
        let latest = Self.loadStateSynchronized(defaults: defaults, archiveURL: archiveURL)
        if tabs != latest.tabs {
            tabs = latest.tabs
        }
        if activeTabID != latest.activeTabID {
            activeTabID = latest.activeTabID
        }
    }

    private var activeIndex: Int {
        tabs.firstIndex { $0.id == activeTabID } ?? 0
    }

    private func clampSelection(for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let range = NSRange(location: tabs[index].selectionLocation ?? 0, length: tabs[index].selectionLength ?? 0)
        let clamped = clampedRange(range, text: tabs[index].text)
        tabs[index].selectionLocation = clamped.location
        tabs[index].selectionLength = clamped.length
    }

    private func clampedRange(_ range: NSRange, text: String) -> NSRange {
        let clamped = NoteStorage.clampedSelection(
            location: range.location,
            length: range.length,
            for: text
        )
        return NSRange(location: clamped.0, length: clamped.1)
    }

    private func scheduleSave() {
        isDirty = true
        pendingSave?.cancel()
        let save = DispatchWorkItem { [weak self] in
            self?.pendingSave = nil
            self?.persistNow()
        }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: save)
    }

    private func persistNow() {
        isDirty = false
        let savedAt = Date()
        let snapshot = PersistedNotes(tabs: tabs, activeTabID: activeTabID, savedAt: savedAt)

        guard let archiveData = try? JSONEncoder().encode(snapshot) else { return }
        NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: archiveData, defaults: defaults)

        guard let targetArchiveURL = archiveURL else { return }
        persistenceQueue.async {
            do {
                try NoteStorage.writeArchiveFileLocked(archiveData, to: targetArchiveURL)
            } catch {
                // UserDefaults remains the compatible recovery copy.
            }
        }
    }

    private static func loadStateSynchronized(
        defaults: UserDefaults,
        archiveURL: URL?
    ) -> (tabs: [NoteTab], activeTabID: UUID) {
        guard let archiveURL else {
            return NoteStorage.loadInitialState(defaults: defaults, archiveURL: nil)
        }
        return (try? NoteStorage.withExclusiveFileLock(for: archiveURL) {
            NoteStorage.loadInitialState(defaults: defaults, archiveURL: archiveURL)
        }) ?? NoteStorage.loadInitialState(defaults: defaults, archiveURL: archiveURL)
    }

    static func defaultUserDefaults() -> UserDefaults {
        NoteStorage.resolveUserDefaults()
    }

    static func defaultArchiveURL(defaults: UserDefaults = defaultUserDefaults()) -> URL? {
        NoteStorage.activeArchiveURL(defaults: defaults)
    }
}
