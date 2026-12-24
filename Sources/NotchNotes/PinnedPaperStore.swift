import AppKit
import CoreGraphics
import Foundation
import MarkdownEngine

enum PinnedPaperStoreError: LocalizedError, Sendable {
    case archiveUnreadable
    case imageCopyFailed(String)
    case persistFailed(String)
    case migrationFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveUnreadable:
            return "Existing pinned papers archive could not be read or backed up; refusing to overwrite."
        case let .imageCopyFailed(reason):
            return "Failed to snapshot embedded image: \(reason)"
        case let .persistFailed(reason):
            return "Failed to save pinned papers: \(reason)"
        case let .migrationFailed(reason):
            return "Failed to migrate pinned papers: \(reason)"
        }
    }
}

/// A frozen, read-only paper pinned on the desktop.
/// Stored completely separately from `notes.json` so original note edits/deletes never affect it.
struct PinnedPaper: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var markdown: String
    var createdAt: Date
    var style: PaperStyle
    var originX: Double
    var originY: Double
    var rotationDegrees: Double
    var scale: Double
    /// Maps typed image lookup keys (`id:...`, `path:...`, `embed:...`; backward-compatible with legacy untyped keys)
    /// to snapshot filenames stored inside `PinnedPapers/Images/<paperID>/`.
    var imageFiles: [String: String]

    var origin: CGPoint {
        get { CGPoint(x: originX, y: originY) }
        set {
            originX = Double(newValue.x)
            originY = Double(newValue.y)
        }
    }

    var snapshot: PaperSnapshot {
        PaperSnapshot(markdown: markdown, createdAt: createdAt, style: style)
    }

    init(
        id: UUID = UUID(),
        markdown: String,
        createdAt: Date = Date(),
        style: PaperStyle,
        origin: CGPoint,
        rotationDegrees: Double,
        scale: Double = 0.88,
        imageFiles: [String: String] = [:]
    ) {
        self.id = id
        self.markdown = markdown
        self.createdAt = createdAt
        self.style = style
        self.originX = Double(origin.x)
        self.originY = Double(origin.y)
        self.rotationDegrees = rotationDegrees
        self.scale = scale
        self.imageFiles = imageFiles
    }
}

private struct PersistedPinnedPapers: Codable, Equatable {
    var version: Int = 1
    var papers: [PinnedPaper]
}

@MainActor
final class PinnedPaperStore: ObservableObject {
    @Published private(set) var papers: [PinnedPaper] = []
    @Published private(set) var isWriteBlockedDueToLoadError = false
    @Published private(set) var lastLoadWarningMessage: String?

    private(set) var baseDirectoryURL: URL
    private var archiveURL: URL
    private var imagesRootURL: URL
    private var isDirty = false

    init(baseDirectoryURL: URL? = nil) {
        let resolvedBase = (baseDirectoryURL
            ?? NoteStorage.builtInDefaultDataDirectoryURL()
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NotchNotes", isDirectory: true))
            .standardizedFileURL
        self.baseDirectoryURL = resolvedBase
        self.archiveURL = resolvedBase.appendingPathComponent("pinned-papers.json")
        self.imagesRootURL = resolvedBase
            .appendingPathComponent("PinnedPapers", isDirectory: true)
            .appendingPathComponent("Images", isDirectory: true)
        loadFromCurrentArchive()
    }

    /// Rebinds the store to a new storage directory and loads whatever pinned papers exist there.
    func rebind(to newBaseDirectoryURL: URL) {
        let resolved = newBaseDirectoryURL.standardizedFileURL
        guard resolved != baseDirectoryURL else { return }
        baseDirectoryURL = resolved
        archiveURL = resolved.appendingPathComponent("pinned-papers.json")
        imagesRootURL = resolved
            .appendingPathComponent("PinnedPapers", isDirectory: true)
            .appendingPathComponent("Images", isDirectory: true)
        isDirty = false
        loadFromCurrentArchive()
    }

    /// Transactional pre-commit migration of `pinned-papers.json` and every referenced image snapshot
    /// into `destinationBaseDirectoryURL`.
    /// - Never deletes or overwrites pre-existing files in destination.
    /// - Completes incomplete pre-existing `<paperID>` image directories when missing files can be written.
    /// - Rolls back ONLY files/directories created by this call on any error, keeping the store bound to the old directory.
    func prepareMigration(to destinationBaseDirectoryURL: URL) throws {
        let destBase = destinationBaseDirectoryURL.standardizedFileURL
        guard destBase != baseDirectoryURL else { return }
        guard !isWriteBlockedDueToLoadError else {
            throw PinnedPaperStoreError.archiveUnreadable
        }

        let fm = FileManager.default
        let destArchive = destBase.appendingPathComponent("pinned-papers.json")
        // If destination already contains a pinned-papers archive, leave destination untouched.
        if fm.fileExists(atPath: destArchive.path) {
            return
        }
        guard !papers.isEmpty || fm.fileExists(atPath: archiveURL.path) else {
            return
        }

        let destPinnedRoot = destBase.appendingPathComponent("PinnedPapers", isDirectory: true)
        let destImagesRoot = destPinnedRoot.appendingPathComponent("Images", isDirectory: true)
        var createdURLs: [URL] = []

        func rollbackCreatedItems() {
            for url in createdURLs.reversed() {
                try? fm.removeItem(at: url)
            }
        }

        func ensureDirectory(_ dirURL: URL) throws {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
                if !isDir.boolValue {
                    throw PinnedPaperStoreError.migrationFailed("Destination path is not a directory: \(dirURL.path)")
                }
                return
            }
            // Track every newly created ancestor component within destBase
            var missingChain: [URL] = []
            var cursor = dirURL
            while cursor.path != destBase.path && cursor.path.hasPrefix(destBase.path + "/") {
                if !fm.fileExists(atPath: cursor.path) {
                    missingChain.append(cursor)
                    cursor = cursor.deletingLastPathComponent()
                } else {
                    break
                }
            }
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            for createdDir in missingChain.reversed() {
                createdURLs.append(createdDir)
            }
        }

        do {
            try ensureDirectory(destBase)

            // Copy & verify every referenced image file per paper before writing destination JSON
            for paper in papers {
                let uniqueFilenames = Set(paper.imageFiles.values)
                guard !uniqueFilenames.isEmpty else { continue }
                let srcPaperDir = imagesDirectoryURL(for: paper.id)
                let destPaperDir = destImagesRoot.appendingPathComponent(paper.id.uuidString, isDirectory: true)
                try ensureDirectory(destPaperDir)

                for filename in uniqueFilenames.sorted() {
                    let srcFile = srcPaperDir.appendingPathComponent(filename)
                    let destFile = destPaperDir.appendingPathComponent(filename)

                    // If destination already has a file at this path, verify it is a decodable image; never overwrite/delete it.
                    if fm.fileExists(atPath: destFile.path) {
                        guard Self.isDecodableRegularImageFile(at: destFile) else {
                            throw PinnedPaperStoreError.migrationFailed("Existing destination image is unreadable: \(destFile.lastPathComponent)")
                        }
                        continue
                    }

                    guard let verifiedBytes = Self.readDecodableImageBytes(from: srcFile) else {
                        throw PinnedPaperStoreError.migrationFailed("Source pinned image missing or unreadable: \(filename)")
                    }
                    try verifiedBytes.write(to: destFile, options: .atomic)
                    createdURLs.append(destFile)
                    guard Self.isDecodableRegularImageFile(at: destFile) else {
                        throw PinnedPaperStoreError.migrationFailed("Migrated image failed decode verification: \(filename)")
                    }
                }
            }

            // Atomically write destination pinned-papers.json
            let payload = PersistedPinnedPapers(papers: papers)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let archiveData = try encoder.encode(payload)
            try archiveData.write(to: destArchive, options: .atomic)
            createdURLs.append(destArchive)
        } catch let err as PinnedPaperStoreError {
            rollbackCreatedItems()
            throw err
        } catch {
            rollbackCreatedItems()
            throw PinnedPaperStoreError.migrationFailed(error.localizedDescription)
        }
    }

    @discardableResult
    func pinOrThrow(
        snapshot: PaperSnapshot,
        origin: CGPoint,
        rotationDegrees: Double,
        scale: Double = 0.88,
        imageStore: LocalImageStore? = nil
    ) throws -> PinnedPaper {
        guard !isWriteBlockedDueToLoadError else {
            throw PinnedPaperStoreError.archiveUnreadable
        }

        let paperID = UUID()
        let copiedImages: [String: String]
        do {
            copiedImages = try copyReferencedImages(
                for: snapshot.markdown,
                paperID: paperID,
                imageStore: imageStore
            )
        } catch {
            try? FileManager.default.removeItem(at: imagesDirectoryURL(for: paperID))
            throw error
        }

        let paper = PinnedPaper(
            id: paperID,
            markdown: snapshot.markdown,
            createdAt: snapshot.createdAt,
            style: snapshot.style,
            origin: origin,
            rotationDegrees: rotationDegrees,
            scale: scale,
            imageFiles: copiedImages
        )
        var nextPapers = papers
        nextPapers.append(paper)

        do {
            try writeArchiveAtomically(nextPapers)
        } catch {
            try? FileManager.default.removeItem(at: imagesDirectoryURL(for: paperID))
            throw error
        }

        papers = nextPapers
        isDirty = false
        return paper
    }

    @discardableResult
    func pin(
        snapshot: PaperSnapshot,
        origin: CGPoint,
        rotationDegrees: Double,
        scale: Double = 0.88,
        imageStore: LocalImageStore? = nil
    ) -> PinnedPaper {
        if let saved = try? pinOrThrow(
            snapshot: snapshot,
            origin: origin,
            rotationDegrees: rotationDegrees,
            scale: scale,
            imageStore: imageStore
        ) {
            return saved
        }
        return PinnedPaper(
            markdown: snapshot.markdown,
            createdAt: snapshot.createdAt,
            style: snapshot.style,
            origin: origin,
            rotationDegrees: rotationDegrees,
            scale: scale
        )
    }

    func updateOriginOrThrow(id: UUID, to origin: CGPoint) throws {
        guard !isWriteBlockedDueToLoadError else {
            throw PinnedPaperStoreError.archiveUnreadable
        }
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        let dx = abs(papers[index].originX - Double(origin.x))
        let dy = abs(papers[index].originY - Double(origin.y))
        guard dx > 0.5 || dy > 0.5 else { return }
        var nextPapers = papers
        nextPapers[index].origin = origin
        try writeArchiveAtomically(nextPapers)
        papers = nextPapers
        isDirty = false
    }

    func updateOrigin(id: UUID, to origin: CGPoint) {
        try? updateOriginOrThrow(id: id, to: origin)
    }

    func removeOrThrow(id: UUID) throws {
        guard !isWriteBlockedDueToLoadError else {
            throw PinnedPaperStoreError.archiveUnreadable
        }
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        var nextPapers = papers
        nextPapers.remove(at: index)

        try writeArchiveAtomically(nextPapers)
        papers = nextPapers
        isDirty = false
        try? FileManager.default.removeItem(at: imagesDirectoryURL(for: id))
    }

    func remove(id: UUID) {
        try? removeOrThrow(id: id)
    }

    func flush() {
        guard isDirty, !isWriteBlockedDueToLoadError else { return }
        if (try? writeArchiveAtomically(papers)) != nil {
            isDirty = false
        }
    }

    /// Strict snapshot-only resolver: pinned papers ONLY read their own copied snapshots.
    /// Uses typed keys (`id:`, `path:`, `embed:`) and falls back to untyped `legacyLookupKey`
    /// only for archives saved before typed keys were introduced.
    func imageResolver(for paper: PinnedPaper) -> @Sendable (PaperImageReference) -> NSImage? {
        let dir = imagesDirectoryURL(for: paper.id)
        let files = paper.imageFiles
        let hasTypedKeys = files.keys.contains(where: {
            $0.hasPrefix("id:") || $0.hasPrefix("path:") || $0.hasPrefix("embed:")
        })
        return { ref in
            let filename: String?
            if let typed = files[ref.lookupKey] {
                filename = typed
            } else if !hasTypedKeys, let legacy = files[ref.legacyLookupKey] {
                filename = legacy
            } else {
                filename = nil
            }
            guard let filename else { return nil }
            let url = dir.appendingPathComponent(filename)
            return NSImage(contentsOf: url)
        }
    }

    func imagesDirectoryURL(for paperID: UUID) -> URL {
        imagesRootURL.appendingPathComponent(paperID.uuidString, isDirectory: true)
    }

    /// Clamps a saved pinned paper origin so it always remains reachable even if
    /// external displays were disconnected or rearranged since the previous launch.
    static func clampedOrigin(
        _ origin: CGPoint,
        windowSize: CGSize,
        in displays: [DisplayMetrics]
    ) -> CGPoint {
        guard !displays.isEmpty else { return origin }
        let proposedRect = NSRect(origin: origin, size: windowSize)
        let minOverlapWidth = min(windowSize.width * 0.4, 80)
        let minOverlapHeight = min(windowSize.height * 0.4, 80)

        let isReachable = displays.contains { display in
            let intersection = display.visibleFrame.intersection(proposedRect)
            return !intersection.isNull
                && intersection.width >= minOverlapWidth
                && intersection.height >= minOverlapHeight
        }
        if isReachable {
            return origin
        }

        let target = displays.first(where: \.isMain) ?? displays[0]
        let vf = target.visibleFrame
        let maxX = max(vf.minX + 16, vf.maxX - windowSize.width - 16)
        let maxY = max(vf.minY + 16, vf.maxY - windowSize.height - 16)
        let clampedX = min(max(origin.x, vf.minX + 16), maxX)
        let clampedY = min(max(origin.y, vf.minY + 16), maxY)
        return CGPoint(x: clampedX, y: clampedY)
    }

    /// Resolves symlinks, requires a regular file (never a directory), reads raw bytes,
    /// and verifies the bytes decode as a real image with valid pixels.
    private static func readDecodableImageBytes(from rawURL: URL) -> Data? {
        let resolved = rawURL.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
              values.isRegularFile == true,
              values.isDirectory != true else {
            return nil
        }
        guard let data = try? Data(contentsOf: resolved), !data.isEmpty else {
            return nil
        }
        guard isDecodableImageData(data) else {
            return nil
        }
        return data
    }

    private static func isDecodableImageData(_ data: Data) -> Bool {
        guard let img = NSImage(data: data),
              img.size.width > 0,
              img.size.height > 0,
              img.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil else {
            return false
        }
        return true
    }

    private static func isDecodableRegularImageFile(at url: URL) -> Bool {
        readDecodableImageBytes(from: url) != nil
    }

    private func copyReferencedImages(
        for markdown: String,
        paperID: UUID,
        imageStore: LocalImageStore?
    ) throws -> [String: String] {
        let refs = PaperMarkdownParser.extractImageReferences(from: markdown)
        guard !refs.isEmpty else { return [:] }

        let targetDir = imagesDirectoryURL(for: paperID)
        var mapping: [String: String] = [:]
        var counter = 0

        for ref in refs {
            let key = ref.lookupKey
            if mapping[key] != nil { continue }

            // Resolve strictly by reference type -> verified decodable image bytes (never symlinks, never directories, never non-image files).
            var verifiedBytes: Data?
            var fileExt = "png"

            if let assetID = ref.assetID, !assetID.isEmpty {
                if let imageStore {
                    let strictReq = EmbeddedImageRequest(name: assetID, id: assetID)
                    if let storedURL = imageStore.storedFileURL(for: strictReq),
                       let bytes = Self.readDecodableImageBytes(from: storedURL) {
                        verifiedBytes = bytes
                        let ext = storedURL.resolvingSymlinksInPath().pathExtension
                        if !ext.isEmpty { fileExt = ext }
                    } else if let img = imageStore.image(for: strictReq),
                              let tiff = img.tiffRepresentation,
                              let rep = NSBitmapImageRep(data: tiff),
                              let png = rep.representation(using: .png, properties: [:]),
                              Self.isDecodableImageData(png) {
                        verifiedBytes = png
                    }
                }
            } else if let filePath = ref.filePath, !filePath.isEmpty {
                let expanded = (filePath as NSString).expandingTildeInPath
                let candidateURL = URL(fileURLWithPath: expanded)
                if let bytes = Self.readDecodableImageBytes(from: candidateURL) {
                    verifiedBytes = bytes
                    let ext = candidateURL.resolvingSymlinksInPath().pathExtension
                    if !ext.isEmpty { fileExt = ext }
                }
            } else if let imageStore {
                let nameReq = EmbeddedImageRequest(name: ref.displayName, id: nil)
                if let storedURL = imageStore.storedFileURL(for: nameReq),
                   let bytes = Self.readDecodableImageBytes(from: storedURL) {
                    verifiedBytes = bytes
                    let ext = storedURL.resolvingSymlinksInPath().pathExtension
                    if !ext.isEmpty { fileExt = ext }
                } else if let img = imageStore.image(for: nameReq),
                          let tiff = img.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]),
                          Self.isDecodableImageData(png) {
                    verifiedBytes = png
                }
            }

            // Missing image, directory, or non-image file in original note -> skip without blocking pin
            // (matches preview's missing-image placeholder).
            guard let bytes = verifiedBytes else {
                continue
            }

            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                let filename = "img-\(counter).\(fileExt)"
                let destURL = targetDir.appendingPathComponent(filename)
                try bytes.write(to: destURL, options: .atomic)
                // Verify written snapshot decodes cleanly from disk!
                guard Self.isDecodableRegularImageFile(at: destURL) else {
                    throw PinnedPaperStoreError.imageCopyFailed("Written snapshot failed decode verification: \(filename)")
                }
                counter += 1
                mapping[key] = filename
            } catch let err as PinnedPaperStoreError {
                throw err
            } catch {
                throw PinnedPaperStoreError.imageCopyFailed(error.localizedDescription)
            }
        }

        return mapping
    }

    private func writeArchiveAtomically(_ nextPapers: [PinnedPaper]) throws {
        do {
            try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
            let payload = PersistedPinnedPapers(papers: nextPapers)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: archiveURL, options: .atomic)
        } catch {
            throw PinnedPaperStoreError.persistFailed(error.localizedDescription)
        }
    }

    private func loadFromCurrentArchive() {
        lastLoadWarningMessage = nil

        // Read directly without pre-checking fileExists: ONLY "file does not exist" is an empty store.
        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                papers = []
                isWriteBlockedDueToLoadError = false
                return
            }
            papers = []
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Could not read pinned-papers.json (\(error.localizedDescription)); store kept read-only."
            return
        }

        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(PersistedPinnedPapers.self, from: rawData) {
            papers = decoded.papers
            isWriteBlockedDueToLoadError = false
            return
        }
        if let legacyArray = try? decoder.decode([PinnedPaper].self, from: rawData) {
            papers = legacyArray
            isWriteBlockedDueToLoadError = false
            return
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: rawData) else {
            papers = []
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Pinned papers archive is corrupted; store kept read-only."
            return
        }

        let rawItems: [Any]?
        if let dict = jsonObject as? [String: Any], let array = dict["papers"] as? [Any] {
            rawItems = array
        } else if let array = jsonObject as? [Any] {
            rawItems = array
        } else {
            rawItems = nil
        }

        guard let rawItems else {
            papers = []
            isWriteBlockedDueToLoadError = true
            lastLoadWarningMessage = "Pinned papers archive has unexpected format; store kept read-only."
            return
        }

        var recovered: [PinnedPaper] = []
        var skippedCount = 0
        for item in rawItems {
            guard JSONSerialization.isValidJSONObject(item),
                  let itemData = try? JSONSerialization.data(withJSONObject: item),
                  let paper = try? decoder.decode(PinnedPaper.self, from: itemData) else {
                skippedCount += 1
                continue
            }
            recovered.append(paper)
        }

        if skippedCount > 0 {
            let backedUp = backupCorruptArchive(rawData)
            if !backedUp {
                // Backup failed: keep valid papers visible in read-only mode and block overwriting original file!
                papers = recovered
                isWriteBlockedDueToLoadError = true
                lastLoadWarningMessage = "Skipped \(skippedCount) corrupt pinned paper(s), but backup failed; store kept read-only."
                return
            }
            if recovered.isEmpty && !rawItems.isEmpty {
                papers = []
                isWriteBlockedDueToLoadError = true
                lastLoadWarningMessage = "All pinned paper entries were corrupt; raw file backed up and store kept read-only."
                return
            }
        }

        papers = recovered
        isWriteBlockedDueToLoadError = false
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

    @discardableResult
    private func backupCorruptArchive(_ rawData: Data) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970)
        let backupURL = baseDirectoryURL.appendingPathComponent("pinned-papers.corrupt-\(stamp)-\(UUID().uuidString.prefix(4)).json")
        do {
            try rawData.write(to: backupURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
