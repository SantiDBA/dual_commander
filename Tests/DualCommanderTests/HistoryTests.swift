import XCTest
@testable import DualCommander

/// USE-6: each pane has back/forward history (⌘[ / ⌘]).
@MainActor
final class HistoryTests: XCTestCase {
    private var root: String!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-hist-\(UUID().uuidString)").path
        for d in ["a", "b", "c"] { try FileManager.default.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
        root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: root) }

    private func pane() async -> PaneModel {
        let p = PaneModel(side: .left)
        await p.setProvider(LocalProvider(), home: root, initialPath: root)
        return p
    }

    func testBackAndForward() async {
        let p = await pane()
        XCTAssertFalse(p.canGoBack)
        await p.navigate(to: root + "/a")
        await p.navigate(to: root + "/b")
        XCTAssertTrue(p.canGoBack); XCTAssertFalse(p.canGoForward)
        await p.goBack()
        XCTAssertEqual(p.path, root + "/a")
        await p.goBack()
        XCTAssertEqual(p.path, root)
        XCTAssertFalse(p.canGoBack)
        await p.goForward()
        XCTAssertEqual(p.path, root + "/a")
        await p.goForward()
        XCTAssertEqual(p.path, root + "/b")
        XCTAssertFalse(p.canGoForward)
    }

    func testNewNavigationClearsForward() async {
        let p = await pane()
        await p.navigate(to: root + "/a")
        await p.goBack()
        await p.navigate(to: root + "/c")
        XCTAssertFalse(p.canGoForward)
        await p.goBack()
        XCTAssertEqual(p.path, root)
    }

    func testReloadAndFailuresAreNotRecorded() async {
        let p = await pane()
        await p.navigate(to: root + "/a")
        await p.reload()
        await p.navigate(to: root + "/missing")
        XCTAssertNotNil(p.loadError)
        await p.goBack()
        XCTAssertEqual(p.path, root, "one step back skips the reload and the failed path")
    }

    func testBackGoesBackToTheFolderShownWhenLeaving() async {
        let p = await pane()
        await p.navigate(to: root + "/a")
        await p.goUp()
        await p.goBack()
        XCTAssertEqual(p.path, root + "/a", "goUp is a navigation like any other")
    }

    func testProviderSwitchClearsHistory() async {
        let p = await pane()
        await p.navigate(to: root + "/a")
        await p.setProvider(LocalProvider(), home: root, initialPath: root + "/b")
        XCTAssertFalse(p.canGoBack)
        XCTAssertFalse(p.canGoForward)
    }
}
