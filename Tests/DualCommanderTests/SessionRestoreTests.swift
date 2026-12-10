import XCTest
@testable import DualCommander

@MainActor
final class SessionRestoreTests: XCTestCase {
    private var dir: URL!
    private var root: URL!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-session-\(UUID().uuidString)")
        dir = base.appendingPathComponent("store")
        root = base.appendingPathComponent("tree")
        for sub in ["a", "b"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private func sample() -> AppSession {
        AppSession(
            left: PaneSession(path: root.appendingPathComponent("a").path, endpoint: "local",
                              sortColumn: .size, ascending: false, showHidden: true),
            right: PaneSession(path: root.appendingPathComponent("b").path, endpoint: "local",
                               sortColumn: .name, ascending: true, showHidden: false),
            active: .right)
    }

    func testRoundTripAndPrivatePermissions() throws {
        let store = ConnectionStore(directory: dir)
        XCTAssertNil(store.loadSession())
        try store.saveSession(sample())
        XCTAssertEqual(store.loadSession(), sample())
        let fm = FileManager.default
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.sessionFile.path)[.posixPermissions] as? Int), 0o600)
        XCTAssertEqual((try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int), 0o700)
    }

    func testCorruptSessionLoadsNil() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ nope".utf8).write(to: ConnectionStore(directory: dir).sessionFile)
        XCTAssertNil(ConnectionStore(directory: dir).loadSession())
    }

    func testPaneSessionCapturesSortAndHidden() async {
        let p = PaneModel(side: .left)
        await p.navigate(to: root.path)
        p.applySession(sortColumn: .modified, ascending: false, showHidden: true)
        let s = p.session
        XCTAssertEqual(s.path, PathUtil.normalize(root.path))
        XCTAssertEqual(s.endpoint, "local")
        XCTAssertEqual(s.sortColumn, .modified)
        XCTAssertFalse(s.ascending)
        XCTAssertTrue(s.showHidden)
    }

    func testStartRestoresPathsSortHiddenAndActive() async throws {
        let store = ConnectionStore(directory: dir)
        try store.saveSession(sample())
        let m = AppModel(store: store, launch: LaunchOptions())
        await m.start()
        XCTAssertEqual(m.left.path, PathUtil.normalize(root.appendingPathComponent("a").path))
        XCTAssertEqual(m.right.path, PathUtil.normalize(root.appendingPathComponent("b").path))
        XCTAssertEqual(m.left.session.sortColumn, .size)
        XCTAssertFalse(m.left.session.ascending)
        XCTAssertTrue(m.left.showHidden)
        XCTAssertEqual(m.active, .right)
    }

    func testSaveSessionWritesCurrentState() async throws {
        let store = ConnectionStore(directory: dir)
        let m = AppModel(store: store, launch: LaunchOptions())
        await m.start()
        await m.left.navigate(to: root.appendingPathComponent("b").path)
        m.saveSession()
        XCTAssertEqual(store.loadSession()?.left.path, PathUtil.normalize(root.appendingPathComponent("b").path))
    }

    func testLaunchArgumentsWinAndDisableSaving() async throws {
        let store = ConnectionStore(directory: dir)
        try store.saveSession(sample())
        let m = AppModel(store: store, launch: LaunchOptions(leftPath: root.path, rightPath: nil))
        await m.start()
        XCTAssertEqual(m.left.path, PathUtil.normalize(root.path))
        XCTAssertEqual(m.right.path, NSHomeDirectory())
        m.saveSession()
        XCTAssertEqual(store.loadSession(), sample(), "a scripted launch must not overwrite the session")
    }

    func testMissingFolderFallsBackToHome() async throws {
        let store = ConnectionStore(directory: dir)
        var s = sample()
        s.left.path = root.appendingPathComponent("gone").path
        try store.saveSession(s)
        let m = AppModel(store: store, launch: LaunchOptions())
        await m.start()
        XCTAssertEqual(m.left.path, NSHomeDirectory())
        XCTAssertNil(m.left.loadError)
    }

    func testRestorePlan() {
        let c = SavedConnection(name: "box", host: "h", user: "u", port: 2222, initialPath: nil, hasPassword: false)
        func pane(_ endpoint: String) -> PaneSession {
            PaneSession(path: "/srv", endpoint: endpoint, sortColumn: .name, ascending: true, showHidden: false)
        }
        XCTAssertEqual(RestorePlan.make(pane("local"), saved: [c], sshHosts: ["web"]), .local("/srv"))
        XCTAssertEqual(RestorePlan.make(pane(c.endpointID), saved: [c], sshHosts: []), .saved(c, "/srv"))
        let alias = SSHProvider.endpointID(for: SSHConnectionInfo(host: "web"))
        XCTAssertEqual(RestorePlan.make(pane(alias), saved: [c], sshHosts: ["web"]), .sshHost("web", "/srv"))
        // Unknown endpoint (an unsaved ad-hoc connection, a removed one): local home.
        XCTAssertEqual(RestorePlan.make(pane("ssh://x@y:22"), saved: [c], sshHosts: ["web"]), .localHome)
    }
}
