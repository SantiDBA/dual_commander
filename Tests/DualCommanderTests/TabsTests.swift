import XCTest
@testable import DualCommander

/// FEAT-1: several tabs per pane.
@MainActor
final class TabsTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var storeDir: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        base = URL(fileURLWithPath: "/tmp/dcmd-tabs-\(UUID().uuidString.prefix(8))")
        root = base.appendingPathComponent("tree")
        storeDir = base.appendingPathComponent("store")
        for d in ["a", "b", "c"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try "x".write(to: root.appendingPathComponent("a/x.txt"), atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws { try? fm.removeItem(at: base) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }

    private func model() async -> AppModel {
        let m = AppModel(store: ConnectionStore(directory: storeDir), launch: LaunchOptions())
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: p("a"))
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: p("b"))
        m.active = .left
        return m
    }

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<1000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testOnePaneStartsWithOneTab() async {
        let m = await model()
        XCTAssertEqual(m.tabs(.left).count, 1)
        XCTAssertTrue(m.tabs(.left).first === m.left)
        XCTAssertEqual(m.tabIndex(.left), 0)
        XCTAssertFalse(m.closeTab(side: .left), "the last tab of a pane cannot be closed")
        XCTAssertEqual(m.tabs(.left).count, 1)
    }

    func testNewTabOpensOnTheSameFolderAndBecomesCurrent() async {
        let m = await model()
        let first = m.left
        first.applySession(sortColumn: .size, ascending: false, showHidden: true)
        first.selection = [p("a/x.txt")]
        await m.newTab(side: .left)
        XCTAssertEqual(m.tabs(.left).count, 2)
        XCTAssertEqual(m.tabIndex(.left), 1)
        XCTAssertFalse(m.left === first)
        XCTAssertEqual(m.left.path, p("a"))
        XCTAssertTrue(m.left.items.contains { $0.name == "x.txt" })
        XCTAssertEqual(m.left.session.sortColumn, .size, "a new tab copies sort and hidden")
        XCTAssertTrue(m.left.showHidden)
        XCTAssertEqual(m.active, .left)

        await m.left.navigate(to: p("c"))
        m.selectTab(side: .left, index: 0)
        XCTAssertTrue(m.left === first)
        XCTAssertEqual(m.left.path, p("a"), "each tab keeps its own folder")
        XCTAssertEqual(first.selection, [p("a/x.txt")], "and its selection")
        XCTAssertEqual(m.tabs(.right).count, 1, "the other pane is unaffected")
    }

    func testNewTabIsInsertedAfterTheCurrentOneAndCloseSelectsANeighbour() async {
        let m = await model()
        await m.newTab(side: .left)              // [a, a*]
        await m.left.navigate(to: p("b"))        // [a, b*]
        m.selectTab(side: .left, index: 0)
        await m.newTab(side: .left)              // [a, a*, b]
        XCTAssertEqual(m.tabs(.left).map(\.path), [p("a"), p("a"), p("b")])
        XCTAssertEqual(m.tabIndex(.left), 1)
        await m.left.navigate(to: p("c"))        // [a, c*, b]
        XCTAssertTrue(m.closeTab(side: .left))   // [a, b*]
        XCTAssertEqual(m.tabs(.left).map(\.path), [p("a"), p("b")])
        XCTAssertEqual(m.left.path, p("b"), "the tab to the right takes its place")
        XCTAssertTrue(m.closeTab(side: .left))
        XCTAssertEqual(m.left.path, p("a"), "closing the last tab selects the one before")
    }

    func testNextAndPreviousWrapAround() async {
        let m = await model()
        await m.newTab(side: .left)
        await m.newTab(side: .left)
        XCTAssertEqual(m.tabIndex(.left), 2)
        m.nextTab()
        XCTAssertEqual(m.tabIndex(.left), 0)
        m.previousTab()
        XCTAssertEqual(m.tabIndex(.left), 2)
        m.selectTab(side: .left, index: 9)
        XCTAssertEqual(m.tabIndex(.left), 2, "an out-of-range index is ignored")
        m.active = .right
        m.nextTab()
        XCTAssertEqual(m.tabIndex(.right), 0, "one tab: next stays")
        XCTAssertEqual(m.tabIndex(.left), 2, "keys act on the active pane only")
    }

    func testSelectingATabOnTheOtherSideActivatesIt() async {
        let m = await model()
        await m.newTab(side: .right)
        m.active = .left
        m.selectTab(side: .right, index: 0)
        XCTAssertEqual(m.active, .right)
    }

    func testClosingATabStopsItsWatcher() async {
        let m = await model()
        m.left.autoRefresh = true
        await m.newTab(side: .left)
        let tab = m.left
        XCTAssertTrue(tab.autoRefresh, "a new tab watches like the others once the app started")
        XCTAssertNotNil(tab.watchedPath)
        XCTAssertTrue(m.closeTab(side: .left))
        XCTAssertNil(tab.watchedPath)
    }

    func testTabTitles() async {
        let m = await model()
        XCTAssertEqual(m.left.tabTitle, "a")
        await m.left.navigate(to: "/")
        XCTAssertEqual(m.left.tabTitle, "/")
    }

    func testJobsReloadBackgroundTabsOnTheTouchedFolder() async throws {
        let m = await model()
        await m.newTab(side: .right)             // right: [b, b*]
        let background = m.tabs(.right)[0]
        await m.right.navigate(to: p("c"))       // right: [b, c*]
        m.left.selection = [p("a/x.txt")]
        // Copy goes to the current right tab (c); then copy into b through the background tab.
        m.selectTab(side: .right, index: 0)      // right: [b*, c]
        m.active = .left
        m.copySelection()
        await waitIdle(m)
        XCTAssertTrue(background.items.contains { $0.name == "x.txt" })
        let other = m.tabs(.right)[1]
        try "y".write(toFile: p("c/y.txt"), atomically: true, encoding: .utf8)
        m.left.selection = [p("a/x.txt")]
        m.selectTab(side: .right, index: 1)
        m.active = .left
        m.copySelection()
        await waitIdle(m)
        XCTAssertTrue(other.items.contains { $0.name == "x.txt" })
        XCTAssertTrue(background.items.contains { $0.name == "x.txt" })
    }

    func testSessionKeepsTabsAndOldSessionsStillLoad() async throws {
        let store = ConnectionStore(directory: storeDir)
        let m = AppModel(store: store, launch: LaunchOptions())
        await m.start()
        await m.left.navigate(to: p("a"))
        await m.newTab(side: .left)
        await m.left.navigate(to: p("b"))
        await m.newTab(side: .left)
        await m.left.navigate(to: p("c"))
        m.selectTab(side: .left, index: 1)
        m.saveSession()
        let saved = try XCTUnwrap(store.loadSession())
        XCTAssertEqual(saved.left.path, p("b"), "`left` stays the current tab, so older builds read it")
        XCTAssertEqual(saved.leftTabs?.map(\.path), [p("a"), p("b"), p("c")])
        XCTAssertEqual(saved.leftTab, 1)

        let again = AppModel(store: store, launch: LaunchOptions())
        await again.start()
        XCTAssertEqual(again.tabs(.left).map(\.path), [p("a"), p("b"), p("c")])
        XCTAssertEqual(again.tabIndex(.left), 1)
        XCTAssertEqual(again.left.path, p("b"))
        XCTAssertTrue(again.tabs(.left).allSatisfy(\.autoRefresh))

        // A session written before tabs existed.
        let old = """
            {"left":{"path":"\(p("c"))","endpoint":"local","sortColumn":"name","ascending":true,"showHidden":false},
             "right":{"path":"\(p("a"))","endpoint":"local","sortColumn":"name","ascending":true,"showHidden":false},
             "active":"left"}
            """
        try Data(old.utf8).write(to: store.sessionFile)
        let legacy = AppModel(store: store, launch: LaunchOptions())
        await legacy.start()
        XCTAssertEqual(legacy.tabs(.left).map(\.path), [p("c")])
        XCTAssertEqual(legacy.right.path, p("a"))
    }

    func testCloseShortcutClosesATabBeforeTheWindow() async {
        let m = await model()
        XCTAssertFalse(m.closeTabForShortcut(), "one tab: the window closes instead")
        await m.newTab(side: .left)
        XCTAssertTrue(m.closeTabForShortcut())
        XCTAssertEqual(m.tabs(.left).count, 1)
    }

    // MARK: Remote tabs share the connection

    func testRemoteTabsShareTheConnectionUntilTheLastOneCloses() async throws {
        let m = await model()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: p("a"))
        m.active = .right
        await m.newTab(side: .right)
        XCTAssertTrue(m.right.provider as? SSHProvider === ssh, "a new remote tab reuses the connection")
        XCTAssertTrue(m.right.items.contains { $0.name == "x.txt" })

        // Switching one tab to another provider keeps the connection for the other tab.
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: p("b"))
        let alive = await ssh.masterProcessIdentifier
        XCTAssertNotNil(alive, "still used by the first tab")

        // Closing the remote tab while another remote tab exists keeps it too.
        await m.newTab(side: .right)
        m.selectTab(side: .right, index: 0)
        await m.newTab(side: .right)             // right: [ssh, ssh*, local, local]
        XCTAssertTrue(m.closeTab(side: .right))  // right: [ssh, local*, local]
        let stillAlive = await ssh.masterProcessIdentifier
        XCTAssertNotNil(stillAlive)
        await m.tabs(.right)[0].reload()
        XCTAssertNil(m.tabs(.right)[0].loadError)

        // The last tab using it closes it.
        m.selectTab(side: .right, index: 0)
        XCTAssertTrue(m.closeTab(side: .right))
        for _ in 0..<400 where await ssh.masterProcessIdentifier != nil { try await Task.sleep(nanoseconds: 5_000_000) }
        let gone = await ssh.masterProcessIdentifier
        XCTAssertNil(gone)
    }

    func testRestoredRemoteTabsOnTheSameServerShareOneConnection() async throws {
        let store = ConnectionStore(directory: storeDir)
        let conn = SavedConnection(name: "test", host: "127.0.0.1", user: NSUserName(), port: try port(),
                                   initialPath: nil, hasPassword: false)
        var state = SavedState()
        state.connections = [conn]
        try store.save(state)
        let ep = conn.endpointID
        let pane = { (path: String) in
            PaneSession(path: path, endpoint: ep, sortColumn: .name, ascending: true, showHidden: false)
        }
        let local = PaneSession(path: p("a"), endpoint: "local", sortColumn: .name, ascending: true, showHidden: false)
        var s = AppSession(left: local, right: pane(p("b")), active: .left)
        s.rightTabs = [pane(p("a")), pane(p("b"))]
        s.rightTab = 1
        try store.saveSession(s)

        let m = AppModel(store: store, launch: LaunchOptions())
        m.makeSSHProvider = { info, _ in
            SSHProvider(info, knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true })
        }
        await m.start()
        for _ in 0..<2000 where m.jobs.count > 0 || !m.tabs(.right).allSatisfy({ $0.provider.isRemote }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let tabs = m.tabs(.right)
        XCTAssertEqual(tabs.map(\.path), [p("a"), p("b")])
        let a = try XCTUnwrap(tabs[0].provider as? SSHProvider)
        let b = try XCTUnwrap(tabs[1].provider as? SSHProvider)
        XCTAssertTrue(a === b, "one connection for both tabs")
        XCTAssertTrue(m.right === tabs[1])
        for t in m.tabs(.right) { await t.setProvider(LocalProvider(), home: root.path, initialPath: root.path) }
        await a.close()
    }
}
