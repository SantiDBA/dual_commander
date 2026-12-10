import Foundation

/// One entry in a pane listing (local or remote).
struct FileItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let isPackage: Bool
    let isHidden: Bool
    let size: Int64
    let modified: Date
    let permissions: String
    let isParent: Bool

    init(name: String, path: String, isDirectory: Bool, isSymlink: Bool = false,
         isPackage: Bool = false, isHidden: Bool? = nil, size: Int64 = 0,
         modified: Date = .distantPast, permissions: String = "", isParent: Bool = false) {
        self.id = isParent ? "\u{0}..parent" : path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.isPackage = isPackage
        self.isHidden = isHidden ?? name.hasPrefix(".")
        self.size = size
        self.modified = modified
        self.permissions = permissions
        self.isParent = isParent
    }

    static func parentEntry(of path: String) -> FileItem {
        FileItem(name: "..", path: PathUtil.parent(path), isDirectory: true, isHidden: false, isParent: true)
    }

    var iconName: String {
        if isParent { return "arrow.turn.left.up" }
        if isPackage { return "app.dashed" }
        if isDirectory { return isSymlink ? "folder.badge.gearshape" : "folder.fill" }
        return isSymlink ? "link" : "doc"
    }
}

/// POSIX-style path helpers shared by local and remote providers.
enum PathUtil {
    static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    static func parent(_ path: String) -> String {
        let n = normalize(path)
        guard n != "/" else { return "/" }
        let parent = (n as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// Collapses `//`, `.` and `..` in an absolute path.
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for comp in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch comp {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(comp)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Resolves user input (absolute, relative, or `~`-prefixed) against a base directory.
    static func resolve(_ input: String, base: String, home: String) -> String {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return base }
        if s == "~" { return home }
        if s.hasPrefix("~/") { return normalize(join(home, String(s.dropFirst(2)))) }
        if s.hasPrefix("/") { return normalize(s) }
        return normalize(join(base, s))
    }

    /// `rwxr-xr-x` style string from a POSIX mode.
    static func permissionString(mode: Int, isDirectory: Bool, isSymlink: Bool) -> String {
        let type = isSymlink ? "l" : (isDirectory ? "d" : "-")
        let chars = ["r", "w", "x"]
        var out = type
        for shift in stride(from: 8, through: 0, by: -1) {
            out += (mode >> shift) & 1 == 1 ? chars[(8 - shift) % 3] : "-"
        }
        return out
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
