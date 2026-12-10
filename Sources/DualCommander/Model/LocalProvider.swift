import Foundation

final class LocalProvider: FileSystemProvider, @unchecked Sendable {
    let endpointID = "local"
    let title = "Local Disk"
    let isRemote = false

    private var fm: FileManager { FileManager.default }

    func homeDirectory() async throws -> String { NSHomeDirectory() }

    func list(_ path: String) async throws -> [FileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey, .isHiddenKey, .isPackageKey]
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let urls = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])
        return urls.map { u in
            let name = u.lastPathComponent
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isLink = v?.isSymbolicLink ?? false
            var isDir = v?.isDirectory ?? false
            if isLink {
                isDir = (try? u.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            }
            let full = PathUtil.join(path, name)
            let mode = ((try? fm.attributesOfItem(atPath: full))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            return FileItem(
                name: name, path: full, isDirectory: isDir, isSymlink: isLink,
                isPackage: v?.isPackage ?? false,
                isHidden: name.hasPrefix(".") || (v?.isHidden ?? false),
                size: Int64(v?.fileSize ?? 0),
                modified: v?.contentModificationDate ?? .distantPast,
                permissions: PathUtil.permissionString(mode: mode, isDirectory: isDir, isSymlink: isLink))
        }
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
