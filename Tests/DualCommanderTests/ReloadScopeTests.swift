import XCTest
@testable import DualCommander

/// PERF-6: after an operation only the panes that show touched folders reload.
final class ReloadScopeTests: XCTestCase {
    func testListingTouchMatchesOnlyThatFolderOnThatEndpoint() {
        let t = [PaneTouch.listing("local", "/a/b")]
        XCTAssertTrue(PaneTouch.affects(t, endpoint: "local", path: "/a/b"))
        XCTAssertTrue(PaneTouch.affects(t, endpoint: "local", path: "/a/b/"), "normalized")
        XCTAssertFalse(PaneTouch.affects(t, endpoint: "local", path: "/a/b/c"), "subfolder unchanged")
        XCTAssertFalse(PaneTouch.affects(t, endpoint: "local", path: "/a"))
        XCTAssertFalse(PaneTouch.affects(t, endpoint: "ssh://h", path: "/a/b"), "other endpoint")
    }

    func testTreeTouchMatchesTheFolderAndEverythingInside() {
        let t = [PaneTouch.tree("ssh://h", "/srv/x")]
        XCTAssertTrue(PaneTouch.affects(t, endpoint: "ssh://h", path: "/srv/x"))
        XCTAssertTrue(PaneTouch.affects(t, endpoint: "ssh://h", path: "/srv/x/y/z"))
        XCTAssertFalse(PaneTouch.affects(t, endpoint: "ssh://h", path: "/srv/xy"), "prefix is not a parent")
        XCTAssertFalse(PaneTouch.affects(t, endpoint: "ssh://h", path: "/srv"))
    }

    func testOperationScopes() {
        let item = FileItem(name: "f", path: "/src/f", isDirectory: true)
        let copy = PaneTouch.transfer([item], from: "local", to: "ssh://h", destinationDir: "/dst", move: false, replaced: [])
        XCTAssertTrue(PaneTouch.affects(copy, endpoint: "ssh://h", path: "/dst"))
        XCTAssertFalse(PaneTouch.affects(copy, endpoint: "local", path: "/src"), "a copy leaves the source listing alone")

        let move = PaneTouch.transfer([item], from: "local", to: "ssh://h", destinationDir: "/dst", move: true, replaced: ["f"])
        XCTAssertTrue(PaneTouch.affects(move, endpoint: "local", path: "/src"))
        XCTAssertTrue(PaneTouch.affects(move, endpoint: "local", path: "/src/f/deep"), "pane inside the moved tree")
        XCTAssertTrue(PaneTouch.affects(move, endpoint: "ssh://h", path: "/dst/f/old"), "pane inside a replaced tree")

        let del = PaneTouch.removal(["/a/b", "/c/d"], on: "local")
        XCTAssertTrue(PaneTouch.affects(del, endpoint: "local", path: "/a"))
        XCTAssertTrue(PaneTouch.affects(del, endpoint: "local", path: "/c"))
        XCTAssertTrue(PaneTouch.affects(del, endpoint: "local", path: "/a/b/x"))
        XCTAssertFalse(PaneTouch.affects(del, endpoint: "local", path: "/a/z"))
    }
}
