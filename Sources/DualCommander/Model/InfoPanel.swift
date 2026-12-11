import CryptoKit
import Foundation

/// FEAT-5: what Get Info shows and edits about one item (symlinks followed).
struct FileInfo: Equatable, Sendable {
    /// Permission bits, including setuid, setgid and sticky (`0o7777`).
    var mode: Int
    var uid: Int
    var gid: Int
    var owner: String
    var group: String
    var size: Int64
    /// Whole seconds since 1970.
    var mtime: Int64
    var isDirectory: Bool
    var isRegular: Bool

    /// `rwxr-xr-x`, with `s`/`S` for setuid/setgid and `t`/`T` for sticky, like `ls -l`.
    static func modeText(_ mode: Int) -> String {
        var c = Array("rwxrwxrwx")
        for bit in 0..<9 where mode & (1 << (8 - bit)) == 0 { c[bit] = "-" }
        func special(_ flag: Int, _ index: Int, _ on: Character, _ off: Character) {
            guard mode & flag != 0 else { return }
            c[index] = c[index] == "x" ? on : off
        }
        special(0o4000, 2, "s", "S")
        special(0o2000, 5, "s", "S")
        special(0o1000, 8, "t", "T")
        return String(c)
    }

    static func octal(_ mode: Int) -> String {
        let s = String(mode & 0o7777, radix: 8)
        return String(repeating: "0", count: max(0, 4 - s.count)) + s
    }

    /// Three or four octal digits; nil for anything else.
    static func parseOctal(_ text: String) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard (1...4).contains(t.count), t.allSatisfy({ ("0"..."7").contains($0) }) else { return nil }
        return Int(t, radix: 8)
    }
}

extension LocalProvider {
    func fileInfo(_ path: String) async throws -> FileInfo {
        var st = stat()
        guard stat(path, &st) == 0 else { throw AppError(String(cString: strerror(errno)) + ": \(path)") }
        let type = st.st_mode & S_IFMT
        return FileInfo(mode: Int(st.st_mode & 0o7777), uid: Int(st.st_uid), gid: Int(st.st_gid),
                        owner: getpwuid(st.st_uid).map { String(cString: $0.pointee.pw_name) } ?? String(st.st_uid),
                        group: getgrgid(st.st_gid).map { String(cString: $0.pointee.gr_name) } ?? String(st.st_gid),
                        size: Int64(st.st_size), mtime: Int64(st.st_mtimespec.tv_sec),
                        isDirectory: type == S_IFDIR, isRegular: type == S_IFREG)
    }

    func setPermissions(_ path: String, mode: Int) async throws {
        guard chmod(path, mode_t(mode & 0o7777)) == 0 else { throw AppError(String(cString: strerror(errno))) }
    }

    /// nil leaves that part unchanged. Unknown names are refused before anything changes.
    func setOwner(_ path: String, owner: String?, group: String?) async throws {
        var uid = uid_t.max, gid = gid_t.max
        if let owner {
            guard let pw = getpwnam(owner) else { throw AppError("No such user: \(owner)") }
            uid = pw.pointee.pw_uid
        }
        if let group {
            guard let gr = getgrnam(group) else { throw AppError("No such group: \(group)") }
            gid = gr.pointee.gr_gid
        }
        guard chown(path, uid, gid) == 0 else { throw AppError(String(cString: strerror(errno))) }
    }

    /// SHA-256 as lowercase hex, read in 1 MB chunks off the main thread; cancellable.
    func checksum(_ path: String) async throws -> String {
        try await Task.detached {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

extension SSHProvider {
    nonisolated static func parseInfo(_ line: String) -> FileInfo? {
        let f = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true).map(String.init)
        guard f.count == 8, let mode = Int(f[0], radix: 8), let uid = Int(f[1]), let gid = Int(f[2]),
              let size = Int64(f[5]), let mtime = Int64(f[6]) else { return nil }
        let type = f[7].lowercased()
        return FileInfo(mode: mode & 0o7777, uid: uid, gid: gid, owner: f[3], group: f[4], size: size,
                        mtime: mtime, isDirectory: type.contains("directory"), isRegular: type.contains("regular"))
    }

    nonisolated static func isSHA256(_ s: Substring) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isHexDigit }
    }
}

/// The Get Info sheet's state for one item.
@MainActor
@Observable
final class InfoPanel: Identifiable {
    let id = UUID()
    let side: Side
    let provider: any FileSystemProvider
    let item: FileItem
    var info: FileInfo?
    var error: String?
    var folderSummary: TreeSummary?
    var sizing = false
    var checksum: String?
    var hashing = false
    var applying = false
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init(side: Side, provider: any FileSystemProvider, item: FileItem) {
        self.side = side
        self.provider = provider
        self.item = item
    }

    func load() {
        let provider = provider, path = item.path
        tasks.append(Task { [weak self] in
            do {
                let i = try await provider.fileInfo(path)
                guard !Task.isCancelled else { return }
                self?.info = i
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
        })
    }

    func computeSize() {
        guard !sizing else { return }
        sizing = true
        let provider = provider, item = item
        tasks.append(Task { [weak self] in
            do {
                let s = try await Transfer.summary(of: [item], in: provider)
                guard !Task.isCancelled else { return }
                self?.folderSummary = s
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.sizing = false
        })
    }

    func computeChecksum() {
        guard !hashing else { return }
        hashing = true
        let provider = provider, path = item.path
        tasks.append(Task { [weak self] in
            do {
                let h = try await provider.checksum(path)
                guard !Task.isCancelled else { return }
                self?.checksum = h
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.hashing = false
        })
    }

    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
    }
}
