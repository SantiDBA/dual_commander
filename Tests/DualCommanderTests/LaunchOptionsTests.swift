import XCTest
@testable import DualCommander

final class LaunchOptionsTests: XCTestCase {
    func testPanePathsFromArguments() {
        XCTAssertEqual(LaunchOptions(arguments: ["app", "--left", "/tmp/a/", "--right", "/tmp//b"]),
                       LaunchOptions(leftPath: "/tmp/a", rightPath: "/tmp/b"))
        XCTAssertEqual(LaunchOptions(arguments: ["app", "-NSDocumentRevisionsDebugMode", "YES", "--right", "/x"]),
                       LaunchOptions(rightPath: "/x"), "unknown arguments are skipped")
        XCTAssertEqual(LaunchOptions(arguments: ["app", "--left", "relative", "--right"]), LaunchOptions(),
                       "relative or missing paths are ignored")
    }
}
