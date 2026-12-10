import XCTest
@testable import DualCommander

@MainActor
final class AutoRefreshTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func names(_ p: PaneModel) -> Set<String> { Set(p.items.filter { !$0.isParent }.map(\.name)) }

    /// Polls until `cond` holds or `seconds` pass.
    private func eventually(_ seconds: Double = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return cond()
    }

    func testWatcherFiresForChangesInTheFolder() async throws {
        var fired = 0
        let w = try XCTUnwrap(DirectoryWatcher(path: root.path, latency: 0.05) { fired += 1 })
        XCTAssertEqual(w.path, PathUtil.normalize(root.path))
        try Data("x".utf8).write(to: root.appendingPathComponent("new.txt"))
        let ok = await eventually { fired > 0 }
        XCTAssertTrue(ok)
    }

    func testWatcherIgnoresChangesInSubfolders() async throws {
        var fired = 0
        let w = try XCTUnwrap(DirectoryWatcher(path: root.path, latency: 0.05) { fired += 1 })
        try await Task.sleep(nanoseconds: 300_000_000)   // let the stream start
        fired = 0
        try Data("x".utf8).write(to: root.appendingPathComponent("sub/deep.txt"))
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(fired, 0)
        _ = w
    }

    func testLocalPaneShowsExternalChangesAndKeepsSelection() async throws {
        try Data("a".utf8).write(to: root.appendingPathComponent("keep.txt"))
        let p = PaneModel(side: .left)
        p.autoRefresh = true
        await p.navigate(to: root.path)
        let keep = PathUtil.join(PathUtil.normalize(root.path), "keep.txt")
        p.selection = [keep]
        try Data("b".utf8).write(to: root.appendingPathComponent("added.txt"))
        let added = await eventually { self.names(p).contains("added.txt") }
        XCTAssertTrue(added)
        XCTAssertEqual(p.selection, [keep])
        try FileManager.default.removeItem(at: root.appendingPathComponent("added.txt"))
        let removed = await eventually { !self.names(p).contains("added.txt") }
        XCTAssertTrue(removed)
    }

    func testWatcherFollowsNavigationAndStopsWhenOff() async throws {
        let p = PaneModel(side: .left)
        p.autoRefresh = true
        await p.navigate(to: root.path)
        XCTAssertEqual(p.watchedPath, PathUtil.normalize(root.path))
        await p.navigate(to: root.appendingPathComponent("sub").path)
        XCTAssertEqual(p.watchedPath, PathUtil.normalize(root.appendingPathComponent("sub").path))
        p.autoRefresh = false
        XCTAssertNil(p.watchedPath)
    }

    func testRemotePaneIsNotWatched() async {
        let p = PaneModel(side: .left)
        p.autoRefresh = true
        await p.setProvider(FakeProvider(endpointID: "ssh://x", isRemote: true), home: "/h", initialPath: nil)
        XCTAssertNil(p.watchedPath)
    }

    func testRefreshIfIdleNeverCancelsANavigation() async {
        let fake = FakeProvider()
        let p = PaneModel(side: .left)
        await p.setProvider(fake, home: "/a", initialPath: nil)
        fake.hold("/b")
        let nav = Task { await p.navigate(to: "/b") }
        await fake.waitForListing("/b")
        await p.refreshIfIdle()          // a watcher event while /b is loading
        fake.release("/b")
        await nav.value
        XCTAssertEqual(p.path, "/b")
    }

    func testActivationRefreshesOnlyRemotePanes() async {
        let m = AppModel()
        let remote = FakeProvider(endpointID: "ssh://r", isRemote: true)
        let local = FakeProvider(endpointID: "fake-local")
        await m.left.setProvider(remote, home: "/r", initialPath: nil)
        await m.right.setProvider(local, home: "/l", initialPath: nil)
        let before = (remote.listed.count, local.listed.count)
        await m.refreshRemotePanes()
        XCTAssertEqual(remote.listed.count, before.0 + 1)
        XCTAssertEqual(local.listed.count, before.1)
    }
}
