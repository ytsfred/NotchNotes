import Foundation
import Darwin

/// Called under the destination's notes.lock. A staged file and its published
/// name share an inode until commit, so recovery never guesses ownership by name.
struct StorageMigration {
    let destination: URL
    let staging: URL
    private let defaults: UserDefaults
    private var key: String { Self.key(destination) }
    private static func key(_ url: URL) -> String {
        "notchNotes.pendingMigration." + url.resolvingSymlinksInPath().path
    }

    init(destination: URL, defaults: UserDefaults) throws {
        self.destination = destination
        self.defaults = defaults
        let id = UUID()
        staging = destination.appendingPathComponent(".notch-migration-" + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defaults.set(id.uuidString, forKey: key)
        guard defaults.synchronize() else {
            try? FileManager.default.removeItem(at: staging)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    static func recover(in destination: URL, defaults: UserDefaults) throws {
        let key = key(destination)
        guard let raw = defaults.string(forKey: key), let id = UUID(uuidString: raw) else { return }
        let stage = destination.appendingPathComponent(".notch-migration-" + id.uuidString, isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: stage.path) {
            guard try stage.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            for path in try fm.subpathsOfDirectory(atPath: stage.path) {
                let source = stage.appendingPathComponent(path)
                let target = destination.appendingPathComponent(path)
                var a = stat(), b = stat()
                guard lstat(source.path, &a) == 0, a.st_mode & S_IFMT == S_IFREG,
                      lstat(target.path, &b) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino else { continue }
                guard Darwin.unlink(target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            try fm.removeItem(at: stage)
        }
        defaults.removeObject(forKey: key)
        defaults.synchronize()
    }

    func stageImages(from source: URL?) throws {
        guard let source else { return }
        let images = source.appendingPathComponent("Images", isDirectory: true)
        let fm = FileManager.default
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: images, includingPropertiesForKeys: [.isRegularFileKey])
        } catch CocoaError.fileReadNoSuchFile { return }
        let folder = staging.appendingPathComponent("Images", isDirectory: true)
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(file.lastPathComponent)
            try fm.copyItem(at: file, to: copy)
            guard fm.contentsEqual(atPath: file.path, andPath: copy.path) else {
                throw StorageDirectoryError.migrationFailed(file.path)
            }
        }
    }

    func publish() throws {
        let fm = FileManager.default
        let paths = try fm.subpathsOfDirectory(atPath: staging.path).sorted()
        // Publish notes last. Hard links fail atomically if a name appeared during staging.
        for path in paths.filter({ $0 != "notes.json" }) + ["notes.json"] {
            let source = staging.appendingPathComponent(path)
            let target = destination.appendingPathComponent(path)
            let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            var info = stat()
            if lstat(target.path, &info) == 0 {
                if isDirectory && info.st_mode & S_IFMT == S_IFDIR { continue }
                if !isDirectory, path != "notes.json", info.st_mode & S_IFMT == S_IFREG,
                   fm.contentsEqual(atPath: source.path, andPath: target.path) { continue }
                throw StorageDirectoryError.migrationFailed("文件冲突，已保留原文件 " + target.path)
            }
            if isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: false)
            } else {
                guard Darwin.link(source.path, target.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: target.path])
                }
            }
        }
    }

    func commit() {
        defaults.removeObject(forKey: key)
        defaults.synchronize()
        try? FileManager.default.removeItem(at: staging)
    }
}
