import XCTest
@testable import DualCommander

/// USE-10: drag and drop between panes and with Finder.
@MainActor
final class DragDropTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dcmd-dnd-\(UUID().uuidString)")
        for d in ["src/dir/sub", "dst"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try write("src/a.txt", "a")
        try write("src/dir/in.txt", "in")
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func path(_ rel: String) -> String { root.appendingPathComponent(rel).path }
    private func url(_ rel: String) -> URL { root.appendingPathComponent(rel) }
    private func write(_ rel: String, _ text: String) throws { try text.write(toFile: path(rel), atomically: true, encoding: .utf8) }
    private func read(_ rel: String) -> String? { try? String(contentsOfFile: path(rel), encoding: .utf8) }

    private func model(left: String = "src", right: String = "dst") async -> AppModel {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: path(left))
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: path(right))
        m.active = .left
        return m
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<400 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    func testFinderDropCopiesIntoThePaneFolder() async throws {
        let m = await model()
        XCTAssertTrue(m.dropLocalFiles([url("src/a.txt"), url("src/dir")], on: .right, move: false))
        await waitIdle(m)
        XCTAssertEqual(read("dst/a.txt"), "a")
        XCTAssertEqual(read("dst/dir/in.txt"), "in")
        XCTAssertEqual(read("src/a.txt"), "a", "copy keeps the source")
        XCTAssertTrue(m.right.items.contains { $0.name == "a.txt" }, "the target pane shows the new files")
        XCTAssertNil(m.errorMessage)
    }

    func testDropWithMoveRemovesTheSource() async throws {
        let m = await model()
        XCTAssertTrue(m.dropLocalFiles([url("src/a.txt")], on: .right, move: true))
        await waitIdle(m)
        XCTAssertEqual(read("dst/a.txt"), "a")
        XCTAssertFalse(fm.fileExists(atPath: path("src/a.txt")))
    }

    func testDropOntoTheFolderItCameFromIsIgnored() async throws {
        let m = await model()
        XCTAssertFalse(m.dropLocalFiles([url("src/a.txt")], on: .left, move: false))
        await waitIdle(m)
        XCTAssertNil(m.errorMessage, "dragging inside one pane is a no-op, not an error")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("src")).sorted(), ["a.txt", "dir"])
    }

    func testDropOntoTheFolderThroughASymlinkedPathIsIgnored() async throws {
        // /tmp vs /private/tmp: Finder reports resolved paths.
        let link = root.appendingPathComponent("srclink")
        try fm.createSymbolicLink(at: link, withDestinationURL: url("src"))
        let m = await model(left: "srclink")
        XCTAssertFalse(m.dropLocalFiles([url("src/a.txt")], on: .left, move: false))
        await waitIdle(m)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("src")).sorted(), ["a.txt", "dir"])
    }

    func testDropOfAFolderIntoItselfIsRefused() async throws {
        let m = await model(right: "src/dir/sub")
        XCTAssertFalse(m.dropLocalFiles([url("src/dir")], on: .right, move: false))
        XCTAssertNotNil(m.errorMessage)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("src/dir/sub")), [])
    }

    func testNonFileURLsAndVanishedFilesAreSkipped() async throws {
        let m = await model()
        XCTAssertFalse(m.dropLocalFiles([URL(string: "https://example.com/x")!, url("src/gone.txt")], on: .right, move: false))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("dst")), [])
    }

    func testDropFromTheOtherPaneUsesItsProviderAndItems() async throws {
        let m = await model()
        let payload = PaneDragPayload(side: .left, endpoint: m.left.provider.endpointID, path: path("src/a.txt"))
        XCTAssertTrue(m.dropFromPane([payload], on: .right, move: false))
        await waitIdle(m)
        XCTAssertEqual(read("dst/a.txt"), "a")
    }

    func testPaneDropIsRefusedWhenTheSourcePaneChanged() async throws {
        let m = await model()
        // The source pane now shows another endpoint than when the drag began.
        let stale = PaneDragPayload(side: .left, endpoint: "ssh://u@h:22", path: path("src/a.txt"))
        XCTAssertFalse(m.dropFromPane([stale], on: .right, move: false))
        // Its own pane: nothing to do.
        let own = PaneDragPayload(side: .right, endpoint: m.right.provider.endpointID, path: path("dst/x"))
        XCTAssertFalse(m.dropFromPane([own], on: .right, move: false))
        await waitIdle(m)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: path("dst")), [])
    }

    func testItemProvidersRoundTrip() async throws {
        let local = FileItem(name: "a.txt", path: path("src/a.txt"), isDirectory: false)
        let remote = FileItem(name: "r.txt", path: "/srv/r.txt", isDirectory: false)
        let providers = [
            DragDrop.provider(for: local, side: .left, endpoint: "local", isRemote: false),
            DragDrop.provider(for: remote, side: .right, endpoint: "ssh://u@h:22", isRemote: true),
        ]
        let got = await DragDrop.collect(providers)
        XCTAssertEqual(got.urls.map { PathUtil.normalize($0.path) }, [PathUtil.normalize(path("src/a.txt"))])
        XCTAssertEqual(got.payloads, [PaneDragPayload(side: .right, endpoint: "ssh://u@h:22", path: "/srv/r.txt")])
    }

    func testLocalItemAtPath() throws {
        let item = try XCTUnwrap(LocalProvider.item(atPath: path("src/dir")))
        XCTAssertEqual(item.name, "dir")
        XCTAssertTrue(item.isDirectory)
        XCTAssertNil(LocalProvider.item(atPath: path("src/none")))
    }
}
