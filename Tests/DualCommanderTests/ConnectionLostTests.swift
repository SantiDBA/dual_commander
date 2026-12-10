import XCTest
@testable import DualCommander

/// USE-13: a dead SSH master is reported as a lost connection and Reconnect brings it back.
@MainActor
final class ConnectionLostTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-lost-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    /// Kills the master like a dropped network or a sleeping laptop would end it.
    private func killMaster(_ ssh: SSHProvider) async throws {
        let current = await ssh.masterProcessIdentifier
        let pid = try XCTUnwrap(current)
        kill(pid, SIGKILL)
        for _ in 0..<400 where await ssh.masterProcessIdentifier != nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let after = await ssh.masterProcessIdentifier
        XCTAssertNil(after, "the provider notices the master exited")
    }

    func testCommandsAfterTheMasterDiedFailAsLostWithoutReconnectingSilently() async throws {
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        _ = try await ssh.list(root.path)
        let first = await ssh.masterProcessIdentifier
        try await killMaster(ssh)

        do {
            _ = try await ssh.list(root.path)
            XCTFail("listing over a dead master must fail")
        } catch {
            XCTAssertTrue(error is ConnectionLostError, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("lost"), error.localizedDescription)
        }
        let afterFailure = await ssh.masterProcessIdentifier
        XCTAssertNil(afterFailure, "no silent new master (it could prompt or re-auth mid-operation)")
        let lost = await ssh.isConnectionLost
        XCTAssertTrue(lost)

        try await ssh.reconnect()
        let names = try await ssh.list(root.path).map(\.name)
        XCTAssertTrue(names.contains("a.txt"))
        let second = await ssh.masterProcessIdentifier
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
        let lostAfter = await ssh.isConnectionLost
        XCTAssertFalse(lostAfter)
        await ssh.close()
    }

    func testAFirstConnectFailureIsNotALostConnection() async throws {
        let ssh = TestSSH.provider(port: 1)
        do {
            try await ssh.connect()
            XCTFail("nothing listens on port 1")
        } catch {
            XCTAssertFalse(error is ConnectionLostError)
        }
        let lost = await ssh.isConnectionLost
        XCTAssertFalse(lost)
    }

    func testPaneShowsLostAndReconnectRestoresIt() async throws {
        let m = AppModel()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        XCTAssertFalse(m.right.connectionLost)
        try await killMaster(ssh)

        await m.refreshRemotePanes()   // e.g. when the app becomes active again
        XCTAssertTrue(m.right.connectionLost)
        XCTAssertTrue(m.right.loadError?.contains("lost") == true, m.right.loadError ?? "nil")
        XCTAssertEqual(m.right.path, PathUtil.normalize(root.path), "the pane stays on its folder")

        m.reconnect(side: .right)
        for _ in 0..<1000 where m.isBusy || m.right.connectionLost { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.right.connectionLost)
        XCTAssertNil(m.right.loadError)
        XCTAssertTrue(m.right.items.contains { $0.name == "a.txt" })
        XCTAssertNil(m.errorMessage)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }

    func testAJobFailingOnALostConnectionMarksThePane() async throws {
        let m = AppModel()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        m.active = .right
        try await killMaster(ssh)

        m.promptText = "newdir"
        m.confirmMkdir()
        for _ in 0..<1000 where m.isBusy || m.jobs.count > 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNotNil(m.errorMessage)
        XCTAssertTrue(m.right.connectionLost, "Reconnect is offered after a failed operation too")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("newdir").path))
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }

    func testSwitchingProviderOrLocalErrorsClearTheLostFlag() async throws {
        let m = AppModel()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        try await killMaster(ssh)
        await m.right.reload()
        XCTAssertTrue(m.right.connectionLost)

        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        XCTAssertFalse(m.right.connectionLost)
        await m.right.navigate(to: root.appendingPathComponent("missing").path)
        XCTAssertNotNil(m.right.loadError)
        XCTAssertFalse(m.right.connectionLost, "a missing local folder is not a lost connection")
    }

    func testReconnectOnALocalPaneDoesNothing() async {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.reconnect(side: .left)
        XCTAssertFalse(m.isBusy)
        XCTAssertNil(m.errorMessage)
    }
}
