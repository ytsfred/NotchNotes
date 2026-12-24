import AppKit
import CoreGraphics
import Foundation
import MarkdownEngine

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
    /// Maps normalized image lookup keys (`assetID`, `displayName`, or `filePath`) to
    /// snapshot filenames stored inside `PinnedPapers/Images/<paperID>/`.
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

    private let baseDirectoryURL: URL
    private let archiveURL: URL
    private let imagesRootURL: URL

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
        self.papers = Self.load(from: archiveURL)
    }

    @discardableResult
    func pin(
        snapshot: PaperSnapshot,
        origin: CGPoint,
        rotationDegrees: Double,
        scale: Double = 0.88,
        imageStore: LocalImageStore? = nil
    ) -> PinnedPaper {
        let paperID = UUID()
        let copiedImages = copyReferencedImages(
            for: snapshot.markdown,
            paperID: paperID,
            imageStore: imageStore
        )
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
        papers.append(paper)
        persistNow()
        return paper
    }

    func updateOrigin(id: UUID, to origin: CGPoint) {
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        let dx = abs(papers[index].originX - Double(origin.x))
        let dy = abs(papers[index].originY - Double(origin.y))
        guard dx > 0.5 || dy > 0.5 else { return }
        papers[index].origin = origin
        persistNow()
    }

    func remove(id: UUID) {
        guard let index = papers.firstIndex(where: { $0.id == id }) else { return }
        papers.remove(at: index)
        let imageDir = imagesDirectoryURL(for: id)
        try? FileManager.default.removeItem(at: imageDir)
        persistNow()
    }

    func flush() {
        persistNow()
    }

    func imageResolver(for paper: PinnedPaper) -> @Sendable (PaperImageReference) -> NSImage? {
        let dir = imagesDirectoryURL(for: paper.id)
        let files = paper.imageFiles
        return { ref in
            let candidates = [ref.assetID, ref.filePath, ref.displayName].compactMap { $0 }
            for key in candidates {
                if let filename = files[key] {
                    let url = dir.appendingPathComponent(filename)
                    if let img = NSImage(contentsOf: url) {
                        return img
                    }
                }
            }
            if let filePath = ref.filePath {
                let expanded = (filePath as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded),
                   let img = NSImage(contentsOfFile: expanded) {
                    return img
                }
            }
            return nil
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
    ) -> [String: String] {
        let refs = PaperMarkdownParser.extractImageReferences(from: markdown)
        guard !refs.isEmpty else { return [:] }

        let targetDir = imagesDirectoryURL(for: paperID)
        var mapping: [String: String] = [:]
        var counter = 0

        for ref in refs {
            let key = ref.lookupKey
            if mapping[key] != nil { continue }

            var resolvedImage: NSImage?
            if let imageStore {
                let request = EmbeddedImageRequest(name: ref.displayName, id: ref.assetID)
                if let storedURL = imageStore.storedFileURL(for: request) {
                    try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    let ext = storedURL.pathExtension.isEmpty ? "png" : storedURL.pathExtension
                    let filename = "img-\(counter).\(ext)"
                    let destURL = targetDir.appendingPathComponent(filename)
                    if (try? FileManager.default.copyItem(at: storedURL, to: destURL)) != nil {
                        counter += 1
                        mapping[key] = filename
                        if let assetID = ref.assetID { mapping[assetID] = filename }
                        mapping[ref.displayName] = filename
                        continue
                    }
                }
                resolvedImage = imageStore.image(for: request)
            }

            if resolvedImage == nil, let filePath = ref.filePath {
                let expanded = (filePath as NSString).expandingTildeInPath
                resolvedImage = NSImage(contentsOfFile: expanded)
            }

            if let image = resolvedImage,
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                let filename = "img-\(counter).png"
                let destURL = targetDir.appendingPathComponent(filename)
                if (try? png.write(to: destURL, options: .atomic)) != nil {
                    counter += 1
                    mapping[key] = filename
                    if let assetID = ref.assetID { mapping[assetID] = filename }
                    if let filePath = ref.filePath { mapping[filePath] = filename }
                    mapping[ref.displayName] = filename
                }
            }
        }

        return mapping
    }

    private func persistNow() {
        do {
            try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
            let payload = PersistedPinnedPapers(papers: papers)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: archiveURL, options: .atomic)
        } catch {
            // Keep in-memory state intact even if disk write fails.
        }
    }

    private static func load(from url: URL) -> [PinnedPaper] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        if let decoded = try? JSONDecoder().decode(PersistedPinnedPapers.self, from: data) {
            return decoded.papers
        }
        if let legacyArray = try? JSONDecoder().decode([PinnedPaper].self, from: data) {
            return legacyArray
        }
        return []
    }
}
