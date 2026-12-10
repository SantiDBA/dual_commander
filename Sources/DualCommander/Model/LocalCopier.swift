import Darwin
import Foundation

/// Local copy/move with byte progress and cancellation, built on copyfile(3)
/// so permissions, timestamps, xattrs, ACLs and symlinks are preserved like Finder.
enum LocalCopier {
    /// Sum of regular-file sizes under `path` (symlinks are not followed). 0 if missing.
    /// Files (any non-directory, symlinks included and never followed), folders and bytes of
    /// regular files under `paths`. Missing paths add nothing. Stops early when cancelled.
    static func treeSummary(_ paths: [String]) -> TreeSummary {
        var out = TreeSummary()
        var st = stat()
        func add(_ path: String) -> Bool {
            guard lstat(path, &st) == 0 else { return false }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFDIR { out.folders += 1; return true }
            out.files += 1
            if kind == S_IFREG { out.bytes += Int64(st.st_size) }
            return false
        }
        for path in paths where add(path) {
            guard let e = FileManager.default.enumerator(atPath: path) else { continue }
            while let rel = e.nextObject() as? String {
                if Task.isCancelled { return out }
                _ = add(path + "/" + rel)
            }
        }
        return out
    }

    static func treeSize(_ path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) == S_IFREG { return Int64(st.st_size) }
        guard (st.st_mode & S_IFMT) == S_IFDIR,
              let e = FileManager.default.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        while let rel = e.nextObject() as? String {
            if lstat(path + "/" + rel, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                total += Int64(st.st_size)
            }
        }
        return total
    }

    private final class Context {
        let progress: TransferProgress
        var base: Int64 = 0   // bytes of files already finished in this copy
        var failure: (path: String, errno: Int32)?   // first error inside the tree
        init(_ p: TransferProgress) { progress = p }
    }

    private static let callback: copyfile_callback_t = { what, stage, state, src, _, ctx in
        guard let ctx else { return COPYFILE_CONTINUE }
        let c = Unmanaged<Context>.fromOpaque(ctx).takeUnretainedValue()
        if c.progress.isCancelled { return COPYFILE_QUIT }
        // Without this, copyfile skips an unreadable entry and still reports success.
        if stage == COPYFILE_ERR {
            c.failure = (src.map { String(cString: $0) } ?? "", errno)
            return COPYFILE_QUIT
        }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            c.progress.setCurrent(c.base + Int64(copied))
        } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH, let src {
            var st = stat()
            if lstat(src, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG { c.base += Int64(st.st_size) }
            c.progress.setCurrent(c.base)
        }
        return COPYFILE_CONTINUE
    }

    /// Copies a file or directory tree to `dst` (which must not exist).
    /// Reports bytes of the current item through `progress.setCurrent`; throws
    /// `CancellationError` when `progress` is cancelled (a partial `dst` may remain).
    static func copy(_ src: String, to dst: String, progress: TransferProgress, clone: Bool = true) throws {
        if progress.isCancelled { throw CancellationError() }
        let ctx = Context(progress)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let unmanaged = Unmanaged.passRetained(ctx)
        defer { unmanaged.release() }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), unmanaged.toOpaque())

        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
        if clone { flags |= copyfile_flags_t(COPYFILE_CLONE) }
        var st = stat()
        let existed = lstat(dst, &st) == 0
        let rc = copyfile(src, dst, state, flags)
        if rc != 0 || ctx.failure != nil {
            let err = errno
            if progress.isCancelled { throw CancellationError() }
            // Only what this copy created is removed (EXCL refuses an existing dst).
            if !existed { try? FileManager.default.removeItem(atPath: dst) }
            if let f = ctx.failure {
                let inner = f.path.hasPrefix(src + "/") ? " (\(String(f.path.dropFirst(src.count + 1))))" : ""
                throw AppError("Copy of \((src as NSString).lastPathComponent)\(inner) failed: \(String(cString: strerror(f.errno)))")
            }
            if err == ECANCELED { throw CancellationError() }
            throw AppError("Copy of \((src as NSString).lastPathComponent) failed: \(String(cString: strerror(err)))")
        }
        if progress.isCancelled { throw CancellationError() }
        // Clones finish without data callbacks; make sure the item counts in full.
        progress.setCurrent(max(ctx.base, treeSize(dst)))
    }

    /// Renames when on the same volume; otherwise copies with progress, then deletes the source.
    /// Never overwrites an existing `dst`.
    static func move(_ src: String, to dst: String, progress: TransferProgress) throws {
        if renamex_np(src, dst, UInt32(RENAME_EXCL)) == 0 { return }
        let err = errno
        guard err == EXDEV else {
            throw AppError("Move of \((src as NSString).lastPathComponent) failed: \(String(cString: strerror(err)))")
        }
        try copy(src, to: dst, progress: progress)
        try FileManager.default.removeItem(atPath: src)
    }
}

/// What a recursive operation over some paths covers.
struct TreeSummary: Equatable, Sendable {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0

    /// "1,234 files in 56 folders, 5.6 MB" or "1 file, 3 bytes".
    var text: String {
        func count(_ n: Int, _ word: String) -> String {
            "\(NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)) \(word)\(n == 1 ? "" : "s")"
        }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return folders == 0 ? "\(count(files, "file")), \(size)"
                            : "\(count(files, "file")) in \(count(folders, "folder")), \(size)"
    }
}
