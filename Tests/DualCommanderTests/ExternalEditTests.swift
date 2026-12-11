import XCTest
@testable import DualCommander

/// FEAT-3: edit a remote file in another app; every save is uploaded back.
@MainActor
final class ExternalEditTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var opened: [(url: URL, textOnly: Bool)] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-ext-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "hello".write(toFile: p("notes.txt"), atomically: true, encoding: .utf8)
        try "echo hi".write(toFile: p("run.sh"), atomically: true, encoding: .utf8)
        opened = []
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }
    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    private func model(remote: Bool = true) async throws -> AppModel {
        let m = AppModel()
        m.externalOpener = { [weak self] url, textOnly in self?.opened.append((url, textOnly)) }
        if remote {
            let ssh = TestSSH.provider(port: try port())
            try await ssh.connect()
            await m.left.setProvider(ssh, home: root.path, initialPath: root.path)
        } else {
            await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        }
        m.active = .left
        return m
    }

    private func select(_ m: AppModel, _ name: String) { m.left.selection = [p(name)] }

    private func wait(_ timeout: TimeInterval = 10, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Saves the way most editors do: a new file renamed over the old one.
    private func save(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func start(_ m: AppModel, _ name: String) async throws -> ExternalEdit {
        select(m, name)
        m.editExternally()
        await wait { !m.externalEdits.isEmpty && !self.opened.isEmpty }
        return try XCTUnwrap(m.externalEdits.first)
    }

    func testRemoteFileIsDownloadedToAPrivateCopyAndOpened() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened[0].url, s.local)
        XCTAssertFalse(opened[0].textOnly)
        XCTAssertNotEqual(s.local.path, p("notes.txt"), "the app edits a copy, not the server path")
        XCTAssertEqual(read(s.local.path), "hello")
        let mode = try fm.attributesOfItem(atPath: s.local.deletingLastPathComponent().path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700, "the copy lives in an owner-only folder")
        XCTAssertEqual(s.state, .watching)
        m.stopExternalEdit(s)
    }

    func testEverySaveOfTheCopyIsUploaded() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        try save("hello, world", to: s.local)
        await wait { self.read(self.p("notes.txt")) == "hello, world" }
        XCTAssertEqual(read(p("notes.txt")), "hello, world")
        await wait { s.uploads == 1 && s.state == .watching }
        XCTAssertEqual(s.uploads, 1)
        try save("third version", to: s.local)
        await wait { self.read(self.p("notes.txt")) == "third version" }
        XCTAssertEqual(read(p("notes.txt")), "third version", "later saves upload too")
        await wait { m.left.items.first { $0.name == "notes.txt" }?.size == 13 }
        XCTAssertEqual(m.left.items.first { $0.name == "notes.txt" }?.size, 13, "the pane reloads")
        m.stopExternalEdit(s)
    }

    func testAServerChangeAsksBeforeOverwriting() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        try "changed on server".write(toFile: p("notes.txt"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: p("notes.txt"))
        try save("my edit", to: s.local)
        await wait { s.state == .conflict }
        XCTAssertEqual(s.state, .conflict)
        XCTAssertTrue(m.externalConflict === s)
        XCTAssertEqual(read(p("notes.txt")), "changed on server", "nothing is overwritten without asking")

        m.resolveExternalConflict(s, overwrite: true)
        await wait { self.read(self.p("notes.txt")) == "my edit" }
        XCTAssertEqual(read(p("notes.txt")), "my edit")
        await wait { s.state == .watching }
        XCTAssertEqual(s.state, .watching)
        XCTAssertNil(m.externalConflict)
        m.stopExternalEdit(s)
    }

    func testKeepingTheServerCopyStopsWatching() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        try "server wins".write(toFile: p("notes.txt"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: p("notes.txt"))
        try save("mine", to: s.local)
        await wait { s.state == .conflict }
        m.resolveExternalConflict(s, overwrite: false)
        XCTAssertTrue(m.externalEdits.isEmpty)
        XCTAssertNil(m.externalConflict)
        XCTAssertEqual(read(p("notes.txt")), "server wins")
    }

    func testStoppedEditsNoLongerUpload() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        m.stopExternalEdit(s)
        XCTAssertTrue(m.externalEdits.isEmpty)
        try save("too late", to: s.local)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(read(p("notes.txt")), "hello")
    }

    func testEditingTheSameFileAgainReusesTheCopy() async throws {
        let m = try await model()
        let s = try await start(m, "notes.txt")
        m.editExternally()
        await wait { self.opened.count == 2 }
        XCTAssertEqual(m.externalEdits.count, 1)
        XCTAssertEqual(opened.map(\.url), [s.local, s.local])
        m.stopExternalEdit(s)
    }

    func testScriptsOpenInATextEditorNotTheirDefaultApp() async throws {
        let m = try await model()
        let s = try await start(m, "run.sh")
        XCTAssertTrue(opened[0].textOnly, "a script's default app may run it")
        m.stopExternalEdit(s)

        let local = try await model(remote: false)
        opened = []
        select(local, "run.sh")
        local.editExternally()
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened[0].textOnly)
    }

    func testLocalFilesOpenInPlace() async throws {
        let m = try await model(remote: false)
        select(m, "notes.txt")
        m.editExternally()
        XCTAssertEqual(opened.map(\.url.path), [p("notes.txt")])
        XCTAssertFalse(opened[0].textOnly)
        XCTAssertTrue(m.externalEdits.isEmpty, "local files need no upload")
    }

    func testFoldersAndLargeFilesAreRefused() async throws {
        let m = try await model()
        select(m, "sub")
        m.editExternally()
        XCTAssertNotNil(m.errorMessage)
        m.errorMessage = nil
        m.externalEditMaxBytes = 3
        select(m, "notes.txt")
        m.editExternally()
        XCTAssertNotNil(m.errorMessage)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(m.externalEdits.isEmpty)
    }
}
