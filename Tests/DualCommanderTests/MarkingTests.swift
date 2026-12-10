import XCTest
@testable import DualCommander

/// USE-4: Commander-style marks, separate from the table cursor.
@MainActor
final class MarkingTests: XCTestCase {
    private func pane(_ names: [String], dirs: Set<String> = []) async -> PaneModel {
        let fake = FakeProvider()
        fake.listings["/d"] = names.map { FileItem(name: $0, path: "/d/" + $0, isDirectory: dirs.contains($0)) }
        fake.listings["/e"] = [FileItem(name: "z", path: "/e/z", isDirectory: false)]
        let p = PaneModel(side: .left)
        await p.setProvider(fake, home: "/", initialPath: "/d")
        return p
    }
    private func names(_ p: PaneModel) -> [String] { p.selectedItems.map(\.name) }

    func testToggleMarkMarksTheCursorAndMovesDown() async {
        let p = await pane(["a.txt", "b.txt", "c.txt"])
        p.selection = ["/d/a.txt"]
        p.toggleMark()
        XCTAssertEqual(p.selection, ["/d/b.txt"], "cursor moves to the next row")
        p.toggleMark()
        XCTAssertEqual(names(p), ["a.txt", "b.txt"], "marks win over the cursor")
        p.selection = ["/d/a.txt"]
        p.toggleMark()
        XCTAssertEqual(names(p), ["b.txt"], "toggling again unmarks")
    }

    func testParentEntryIsNeverMarked() async {
        let p = await pane(["a"])
        p.selection = [FileItem.parentEntry(of: "/d").id]
        p.toggleMark()
        XCTAssertTrue(p.marked.isEmpty)
        p.markAll()
        p.invertMarks()
        XCTAssertTrue(p.marked.isEmpty)
    }

    func testPatternMarksAreCaseInsensitiveGlobs() async {
        let p = await pane(["a.TXT", "b.txt", "c.log", "sub"], dirs: ["sub"])
        p.mark(matching: "*.txt", true)
        XCTAssertEqual(Set(names(p)), ["a.TXT", "b.txt"])
        p.mark(matching: "a*", false)
        XCTAssertEqual(names(p), ["b.txt"])
        p.mark(matching: "*.txt; *.log", true)
        XCTAssertEqual(Set(names(p)), ["a.TXT", "b.txt", "c.log"], "several patterns separated by ;")
    }

    func testInvertAndMarkAll() async {
        let p = await pane(["a", "b", "c"])
        p.mark(matching: "a", true)
        p.invertMarks()
        XCTAssertEqual(Set(names(p)), ["b", "c"])
        p.markAll()
        XCTAssertEqual(Set(names(p)), ["a", "b", "c"])
        p.clearMarks()
        XCTAssertTrue(p.selectedItems.isEmpty)
    }

    func testMarksSurviveReloadButNotNavigation() async {
        let p = await pane(["a", "b"])
        p.markAll()
        await p.reload()
        XCTAssertEqual(p.marked.count, 2)
        await p.navigate(to: "/e")
        XCTAssertTrue(p.marked.isEmpty)
    }

    func testHiddenItemsDoNotCountAsMarked() async {
        let p = await pane(["a", ".h"])
        p.showHidden = true
        p.markAll()
        p.showHidden = false
        XCTAssertEqual(names(p), ["a"], "operations act only on what is shown")
        XCTAssertTrue(p.summary.hasPrefix("1 of 1 marked"), p.summary)
    }
}
