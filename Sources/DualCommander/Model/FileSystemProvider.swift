import Foundation

/// A file system a pane can browse: the local disk or a remote host over SSH/SFTP.
/// All paths are absolute POSIX paths on that file system.
protocol FileSystemProvider: Sendable {
    /// Two providers with the same endpointID see the same files, so copy/move
    /// between them can be done natively (cp/mv) instead of a transfer.
    var endpointID: String { get }
    var title: String { get }
    var isRemote: Bool { get }
    /// Nothing can be written (archives, FEAT-6); defaults to false.
    var isReadOnly: Bool { get }

    func homeDirectory() async throws -> String
    func list(_ path: String) async throws -> [FileItem]
    func exists(_ path: String) async throws -> Bool
    /// The subset of `names` that exist (symlinks included, even broken ones) inside `dir`.
    func existing(_ names: [String], in dir: String) async throws -> Set<String>
    func makeDirectory(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    func copyWithin(_ from: String, to: String) async throws
    /// `toTrash` is honored only where a Trash exists (local disk); remote deletes are permanent.
    func delete(_ paths: [String], toTrash: Bool) async throws
    /// Reads at most `maxBytes` from the start of a file; `truncated` is true when the file is longer.
    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool)
    /// Size and modification time of a file (symlinks followed); throws if it does not exist.
    func fileStamp(_ path: String) async throws -> FileStamp
    /// Replaces a file's contents in place: permissions, owner and symlinks are kept.
    func writeFile(_ path: String, data: Data) async throws
    /// Mode, owner, group, size and type of an item (symlinks followed).
    func fileInfo(_ path: String) async throws -> FileInfo
    func setPermissions(_ path: String, mode: Int) async throws
    /// nil leaves that part unchanged.
    func setOwner(_ path: String, owner: String?, group: String?) async throws
    /// SHA-256 of a file, lowercase hex.
    func checksum(_ path: String) async throws -> String
    func close() async
}

extension FileSystemProvider {
    func fileInfo(_ path: String) async throws -> FileInfo { throw AppError("Get Info is not available here") }
    func setPermissions(_ path: String, mode: Int) async throws { throw AppError("Not available here") }
    func setOwner(_ path: String, owner: String?, group: String?) async throws { throw AppError("Not available here") }
    func checksum(_ path: String) async throws -> String { throw AppError("Not available here") }
    var isReadOnly: Bool { false }

    /// One `exists` per name; remote providers override this with a single round trip.
    func existing(_ names: [String], in dir: String) async throws -> Set<String> {
        var found = Set<String>()
        for name in names where try await exists(PathUtil.join(dir, name)) { found.insert(name) }
        return found
    }
}

/// What the editor remembers about a file to notice that someone else changed it.
/// Whole seconds, so local and remote stamps compare the same way.
struct FileStamp: Equatable, Sendable {
    var size: Int64
    var mtime: Int64
}

/// A remote provider that moves whole trees to and from the local disk (SFTP, S3).
protocol RemoteTransferring: FileSystemProvider {
    func download(_ remotePath: String, to localPath: String) async throws
    func upload(_ localPath: String, to remotePath: String) async throws
    func treeSize(_ path: String) async throws -> Int64
    func treeSummary(_ paths: [String]) async throws -> TreeSummary
    func treeSizes(_ paths: [String]) async throws -> [Int64]
}

extension SSHProvider: RemoteTransferring {}
extension S3Provider: RemoteTransferring {}

enum Transfer {
    /// Bytes a transfer of `item` will move (regular files under it; symlinks count as 0).
    static func size(of item: FileItem, in provider: any FileSystemProvider) async throws -> Int64 {
        if item.isSymlink { return 0 }
        if !item.isDirectory { return item.size }
        if let remote = provider as? any RemoteTransferring { return try await remote.treeSize(item.path) }
        if let a = provider as? ArchiveProvider { return a.treeSize(item.path) }
        let path = item.path
        return await Task.detached { LocalCopier.treeSize(path) }.value
    }

    /// Recursive files, folders and bytes covered by `items`.
    static func summary(of items: [FileItem], in provider: any FileSystemProvider) async throws -> TreeSummary {
        let paths = items.map(\.path)
        if let remote = provider as? any RemoteTransferring { return try await remote.treeSummary(paths) }
        if let a = provider as? ArchiveProvider { return a.treeSummary(paths) }
        return await Task.detached { LocalCopier.treeSummary(paths) }.value
    }

    /// Sizes of several items, in order. Remote directory trees are sized in one round trip.
    static func sizes(of items: [FileItem], in provider: any FileSystemProvider) async throws -> [Int64] {
        guard let remote = provider as? any RemoteTransferring else {
            var out: [Int64] = []
            for item in items {
                try Task.checkCancellation()
                out.append(try await size(of: item, in: provider))
            }
            return out
        }
        var out = items.map { $0.isSymlink || $0.isDirectory ? 0 : $0.size }
        let trees = items.indices.filter { items[$0].isDirectory && !items[$0].isSymlink }
        guard !trees.isEmpty else { return out }
        let sizes = try await remote.treeSizes(trees.map { items[$0].path })
        for (i, n) in zip(trees, sizes) { out[i] = n }
        return out
    }

    /// Copies or moves one item (file or directory tree) from one provider to another,
    /// reporting bytes through `progress`. `destination` must not exist. On cancellation
    /// the partially written destination is removed and `CancellationError` is rethrown;
    /// the source is never touched in that case.
    static func run(item: FileItem, size: Int64, from src: any FileSystemProvider,
                    to dst: any FileSystemProvider, destination: String, move: Bool,
                    progress: TransferProgress) async throws {
        do {
            try await transfer(item: item, size: size, from: src, to: dst,
                               destination: destination, move: move, progress: progress)
        } catch {
            if error is CancellationError || progress.isCancelled {
                // Fresh task: the current one is cancelled and would abort the cleanup.
                await Task { try? await dst.delete([destination], toTrash: false) }.value
                throw CancellationError()
            }
            throw error
        }
        progress.finishItem(size: size)
    }

    private static func transfer(item: FileItem, size: Int64, from src: any FileSystemProvider,
                                 to dst: any FileSystemProvider, destination: String, move: Bool,
                                 progress: TransferProgress) async throws {
        if dst.isReadOnly { throw AppError("“\(dst.title)” is read-only.") }
        if let a = src as? ArchiveProvider {
            try await extract(item, size: size, from: a, to: dst, destination: destination, move: move,
                              progress: progress)
            return
        }
        if let s = src as? S3Provider, let d = dst as? S3Provider, s.accountID == d.accountID {
            // Same credentials and service: S3 copies on the server, across buckets too.
            let dir = item.isDirectory && !item.isSymlink
            try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                              sample: remoteSampler(d, destination, directory: dir)) {
                if move { try await s.rename(item.path, to: destination) }
                else { try await s.copyWithin(item.path, to: destination) }
            }
            return
        }
        if src.endpointID == dst.endpointID {
            switch src {
            case is LocalProvider:
                let from = item.path
                try await blocking(progress) {
                    if move { try LocalCopier.move(from, to: destination, progress: progress) }
                    else { try LocalCopier.copy(from, to: destination, progress: progress) }
                }
            case let ssh as SSHProvider where !move:
                let dir = item.isDirectory && !item.isSymlink
                try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                                  sample: remoteSampler(ssh, destination, directory: dir)) {
                    try await ssh.copyWithin(item.path, to: destination)
                }
            default:
                try await src.rename(item.path, to: destination)   // remote mv is a rename
            }
            return
        }

        switch (src, dst) {
        case (let s as any RemoteTransferring, is LocalProvider):
            try await polling(progress, schedule: sampleSchedule(remote: false, directory: item.isDirectory),
                              sample: { localSize(destination) }) {
                try await s.download(item.path, to: destination)
            }
            // Files from a server are untrusted: Gatekeeper checks them before they run.
            try Quarantine.mark(URL(fileURLWithPath: destination))
        case (is LocalProvider, let d as any RemoteTransferring):
            let dir = item.isDirectory && !item.isSymlink
            try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                              sample: remoteSampler(d, destination, directory: dir)) {
                try await d.upload(item.path, to: destination)
            }
        case (let s as SSHProvider, let d as SSHProvider)
            where try await canStream(item, from: s, to: d, destination: destination):
            // Different hosts: stream tar to tar, nothing staged locally.
            let dir = item.isDirectory && !item.isSymlink
            try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                              sample: remoteSampler(d, destination, directory: dir)) {
                try await d.receiveStream(of: item.name, in: PathUtil.parent(item.path), from: s,
                                          into: PathUtil.parent(destination))
            }
        case (let s as any RemoteTransferring, let d as any RemoteTransferring):
            // Different services, or no tar on one side (or a renamed target): stage through a local temp directory.
            // Each leg is half the bar.
            let stage = try TempFiles.shared.makeStageDirectory()
            defer { try? FileManager.default.removeItem(at: stage) }
            let local = stage.appendingPathComponent(item.name).path
            try await polling(progress, schedule: sampleSchedule(remote: false, directory: item.isDirectory),
                              sample: { localSize(local) }, map: { $0 / 2 }) {
                try await s.download(item.path, to: local)
            }
            let dir = item.isDirectory && !item.isSymlink
            try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                              sample: remoteSampler(d, destination, directory: dir),
                              map: { size / 2 + $0 / 2 }) {
                try await d.upload(local, to: destination)
            }
        default:
            throw AppError("Unsupported transfer between \(src.title) and \(dst.title)")
        }

        if move {
            try await src.delete([item.path], toTrash: false)
        }
    }

    private static func localSize(_ path: String) -> Int64? { LocalCopier.treeSize(path) }

    /// FEAT-6: an archive member is extracted to a private stage, then moved into a local
    /// folder or uploaded. Each leg is half the bar when it uploads.
    private static func extract(_ item: FileItem, size: Int64, from a: ArchiveProvider,
                                to dst: any FileSystemProvider, destination: String, move: Bool,
                                progress: TransferProgress) async throws {
        if move { throw AppError("“\(a.title)” is read-only: copy instead of moving.") }
        guard dst is LocalProvider || dst is any RemoteTransferring else {
            throw AppError("Unsupported transfer between \(a.title) and \(dst.title)")
        }
        let stage = try TempFiles.shared.makeStageDirectory()
        defer { try? FileManager.default.removeItem(at: stage) }
        let upload = dst is any RemoteTransferring
        let staged = stage.appendingPathComponent(String(PathUtil.normalize(item.path).dropFirst())).path
        var local = ""
        try await polling(progress, schedule: sampleSchedule(remote: false, directory: item.isDirectory),
                          sample: { localSize(staged) }, map: { upload ? $0 / 2 : $0 }) {
            local = try await a.extract(item.path, into: stage.path)
        }
        if a.quarantined { try Quarantine.mark(URL(fileURLWithPath: local)) }
        if let d = dst as? any RemoteTransferring {
            let dir = item.isDirectory && !item.isSymlink
            try await polling(progress, schedule: sampleSchedule(remote: true, directory: dir),
                              sample: remoteSampler(d, destination, directory: dir),
                              map: { size / 2 + $0 / 2 }) {
                try await d.upload(local, to: destination)
            }
        } else {
            let from = local
            try await blocking(progress) { try LocalCopier.move(from, to: destination, progress: progress) }
        }
    }

    /// tar extracts under the source name, so a renamed target, or a host without tar, stages.
    private static func canStream(_ item: FileItem, from s: SSHProvider, to d: SSHProvider,
                                  destination: String) async throws -> Bool {
        guard (destination as NSString).lastPathComponent == item.name else { return false }
        let ok = await s.hasTar()
        return ok ? await d.hasTar() : false
    }

    /// Seconds between progress samples. Remote trees are walked with `find`, which gets
    /// costly on big copies, so their interval grows ×1.5 up to 5 s.
    struct SampleSchedule: Sendable {
        var interval: Double
        let growth: Double
        let maximum: Double

        mutating func next() -> Double {
            let now = interval
            interval = min(interval * growth, maximum)
            return now
        }
    }

    enum SampleKind: Equatable { case stat, tree }

    /// A single remote file is sampled with one `stat`; a remote directory needs a tree walk.
    static func sampleKind(remote: Bool, directory: Bool) -> SampleKind {
        directory ? .tree : .stat
    }

    static func sampleSchedule(remote: Bool, directory: Bool) -> SampleSchedule {
        remote && directory
            ? SampleSchedule(interval: 1.0, growth: 1.5, maximum: 5.0)
            : SampleSchedule(interval: 0.5, growth: 1, maximum: 0.5)
    }

    /// Polls the size of `path` on a remote host as cheaply as its kind allows.
    private static func remoteSampler(_ ssh: any RemoteTransferring, _ path: String,
                                      directory: Bool) -> @Sendable () async -> Int64? {
        switch sampleKind(remote: true, directory: directory) {
        case .stat: return { try? await ssh.fileStamp(path).size }
        case .tree: return { try? await ssh.treeSize(path) }
        }
    }

    /// Runs `op` while a background poller samples the destination size into `progress`.
    private static func polling(_ progress: TransferProgress, schedule: SampleSchedule,
                                sample: @escaping @Sendable () async -> Int64?,
                                map: @escaping @Sendable (Int64) -> Int64 = { $0 },
                                _ op: () async throws -> Void) async throws {
        let poller = Task.detached {
            var schedule = schedule
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(schedule.next() * 1_000_000_000))
                if Task.isCancelled { break }
                if let v = await sample(), !Task.isCancelled { progress.setCurrent(map(v)) }
            }
        }
        do {
            try await op()
        } catch {
            poller.cancel(); _ = await poller.value
            throw error
        }
        poller.cancel(); _ = await poller.value
    }

    /// Runs blocking file I/O off the cooperative pool; task cancellation cancels `progress`.
    private static func blocking(_ progress: TransferProgress,
                                 _ work: @escaping @Sendable () throws -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try work(); cont.resume() } catch { cont.resume(throwing: error) }
                }
            }
        } onCancel: {
            progress.cancel()
        }
    }
}
