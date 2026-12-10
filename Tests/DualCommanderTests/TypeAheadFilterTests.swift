import XCTest
@testable import DualCommander

/// USE-5: type-ahead jumps to a name; the quick filter narrows the shown list.
@MainActor
final class TypeAheadFilterTests: XCTestCase {
    private func pane(_ names: [String]) async -> (PaneModel, FakeProvider) {
        let fake = FakeProvider()
        fake.listings["/d"] = names.map { FileItem(name: $0, path: "/d/" + $0, isDirectory: false) }
        fake.listings["/e"] = [FileItem(name: "zeta", path: "/e/zeta", isDirectory: false)]
        let p = PaneModel(side: .left)
        await p.setProvider(fake, home: "/", initialPath: "/d")
        return (p, fake)
    }
    private func shown(_ p: PaneModel) -> [String] { p.items.filter { !$0.isParent }.map(\.name) }

    func testTypingJumpsToTheFirstPrefixMatch() async {
        let (p, _) = await pane(["alpha", "beta", "Bravo", "charlie"])
        let t0 = Date()
        XCTAssertTrue(p.typeAhead("b", at: t0))
        XCTAssertEqual(p.selection, ["/d/beta"])
        XCTAssertTrue(p.typeAhead("R", at: t0.addingTimeInterval(0.3)), "case-insensitive, buffer grows")
        XCTAssertEqual(p.selection, ["/d/Bravo"])
    }

    func testBufferResetsAfterAPause() async {
        let (p, _) = await pane(["alpha", "beta", "charlie"])
        let t0 = Date()
        _ = p.typeAhead("b", at: t0)
        XCTAssertTrue(p.typeAhead("c", at: t0.addingTimeInterval(1.5)), "a pause starts a new search")
        XCTAssertEqual(p.selection, ["/d/charlie"])
    }

    func testNoMatchRestartsWithTheNewCharacterOrKeepsTheCursor() async {
        let (p, _) = await pane(["alpha", "beta", "charlie"])
        let t0 = Date()
        _ = p.typeAhead("a", at: t0)
        XCTAssertTrue(p.typeAhead("c", at: t0.addingTimeInterval(0.2)), "'ac' fails, so 'c' alone is tried")
        XCTAssertEqual(p.selection, ["/d/charlie"])
        XCTAssertFalse(p.typeAhead("q", at: t0.addingTimeInterval(0.4)))
        XCTAssertEqual(p.selection, ["/d/charlie"], "no match leaves the cursor alone")
    }

    func testTypeAheadNeverPicksTheParentEntry() async {
        let (p, _) = await pane(["dots"])
        XCTAssertTrue(p.typeAhead(".", at: Date()) == false)
        XCTAssertTrue(p.selection.isEmpty)
    }

    func testFilterNarrowsTheListAndKeepsTheParent() async {
        let (p, _) = await pane(["report.txt", "Notes.TXT", "image.png"])
        p.filterText = "txt"
        XCTAssertEqual(shown(p), ["Notes.TXT", "report.txt"])
        XCTAssertTrue(p.items.first?.isParent ?? false)
        XCTAssertEqual(p.summary, "2 items (filtered)")
        p.filterText = ""
        XCTAssertEqual(shown(p).count, 3)
    }

    func testFilterDropsHiddenSelectionAndMarksStayOffScreen() async {
        let (p, _) = await pane(["a.txt", "b.png"])
        p.selection = ["/d/b.png"]
        p.filterText = "txt"
        XCTAssertTrue(p.selection.isEmpty, "the cursor cannot sit on a filtered-out row")
        XCTAssertTrue(p.selectedItems.isEmpty, "operations never reach filtered-out items")
    }

    func testFilterClearsOnNavigationButSurvivesReload() async {
        let (p, _) = await pane(["a.txt", "b.png"])
        p.filterText = "txt"
        await p.reload()
        XCTAssertEqual(p.filterText, "txt")
        XCTAssertEqual(shown(p), ["a.txt"])
        await p.navigate(to: "/e")
        XCTAssertEqual(p.filterText, "")
        XCTAssertEqual(shown(p), ["zeta"])
    }

    func testOnlyPrintableNonMarkingKeysStartTypeAhead() {
        for k in ["a", "Z", "7", ".", "_", "é"] { XCTAssertTrue(PaneView.isTypeAheadKey(k), k) }
        for k in [" ", "+", "-", "*", "\t", "\r", "\u{7F}", "\u{F700}", "ab", ""] {
            XCTAssertFalse(PaneView.isTypeAheadKey(k), k.debugDescription)
        }
    }
}
