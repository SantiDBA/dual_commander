import Foundation
import Security

/// An SFTP connection the user saved. The password, if remembered, lives only in the Keychain.
struct SavedConnection: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var host: String
    var user: String?
    var port: Int?
    var initialPath: String?
    var hasPassword: Bool
    var identityFile: String? = nil
    var jumpHost: String? = nil
    /// FEAT-9b; optional so files saved before it decode as "no sudo".
    var sudo: Bool? = nil

    func info(password: String?) -> SSHConnectionInfo {
        SSHConnectionInfo(host: host, user: user, port: port, password: password, initialPath: initialPath,
                          identityFile: identityFile, jumpHost: jumpHost, sudo: sudo ?? false)
    }

    /// Same value as `SSHProvider.endpointID`, so bookmarks made while connected match.
    var endpointID: String { SSHProvider.endpointID(for: info(password: nil)) }

    /// Two saves of the same user@host:port are one connection.
    fileprivate var identity: String { endpointID }
}

/// A folder the user can jump to, on one endpoint (`"local"` or a provider's `endpointID`).
struct Bookmark: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var endpoint: String
}

/// Everything persisted in connections.json.
struct SavedState: Codable, Equatable, Sendable {
    var connections: [SavedConnection] = []
    var bookmarks: [Bookmark] = []

    func bookmarks(for endpoint: String) -> [Bookmark] {
        bookmarks.filter { $0.endpoint == endpoint }
    }

    /// Adds a bookmark, or returns the existing one for the same folder on the same endpoint.
    @discardableResult
    mutating func addBookmark(name: String, path: String, endpoint: String) -> Bookmark {
        let path = PathUtil.normalize(path)
        if let b = bookmarks.first(where: { $0.endpoint == endpoint && $0.path == path }) { return b }
        let b = Bookmark(name: name, path: path, endpoint: endpoint)
        bookmarks.append(b)
        return b
    }

    mutating func removeBookmark(_ id: UUID) { bookmarks.removeAll { $0.id == id } }

    /// Adds a connection; saving the same user@host:port again updates it in place.
    @discardableResult
    mutating func addConnection(_ c: SavedConnection) -> SavedConnection {
        if let i = connections.firstIndex(where: { $0.identity == c.identity }) {
            var updated = c
            updated.id = connections[i].id
            connections[i] = updated
            return updated
        }
        connections.append(c)
        return c
    }

    mutating func removeConnection(_ id: UUID) { connections.removeAll { $0.id == id } }

    /// After a connection's user@host:port changed, its bookmarks follow it. A folder
    /// already bookmarked on the new endpoint is kept once.
    mutating func moveBookmarks(from old: String, to new: String) {
        guard old != new else { return }
        let existing = Set(bookmarks(for: new).map(\.path))
        bookmarks.removeAll { $0.endpoint == old && existing.contains($0.path) }
        for i in bookmarks.indices where bookmarks[i].endpoint == old { bookmarks[i].endpoint = new }
    }
}

/// Reads and writes `connections.json` in `directory`. Never throws on load: a missing file
/// is an empty state, and a corrupt one is moved aside to `connections.json.bad`.
struct ConnectionStore {
    let directory: URL
    var file: URL { directory.appendingPathComponent("connections.json") }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DualCommander", isDirectory: true)
    }

    init(directory: URL = ConnectionStore.defaultDirectory) { self.directory = directory }

    func load() -> SavedState {
        guard let data = FileManager.default.contents(atPath: file.path) else { return SavedState() }
        if let s = try? JSONDecoder().decode(SavedState.self, from: data) { return s }
        let bad = directory.appendingPathComponent("connections.json.bad")
        try? FileManager.default.removeItem(at: bad)
        try? FileManager.default.moveItem(at: file, to: bad)
        return SavedState()
    }

    func save(_ state: SavedState) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writePrivate(enc.encode(state), to: file)
    }

    /// Host names, users and paths are private: owner-only directory (0700) and file (0600).
    func writePrivate(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Generic-password items in the login Keychain, one per account (a saved connection's id).
struct KeychainStore: Sendable {
    var service = "local.dualcommander"

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func password(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setPassword(_ password: String, account: String) throws {
        let data = Data(password.utf8)
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "Dual Commander SFTP password"
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            let msg = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            throw AppError("Could not store the password in the Keychain (\(msg))")
        }
    }

    func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
