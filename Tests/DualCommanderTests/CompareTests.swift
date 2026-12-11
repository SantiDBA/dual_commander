import XCTest
@testable import DualCommander

/// FEAT-2: compare the two panes' folders and synchronize them.
@MainActor
final class CompareTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let old = Date(timeIntervalSince1970: 1_700_000_000)
    private var new: Date { old.addingTimeInterval(3600) }

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-compare-\(UUID().uuidString.prefix(8))")
        // L: same.txt, newerL.txt (new), newerR.txt (old), onlyL.txt, clash.txt (3 B), d/inner.txt (new), d/deep/x, onlyLdir/f, .hid
        // R: same.txt, newerL.txt (old), newerR.txt (new), onlyR.txt, clash.txt (5 B), d/inner.txt (old), d/deep/, kind (dir; L file)
        try write("L/same.txt", "same", old); try write("R/same.txt", "same", old)
        try write("L/newerL.txt", "left", new); try write("R/newerL.txt", "r", old)
        try write("L/newerR.txt", "l", old); try write("R/newerR.txt", "right", new)
        try write("L/onlyL.txt", "L", old); try write("R/onlyR.txt", "R", old)
        try write("L/clash.txt", "abc", old); try write("R/clash.txt", "abcde", old)
        try write("L/d/inner.txt", "inner-new", new); try write("R/d/inner.txt", "inner", old)
        try write("L/d/deep/x", "x", old); try fm.createDirectory(atPath: p("R/d/deep"), withIntermediateDirectories: true)
        try write("L/onlyLdir/f", "f", old)
        try write("L/.hid", "h", old)
        try write("L/kind", "file", old); try fm.createDirectory(atPath: p("R/kind"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }

    private func write(_ rel: String, _ text: String, _ date: Date) throws {
        let path = p(rel)
        try fm.createDirectory(atPath: PathUtil.parent(path), withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    private func read(_ rel: String) -> String? { try? String(contentsOfFile: p(rel), encoding: .utf8) }

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    private func model() async -> AppModel {
        let m = AppModel()
        m.replaceToTrash = false
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: p("L"))
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: p("R"))
        m.active = .left
        return m
    }

    private func waitPreview(_ m: AppModel) async {
        for _ in 0..<1000 where m.syncRequest?.preview == .counting { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<2000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func names(_ steps: [SyncStep]) -> [String] {
        steps.map { PathUtil.join($0.destinationDir, $0.item.name).replacingOccurrences(of: root.path + "/", with: "") }.sorted()
    }

    // MARK: Diff

    func testDiffClassifiesByNameSizeAndTime() {
        func f(_ n: String, _ size: Int64, _ t: Date, dir: Bool = false) -> FileItem {
            FileItem(name: n, path: "/x/" + n, isDirectory: dir, size: size, modified: t)
        }
        let left = [FileItem(name: "..", path: "/", isDirectory: true, isParent: true),
                    f("a", 1, old), f("b", 1, new), f("c", 1, old), f("onlyL", 1, old),
                    f("tol", 1, old.addingTimeInterval(1.5)), f("clash", 1, old), f("dir", 0, old, dir: true),
                    f("kind", 1, old)]
        let right = [f("a", 1, old), f("b", 1, old), f("c", 1, new), f("onlyR", 1, old),
                     f("tol", 1, old), f("clash", 2, old), f("dir", 0, new, dir: true), f("kind", 0, old, dir: true)]
        let d = FolderCompare.diff(left, right)
        XCTAssertEqual(d.identical, ["a", "tol"], "times within 2 s are equal")
        XCTAssertEqual(d.leftNewer, ["b"])
        XCTAssertEqual(d.rightNewer, ["c"])
        XCTAssertEqual(d.leftOnly, ["onlyL"])
        XCTAssertEqual(d.rightOnly, ["onlyR"])
        XCTAssertEqual(d.conflicts, ["clash", "kind"])
        XCTAssertEqual(d.commonFolders, ["dir"], "folders on both sides are not ordered by time")
        XCTAssertEqual(d.leftMarks, ["onlyL", "b"])
        XCTAssertEqual(d.rightMarks, ["onlyR", "c"])
        XCTAssertTrue(d.summary.hasPrefix("2 newer or only on the left, 2 newer or only on the right, 2 identical"), d.summary)
    }

    // MARK: Compare marks the panes

    func testCompareMarksWhatEachSideHasNewerOrAlone() async {
        let m = await model()
        m.right.markAll()
        m.compareFolders()
        XCTAssertEqual(Set(m.left.selectedItems.map(\.name)), ["newerL.txt", "onlyL.txt", "onlyLdir"])
        XCTAssertEqual(Set(m.right.selectedItems.map(\.name)), ["newerR.txt", "onlyR.txt"], "old marks are replaced")
        XCTAssertTrue(m.compareMessage?.contains("identical") == true)
        XCTAssertFalse(m.left.selectedItems.contains { $0.name == ".hid" }, "only shown items take part")
    }

    func testCompareThenF5CopiesTheMarkedItems() async {
        let m = await model()
        m.compareFolders()
        m.active = .left
        m.copySelection()                       // newerL.txt asks: answer Replace for all
        for _ in 0..<1000 where m.conflictQuestion == nil && m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        if m.conflictQuestion != nil { m.answerConflict(ConflictAnswer(choice: .replace, applyToAll: true)) }
        await waitIdle(m)
        XCTAssertEqual(read("R/onlyL.txt"), "L")
        XCTAssertEqual(read("R/newerL.txt"), "left")
        XCTAssertEqual(read("R/onlyLdir/f"), "f")
    }

    // MARK: Sync plan

    func testPlanIsRecursiveNeverDeletesAndSkipsConflicts() async throws {
        let plan = try await FolderCompare.plan(left: LocalProvider(), p("L"), right: LocalProvider(), p("R"),
                                                direction: .both, recursive: true, includeHidden: false)
        XCTAssertEqual(names(plan.toRight), ["R/d/deep/x", "R/d/inner.txt", "R/newerL.txt", "R/onlyL.txt", "R/onlyLdir"])
        XCTAssertEqual(plan.toRight.filter(\.replace).map(\.item.name).sorted(), ["inner.txt", "newerL.txt"])
        XCTAssertEqual(names(plan.toLeft), ["L/newerR.txt", "L/onlyR.txt"])
        XCTAssertEqual(plan.conflicts.sorted(), ["clash.txt", "kind"])

        let flat = try await FolderCompare.plan(left: LocalProvider(), p("L"), right: LocalProvider(), p("R"),
                                                direction: .leftToRight, recursive: false, includeHidden: true)
        XCTAssertEqual(names(flat.toRight), ["R/.hid", "R/newerL.txt", "R/onlyL.txt", "R/onlyLdir"])
        XCTAssertTrue(flat.toLeft.isEmpty, "one way copies nothing back")
    }

    // MARK: Sync through the model

    func testSyncBothWaysLeavesTheFoldersInSync() async throws {
        let m = await model()
        m.requestSync()
        XCTAssertNotNil(m.syncRequest)
        await waitPreview(m)
        guard case .ready(let plan) = m.syncRequest?.preview else { return XCTFail("no preview") }
        XCTAssertEqual(plan.toRight.count, 5)
        XCTAssertTrue(plan.summary.contains("Copy 5 item(s) (2 replacing older) to the right."), plan.summary)
        m.confirmSync()
        XCTAssertNil(m.syncRequest)
        await waitIdle(m)
        XCTAssertNil(m.report, m.report?.failures.map(\.message).joined() ?? "")
        XCTAssertEqual(read("R/newerL.txt"), "left")
        XCTAssertEqual(read("R/d/inner.txt"), "inner-new")
        XCTAssertEqual(read("R/d/deep/x"), "x")
        XCTAssertEqual(read("L/newerR.txt"), "right")
        XCTAssertEqual(read("L/onlyR.txt"), "R")
        XCTAssertEqual(read("L/clash.txt"), "abc", "conflicts are left alone")
        XCTAssertEqual(read("R/clash.txt"), "abcde")
        XCTAssertNil(read("R/.hid"), "hidden items follow the pane setting")
        XCTAssertTrue(m.right.items.contains { $0.name == "onlyL.txt" }, "panes reload")

        let again = try await FolderCompare.plan(left: LocalProvider(), p("L"), right: LocalProvider(), p("R"),
                                                 direction: .both, recursive: true, includeHidden: false)
        XCTAssertTrue(again.isEmpty, "copies keep their times, so a second sync has nothing to do")
    }

    func testChangingOptionsRecomputesThePreviewAndCancelDoesNothing() async {
        let m = await model()
        m.requestSync()
        m.setSyncOptions(direction: .rightToLeft, recursive: false)
        await waitPreview(m)
        guard case .ready(let plan) = m.syncRequest?.preview else { return XCTFail("no preview") }
        XCTAssertTrue(plan.toRight.isEmpty)
        XCTAssertEqual(plan.toLeft.count, 2)
        m.cancelSync()
        XCTAssertNil(m.syncRequest)
        await waitIdle(m)
        XCTAssertNil(read("L/onlyR.txt"))
    }

    func testSyncRefusesTheSameOrANestedFolder() async {
        let m = await model()
        await m.right.navigate(to: p("L"))
        m.requestSync()
        XCTAssertNil(m.syncRequest)
        XCTAssertNotNil(m.errorMessage)
        m.errorMessage = nil
        await m.right.navigate(to: p("L/onlyLdir"))
        m.requestSync()
        XCTAssertNil(m.syncRequest, "one folder inside the other")
        XCTAssertNotNil(m.errorMessage)
        m.errorMessage = nil
        m.compareFolders()
        XCTAssertNil(m.errorMessage, "compare is read-only, so it is fine")
    }

    func testSyncWithARemotePane() async throws {
        let m = await model()
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        await m.right.setProvider(ssh, home: root.path, initialPath: p("R"))
        m.compareFolders()
        XCTAssertEqual(Set(m.right.selectedItems.map(\.name)), ["newerR.txt", "onlyR.txt"])
        m.requestSync()
        await waitPreview(m)
        guard case .ready(let plan) = m.syncRequest?.preview else { return XCTFail("no preview") }
        XCTAssertEqual(names(plan.toRight), ["R/d/deep/x", "R/d/inner.txt", "R/newerL.txt", "R/onlyL.txt", "R/onlyLdir"])
        m.confirmSync()
        await waitIdle(m)
        XCTAssertNil(m.report, m.report?.failures.map(\.message).joined() ?? "")
        XCTAssertEqual(read("R/d/inner.txt"), "inner-new")
        XCTAssertEqual(read("L/newerR.txt"), "right")
        let again = try await FolderCompare.plan(left: LocalProvider(), p("L"), right: ssh, p("R"),
                                                 direction: .both, recursive: true, includeHidden: false)
        XCTAssertTrue(again.isEmpty, again.summary)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
    }
}
