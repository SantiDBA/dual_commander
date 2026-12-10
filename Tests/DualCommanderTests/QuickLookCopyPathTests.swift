import AppKit
import XCTest
@testable import DualCommander

/// USE-11: Quick Look (⌘Y) and Copy Path (⌥⌘C).
@MainActor
final class QuickLookCopyPathTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var board: NSPasteboard!

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-ql-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "aaa".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "bbbbbbbb".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        board = NSPasteboard(name: .init("dcmd-test-\(UUID().uuidString)"))
    }

    override func tearDown() async throws {
        board?.releaseGlobally()
        try? fm.removeItem(at: root)
    }

    private func p(_ rel: String) -> String { root.appendingPathComponent(rel).path }

    private func localModel() async -> AppModel {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        return m
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<1000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    // MARK: Copy Path

    func testCopyPathPutsTheSelectedPathsOnThePasteboard() async {
        let m = await localModel()
        m.left.selection = [p("b.txt"), p("a.txt")]
        XCTAssertTrue(m.copyPaths(to: board))
        XCTAssertEqual(board.string(forType: .string), "\(p("a.txt"))\n\(p("b.txt"))", "listing order, one per line")
    }

    func testCopyPathPrefersMarksAndSkipsTheParentEntry() async {
        let m = await localModel()
        m.left.selection = [FileItem.parentEntry(of: root.path).id, p("a.txt")]
        m.left.mark(matching: "sub", true)
        XCTAssertTrue(m.copyPaths(to: board))
        XCTAssertEqual(board.string(forType: .string), p("sub"))
    }

    func testCopyPathWithNothingSelectedLeavesThePasteboard() async {
        let m = await localModel()
        board.clearContents()
        board.setString("before", forType: .string)
        XCTAssertFalse(m.copyPaths(to: board))
        XCTAssertEqual(board.string(forType: .string), "before")
    }

    func testCopyPathForExplicitItems() async {
        let m = await localModel()
        let item = try! XCTUnwrap(m.left.item(withID: p("b.txt")))
        XCTAssertTrue(m.copyPaths([item], to: board))
        XCTAssertEqual(board.string(forType: .string), p("b.txt"))
    }

    // MARK: Quick Look

    func testQuickLookPreviewsTheLocalSelectionAndTogglesOff() async {
        let m = await localModel()
        m.left.selection = [p("a.txt"), p("sub")]
        m.toggleQuickLook()
        let ql = m.quickLook
        XCTAssertEqual(ql?.urls.map(\.path), [p("sub"), p("a.txt")], "local folders preview too (Finder does)")
        XCTAssertEqual(ql?.current, ql?.urls.first)
        m.toggleQuickLook()
        XCTAssertNil(m.quickLook)
    }

    func testQuickLookWithNothingSelectedDoesNothing() async {
        let m = await localModel()
        m.toggleQuickLook()
        XCTAssertNil(m.quickLook)
        XCTAssertNil(m.errorMessage)
    }

    func testRemoteQuickLookDownloadsQuarantinedCopiesOfSmallFiles() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let m = AppModel()
        let ssh = TestSSH.provider(port: port)
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        m.active = .right
        m.quickLookMaxRemoteBytes = 5   // b.txt (8 bytes) is too big
        m.right.markAll()
        m.toggleQuickLook()
        await waitIdle(m)
        let urls = try XCTUnwrap(m.quickLook?.urls)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a.txt"], "folders and large files are skipped")
        let local = try XCTUnwrap(urls.first)
        XCTAssertNotEqual(local.path, p("a.txt"), "a downloaded copy, not the remote path")
        XCTAssertTrue(local.path.contains("DualCommander-open-"))
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "aaa")
        XCTAssertGreaterThan(getxattr(local.path, Quarantine.attribute, nil, 0, 0, XATTR_NOFOLLOW), 0)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }

    func testRemoteQuickLookOfOnlyFoldersExplains() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let m = AppModel()
        let ssh = TestSSH.provider(port: port)
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        m.active = .right
        m.right.selection = [p("sub")]
        m.toggleQuickLook()
        await waitIdle(m)
        XCTAssertNil(m.quickLook)
        XCTAssertNotNil(m.errorMessage)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }
}
