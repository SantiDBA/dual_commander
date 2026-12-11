import XCTest
@testable import DualCommander

/// FEAT-5: Get Info — permissions, owner and group, folder size, SHA-256.
@MainActor
final class InfoPanelTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let helloSHA = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-info-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root.appendingPathComponent("dir/sub"), withIntermediateDirectories: true)
        try "hello".write(toFile: p("a b\\c.txt"), atomically: true, encoding: .utf8)
        try "12345".write(toFile: p("dir/one"), atomically: true, encoding: .utf8)
        try "123".write(toFile: p("dir/sub/two"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: p("a b\\c.txt"))
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }
    private func mode(_ rel: String) -> Int? { (try? fm.attributesOfItem(atPath: p(rel)))?[.posixPermissions] as? Int }
    private func group(_ rel: String) -> String? { (try? fm.attributesOfItem(atPath: p(rel)))?[.groupOwnerAccountName] as? String }

    private func ssh() async throws -> SSHProvider {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let s = TestSSH.provider(port: port)
        try await s.connect()
        return s
    }

    /// A group the user belongs to that the test file does not have yet.
    private func otherGroup(than current: String?) throws -> String {
        let r = Process()
        r.executableURL = URL(fileURLWithPath: "/usr/bin/id")
        r.arguments = ["-Gn"]
        let pipe = Pipe()
        r.standardOutput = pipe
        try r.run(); r.waitUntilExit()
        let groups = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard let g = groups.first(where: { $0 != current }) else { throw XCTSkip("user has one group only") }
        return g
    }

    // MARK: Permission bits

    func testModeTextAndBits() {
        XCTAssertEqual(FileInfo.modeText(0o754), "rwxr-xr--")
        XCTAssertEqual(FileInfo.modeText(0o4755), "rwsr-xr-x")
        XCTAssertEqual(FileInfo.modeText(0o1777), "rwxrwxrwt")
        XCTAssertEqual(FileInfo.octal(0o640), "0640")
        XCTAssertEqual(FileInfo.parseOctal("755"), 0o755)
        XCTAssertEqual(FileInfo.parseOctal("4755"), 0o4755)
        XCTAssertNil(FileInfo.parseOctal("789"))
        XCTAssertNil(FileInfo.parseOctal("17777"))
    }

    // MARK: Providers

    func testLocalAndRemoteInfoAgree() async throws {
        let local = LocalProvider()
        let li = try await local.fileInfo(p("a b\\c.txt"))
        XCTAssertEqual(li.mode, 0o640)
        XCTAssertEqual(li.owner, NSUserName())
        XCTAssertEqual(li.size, 5)
        XCTAssertFalse(li.isDirectory)
        XCTAssertFalse(li.group.isEmpty)
        let ld = try await local.fileInfo(p("dir"))
        XCTAssertTrue(ld.isDirectory)

        let remote = try await ssh()
        let ri = try await remote.fileInfo(p("a b\\c.txt"))
        XCTAssertEqual(ri, li)
        let rd = try await remote.fileInfo(p("dir"))
        XCTAssertEqual(rd, ld)
        await remote.close()
    }

    func testChmodLocalAndRemote() async throws {
        try await LocalProvider().setPermissions(p("a b\\c.txt"), mode: 0o600)
        XCTAssertEqual(mode("a b\\c.txt"), 0o600)
        let remote = try await ssh()
        try await remote.setPermissions(p("a b\\c.txt"), mode: 0o755)
        XCTAssertEqual(mode("a b\\c.txt"), 0o755)
        try await remote.setPermissions(p("dir"), mode: 0o700)
        XCTAssertEqual(mode("dir"), 0o700)
        await remote.close()
    }

    func testChangeGroupLocalAndRemoteAndRefuseUnknownNames() async throws {
        let g1 = try otherGroup(than: group("a b\\c.txt"))
        try await LocalProvider().setOwner(p("a b\\c.txt"), owner: nil, group: g1)
        XCTAssertEqual(group("a b\\c.txt"), g1)

        let remote = try await ssh()
        let g2 = try otherGroup(than: group("dir/one"))
        try await remote.setOwner(p("dir/one"), owner: NSUserName(), group: g2)
        XCTAssertEqual(group("dir/one"), g2)

        do { try await remote.setOwner(p("dir/one"), owner: "no-such-user-dcmd", group: nil); XCTFail("unknown user") }
        catch {}
        do { try await LocalProvider().setOwner(p("dir/one"), owner: nil, group: "no-such-group-dcmd"); XCTFail("unknown group") }
        catch {}
        do { try await remote.setOwner(p("dir/one"), owner: "x; touch \(p("pwned"))", group: nil); XCTFail("bad name") }
        catch {}
        XCTAssertFalse(fm.fileExists(atPath: p("pwned")), "names are quoted, never run")
        await remote.close()
    }

    func testChecksumLocalAndRemote() async throws {
        let l = try await LocalProvider().checksum(p("a b\\c.txt"))
        XCTAssertEqual(l, helloSHA)
        let remote = try await ssh()
        let r = try await remote.checksum(p("a b\\c.txt"))
        XCTAssertEqual(r, helloSHA, "a backslash in the name must not leak into the digest")
        await remote.close()
    }

    // MARK: Model

    private func model(remote: Bool) async throws -> AppModel {
        let m = AppModel()
        if remote {
            await m.left.setProvider(try await ssh(), home: root.path, initialPath: root.path)
        } else {
            await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        }
        m.active = .left
        return m
    }

    private func wait(_ cond: () -> Bool) async {
        for _ in 0..<500 where !cond() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testGetInfoLoadsSizesAndHashes() async throws {
        for remote in [false, true] {
            let m = try await model(remote: remote)
            m.left.selection = [p("dir")]
            m.requestInfo()
            let panel = try XCTUnwrap(m.infoPanel)
            await wait { panel.info != nil }
            XCTAssertEqual(panel.info?.isDirectory, true)
            panel.computeSize()
            await wait { panel.folderSummary != nil }
            XCTAssertEqual(panel.folderSummary, TreeSummary(files: 2, folders: 2, bytes: 8), "remote: \(remote)")
            m.closeInfo()

            m.left.selection = [p("a b\\c.txt")]
            m.requestInfo()
            let file = try XCTUnwrap(m.infoPanel)
            file.computeChecksum()
            await wait { file.checksum != nil }
            XCTAssertEqual(file.checksum, helloSHA)
            m.closeInfo()
        }
    }

    func testApplyChangesModeAndReloadsThePane() async throws {
        let m = try await model(remote: true)
        m.left.selection = [p("a b\\c.txt")]
        m.requestInfo()
        let panel = try XCTUnwrap(m.infoPanel)
        await wait { panel.info != nil }
        await m.applyInfo(mode: 0o751, owner: panel.info!.owner, group: panel.info!.group)
        XCTAssertNil(panel.error)
        XCTAssertEqual(mode("a b\\c.txt"), 0o751)
        XCTAssertEqual(panel.info?.mode, 0o751)
        XCTAssertEqual(m.left.items.first { $0.name == "a b\\c.txt" }?.permissions.suffix(9), "rwxr-x--x")

        await m.applyInfo(mode: 0o751, owner: "no-such-user-dcmd", group: panel.info!.group)
        XCTAssertNotNil(panel.error)
    }

    func testGetInfoNeedsOneItem() async throws {
        let m = try await model(remote: false)
        m.left.selection = []
        m.requestInfo()
        XCTAssertNil(m.infoPanel)
        m.left.setMarks(names: ["dir", "a b\\c.txt"])
        m.requestInfo()
        XCTAssertNil(m.infoPanel)
        XCTAssertNotNil(m.errorMessage)
    }
}
