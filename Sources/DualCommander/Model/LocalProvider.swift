import Foundation

final class LocalProvider: FileSystemProvider, @unchecked Sendable {
    let endpointID = "local"
    let title = String(localized: "Local Disk")
    let isRemote = false

    private var fm: FileManager { FileManager.default }

    func homeDirectory() async throws -> String { NSHomeDirectory() }

    /// Metadata reads made by `list` (lstat, stat, package lookups); tests check the count.
    static var metadataReads: Int { counterLock.lock(); defer { counterLock.unlock() }; return _reads }
    private static let counterLock = NSLock()
    nonisolated(unsafe) private static var _reads = 0
    private static func countRead() { counterLock.lock(); _reads += 1; counterLock.unlock() }

    /// One `lstat` per entry. Only symlinks get a second `stat` (is the target a folder?),
    /// and only folders with an extension get a package lookup (`.app`, `.bundle`, …).
    func list(_ path: String) async throws -> [FileItem] {
        let names = try fm.contentsOfDirectory(atPath: path)
        return names.compactMap { Self.item(name: $0, path: PathUtil.join(path, $0)) }   // nil: vanished since readdir
    }

    /// The entry at one path (a Finder drop), or nil when it does not exist.
    static func item(atPath path: String) -> FileItem? {
        let p = PathUtil.normalize(path)
        guard p != "/" else { return nil }
        return item(name: (p as NSString).lastPathComponent, path: p)
    }

    private static func item(name: String, path full: String) -> FileItem? {
        var st = stat()
        countRead()
        guard lstat(full, &st) == 0 else { return nil }
        let type = st.st_mode & S_IFMT
        let isLink = type == S_IFLNK
        var isDir = type == S_IFDIR
        if isLink {
            var target = stat()
            countRead()
            isDir = stat(full, &target) == 0 && (target.st_mode & S_IFMT) == S_IFDIR
        }
        var isPackage = false
        if type == S_IFDIR && !(name as NSString).pathExtension.isEmpty {
            countRead()
            isPackage = (try? URL(fileURLWithPath: full).resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
        }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        return FileItem(
            name: name, path: full, isDirectory: isDir, isSymlink: isLink,
            isPackage: isPackage,
            isHidden: name.hasPrefix(".") || st.st_flags & UInt32(UF_HIDDEN) != 0,
            size: type == S_IFDIR ? 0 : Int64(st.st_size),
            modified: Date(timeIntervalSince1970: mtime),
            permissions: PathUtil.permissionString(mode: Int(st.st_mode & 0o7777), isDirectory: isDir, isSymlink: isLink))
    }

    func exists(_ path: String) async throws -> Bool {
        // attributesOfItem does not follow symlinks, so broken links still count as existing.
        (try? fm.attributesOfItem(atPath: path)) != nil
    }

    func makeDirectory(_ path: String) async throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    func rename(_ from: String, to: String) async throws {
        try fm.moveItem(atPath: from, toPath: to)
    }

    func copyWithin(_ from: String, to: String) async throws {
        try fm.copyItem(atPath: from, toPath: to)
    }

    func delete(_ paths: [String], toTrash: Bool) async throws {
        for p in paths where PathUtil.isProtectedFromDelete(p, home: NSHomeDirectory()) {
            throw AppError("Refusing to delete \(p.isEmpty ? "an empty path" : p)")
        }
        for p in paths {
            let url = URL(fileURLWithPath: p)
            if toTrash {
                do {
                    try fm.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    throw AppError("Could not move \(url.lastPathComponent) to the Trash (\(error.localizedDescription)). Use Delete Permanently instead.")
                }
            } else {
                try fm.removeItem(at: url)
            }
        }
    }

    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool) {
        try await Task.detached { try FileDocumentLoader.readLocalPrefix(path, maxBytes: maxBytes) }.value
    }

    func fileStamp(_ path: String) async throws -> FileStamp {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let a = try fm.attributesOfItem(atPath: real)
        let size = (a[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return FileStamp(size: size, mtime: Int64(mtime.rounded(.down)))
    }

    func writeFile(_ path: String, data: Data) async throws {
        // Write the symlink's target, not over the link; atomic replace, then restore the mode.
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let mode = (try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions]
        try data.write(to: url, options: .atomic)
        if let mode { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    }

    func close() async {}
}
