import Foundation
import NetFS

/// FEAT-9c: an SMB share to mount. The password is never part of this value or of the URL;
/// it goes to NetFS in memory only (or macOS asks for it), and the app never stores it.
struct SMBConnectionInfo: Equatable, Hashable, Codable {
    var host: String
    var share: String
    var user: String? = nil
    var domain: String? = nil
    var port: Int? = nil

    private static func clean(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    func validate() throws {
        let hostChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:[]"))
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(hostChars.contains) else {
            throw SMBError("Invalid SMB host: \(host)")
        }
        guard !share.isEmpty, share != ".", share != "..", !share.contains("/"),
              !share.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SMBError("Invalid share name: \(share)")
        }
        let bad = CharacterSet(charactersIn: ";@:/").union(.controlCharacters)
        for (label, v) in [("user", Self.clean(user)), ("domain", Self.clean(domain))] {
            if let v, v.hasPrefix("-") || v.unicodeScalars.contains(where: bad.contains) {
                throw SMBError("Invalid SMB \(label): \(v)")
            }
        }
        if let port, !(1...65535).contains(port) { throw SMBError("Invalid SMB port: \(port)") }
    }

    private static let userAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$&'()*+,="))
    private static let pathAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$&'()*+,=:@"))

    /// `smb://[domain;]user@host[:port]/share`, percent-encoded, with no password.
    func url() throws -> URL {
        try validate()
        var s = "smb://"
        if let u = Self.clean(user) {
            let enc = { (x: String) in x.addingPercentEncoding(withAllowedCharacters: Self.userAllowed) ?? x }
            s += (Self.clean(domain).map { enc($0) + ";" } ?? "") + enc(u) + "@"
        }
        s += host
        if let port { s += ":\(port)" }
        s += "/" + (share.addingPercentEncoding(withAllowedCharacters: Self.pathAllowed) ?? share)
        guard let url = URL(string: s) else { throw SMBError("Could not build an SMB URL for \(display)") }
        return url
    }

    var display: String {
        "smb://" + (Self.clean(user).map { $0 + "@" } ?? "") + host + (port.map { ":\($0)" } ?? "") + "/" + share
    }

    /// Matches a mount table entry (`//[domain;]user@host/share`), case-insensitively.
    func matches(mountedFrom from: String) -> Bool {
        guard from.hasPrefix("//") else { return false }
        let rest = from.dropFirst(2)
        guard let slash = rest.firstIndex(of: "/") else { return false }
        let authority = String(rest[..<slash])
        let sharePart = String(rest[rest.index(after: slash)...])
        let decodedShare = sharePart.removingPercentEncoding ?? sharePart
        var hostPart = authority
        var userPart: String?
        if let at = authority.lastIndex(of: "@") {
            userPart = String(authority[..<at])
            hostPart = String(authority[authority.index(after: at)...])
        }
        let hostOnly = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
        guard hostOnly.caseInsensitiveCompare(host) == .orderedSame,
              decodedShare.caseInsensitiveCompare(share) == .orderedSame else { return false }
        guard let u = Self.clean(user) else { return true }
        guard let userPart else { return false }
        var mountedUser = userPart.split(separator: ":", maxSplits: 1).first.map(String.init) ?? userPart
        mountedUser = mountedUser.removingPercentEncoding ?? mountedUser
        var mountedDomain: String?
        if let semi = mountedUser.firstIndex(of: ";") {
            mountedDomain = String(mountedUser[..<semi])
            mountedUser = String(mountedUser[mountedUser.index(after: semi)...])
        }
        guard mountedUser.caseInsensitiveCompare(u) == .orderedSame else { return false }
        if let d = Self.clean(domain) {
            return mountedDomain.map { $0.caseInsensitiveCompare(d) == .orderedSame } ?? false
        }
        return true
    }
}

struct SMBError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One row of the kernel mount table.
struct SMBMountEntry: Equatable {
    let from: String
    let on: String
}

/// A share the app opened. `owned` is false when it was already mounted (Finder, another app):
/// such mounts are reused and never unmounted by Dual Commander.
struct SMBMount: Equatable {
    let info: SMBConnectionInfo
    let path: String
    let owned: Bool
    /// The private 0700 folder that holds the mount point (owned mounts only).
    let base: String?
}

/// Mounts and unmounts; injectable so tests never touch a real share.
protocol SMBMounting: Sendable {
    /// Mounts `url` on `mountPoint` (an empty private folder) and returns the mounted path.
    func mount(_ url: URL, at mountPoint: String, user: String?, password: String?) async throws -> String
    func unmount(_ path: String) throws
}

enum SMBMounts {
    /// The current smbfs mounts (getfsstat).
    static func current() -> [SMBMountEntry] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buf = Array(repeating: Darwin.statfs(), count: Int(count))
        let got = buf.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        }
        guard got > 0 else { return [] }
        func str<T>(_ t: T) -> String {
            withUnsafeBytes(of: t) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
        }
        return buf.prefix(Int(got)).compactMap { s in
            str(s.f_fstypename) == "smbfs" ? SMBMountEntry(from: str(s.f_mntfromname), on: str(s.f_mntonname)) : nil
        }
    }

    static func existing(for info: SMBConnectionInfo, in table: [SMBMountEntry]) -> String? {
        table.first { info.matches(mountedFrom: $0.from) }?.on
    }

    /// Creates `$TMPDIR/dcmd-smb-<hex>` (0700) and the mount point inside it.
    static func makeMountPoint(share: String) throws -> (base: String, point: String) {
        let base = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("dcmd-smb-" + UUID().uuidString.prefix(8).lowercased())
        let fm = FileManager.default
        try fm.createDirectory(atPath: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let point = (base as NSString).appendingPathComponent(share)
        do {
            try fm.createDirectory(atPath: point, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            try? fm.removeItem(atPath: base)
            throw error
        }
        return (base, point)
    }

    /// Removes the (now empty) private folder; `rmdir` only, so a still-mounted share is never touched.
    static func removeMountPoint(base: String, point: String) {
        rmdir(point)
        rmdir(base)
    }
}

/// The real mounter: NetFS, so the password is passed in memory instead of on a command line
/// (a `mount_smbfs` argument would show in `ps`). Without a password macOS may show its own
/// sign-in dialog, which can use the Keychain.
struct NetFSMounter: SMBMounting {
    func mount(_ url: URL, at mountPoint: String, user: String?, password: String?) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let open = NSMutableDictionary()
            open[kNAUIOptionKey] = (password == nil) ? kNAUIOptionAllowUI : kNAUIOptionNoUI
            let mountOpts = NSMutableDictionary()
            mountOpts[kNetFSMountAtMountDirKey] = true
            mountOpts[kNetFSSoftMountKey] = true
            var points: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(url as CFURL, URL(fileURLWithPath: mountPoint, isDirectory: true) as CFURL,
                                           user.map { $0 as CFString }, password.map { $0 as CFString },
                                           open as CFMutableDictionary, mountOpts as CFMutableDictionary, &points)
            let mounted = (points?.takeRetainedValue() as? [String])?.first
            guard status == 0 else {
                switch status {
                case EAUTH, Int32(EACCES): throw SMBError("Authentication failed for \(url.absoluteString)")
                case Int32(ENOENT): throw SMBError("Share not found: \(url.absoluteString)")
                case Int32(ECANCELED), -128: throw SMBError("Cancelled")
                default:
                    let reason = status > 0 ? String(cString: strerror(status)) : "NetFS error \(status)"
                    throw SMBError("Could not mount \(url.absoluteString): \(reason)")
                }
            }
            return mounted ?? mountPoint
        }.value
    }

    func unmount(_ path: String) throws {
        guard Darwin.unmount(path, 0) == 0 else {
            let e = errno
            throw SMBError(e == EBUSY ? "The share is in use; close files on it and try again."
                                      : "Could not unmount \(path): \(String(cString: strerror(e)))")
        }
    }
}
