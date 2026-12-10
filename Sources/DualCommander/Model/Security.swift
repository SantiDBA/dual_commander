import Darwin
import Foundation

/// Marks files that came from a server the way browsers do, so Gatekeeper checks apps,
/// scripts and installers before they first run.
enum Quarantine {
    static let attribute = "com.apple.quarantine"

    /// Sets the quarantine attribute on `url` and, for a directory, everything below it.
    /// Symlinks are marked themselves, never followed. Flag 0x0081 = downloaded, no
    /// user approval yet.
    static func mark(_ url: URL, agent: String = "Dual Commander") throws {
        let value = String(format: "0081;%08x;%@;", Int(Date().timeIntervalSince1970), agent)
        try set(value, on: url.path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
              !isSymlink(url.path),
              let walker = FileManager.default.enumerator(atPath: url.path) else { return }
        for case let rel as String in walker {
            try set(value, on: (url.path as NSString).appendingPathComponent(rel))
        }
    }

    /// The attribute's value, or nil when the item is not quarantined.
    static func value(_ url: URL) -> String? {
        let n = getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard getxattr(url.path, attribute, &buf, n, 0, XATTR_NOFOLLOW) == n else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }

    private static func set(_ value: String, on path: String) throws {
        let bytes = Array(value.utf8)
        if setxattr(path, attribute, bytes, bytes.count, 0, XATTR_NOFOLLOW) != 0 {
            // Some file systems (and symlinks on a few of them) have no xattrs: not fatal for links.
            if isSymlink(path) { return }
            throw AppError("Could not quarantine \((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
}

/// Decides whether opening a downloaded file could run code, so the user is asked first.
enum OpenSafety {
    /// Extensions macOS (or an installed tool) may execute when the file is opened.
    static let riskyExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "sh", "bash", "zsh", "csh", "ksh", "py", "pl", "rb",
        "php", "js", "jxa", "pkg", "mpkg", "dmg", "workflow", "action", "scpt", "scptd", "applescript",
        "jar", "fileloc", "inetloc", "webloc", "url", "prefpane", "kext", "plugin", "bundle",
        "dylib", "so", "exe", "msi", "bat", "cmd", "ps1", "vbs", "iso", "img", "mobileconfig",
        "osax", "service", "qlgenerator", "saver", "xpc",
    ]

    /// `permissions` is the listing's `rwxr-xr-x` string; any execute bit counts.
    static func isRisky(name: String, permissions: String) -> Bool {
        if riskyExtensions.contains((name as NSString).pathExtension.lowercased()) { return true }
        let bits = permissions.dropFirst()
        return bits.count == 9 && bits.enumerated().contains { $0.offset % 3 == 2 && $0.element != "-" }
    }
}

/// Local temporary copies the app makes (files opened from a server, remote-to-remote staging).
/// Copies made by this run are removed on quit; leftovers of a crashed run are removed at the
/// next launch once they are older than a day.
final class TempFiles: @unchecked Sendable {
    static let shared = TempFiles()
    static let prefixes = ["DualCommander-open-", "DualCommander-stage-"]

    let root: URL
    private let lock = NSLock()
    private var owned: [URL] = []

    init(root: URL = FileManager.default.temporaryDirectory) { self.root = root }

    /// A new owner-only directory for one opened file.
    func makeOpenDirectory() throws -> URL { try makeDirectory(prefix: "DualCommander-open-") }

    /// A new owner-only staging directory; the caller removes it when done.
    func makeStageDirectory() throws -> URL { try makeDirectory(prefix: "DualCommander-stage-") }

    private func makeDirectory(prefix: String) throws -> URL {
        let d = root.appendingPathComponent(prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if prefix == "DualCommander-open-" { lock.lock(); owned.append(d); lock.unlock() }
        return d
    }

    /// Removes the open-copies made by this run (called when the app quits).
    func removeOwned() {
        lock.lock(); let all = owned; owned.removeAll(); lock.unlock()
        for d in all { try? FileManager.default.removeItem(at: d) }
    }

    /// Removes app temp directories last modified more than `maxAge` seconds ago.
    func purgeStale(maxAge: TimeInterval = 86_400, now: Date = Date()) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        lock.lock(); let mine = Set(owned.map(\.lastPathComponent)); lock.unlock()
        for name in names where Self.prefixes.contains(where: name.hasPrefix) && !mine.contains(name) {
            let path = root.appendingPathComponent(name).path
            guard let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(m) > maxAge else { continue }
            try? fm.removeItem(atPath: path)
        }
    }
}
