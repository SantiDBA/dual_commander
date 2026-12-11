import XCTest
@testable import DualCommander

/// USE-14: the delete confirmation says how many files and folders a recursive delete
/// removes and how much data that is.
@MainActor
final class DeleteSummaryTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-delsum-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root.appendingPathComponent("x/sub"), withIntermediateDirectories: true)
        try "aaa".write(to: root.appendingPathComponent("x/a.txt"), atomically: true, encoding: .utf8)
        try "bbbbb".write(to: root.appendingPathComponent("x/sub/b.txt"), atomically: true, encoding: .utf8)
        try "cc".write(to: root.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        // A symlink counts as one entry of size 0 and is never followed.
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("x/link").path, withDestinationPath: "/usr")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("toplink").path,
                                  withDestinationPath: root.appendingPathComponent("x").path)
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { root.appendingPathComponent(rel).path }

    /// x (a.txt, link, sub/b.txt) + c.txt → 4 files, 2 folders, 3 + 5 + 2 bytes.
    private let expected = TreeSummary(files: 4, folders: 2, bytes: 10)

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    private func waitSummary(_ m: AppModel) async {
        for _ in 0..<1000 where m.deleteSummary == .counting { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testLocalTreeSummaryCountsWithoutFollowingSymlinks() {
        XCTAssertEqual(LocalCopier.treeSummary([p("x"), p("c.txt")]), expected)
        XCTAssertEqual(LocalCopier.treeSummary([p("toplink")]), TreeSummary(files: 1, folders: 0, bytes: 0))
        XCTAssertEqual(LocalCopier.treeSummary([p("missing")]), TreeSummary())
    }

    func testRemoteTreeSummaryMatchesLocal() async throws {
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        let got = try await ssh.treeSummary([p("x"), p("c.txt")])
        XCTAssertEqual(got, expected)
        let link = try await ssh.treeSummary([p("toplink")])
        XCTAssertEqual(link, TreeSummary(files: 1, folders: 0, bytes: 0))
        let odd = try await ssh.treeSummary([p("x/sub"), p("it's here")])
        XCTAssertEqual(odd, TreeSummary(files: 1, folders: 1, bytes: 5), "quoted paths; a missing one adds nothing")
        await ssh.close()
    }

    func testSummaryText() {
        XCTAssertEqual(TreeSummary(files: 1, folders: 0, bytes: 3).text,
                       "1 file, \(ByteCountFormatter.string(fromByteCount: 3, countStyle: .file))")
        XCTAssertEqual(TreeSummary(files: 1234, folders: 1, bytes: 2_000_000).text,
                       "\(NumberFormatter.localizedString(from: 1234, number: .decimal)) files in 1 folder, \(ByteCountFormatter.string(fromByteCount: 2_000_000, countStyle: .file))")
        XCTAssertEqual(TreeSummary(files: 0, folders: 3, bytes: 0).text,
                       "0 files in 3 folders, \(ByteCountFormatter.string(fromByteCount: 0, countStyle: .file))")
    }

    func testConfirmationShowsCountingThenTheTotals() async {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        m.left.selection = [p("x"), p("c.txt")]
        m.requestDelete()
        XCTAssertTrue(m.showDeleteConfirm)
        if m.deleteSummary == .counting { XCTAssertTrue(m.deleteMessage.contains("Counting…"), m.deleteMessage) }
        await waitSummary(m)
        XCTAssertEqual(m.deleteSummary, .done(expected))
        XCTAssertTrue(m.deleteMessage.contains("In total: \(expected.text)."), m.deleteMessage)
        m.cancelDelete()
        XCTAssertTrue(m.deleteCandidates.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: p("x/a.txt")), "cancel deletes nothing")
    }

    func testRemoteConfirmationShowsTheTotals() async throws {
        let m = AppModel()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: root.path)
        m.active = .right
        m.right.selection = [p("x"), p("c.txt")]
        m.requestDelete()
        await waitSummary(m)
        XCTAssertEqual(m.deleteSummary, .done(expected))
        XCTAssertTrue(m.deleteMessage.contains("permanently"), m.deleteMessage)
        m.cancelDelete()
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }

    func testAStaleSummaryDoesNotReplaceANewerRequest() async {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        m.left.selection = [p("x")]
        m.requestDelete()
        m.cancelDelete()
        m.left.selection = [p("c.txt")]
        m.requestDelete()
        await waitSummary(m)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(m.deleteSummary, .done(TreeSummary(files: 1, folders: 0, bytes: 2)))
        m.cancelDelete()
    }

    func testConfirmingStillDeletesAndClearsTheSummary() async {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        m.left.selection = [p("c.txt")]
        m.requestDelete()
        m.confirmDelete(toTrash: false)
        for _ in 0..<1000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(fm.fileExists(atPath: p("c.txt")))
        XCTAssertEqual(m.deleteSummary, .counting, "reset for the next request")
    }

    /// Found driving the app: an `.alert` freezes its message at presentation, so the total
    /// never replaced "Counting…". The confirmation must stay a view that observes the model.
    func testConfirmationIsNotAFrozenAlert() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/DualCommander/Views").standardized
        let content = try String(contentsOf: views.appendingPathComponent("ContentView.swift"), encoding: .utf8)
        XCTAssertFalse(content.contains(".alert(model.deleteTitle"))
        XCTAssertTrue(content.contains("DeleteConfirmSheet()"))
        let sheet = try String(contentsOf: views.appendingPathComponent("DeleteConfirmSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("model.deleteMessage"))
    }
}
