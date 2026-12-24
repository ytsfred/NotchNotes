import AppKit
import CoreGraphics
import Foundation
import MarkdownEngine

enum PinnedPaperStoreError: LocalizedError, Sendable {
    case archiveUnreadable
    case imageCopyFailed(String)
    case persistFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveUnreadable:
            return "Existing pinned papers archive could not be read; refusing to overwrite."
        case let .imageCopyFailed(reason):
            return "Failed to snapshot embedded image: \(reason)"
        case let .persistFailed(reason):
            return "Failed to save pinned papers: \(reason)"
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
    /// Maps strict image lookup keys (`assetID` if present, else `filePath` if present, else `displayName`)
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

    /// Migrates `pinned-papers.json` and `PinnedPapers/Images/` into `destinationBaseDirectoryURL`
    /// when notes are migrated to a fresh directory, then rebinds to the new directory.
    /// Never deletes or alters old data if migration fails.
    func migrateAndRebind(to destinationBaseDirectoryURL: URL) {
        let destBase = destinationBaseDirectoryURL.standardizedFileURL
        guard destBase != baseDirectoryURL else { return }

        let fm = FileManager.default
        let destArchive = destBase.appendingPathComponent("pinned-papers.json")
        let destImagesRoot = destBase
            .appendingPathComponent("PinnedPapers", isDirectory: true)
            .appendingPathComponent("Images", isDirectory: true)

        if !fm.fileExists(atPath: destArchive.path), fm.fileExists(atPath: archiveURL.path) {
            do {
                try fm.createDirectory(at: destBase, withIntermediateDirectories: true)
                // Copy images first so archive never points to missing image snapshots
                if fm.fileExists(atPath: imagesRootURL.path) {
                    try fm.createDirectory(at: destImagesRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: destImagesRoot.path) {
                        try fm.copyItem(at: imagesRootURL, to: destImagesRoot)
                    } else {
                        let subdirs = (try? fm.contentsOfDirectory(at: imagesRootURL, includingPropertiesForKeys: nil)) ?? []
                        for subdir in subdirs {
                            let targetSub = destImagesRoot.appendingPathComponent(subdir.lastPathComponent)
                            if !fm.fileExists(atPath: targetSub.path) {
                                try fm.copyItem(at: subdir, to: targetSub)
                            }
                        }
                    }
                }
                let rawData = try Data(contentsOf: archiveURL)
                try rawData.write(to: destArchive, options: .atomic)
            } catch {
                // Migration failed: keep old directory intact and still rebind cleanly so we never mix directories.
            }
        }

        rebind(to: destBase)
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
            // Roll back copied image directory on JSON write failure
            try? FileManager.default.removeItem(at: imagesDirectoryURL(for: paperID))
            throw error
        }

        papers = nextPapers
        isDirty = false
        return paper
    }

    /// Convenience non-throwing wrapper kept for existing callers/tests.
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

    func updateOrigin(id: UUID, to origin: CGPoint) {
        guard !isWriteBlockedDueToLoadError else { return }
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        let dx = abs(papers[index].originX - Double(origin.x))
        let dy = abs(papers[index].originY - Double(origin.y))
        guard dx > 0.5 || dy > 0.5 else { return }
        var nextPapers = papers
        nextPapers[index].origin = origin
        do {
            try writeArchiveAtomically(nextPapers)
            papers = nextPapers
            isDirty = false
        } catch {
            // Keep previous persisted state intact if disk write fails.
        }
    }

    func removeOrThrow(id: UUID) throws {
        guard !isWriteBlockedDueToLoadError else {
            throw PinnedPaperStoreError.archiveUnreadable
        }
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        var nextPapers = papers
        nextPapers.remove(at: index)

        // Write updated JSON atomically FIRST; only delete image snapshots AFTER write succeeds!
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

    /// Strict snapshot-only resolver: pinned papers ONLY read their own copied snapshots
    /// matched strictly by `ref.lookupKey` (ID if present, else filePath, else displayName).
    func imageResolver(for paper: PinnedPaper) -> @Sendable (PaperImageReference) -> NSImage? {
        let dir = imagesDirectoryURL(for: paper.id)
        let files = paper.imageFiles
        return { ref in
            guard let filename = files[ref.lookupKey] else { return nil }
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

            // Locate existing source strictly by ID (if present) or filePath (if present) or displayName (only when bare).
            var sourceURL: URL?
            var resolvedImage: NSImage?

            if let assetID = ref.assetID, !assetID.isEmpty {
                if let imageStore {
                    let strictReq = EmbeddedImageRequest(name: assetID, id: assetID)
                    sourceURL = imageStore.storedFileURL(for: strictReq)
                    if sourceURL == nil {
                        resolvedImage = imageStore.image(for: strictReq)
                    }
                }
            } else if let filePath = ref.filePath, !filePath.isEmpty {
                let expanded = (filePath as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    sourceURL = URL(fileURLWithPath: expanded)
                }
            } else if let imageStore {
                let nameReq = EmbeddedImageRequest(name: ref.displayName, id: nil)
                sourceURL = imageStore.storedFileURL(for: nameReq)
                if sourceURL == nil {
                    resolvedImage = imageStore.image(for: nameReq)
                }
            }

            // If the image was already missing in the original note, do NOT block pinning:
            // the pinned paper will render the same missing-image placeholder as preview.
            guard sourceURL != nil || resolvedImage != nil else {
                continue
            }

            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                if let sourceURL {
                    let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension
                    let filename = "img-\(counter).\(ext)"
                    let destURL = targetDir.appendingPathComponent(filename)
                    try FileManager.default.copyItem(at: sourceURL, to: destURL)
                    counter += 1
                    mapping[key] = filename
                } else if let image = resolvedImage,
                          let tiff = image.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) {
                    let filename = "img-\(counter).png"
                    let destURL = targetDir.appendingPathComponent(filename)
                    try png.write(to: destURL, options: .atomic)
                    counter += 1
                    mapping[key] = filename
                } else {
                    throw PinnedPaperStoreError.imageCopyFailed("Could not encode image '\(ref.displayName)'")
                }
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
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            papers = []
            isWriteBlockedDueToLoadError = false
            return
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: archiveURL)
        } catch {
            // File exists but cannot be read (permissions/transient I/O): block writes & preserve file!
            papers = []
            isWriteBlockedDueToLoadError = true
            return
        }

        let decoder = JSONDecoder()
        // Fast path: clean decode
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

        // Partial corruption recovery: parse JSON container and decode entries individually.
        guard let jsonObject = try? JSONSerialization.jsonObject(with: rawData) else {
            papers = []
            isWriteBlockedDueToLoadError = true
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
            backupCorruptArchive(rawData)
            if recovered.isEmpty && !rawItems.isEmpty {
                // Every entry was corrupt: preserve archive and block overwriting.
                papers = []
                isWriteBlockedDueToLoadError = true
                return
            }
        }

        papers = recovered
        isWriteBlockedDueToLoadError = false
    }

    private func backupCorruptArchive(_ rawData: Data) {
        let stamp = Int(Date().timeIntervalSince1970)
        let backupURL = baseDirectoryURL.appendingPathComponent("pinned-papers.corrupt-\(stamp)-\(UUID().uuidString.prefix(4)).json")
        try? rawData.write(to: backupURL, options: .atomic)
    }
}
