import XCTest
@testable import DualCommander

/// USE-12: editing saved connections; identity file and jump host.
@MainActor
final class ConnectionEditTests: XCTestCase {
    private var dir: URL!
    private let kc = KeychainStore(service: "local.dualcommander.tests")
    private var accounts: [String] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-ce-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for a in accounts { kc.delete(account: a) }
        try? FileManager.default.removeItem(at: dir)
    }

    private func key(_ name: String = "id_test") throws -> String {
        let p = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: p, contents: Data("k".utf8), attributes: [.posixPermissions: 0o600])
        return p
    }

    private func model() -> AppModel {
        AppModel(store: ConnectionStore(directory: dir), keychain: kc, launch: LaunchOptions(leftPath: "/tmp", rightPath: "/tmp"))
    }

    private func saved(_ m: AppModel, host: String = "web.example", password: String? = nil) -> SavedConnection {
        m.saveConnection(name: "Web", info: SSHConnectionInfo(host: host, user: "deploy", port: 2200, password: password),
                         rememberPassword: password != nil)
        let c = m.saved.connections.first { $0.host == host }!
        accounts.append(c.id.uuidString)
        return c
    }

    // MARK: Model and storage

    func testSavedConnectionCarriesIdentityAndJumpHost() throws {
        let c = SavedConnection(name: "Web", host: "web", user: "u", port: nil, initialPath: nil, hasPassword: false,
                                identityFile: "~/.ssh/id_web", jumpHost: "bastion")
        let info = c.info(password: nil)
        XCTAssertEqual(info.identityFile, "~/.ssh/id_web")
        XCTAssertEqual(info.jumpHost, "bastion")
    }

    func testConnectionsSavedBeforeUSE12StillLoad() throws {
        let json = """
            {"bookmarks":[],"connections":[{"hasPassword":false,"host":"old.example",
            "id":"\(UUID().uuidString)","name":"Old"}]}
            """
        try Data(json.utf8).write(to: dir.appendingPathComponent("connections.json"))
        let s = ConnectionStore(directory: dir).load()
        XCTAssertEqual(s.connections.first?.host, "old.example")
        XCTAssertNil(s.connections.first?.identityFile)
        XCTAssertNil(s.connections.first?.jumpHost)
    }

    func testSaveConnectionKeepsIdentityAndJumpHost() throws {
        let m = model()
        let k = try key()
        m.saveConnection(name: "J", info: SSHConnectionInfo(host: "h", identityFile: k, jumpHost: "me@bastion:2200"),
                         rememberPassword: false)
        let c = try XCTUnwrap(ConnectionStore(directory: dir).load().connections.first)
        XCTAssertEqual(c.identityFile, k)
        XCTAssertEqual(c.jumpHost, "me@bastion:2200")
    }

    // MARK: Validation

    func testJumpHostValidation() throws {
        for good in ["bastion", "me@bastion.example:2200", "10.0.0.1", "jump-1.corp_x"] {
            XCTAssertNoThrow(try SSHConnectionInfo(host: "h", jumpHost: good).validate(), good)
        }
        for bad in ["-oProxyCommand=touch /tmp/x", "a b", "h:99999", "h:0", "user@-h", "-u@h", "h;rm", "h'x",
                    "a,b", "h:", "@h", "h\nx"] {
            XCTAssertThrowsError(try SSHConnectionInfo(host: "h", jumpHost: bad).validate(), bad)
        }
        XCTAssertNoThrow(try SSHConnectionInfo(host: "h", jumpHost: "").validate(), "empty = no jump host")
    }

    func testIdentityFileValidation() throws {
        let k = try key("id with space %h")
        XCTAssertNoThrow(try SSHConnectionInfo(host: "h", identityFile: k).validate())
        XCTAssertThrowsError(try SSHConnectionInfo(host: "h", identityFile: dir.path).validate(), "a folder")
        XCTAssertThrowsError(try SSHConnectionInfo(host: "h", identityFile: dir.appendingPathComponent("none").path).validate())
        let quoted = try key("bad\"name")
        XCTAssertThrowsError(try SSHConnectionInfo(host: "h", identityFile: quoted).validate(), "quotes break ssh option parsing")
        XCTAssertThrowsError(try SSHConnectionInfo(host: "h", port: 70000).validate())
        XCTAssertThrowsError(try SSHConnectionInfo(host: "-oProxyCommand=x").validate(), "host must not look like an option")
    }

    func testIdentityAndJumpOptions() throws {
        let k = try key("id with space %h")
        let opts = SSHProvider.routeOptions(for: SSHConnectionInfo(host: "h", identityFile: k, jumpHost: "me@bastion:2200"),
                                            hostKeyOptions: ["-o", "StrictHostKeyChecking=yes"])
        let identity = "IdentityFile=\"\(k.replacingOccurrences(of: "%", with: "%%"))\""
        XCTAssertEqual(Array(opts.prefix(2)), ["-o", identity], "quoted, % escaped (ssh expands % tokens)")
        let proxy = try XCTUnwrap(opts.first { $0.hasPrefix("ProxyCommand=") })
        XCTAssertTrue(proxy.hasPrefix("ProxyCommand=/usr/bin/ssh "))
        XCTAssertTrue(proxy.contains("'StrictHostKeyChecking=yes'"), "the jump hop keeps our host-key policy")
        XCTAssertTrue(proxy.contains("'BatchMode=yes'"))
        XCTAssertTrue(proxy.contains("'Port=2200'") && proxy.contains("'User=me'"))
        XCTAssertTrue(proxy.hasSuffix(" -W %h:%p -- 'bastion'"), proxy)
        // Expanded twice: by the outer ProxyCommand, then by the jump ssh's IdentityFile.
        XCTAssertTrue(proxy.contains("'IdentityFile=\"\(k.replacingOccurrences(of: "%", with: "%%%%"))\"'"), proxy)

        let home = SSHProvider.routeOptions(for: SSHConnectionInfo(host: "h", identityFile: "~/.ssh/id_x"), hostKeyOptions: [])
        XCTAssertEqual(home, ["-o", "IdentityFile=\"\(NSHomeDirectory())/.ssh/id_x\""])
        XCTAssertEqual(SSHProvider.routeOptions(for: SSHConnectionInfo(host: "h"), hostKeyOptions: []), [])
    }

    func testConnectRefusesAnInvalidJumpHostBeforeRunningSSH() async throws {
        let m = model()
        do {
            try await m.connect(side: .right, info: SSHConnectionInfo(host: "h", jumpHost: "-oProxyCommand=x"))
            XCTFail("should throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Jump host"), error.localizedDescription)
        }
        XCTAssertFalse(m.right.provider.isRemote)
    }

    // MARK: Editing

    func testEditKeepsTheIdPersistsAndMovesBookmarks() async throws {
        var seed = SavedState()
        let c = seed.addConnection(SavedConnection(name: "Web", host: "web.example", user: "deploy", port: 2200,
                                                   initialPath: nil, hasPassword: false))
        seed.addBookmark(name: "logs", path: "/var/log", endpoint: c.endpointID)
        seed.addBookmark(name: "tmp", path: "/tmp", endpoint: "local")
        try ConnectionStore(directory: dir).save(seed)
        let m = model()
        await m.start()
        var x = c
        x.name = "Web 2"; x.host = "web2.example"; x.port = 22; x.identityFile = try key(); x.jumpHost = "bastion"
        try m.updateConnection(x, password: .keep)
        let s = ConnectionStore(directory: dir).load()
        XCTAssertEqual(s.connections.count, 1)
        XCTAssertEqual(s.connections[0].id, c.id)
        XCTAssertEqual(s.connections[0].name, "Web 2")
        XCTAssertEqual(s.connections[0].jumpHost, "bastion")
        XCTAssertEqual(s.bookmarks.map(\.endpoint), [x.endpointID, "local"], "the bookmark follows the connection")
    }

    func testEditPasswordKeepSetRemove() throws {
        let m = model()
        let c = saved(m, password: "one")
        XCTAssertEqual(kc.password(account: c.id.uuidString), "one")
        try m.updateConnection(c, password: .keep)
        XCTAssertEqual(kc.password(account: c.id.uuidString), "one")
        try m.updateConnection(c, password: .set("two"))
        XCTAssertEqual(kc.password(account: c.id.uuidString), "two")
        XCTAssertTrue(m.saved.connections[0].hasPassword)
        try m.updateConnection(c, password: .remove)
        XCTAssertNil(kc.password(account: c.id.uuidString))
        XCTAssertFalse(m.saved.connections[0].hasPassword)
    }

    func testEditRejectsInvalidValuesAndCollisions() throws {
        let m = model()
        let a = saved(m, host: "a.example")
        let b = saved(m, host: "b.example")
        var x = b
        x.host = a.host   // now the same user@host:port as `a`
        XCTAssertThrowsError(try m.updateConnection(x, password: .keep))
        var y = b
        y.jumpHost = "bad host"
        XCTAssertThrowsError(try m.updateConnection(y, password: .keep))
        var z = b
        z.host = "  "
        XCTAssertThrowsError(try m.updateConnection(z, password: .keep))
        XCTAssertEqual(ConnectionStore(directory: dir).load().connections.map(\.host), ["a.example", "b.example"],
                       "nothing changed")
    }

    func testEditWithEmptyNameUsesTheAddress() throws {
        let m = model()
        var c = saved(m)
        c.name = " "
        try m.updateConnection(c, password: .keep)
        XCTAssertEqual(m.saved.connections[0].name, "deploy@web.example:2200")
    }

    // MARK: Integration (test sshd)

    func testJumpHostRoutesTheConnection() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        func provider(jump: String) -> SSHProvider {
            SSHProvider(SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port, jumpHost: jump),
                        knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true })
        }
        // Trust the test host key first (the jump hop never prompts).
        let direct = TestSSH.provider(port: port)
        try await direct.connect()
        await direct.close()

        let broken = provider(jump: "127.0.0.1:1")
        do {
            try await broken.connect()
            XCTFail("an unreachable jump host must fail the connection")
        } catch {}
        await broken.close()

        let viaJump = provider(jump: "\(NSUserName())@127.0.0.1:\(port)")
        try await viaJump.connect()
        let home = try await viaJump.homeDirectory()
        XCTAssertFalse(home.isEmpty)
        await viaJump.close()
    }

    func testIdentityFileConnects() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let p = SSHProvider(SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port,
                                              identityFile: "/tmp/dcmd-test-sshd/user_key"),
                            knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true })
        try await p.connect()
        await p.close()
    }
}
