import XCTest
@testable import DualCommander

/// Security slice 1 (odd/tasks/product-review-improvements.md): SEC-1, 2, 3, 7, 8, 9.
final class SecurityTests: XCTestCase {
    var dir: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("dcmd-sec-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: dir) }

    private func mode(_ url: URL) throws -> Int {
        (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    // SEC-3

    func testControlCharactersAreDetected() {
        for bad in ["a\nb", "a\rb", "a\u{0}b", "a\u{7f}b", "\tx", "x\u{1b}[31m"] {
            XCTAssertTrue(PathUtil.hasControlCharacters(bad), bad.debugDescription)
        }
        for ok in ["plain.txt", "with space", "ñandú – ✓", "it's \"quoted\""] {
            XCTAssertFalse(PathUtil.hasControlCharacters(ok), ok)
        }
    }

    func testSFTPQuoteRejectsControlCharacters() throws {
        XCTAssertEqual(try SSHProvider.sftpQuote("/a b/\"c\"\\d"), "\"/a b/\\\"c\\\"\\\\d\"")
        XCTAssertThrowsError(try SSHProvider.sftpQuote("/tmp/x\n!touch pwned")) { e in
            XCTAssertTrue(e.localizedDescription.contains("control character"), e.localizedDescription)
        }
    }

    // SEC-7

    func testProtectedPathsAreRefused() {
        let home = "/Users/alice"
        for p in ["/", "", "/etc", "/Users", "/tmp/", "/Users/alice", "/Users/alice/", "/Users/alice/../bob/x", "/a/./.."] {
            XCTAssertTrue(PathUtil.isProtectedFromDelete(p, home: home), p.debugDescription)
        }
        for p in ["/Users/alice/Downloads", "/tmp/dcmd-x", "/var/www/site", "/Users/alice/.cache"] {
            XCTAssertFalse(PathUtil.isProtectedFromDelete(p, home: home), p)
        }
    }

    func testLocalProviderRefusesProtectedDelete() async throws {
        do {
            try await LocalProvider().delete([NSHomeDirectory()], toTrash: true)
            XCTFail("deleting home must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Refusing"), error.localizedDescription)
        }
        XCTAssertTrue(fm.fileExists(atPath: NSHomeDirectory()))
    }

    // SEC-9

    func testStoreFileAndDirectoryArePrivate() throws {
        let store = ConnectionStore(directory: dir.appendingPathComponent("Support"))
        try store.save(SavedState())
        XCTAssertEqual(try mode(store.file), 0o600)
        XCTAssertEqual(try mode(store.directory), 0o700)
        // Re-saving keeps the mode (atomic writes create a fresh file).
        try store.save(SavedState())
        XCTAssertEqual(try mode(store.file), 0o600)
    }

    // SEC-1

    func testQuarantineMarksFileAndNestedItems() throws {
        let tree = dir.appendingPathComponent("tree")
        try fm.createDirectory(at: tree.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: tree.appendingPathComponent("sub/run.command"))
        try Data("y".utf8).write(to: tree.appendingPathComponent("a.txt"))
        try fm.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts")

        try Quarantine.mark(tree)
        for rel in ["", "sub", "sub/run.command", "a.txt"] {
            let v = Quarantine.value(tree.appendingPathComponent(rel))
            XCTAssertNotNil(v, rel)
            XCTAssertTrue(v?.hasPrefix("0081;") ?? false, v ?? "nil")
            XCTAssertTrue(v?.contains(";Dual Commander;") ?? false, v ?? "nil")
        }
        // The link's target (outside the tree) is never touched.
        XCTAssertNil(Quarantine.value(URL(fileURLWithPath: "/etc/hosts")))
    }

    // SEC-2

    func testRiskyOpenClassifier() {
        for n in ["run.command", "x.sh", "Tool.app", "a.PKG", "i.dmg", "s.scpt", "w.workflow", "j.jar",
                  "t.terminal", "l.webloc", "f.fileloc", "p.py", "e.exe"] {
            XCTAssertTrue(OpenSafety.isRisky(name: n, permissions: "-rw-r--r--"), n)
        }
        XCTAssertTrue(OpenSafety.isRisky(name: "binary", permissions: "-rwxr-xr-x"))
        XCTAssertTrue(OpenSafety.isRisky(name: "binary", permissions: "-rw-r--r-x"))
        for n in ["photo.jpg", "notes.txt", "report.pdf", "data.csv"] {
            XCTAssertFalse(OpenSafety.isRisky(name: n, permissions: "-rw-r--r--"), n)
        }
    }

    // SEC-8

    func testTempFilesRemovesOwnedAndStaleDirectories() throws {
        let tmp = TempFiles(root: dir)
        let mine = try tmp.makeOpenDirectory()
        XCTAssertEqual(try mode(mine), 0o700)
        XCTAssertTrue(mine.lastPathComponent.hasPrefix("DualCommander-open-"))

        let stale = dir.appendingPathComponent("DualCommander-stage-old")
        let fresh = dir.appendingPathComponent("DualCommander-open-fresh")
        let other = dir.appendingPathComponent("unrelated-old")
        for d in [stale, fresh, other] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let old = Date().addingTimeInterval(-2 * 86400)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: other.path)

        tmp.purgeStale(maxAge: 86400)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: mine.path))

        tmp.removeOwned()
        XCTAssertFalse(fm.fileExists(atPath: mine.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
    }
}
