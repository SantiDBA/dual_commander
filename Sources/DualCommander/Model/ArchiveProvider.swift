import Foundation

/// FEAT-6: a zip or tar archive browsed as a read-only folder tree.
///
/// The index is built once from bsdtar's mtree listing. Paths inside the archive are rooted
/// at "/". Members whose names contain `..` (or are empty after `./` is stripped) are left
/// out, and extraction runs bsdtar with its path checks on and owners, ACLs, xattrs and flags
/// off, so a hostile archive cannot write outside the staging folder.
final class ArchiveProvider: FileSystemProvider, Sendable {
    static let tar = "/usr/bin/tar"
    static let extensions = ["zip", "jar", "tar", "tgz", "tar.gz", "tbz", "tbz2", "tar.bz2", "txz", "tar.xz"]

    static func isArchive(_ name: String) -> Bool {
        let n = name.lowercased()
        return extensions.contains { n.hasSuffix("." + $0) && n.count > $0.count + 1 }
    }

    struct Entry: Sendable {
        var isDirectory: Bool
        var isSymlink: Bool
        var size: Int64
        var mtime: Double
        var mode: Int
    }

    /// The archive file on the local disk.
    let archivePath: String
    let title: String
    let endpointID: String
    /// Extracted files get the quarantine flag (the archive came from a server or was quarantined).
    let quarantined: Bool
    /// Members left out of the index because their names were unsafe.
    let skipped: Int
    private let entries: [String: Entry]
    private let children: [String: [FileItem]]
    /// A private copy of the archive (downloaded or extracted) that `close()` removes.
    private let ownedDirectory: URL?

    var isRemote: Bool { true }
    var isReadOnly: Bool { true }

    private init(archivePath: String, title: String, quarantined: Bool, ownedDirectory: URL?,
                 entries: [String: Entry], skipped: Int) {
        self.archivePath = archivePath
        self.title = title
        self.endpointID = "archive:\(UUID().uuidString)"
        self.quarantined = quarantined
        self.ownedDirectory = ownedDirectory
        self.entries = entries
        self.skipped = skipped
        var kids: [String: [FileItem]] = ["/": []]
        for (path, e) in entries where path != "/" {
            let name = (path as NSString).lastPathComponent
            let item = FileItem(name: name, path: path, isDirectory: e.isDirectory, isSymlink: e.isSymlink,
                                isPackage: false, isHidden: name.hasPrefix(".") || name == "__MACOSX",
                                size: e.isDirectory ? 0 : e.size,
                                modified: Date(timeIntervalSince1970: e.mtime),
                                permissions: PathUtil.permissionString(mode: e.mode & 0o7777,
                                                                       isDirectory: e.isDirectory,
                                                                       isSymlink: e.isSymlink),
                                isParent: false)
            kids[PathUtil.parent(path), default: []].append(item)
            if e.isDirectory, kids[path] == nil { kids[path] = [] }
        }
        self.children = kids
    }

    /// Reads the archive's index. `ownedDirectory` is removed by `close()`.
    static func open(_ archivePath: String, title: String? = nil, quarantined: Bool? = nil,
                     ownedDirectory: URL? = nil) async throws -> ArchiveProvider {
        let r = try await Shell.run(tar, ["-cf", "-", "--format=mtree",
                                          "--options", "!all,type,size,time,mode,link", "@" + archivePath])
        guard r.status == 0 else {
            throw AppError("Cannot read \((archivePath as NSString).lastPathComponent): \(r.stderrTrimmed)")
        }
        let (entries, skipped) = parseMtree(r.stdoutString)
        let q = quarantined ?? (Quarantine.value(URL(fileURLWithPath: archivePath)) != nil)
        return ArchiveProvider(archivePath: archivePath, title: title ?? (archivePath as NSString).lastPathComponent,
                               quarantined: q, ownedDirectory: ownedDirectory, entries: entries, skipped: skipped)
    }

    // MARK: Index

    /// Parses `#mtree` lines into entries keyed by "/"-rooted paths; missing parent folders are added.
    static func parseMtree(_ text: String) -> (entries: [String: Entry], skipped: Int) {
        var entries: [String: Entry] = ["/": Entry(isDirectory: true, isSymlink: false, size: 0, mtime: 0, mode: 0o755)]
        var skipped = 0
        for raw in text.split(separator: "\n") {
            guard !raw.hasPrefix("#"), let first = raw.split(separator: " ").first else { continue }
            guard let path = memberPath(decode(String(first))) else { skipped += 1; continue }
            if path == "/" { continue }
            var e = Entry(isDirectory: false, isSymlink: false, size: 0, mtime: 0, mode: 0o644)
            for field in raw.split(separator: " ").dropFirst() {
                let kv = field.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "type": e.isDirectory = kv[1] == "dir"; e.isSymlink = kv[1] == "link"
                case "size": e.size = Int64(kv[1]) ?? 0
                case "time": e.mtime = Double(kv[1]) ?? 0
                case "mode": e.mode = Int(kv[1], radix: 8) ?? e.mode
                default: break
                }
            }
            if e.isDirectory && !raw.contains(" mode=") { e.mode = 0o755 }
            entries[path] = e
            var dir = PathUtil.parent(path)
            while dir != "/", entries[dir] == nil {
                entries[dir] = Entry(isDirectory: true, isSymlink: false, size: 0, mtime: e.mtime, mode: 0o755)
                dir = PathUtil.parent(dir)
            }
        }
        return (entries, skipped)
    }

    /// "/"-rooted path for a member name, or nil when it is unsafe (`..`) or empty.
    static func memberPath(_ name: String) -> String? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        if parts.contains("..") { return nil }
        if parts.isEmpty { return name.isEmpty ? nil : "/" }
        return "/" + parts.joined(separator: "/")
    }

    /// Undoes mtree's vis(3) encoding: `\ooo` octal bytes and `\\`.
    static func decode(_ s: String) -> String {
        var out: [UInt8] = []
        let b = Array(s.utf8)
        var i = 0
        while i < b.count {
            if b[i] == UInt8(ascii: "\\"), i + 3 < b.count, let v = octal(b[(i + 1)...(i + 3)]) {
                out.append(v); i += 4
            } else if b[i] == UInt8(ascii: "\\"), i + 1 < b.count, b[i + 1] == UInt8(ascii: "\\") {
                out.append(b[i]); i += 2
            } else {
                out.append(b[i]); i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func octal(_ digits: ArraySlice<UInt8>) -> UInt8? {
        guard digits.count == 3, digits.allSatisfy({ (48...55).contains($0) }) else { return nil }
        let v = digits.reduce(0) { $0 * 8 + Int($1 - 48) }
        return v <= 255 ? UInt8(v) : nil
    }

    /// A bsdtar include pattern matching exactly `path` (its glob characters escaped).
    static func pattern(_ path: String) -> String {
        var out = ""
        for c in path.drop(while: { $0 == "/" }) {
            if "*?[\\".contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }

    private func entry(_ path: String) throws -> Entry {
        guard let e = entries[PathUtil.normalize(path)] else { throw AppError("Not in the archive: \(path)") }
        return e
    }

    // MARK: Sizes

    private func below(_ path: String) -> [(String, Entry)] {
        let p = PathUtil.normalize(path)
        let prefix = p == "/" ? "/" : p + "/"
        return entries.filter { $0.key == p || $0.key.hasPrefix(prefix) }.map { ($0.key, $0.value) }
    }

    /// Bytes of the regular files at or below `path`.
    func treeSize(_ path: String) -> Int64 {
        below(path).reduce(0) { $0 + ($1.1.isDirectory || $1.1.isSymlink ? 0 : $1.1.size) }
    }

    func treeSummary(_ paths: [String]) -> TreeSummary {
        var out = TreeSummary()
        var seen = Set<String>()
        for p in paths {
            for (key, e) in below(p) where seen.insert(key).inserted {
                if e.isDirectory { out.folders += 1 } else {
                    out.files += 1
                    if !e.isSymlink { out.bytes += e.size }
                }
            }
        }
        return out
    }

    // MARK: Extraction

    /// Extracts `path` (a file, link or whole folder) under `dir`, keeping its path inside
    /// the archive. Returns where it landed.
    @discardableResult
    func extract(_ path: String, into dir: String) async throws -> String {
        let p = PathUtil.normalize(path)
        _ = try entry(p)
        let r = try await Shell.run(Self.tar, ["-xf", archivePath, "-C", dir, "--no-same-owner", "--no-xattrs",
                                               "--no-mac-metadata", "--no-acls", "--no-fflags", "--", Self.pattern(p)])
        let target = PathUtil.join(dir, String(p.dropFirst()))
        var isDir: ObjCBool = false
        let landed = FileManager.default.fileExists(atPath: target, isDirectory: &isDir)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: target)) != nil
        guard r.status == 0, landed else {
            throw AppError("Cannot extract \((p as NSString).lastPathComponent): \(r.stderrTrimmed)")
        }
        if entries[p]?.isDirectory == true, !isDir.boolValue {
            throw AppError("Cannot extract \((p as NSString).lastPathComponent)")
        }
        return target
    }

    // MARK: FileSystemProvider

    func homeDirectory() async throws -> String { "/" }

    func list(_ path: String) async throws -> [FileItem] {
        guard let items = children[PathUtil.normalize(path)] else {
            throw AppError("No such folder in \(title): \(path)")
        }
        return items
    }

    func exists(_ path: String) async throws -> Bool { entries[PathUtil.normalize(path)] != nil }

    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool) {
        let e = try entry(path)
        guard !e.isDirectory else { throw AppError("\(path) is a folder") }
        let args = ["-xOf", archivePath, "--", Self.pattern(PathUtil.normalize(path))]
        let data: Data
        if e.size <= Int64(maxBytes) {
            let r = try await Shell.run(Self.tar, args)
            guard r.status == 0 else { throw AppError("Cannot read \(path): \(r.stderrTrimmed)") }
            data = r.stdout
        } else {
            // Only the prefix is kept: head closes the pipe and tar stops.
            let (_, h) = try await Shell.pipe((Self.tar, args), ("/usr/bin/head", ["-c", String(maxBytes + 1)]))
            data = h.stdout
        }
        return (data.prefix(maxBytes), data.count > maxBytes)
    }

    func fileStamp(_ path: String) async throws -> FileStamp {
        let e = try entry(path)
        return FileStamp(size: e.size, mtime: Int64(e.mtime))
    }

    func fileInfo(_ path: String) async throws -> FileInfo {
        let e = try entry(path)
        return FileInfo(mode: e.mode & 0o7777, uid: 0, gid: 0, owner: "", group: "", size: e.size,
                        mtime: Int64(e.mtime), isDirectory: e.isDirectory, isRegular: !e.isDirectory && !e.isSymlink)
    }

    private var readOnly: AppError { AppError("“\(title)” is read-only.") }
    func makeDirectory(_ path: String) async throws { throw readOnly }
    func rename(_ from: String, to: String) async throws { throw readOnly }
    func copyWithin(_ from: String, to: String) async throws { throw readOnly }
    func delete(_ paths: [String], toTrash: Bool) async throws { throw readOnly }
    func writeFile(_ path: String, data: Data) async throws { throw readOnly }
    func setPermissions(_ path: String, mode: Int) async throws { throw readOnly }
    func setOwner(_ path: String, owner: String?, group: String?) async throws { throw readOnly }

    func checksum(_ path: String) async throws -> String {
        let stage = try TempFiles.shared.makeStageDirectory()
        defer { try? FileManager.default.removeItem(at: stage) }
        let local = try await extract(path, into: stage.path)
        return try await LocalProvider().checksum(local)
    }

    func close() async {
        if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
    }
}
