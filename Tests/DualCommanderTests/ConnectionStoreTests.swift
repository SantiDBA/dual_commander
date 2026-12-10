import XCTest
@testable import DualCommander

/// SC-1 / SC-2: saved connections and per-endpoint bookmarks on disk.
final class ConnectionStoreTests: XCTestCase {
    var dir: URL!
    var file: URL { dir.appendingPathComponent("connections.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-cs-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func sample() -> SavedState {
        var s = SavedState()
        s.connections = [SavedConnection(name: "Web", host: "web.example", user: "deploy", port: 2222,
                                         initialPath: "/var/www", hasPassword: true)]
        _ = s.addBookmark(name: "Logs", path: "/var/log", endpoint: "local")
        return s
    }

    // SC-1

    func testRoundTrip() throws {
        let s = sample()
        try ConnectionStore(directory: dir).save(s)
        XCTAssertEqual(ConnectionStore(directory: dir).load(), s)
    }

    func testSaveCreatesDirectoryAndWritesNoPassword() throws {
        try ConnectionStore(directory: dir).save(sample())
        let json = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(json.contains("\"hasPassword\" : true"))
        XCTAssertFalse(json.lowercased().contains("\"password\""))
    }

    func testMissingFileLoadsEmpty() {
        XCTAssertEqual(ConnectionStore(directory: dir).load(), SavedState())
    }

    func testCorruptFileLoadsEmptyAndIsBackedUp() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        XCTAssertEqual(ConnectionStore(directory: dir).load(), SavedState())
        let bad = dir.appendingPathComponent("connections.json.bad")
        XCTAssertEqual(FileManager.default.contents(atPath: bad.path), Data("{ not json".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testConnectionInfoAndEndpointMatchTheProvider() {
        let c = SavedConnection(name: "Web", host: "web.example", user: "deploy", port: 2222,
                                initialPath: "/var/www", hasPassword: false)
        let info = c.info(password: "pw")
        XCTAssertEqual(info, SSHConnectionInfo(host: "web.example", user: "deploy", port: 2222,
                                               password: "pw", initialPath: "/var/www"))
        XCTAssertEqual(c.endpointID, SSHProvider(info).endpointID)
    }

    // SC-2

    func testBookmarksFilteredByEndpoint() {
        var s = SavedState()
        _ = s.addBookmark(name: "Logs", path: "/var/log", endpoint: "local")
        _ = s.addBookmark(name: "Web", path: "/var/www", endpoint: "ssh://deploy@web:22")
        XCTAssertEqual(s.bookmarks(for: "local").map(\.path), ["/var/log"])
        XCTAssertEqual(s.bookmarks(for: "ssh://deploy@web:22").map(\.path), ["/var/www"])
        XCTAssertEqual(s.bookmarks(for: "ssh://other@web:22"), [])
    }

    func testSamePathOnSameEndpointIsNotDuplicated() {
        var s = SavedState()
        let a = s.addBookmark(name: "Logs", path: "/var/log", endpoint: "local")
        let b = s.addBookmark(name: "Again", path: "/var/log/", endpoint: "local")
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(s.bookmarks.count, 1)
        _ = s.addBookmark(name: "Logs", path: "/var/log", endpoint: "ssh://x@y:22")
        XCTAssertEqual(s.bookmarks.count, 2)
    }

    func testRemoval() {
        var s = sample()
        let b = s.bookmarks[0]
        s.removeBookmark(b.id)
        XCTAssertEqual(s.bookmarks, [])
        s.removeConnection(s.connections[0].id)
        XCTAssertEqual(s.connections, [])
    }

    func testSameConnectionIsNotDuplicated() {
        var s = SavedState()
        let a = s.addConnection(SavedConnection(name: "A", host: "h", user: "u", port: nil, initialPath: nil, hasPassword: false))
        let b = s.addConnection(SavedConnection(name: "B", host: "h", user: "u", port: 22, initialPath: "/x", hasPassword: true))
        XCTAssertEqual(s.connections.count, 1)
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(s.connections[0].name, "B")       // newer details win
        XCTAssertEqual(s.connections[0].initialPath, "/x")
    }
}

/// SC-3: real Keychain with a throwaway service + account, removed afterwards.
final class KeychainStoreTests: XCTestCase {
    func testSaveReadDelete() throws {
        let kc = KeychainStore(service: "local.dualcommander.tests")
        let account = UUID().uuidString
        defer { kc.delete(account: account) }
        XCTAssertNil(kc.password(account: account))
        try kc.setPassword("s3cret ñ", account: account)
        XCTAssertEqual(kc.password(account: account), "s3cret ñ")
        try kc.setPassword("changed", account: account)        // update, not duplicate
        XCTAssertEqual(kc.password(account: account), "changed")
        kc.delete(account: account)
        XCTAssertNil(kc.password(account: account))
    }
}
