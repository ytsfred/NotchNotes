import Combine
import Foundation
@_exported import NotchNotesCore

struct MissingStorageDirectory: Error { let url: URL }

@MainActor
final class NoteStore: ObservableObject {
    @Published private(set) var tabs: [NoteTab]
    @Published private(set) var activeTabID: UUID
    @Published private(set) var storageDirectoryURL: URL?
    @Published private(set) var isUsingCustomStorageDirectory: Bool

    var onStorageDirectoryChanged: ((URL) -> Void)?
    var onWillSwitchStorageDirectory: (() throws -> Void)?
    var onWillMigrateStorageDirectory: ((_ from: URL?, _ to: URL) throws -> Void)?
    var onWillMigrateMemoryOnlyStorageDirectory: ((_ to: URL) throws -> Void)?
    var onStorageDirectorySwitched: ((StorageDirectorySwitchResult, URL?) -> Void)?
    var onStorageDirectorySwitchFailed: (() -> Void)?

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

    private final class DefaultsBox: @unchecked Sendable {
        let value: UserDefaults
        init(_ value: UserDefaults) { self.value = value }
    }

    private let defaults: UserDefaults
    var recoveryDefaults: UserDefaults { defaults }
    private(set) var archiveURL: URL?
    private let persistenceQueue = DispatchQueue(label: "io.github.oiloil.NotchNotes.persistence")
    private var pendingSave: DispatchWorkItem?
    private var isDirty = false
    private var hasPendingSelectionChanges = false
    private var selectionByTabID: [UUID: NSRange] = [:]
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
        seedSelections(from: initialState.tabs)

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

    /// Verifies that if `notes.json` exists on disk, it is readable and valid JSON.
    /// Throws `StorageDirectoryError.corruptedArchive` if an unreadable archive exists,
    /// ensuring migrations never overwrite or retire legacy data when the primary archive is damaged.
    func ensureArchiveReadableForMigration() throws {
        pendingSave?.cancel()
        pendingSave = nil
        persistenceQueue.sync {}
        guard let archiveURL else {
            throw StorageDirectoryError.defaultDirectoryUnavailable
        }
        try NoteStorage.withExclusiveFileLock(for: archiveURL) {
            if FileManager.default.fileExists(atPath: archiveURL.path) {
                _ = try NoteStorage.readArchiveSnapshot(at: archiveURL)
            }
        }
    }

    /// Unified locked migration entry:
    /// 1. Acquires the exclusive file lock for `notes.json`.
    /// 2. Refuses to write if `notes.json` exists on disk but is unreadable/corrupted.
    /// 3. Re-reads the latest disk snapshot and `UserDefaults` snapshot inside the same lock so
    ///    notes written concurrently (e.g. via offline CLI) are never overwritten.
    /// 4. Merges the migrated tab if absent, atomically writes `notes.json`, reads back to verify,
    ///    and syncs `UserDefaults` — all before releasing the lock.
    /// Returns `true` if the migrated tab was newly inserted, `false` if it already existed.
    @discardableResult
    func mergeAndPersistMigratedTabSynchronously(
        id: UUID,
        text: String,
        createdAt: Date = Date()
    ) throws -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        persistenceQueue.sync {}
        guard let archiveURL else {
            throw StorageDirectoryError.defaultDirectoryUnavailable
        }

        let fallbackTabs = persistedTabsSnapshot()
        let fallbackActiveID = activeTabID
        let (committedSnapshot, didInsert): (PersistedNotes, Bool) = try NoteStorage.withExclusiveFileLock(
            for: archiveURL
        ) {
            let fileManager = FileManager.default
            let diskSnapshot: PersistedNotes?
            if fileManager.fileExists(atPath: archiveURL.path) {
                // Hard stop if the existing notes.json on disk is unreadable/corrupted.
                diskSnapshot = try NoteStorage.readArchiveSnapshot(at: archiveURL)
            } else {
                diskSnapshot = nil
            }

            _ = defaults.synchronize()
            let defaultsSnapshot = NoteStorage.loadDefaultsSnapshot(defaults: defaults)
            let baseSnapshot: PersistedNotes?
            switch (diskSnapshot, defaultsSnapshot) {
            case let (disk?, prefs?):
                baseSnapshot = prefs.savedAt > disk.savedAt ? prefs : disk
            case let (disk?, nil):
                baseSnapshot = disk
            case let (nil, prefs?):
                baseSnapshot = prefs
            case (nil, nil):
                baseSnapshot = nil
            }

            var mergedTabs = baseSnapshot?.tabs ?? fallbackTabs
            let baseActiveID = baseSnapshot?.activeTabID ?? fallbackActiveID
            let alreadyExists = mergedTabs.contains(where: { $0.id == id })
            let didInsert = !alreadyExists
            if didInsert {
                mergedTabs.append(NoteTab(id: id, text: text, createdAt: createdAt))
            }

            let resolvedActiveID = mergedTabs.contains(where: { $0.id == baseActiveID })
                ? baseActiveID
                : (mergedTabs.first?.id ?? id)
            let nextSavedAt = max(
                Date(),
                (baseSnapshot?.savedAt ?? .distantPast).addingTimeInterval(0.001)
            )
            let nextSnapshot = PersistedNotes(
                tabs: mergedTabs,
                activeTabID: resolvedActiveID,
                savedAt: nextSavedAt
            )

            // Always ensure disk contains the merged snapshot and passes read-back verification.
            let diskAlreadyHasTab = diskSnapshot?.tabs.contains(where: { $0.id == id }) == true
            if didInsert || !diskAlreadyHasTab {
                let archiveData = try JSONEncoder().encode(nextSnapshot)
                try archiveData.write(to: archiveURL, options: .atomic)
                let verified = try NoteStorage.readArchiveSnapshot(at: archiveURL)
                let verifiedIDs = Set(verified.tabs.map(\.id))
                let expectedIDs = Set(mergedTabs.map(\.id))
                let matchesMigrated = verified.tabs.contains { tab in
                    guard tab.id == id else { return false }
                    return didInsert ? tab.text == text : true
                }
                guard verifiedIDs == expectedIDs, matchesMigrated else {
                    throw StorageDirectoryError.migrationFailed("Migrated note verification failed at \(archiveURL.path)")
                }
                NoteStorage.writeDefaultsSnapshot(
                    nextSnapshot,
                    archiveData: archiveData,
                    defaults: defaults,
                    synchronize: true
                )
            }

            return (nextSnapshot, didInsert)
        }

        tabs = committedSnapshot.tabs
        activeTabID = committedSnapshot.activeTabID
        seedSelections(from: committedSnapshot.tabs)
        titleCache.removeAll(keepingCapacity: true)
        isDirty = false
        hasPendingSelectionChanges = false
        return didInsert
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
        var removedTab = tabs.remove(at: removedIndex)
        let savedRange = clampedRange(
            selectionByTabID[id] ?? NSRange(location: removedTab.selectionLocation ?? 0, length: removedTab.selectionLength ?? 0),
            text: removedTab.text
        )
        removedTab.selectionLocation = savedRange.location
        removedTab.selectionLength = savedRange.length
        selectionByTabID.removeValue(forKey: id)
        titleCache.removeValue(forKey: id)
        recentlyDeletedNote = DeletedNote(tab: removedTab, index: removedIndex)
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
        selectionByTabID[recentlyDeletedNote.tab.id] = clampedRange(
            NSRange(
                location: recentlyDeletedNote.tab.selectionLocation ?? 0,
                length: recentlyDeletedNote.tab.selectionLength ?? 0
            ),
            text: recentlyDeletedNote.tab.text
        )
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
        let current = selectionRange(for: id)
        guard current.location != clamped.location || current.length != clamped.length else {
            return
        }
        selectionByTabID[id] = clamped
        hasPendingSelectionChanges = true
    }

    func selectionRange(for id: UUID) -> NSRange {
        guard let tab = tabs.first(where: { $0.id == id }) else {
            return NSRange(location: 0, length: 0)
        }

        let stored = selectionByTabID[id]
            ?? NSRange(location: tab.selectionLocation ?? 0, length: tab.selectionLength ?? 0)
        return clampedRange(stored, text: tab.text)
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
        if isDirty || hasPendingSelectionChanges {
            persistNow()
        }
        if waitForDisk {
            persistenceQueue.sync {}
        }
    }

    func flushAsync() async {
        pendingSave?.cancel()
        pendingSave = nil
        guard isDirty || hasPendingSelectionChanges else {
            await withCheckedContinuation { continuation in
                persistenceQueue.async {
                    continuation.resume()
                }
            }
            return
        }

        let savedAt = Date()
        let snapshot = PersistedNotes(tabs: persistedTabsSnapshot(), activeTabID: activeTabID, savedAt: savedAt)
        isDirty = false
        hasPendingSelectionChanges = false

        let defaultsBox = DefaultsBox(defaults)
        let targetArchiveURL = archiveURL
        await withCheckedContinuation { continuation in
            persistenceQueue.async {
                if let archiveData = try? JSONEncoder().encode(snapshot) {
                    NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: archiveData, defaults: defaultsBox.value)
                    if let targetArchiveURL {
                        do {
                            try NoteStorage.writeArchiveFileLocked(archiveData, to: targetArchiveURL)
                        } catch {
                            // UserDefaults remains the compatible recovery copy.
                        }
                    }
                }
                continuation.resume()
            }
        }
    }

    @discardableResult
    func switchStorageDirectory(
        to destinationDirectoryURL: URL,
        persistAsCustom: Bool = true,
        allowMissingSource: Bool = false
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

        let previousDirectoryURL = storageDirectoryURL?.standardizedFileURL
        var memoryOnly = false
        if let current = previousDirectoryURL {
            StorageMigration.retireActiveDirectory(current, defaults: defaults)
            var info = stat()
            if stat(current.path, &info) != 0 {
                guard errno == ENOENT else { throw StorageDirectoryError.notWritable(current.path) }
                // Avoid recreating the lost folder via the file lock or a queued autosave.
                pendingSave?.cancel()
                pendingSave = nil
                persistenceQueue.sync {}
                guard allowMissingSource else { throw MissingStorageDirectory(url: current) }
                memoryOnly = true
            } else if !FileManager.default.isWritableFile(atPath: current.path) {
                throw StorageDirectoryError.notWritable(current.path)
            }
        }
        var didCommitPreSwitch = false
        do {
            let validatedDirectory = try NoteStorage.validateWritableDirectory(standardizedDestination)
            if !memoryOnly {
                try saveBeforeSwitch()
                didCommitPreSwitch = true
                try onWillSwitchStorageDirectory?()
            }
            let targetArchiveURL = validatedDirectory.appendingPathComponent("notes.json")

            let switchResult: StorageDirectorySwitchResult = try NoteStorage.withExclusiveFileLock(
                for: targetArchiveURL
            ) {
                try StorageMigration.recover(in: validatedDirectory, defaults: defaults)
                if FileManager.default.fileExists(atPath: targetArchiveURL.path) {
                    guard !memoryOnly else {
                        throw StorageDirectoryError.migrationFailed("目标已有笔记。请另选空文件夹保存当前笔记，原文件不会被覆盖。")
                    }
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
                    hasPendingSelectionChanges = false
                    recentlyDeletedNote = nil
                    archiveURL = targetArchiveURL
                    storageDirectoryURL = validatedDirectory
                    tabs = normalizedSnapshot.tabs
                    activeTabID = resolvedActiveID
                    seedSelections(from: normalizedSnapshot.tabs)

                    NoteStorage.setCustomDataDirectoryURL(
                        shouldPersistCustom ? validatedDirectory : nil, in: defaults
                    )
                    NoteStorage.writeDefaultsSnapshot(
                        normalizedSnapshot, archiveData: archiveData, defaults: defaults, synchronize: true
                    )
                    isUsingCustomStorageDirectory = shouldPersistCustom
                    return .loadedExistingNotes(
                        directoryURL: validatedDirectory,
                        noteCount: normalizedSnapshot.tabs.count,
                        previousDirectoryURL: previousDirectoryURL
                    )
                } else {
                    let snapshot = PersistedNotes(tabs: persistedTabsSnapshot(), activeTabID: activeTabID, savedAt: Date())
                    let archiveData = try JSONEncoder().encode(snapshot)
                    let migration = try StorageMigration(destination: validatedDirectory, defaults: defaults)
                    do {
                        if !memoryOnly {
                            try onWillMigrateStorageDirectory?(previousDirectoryURL, migration.staging)
                            try migration.stageImages(from: previousDirectoryURL)
                        } else {
                            try onWillMigrateMemoryOnlyStorageDirectory?(migration.staging)
                        }
                        let stagedNotes = migration.staging.appendingPathComponent("notes.json")
                        try archiveData.write(to: stagedNotes, options: .withoutOverwriting)
                        guard try NoteStorage.readArchiveSnapshot(at: stagedNotes) == snapshot else {
                            throw StorageDirectoryError.corruptedArchive(stagedNotes.path)
                        }
                        try migration.publish()
                    } catch {
                        try StorageMigration.recover(in: validatedDirectory, defaults: defaults)
                        throw (error as? StorageDirectoryError) ?? StorageDirectoryError.migrationFailed(error.localizedDescription)
                    }

                    pendingSave?.cancel()
                    pendingSave = nil
                    isDirty = false
                    hasPendingSelectionChanges = false
                    archiveURL = targetArchiveURL
                    storageDirectoryURL = validatedDirectory

                    NoteStorage.setCustomDataDirectoryURL(
                        shouldPersistCustom ? validatedDirectory : nil, in: defaults
                    )
                    migration.commit()
                    NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: archiveData, defaults: defaults, synchronize: true)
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
        } catch {
            if didCommitPreSwitch {
                onStorageDirectorySwitchFailed?()
            }
            throw error
        }
    }

    /// Drain earlier asynchronous saves, including ones that only reached UserDefaults.
    /// Keep the original bytes when the current snapshot is already durable.
    private func saveBeforeSwitch() throws {
        pendingSave?.cancel()
        pendingSave = nil
        persistenceQueue.sync {}
        guard let archiveURL else { throw StorageDirectoryError.defaultDirectoryUnavailable }
        let currentTabs = persistedTabsSnapshot()
        do {
            try NoteStorage.withExclusiveFileLock(for: archiveURL) {
                if FileManager.default.fileExists(atPath: archiveURL.path) {
                    let saved = try NoteStorage.readArchiveSnapshot(at: archiveURL)
                    if saved.tabs == currentTabs, saved.activeTabID == activeTabID { return }
                    if !isDirty {
                        let onlySelectionDiffers = hasPendingSelectionChanges
                            && saved.activeTabID == activeTabID
                            && Self.tabsMatchContent(saved.tabs, currentTabs)
                        if !onlySelectionDiffers {
                            // Only retry a failed async write when our recovery copy is newer.
                            guard let local = NoteStorage.loadLatestSnapshot(defaults: defaults, archiveURL: nil),
                                  Self.tabsMatchContent(local.tabs, currentTabs),
                                  local.activeTabID == activeTabID,
                                  local.savedAt > saved.savedAt else {
                                throw StorageDirectoryError.migrationFailed("原文件已变更，请退出并重新打开刘海笔记后再切换目录。文件位置 " + archiveURL.path)
                            }
                        }
                    }
                }
                let snapshot = PersistedNotes(tabs: currentTabs, activeTabID: activeTabID, savedAt: Date())
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: archiveURL, options: .atomic)
                guard try Data(contentsOf: archiveURL) == data else { throw CocoaError(.fileWriteUnknown) }
                NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: data, defaults: defaults)
            }
            isDirty = false
            hasPendingSelectionChanges = false
        } catch let error as StorageDirectoryError {
            throw error
        } catch {
            isDirty = true
            throw StorageDirectoryError.migrationFailed("当前笔记未能保存，仍在使用 " + archiveURL.path + " " + error.localizedDescription)
        }
    }

    @discardableResult
    func resetStorageDirectoryToDefault(
        defaultDirectoryURL: URL? = nil,
        allowMissingSource: Bool = false
    ) throws -> StorageDirectorySwitchResult {
        guard let target = defaultDirectoryURL ?? NoteStorage.defaultDataDirectoryURL() else {
            throw StorageDirectoryError.defaultDirectoryUnavailable
        }
        return try switchStorageDirectory(to: target, persistAsCustom: false, allowMissingSource: allowMissingSource)
    }

    func reloadFromDiskIfClean() {
        guard !isDirty, pendingSave == nil else { return }
        let latest = Self.loadStateSynchronized(defaults: defaults, archiveURL: archiveURL)
        if tabs != latest.tabs {
            tabs = latest.tabs
            seedSelections(from: latest.tabs)
            hasPendingSelectionChanges = false
        }
        if activeTabID != latest.activeTabID {
            activeTabID = latest.activeTabID
        }
    }

    private func seedSelections(from sourceTabs: [NoteTab]) {
        selectionByTabID.removeAll(keepingCapacity: true)
        for tab in sourceTabs {
            selectionByTabID[tab.id] = clampedRange(
                NSRange(location: tab.selectionLocation ?? 0, length: tab.selectionLength ?? 0),
                text: tab.text
            )
        }
    }

    private func persistedTabsSnapshot() -> [NoteTab] {
        tabs.map { tab in
            var copy = tab
            let range = selectionRange(for: tab.id)
            copy.selectionLocation = range.location
            copy.selectionLength = range.length
            return copy
        }
    }

    private static func tabsMatchContent(_ lhs: [NoteTab], _ rhs: [NoteTab]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id || a.text != b.text || a.createdAt != b.createdAt || a.isPinned != b.isPinned {
                return false
            }
        }
        return true
    }

    private var activeIndex: Int {
        tabs.firstIndex { $0.id == activeTabID } ?? 0
    }

    private func clampSelection(for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let range = selectionByTabID[id]
            ?? NSRange(location: tabs[index].selectionLocation ?? 0, length: tabs[index].selectionLength ?? 0)
        selectionByTabID[id] = clampedRange(range, text: tabs[index].text)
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
        hasPendingSelectionChanges = false
        let savedAt = Date()
        let snapshot = PersistedNotes(tabs: persistedTabsSnapshot(), activeTabID: activeTabID, savedAt: savedAt)
        let defaultsBox = DefaultsBox(defaults)
        let targetArchiveURL = archiveURL

        persistenceQueue.async {
            guard let archiveData = try? JSONEncoder().encode(snapshot) else { return }
            NoteStorage.writeDefaultsSnapshot(snapshot, archiveData: archiveData, defaults: defaultsBox.value)
            guard let targetArchiveURL else { return }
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
