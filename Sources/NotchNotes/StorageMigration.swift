import Foundation
import Darwin

/// Called under the destination's notes.lock. Prefer hard links for atomic
/// publication. Volumes such as exFAT use exclusive copies with a staging log.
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

    /// If the app relaunched into a published directory, it owns the contents
    /// even if it quit before clearing the pending flag. Never roll them back.
    static func retireActiveDirectory(_ directory: URL, defaults: UserDefaults) {
        let key = key(directory)
        guard let raw = defaults.string(forKey: key), let id = UUID(uuidString: raw) else { return }
        defaults.removeObject(forKey: key)
        defaults.synchronize()
        let stage = directory.appendingPathComponent(".notch-migration-" + id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: stage)
    }

    static func recover(in destination: URL, defaults: UserDefaults) throws {
        let key = key(destination)
        guard let raw = defaults.string(forKey: key), let id = UUID(uuidString: raw) else { return }
        if let active = NoteStorage.activeDataDirectoryURL(defaults: defaults),
           Self.key(active) == key {
            retireActiveDirectory(destination, defaults: defaults)
            return
        }
        let stage = destination.appendingPathComponent(".notch-migration-" + id.uuidString, isDirectory: true)
        let fm = FileManager.default
        // An unavailable volume must not look like a completed rollback.
        let values = try stage.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        for path in try visiblePaths(in: stage) {
            let source = stage.appendingPathComponent(path)
            let target = destination.appendingPathComponent(path)
            var a = stat(), b = stat()
            guard lstat(source.path, &a) == 0 else { throw POSIXError(.EIO) }
            guard a.st_mode & S_IFMT == S_IFREG else { continue }
            if lstat(target.path, &b) != 0 {
                if errno == ENOENT || errno == ENOTDIR { continue }
                throw POSIXError(.EIO)
            }
            guard b.st_mode & S_IFMT == S_IFREG else { continue }
            let linked = a.st_dev == b.st_dev && a.st_ino == b.st_ino
            let record = stage.appendingPathComponent(".copies/" + path)
            let copied = fm.fileExists(atPath: record.path) && fm.contentsEqual(atPath: source.path, andPath: target.path)
            guard linked || copied else { continue }
            guard Darwin.unlink(target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try fm.removeItem(at: stage)
        defaults.removeObject(forKey: key)
        defaults.synchronize()
    }

    private static func visiblePaths(in stage: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: stage.path).filter {
            !$0.split(separator: "/").contains { $0.hasPrefix(".") }
        }
    }

    func stageImages(from source: URL?) throws {
        guard let source else { return }
        let images = source.appendingPathComponent("Images", isDirectory: true).resolvingSymlinksInPath()
        let fm = FileManager.default
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: images, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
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
        let paths = try Self.visiblePaths(in: staging).sorted()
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
            } else if Darwin.link(source.path, target.path) != 0 {
                let code = errno
                guard code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: target.path])
                }
                try publishCopy(source, to: target, path: path)
            }
        }
    }

    private func publishCopy(_ source: URL, to target: URL, path: String) throws {
        let fm = FileManager.default
        let record = staging.appendingPathComponent(".copies/" + path)
        try fm.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: source)
        let fd = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try Data().write(to: record, options: .withoutOverwriting)
            try file.write(contentsOf: bytes)
            try file.close()
            guard fm.contentsEqual(atPath: source.path, andPath: target.path) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            try? file.close()
            _ = Darwin.unlink(target.path)
            throw error
        }
    }

    func commit() {
        Self.retireActiveDirectory(destination, defaults: defaults)
    }
}
