import XCTest
@testable import DualCommander

/// USE-7: the path bar shows one clickable component per folder.
final class BreadcrumbTests: XCTestCase {
    private func crumbs(_ path: String, home: String = "/Users/me") -> [String] {
        PathUtil.breadcrumbs(path, home: home).map { "\($0.name)=\($0.path)" }
    }

    func testRootAndAbsolutePaths() {
        XCTAssertEqual(crumbs("/"), ["/=/"])
        XCTAssertEqual(crumbs("/usr/local/bin"), ["/=/", "usr=/usr", "local=/usr/local", "bin=/usr/local/bin"])
    }

    func testHomeIsShownAsTilde() {
        XCTAssertEqual(crumbs("/Users/me"), ["~=/Users/me"])
        XCTAssertEqual(crumbs("/Users/me/Documents/x"), ["~=/Users/me", "Documents=/Users/me/Documents",
                                                         "x=/Users/me/Documents/x"])
        XCTAssertEqual(crumbs("/Users/meow"), ["/=/", "Users=/Users", "meow=/Users/meow"],
                       "a sibling with the same prefix is not home")
        XCTAssertEqual(crumbs("/Users"), ["/=/", "Users=/Users"], "home's parent is shown in full")
    }

    func testRootHomeAndMessyPaths() {
        XCTAssertEqual(crumbs("/etc", home: "/"), ["/=/", "etc=/etc"], "a root home is not abbreviated")
        XCTAssertEqual(crumbs("//a/./b/../c/"), ["/=/", "a=/a", "c=/a/c"])
    }
}
