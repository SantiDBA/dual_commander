import XCTest
@testable import DualCommander

/// USE-3: one failing item does not stop the rest; failures are listed with Retry.
@MainActor
final class OperationReportTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dcmd-report-\(UUID().uuidString)")
        for d in ["src", "dst"] { try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
    }

    override func tearDown() async throws {
        // Restore permissions so the folder can be removed.
        if let e = fm.enumerator(atPath: root.path) {
            for case let rel as String in e { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(rel).path) }
        }
        try? fm.removeItem(at: root)
    }

    private func path(_ rel: String) -> String { root.appendingPathComponent(rel).path }
    private func write(_ rel: String, _ text: String) throws { try text.write(toFile: path(rel), atomically: true, encoding: .utf8) }
    private func read(_ rel: String) -> String? { try? String(contentsOfFile: path(rel), encoding: .utf8) }
    private func chmod(_ rel: String, _ mode: Int) throws { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path(rel)) }

    private func model() async -> AppModel {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: path("src"))
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: path("dst"))
        m.active = .left
        m.left.markAll()
        return m
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<400 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    /// Found driving the app: the progress ticker woke from its cancelled sleep and wrote the
    /// snapshot back after the job had cleared it, leaving "5 KB of 5 KB" + Cancel on screen.
    func testProgressBarClearsAfterACopy() async throws {
        try fm.createDirectory(atPath: path("src/docs"), withIntermediateDirectories: true)
        try write("src/docs/big.txt", String(repeating: "x", count: 5000))
        let m = await model()
        m.copySelection()
        await waitIdle(m)
        try await Task.sleep(nanoseconds: 600_000_000) // longer than one ticker period
        XCTAssertEqual(read("dst/docs/big.txt")?.count, 5000)
        XCTAssertNil(m.transfer, "the progress bar must not come back after the job ends")
    }

    func testCopyContinuesPastAFailureAndRetries() async throws {
        // An unreadable folder: its contents cannot be listed. (An unreadable file would
        // still copy, because an APFS clone only needs metadata.)
        try fm.createDirectory(atPath: path("src/a"), withIntermediateDirectories: true)
        try write("src/a/in.txt", "a")
        try chmod("src/a", 0o000)
        try write("src/b.txt", "b"); try write("src/c.txt", "c")
        let m = await model()
        m.copySelection()
        await waitIdle(m)
        XCTAssertEqual(read("dst/b.txt"), "b", "items after the failure are still copied")
        XCTAssertEqual(read("dst/c.txt"), "c")
        XCTAssertNil(m.errorMessage, "per-item failures go to the report, not the error alert")
        let report = try XCTUnwrap(m.report)
        XCTAssertEqual(report.failures.map(\.name), ["a"])
        XCTAssertEqual(report.succeeded, 2)

        try chmod("src/a", 0o755)
        XCTAssertFalse(fm.fileExists(atPath: path("dst/a")), "a failed copy leaves no partial folder")
        m.retryFailed()
        XCTAssertNil(m.report)
        await waitIdle(m)
        XCTAssertEqual(read("dst/a/in.txt"), "a", "retry copies only what failed")
        XCTAssertNil(m.report)
        XCTAssertNil(m.errorMessage)
    }

    func testDeleteRemovesWhatItCanAndListsTheRest() async throws {
        try write("src/x.txt", "x")
        try fm.createDirectory(atPath: path("src/locked"), withIntermediateDirectories: true)
        try write("src/locked/inner.txt", "i")
        try chmod("src/locked", 0o555)   // its child cannot be removed
        try write("src/z.txt", "z")
        let m = await model()
        m.requestDelete()
        m.confirmDelete(toTrash: false)  // permanent: keeps the real Trash out of it
        await waitIdle(m)
        XCTAssertFalse(fm.fileExists(atPath: path("src/x.txt")))
        XCTAssertFalse(fm.fileExists(atPath: path("src/z.txt")), "paths after the failure are still deleted")
        XCTAssertEqual(m.report?.failures.map(\.name), ["locked"])
        XCTAssertNil(m.errorMessage)
        m.dismissReport()
        XCTAssertNil(m.report)
    }

    func testCleanRunHasNoReport() async throws {
        try write("src/a.txt", "a")
        let m = await model()
        m.copySelection()
        await waitIdle(m)
        XCTAssertEqual(read("dst/a.txt"), "a")
        XCTAssertNil(m.report)
    }
}
