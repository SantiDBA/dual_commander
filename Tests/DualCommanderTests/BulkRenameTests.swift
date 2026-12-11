import XCTest
@testable import DualCommander

/// FEAT-8: renaming many items at once by a mask, find/replace and case rule, with a preview.
@MainActor
final class BulkRenameTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-bulk-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }
    private func write(_ rel: String, _ text: String) throws { try text.write(toFile: p(rel), atomically: true, encoding: .utf8) }
    private func text(_ rel: String) -> String? { try? String(contentsOfFile: p(rel), encoding: .utf8) }
    private func listing() throws -> [String] { try fm.contentsOfDirectory(atPath: root.path).sorted() }

    private func file(_ name: String, dir: Bool = false) -> FileItem {
        FileItem(name: name, path: "/f/" + name, isDirectory: dir)
    }

    private func names(_ items: [FileItem], _ rule: BulkRenameRule) throws -> [String] {
        try items.enumerated().map { try BulkRename.newName(for: $0.element, index: $0.offset, rule: rule) }
    }

    private func ssh() async throws -> SSHProvider {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let s = TestSSH.provider(port: port)
        try await s.connect()
        return s
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<2000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    // MARK: Rule

    func testMaskTokens() throws {
        var rule = BulkRenameRule()
        XCTAssertEqual(try names([file("photo.JPG")], rule), ["photo.JPG"], "the default mask keeps the name")
        rule.mask = "[C]-[N][E]"
        rule.counterDigits = 3
        XCTAssertEqual(try names([file("photo.JPG"), file("b.tar.gz")], rule), ["001-photo.JPG", "002-b.tar.gz"])
        rule.mask = "[N]_x[E]"
        XCTAssertEqual(try names([file("my.dir", dir: true), file(".bashrc"), file("noext")], rule),
                       ["my.dir_x", ".bashrc_x", "noext_x"], "folders and dot-files have no extension")
        rule.mask = "[N] [Q][E]"
        XCTAssertEqual(try names([file("a.txt")], rule), ["a [Q].txt"], "unknown tokens stay as typed")
    }

    func testCounterStartStepAndDigits() throws {
        var rule = BulkRenameRule()
        rule.mask = "img[C][E]"
        rule.counterStart = 10
        rule.counterStep = 5
        rule.counterDigits = 2
        XCTAssertEqual(try names([file("a.png"), file("b.png"), file("c.png")], rule),
                       ["img10.png", "img15.png", "img20.png"])
    }

    func testFindReplacePlainAndIgnoringCase() throws {
        var rule = BulkRenameRule()
        rule.find = "IMG"
        rule.replace = "photo"
        XCTAssertEqual(try names([file("IMG_1.jpg"), file("img_2.jpg")], rule), ["photo_1.jpg", "img_2.jpg"])
        rule.ignoreCase = true
        XCTAssertEqual(try names([file("IMG_1.jpg"), file("img_2.jpg")], rule), ["photo_1.jpg", "photo_2.jpg"])
        rule.find = "$1."
        rule.replace = "$2"
        XCTAssertEqual(try names([file("a$1.b")], rule), ["a$2b"], "plain mode takes $ literally")
    }

    func testRegexReplaceWithGroups() throws {
        var rule = BulkRenameRule()
        rule.regex = true
        rule.find = #"^(\d+)-(\w+)"#
        rule.replace = "$2_$1"
        XCTAssertEqual(try names([file("12-report.pdf"), file("x.pdf")], rule), ["report_12.pdf", "x.pdf"])
    }

    func testCaseChange() throws {
        var rule = BulkRenameRule()
        rule.caseChange = .lower
        XCTAssertEqual(try names([file("My File.TXT")], rule), ["my file.txt"])
        rule.caseChange = .upper
        XCTAssertEqual(try names([file("My File.txt")], rule), ["MY FILE.TXT"])
        rule.caseChange = .title
        XCTAssertEqual(try names([file("my fILE.txt")], rule), ["My File.txt"], "the extension keeps its case")
    }

    func testInvalidRegexIsReported() {
        var rule = BulkRenameRule()
        rule.regex = true
        rule.find = "(unclosed"
        let preview = BulkRename.preview([file("a")], existing: ["a"], rule: rule)
        XCTAssertNotNil(preview.error)
        XCTAssertFalse(preview.canApply)
    }

    func testPreviewFlagsProblems() {
        let items = [file("a.txt"), file("b.txt"), file("c.txt")]
        var rule = BulkRenameRule()
        rule.mask = "same[E]"
        var preview = BulkRename.preview(items, existing: ["a.txt", "b.txt", "c.txt"], rule: rule)
        XCTAssertTrue(preview.rows.allSatisfy { $0.problem != nil }, "three items cannot all be same.txt")
        XCTAssertFalse(preview.canApply)

        rule.mask = "[N]/x"
        preview = BulkRename.preview(items, existing: [], rule: rule)
        XCTAssertTrue(preview.rows.allSatisfy { $0.problem?.contains("not a valid name") == true })

        rule.mask = ""
        preview = BulkRename.preview(items, existing: [], rule: rule)
        XCTAssertTrue(preview.rows.allSatisfy { $0.problem != nil }, "an empty name is invalid")

        rule.mask = String(repeating: "x", count: 256)
        preview = BulkRename.preview([file("a")], existing: [], rule: rule)
        XCTAssertNotNil(preview.rows.first?.problem, "over 255 bytes")

        // "b.txt" exists outside the batch (here: not selected).
        rule = BulkRenameRule()
        rule.find = "a"
        rule.replace = "B"
        preview = BulkRename.preview([file("a.txt")], existing: ["a.txt", "b.txt"], rule: rule)
        XCTAssertTrue(preview.rows.first?.problem?.contains("already exists") == true, "names compare ignoring case")
    }

    func testSwapsAndUnchangedRowsAreFine() {
        var rule = BulkRenameRule()
        rule.regex = true
        rule.find = "^a|^b"
        rule.replace = "x"
        // a.txt -> x.txt, b.txt -> x.txt: a duplicate.
        XCTAssertFalse(BulkRename.preview([file("a.txt"), file("b.txt")], existing: ["a.txt", "b.txt"], rule: rule).canApply)

        // A name a batch item gives up can be reused by another batch item.
        rule.find = #"^(\d)"#
        rule.replace = "1$1"
        let p = BulkRename.preview([file("1"), file("11")], existing: ["1", "11"], rule: rule)
        XCTAssertEqual(p.rows.map(\.newName), ["11", "111"])
        XCTAssertTrue(p.rows.allSatisfy { $0.problem == nil })
        XCTAssertTrue(p.canApply)

        let none = BulkRename.preview([file("a")], existing: ["a"], rule: BulkRenameRule())
        XCTAssertNil(none.rows.first?.problem)
        XCTAssertFalse(none.canApply, "nothing to rename")
    }

    // MARK: Performing

    func testSwapAndCaseOnlyRenameLocally() async throws {
        try write("a.txt", "A")
        try write("b.txt", "B")
        try write("readme.md", "R")
        let result = await BulkRename.perform([(p("a.txt"), p("b.txt")), (p("b.txt"), p("a.txt")),
                                               (p("readme.md"), p("README.MD"))], on: LocalProvider())
        XCTAssertEqual(result.failures.map(\.message), [])
        XCTAssertEqual(text("a.txt"), "B")
        XCTAssertEqual(text("b.txt"), "A")
        XCTAssertEqual(try listing(), ["README.MD", "a.txt", "b.txt"], "case-only rename on a case-insensitive volume")
        XCTAssertEqual(result.renamed.count, 3)
    }

    func testFailureRollsBackTheWholeBatch() async throws {
        try write("one", "1")
        try write("two", "2")
        try write("late", "appeared after the preview")
        let result = await BulkRename.perform([(p("one"), p("uno")), (p("two"), p("late"))], on: LocalProvider())
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures.first?.message.contains("already exists") == true, result.failures.first?.message ?? "")
        XCTAssertTrue(result.renamed.isEmpty)
        XCTAssertEqual(try listing(), ["late", "one", "two"], "the first rename is undone")
        XCTAssertEqual(text("late"), "appeared after the preview")
    }

    func testRemoteRenameNeverOverwritesOrMovesIntoAFolder() async throws {
        let s = try await ssh()
        try write("src", "S")
        try write("file", "F")
        try fm.createDirectory(atPath: p("dir"), withIntermediateDirectories: true)
        do { try await s.rename(p("src"), to: p("file")); XCTFail("overwrote a file") } catch {}
        do { try await s.rename(p("src"), to: p("dir")); XCTFail("moved into a folder") } catch {}
        XCTAssertEqual(text("src"), "S")
        XCTAssertEqual(text("file"), "F")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: p("dir")), [])
        try await s.rename(p("src"), to: p("it's new"))
        XCTAssertEqual(text("it's new"), "S")
        await s.close()
    }

    func testRemoteSwap() async throws {
        let s = try await ssh()
        try write("a", "A")
        try write("b", "B")
        let result = await BulkRename.perform([(p("a"), p("b")), (p("b"), p("a"))], on: s)
        XCTAssertEqual(result.failures.map(\.message), [])
        XCTAssertEqual(text("a"), "B")
        XCTAssertEqual(text("b"), "A")
        XCTAssertEqual(try listing(), ["a", "b"], "no temp names left behind")
        await s.close()
    }

    // MARK: App

    private func model() async -> AppModel {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        return m
    }

    func testF2WithSeveralItemsOpensBulkRenameAndApplies() async throws {
        try write("b.jpg", "B")
        try write("a.jpg", "A")
        try write(".hidden", "H")
        let m = await model()
        m.left.selection = [p("a.jpg"), p("b.jpg")]
        m.requestRename()
        for _ in 0..<400 where m.bulkRename == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        let request = try XCTUnwrap(m.bulkRename)
        XCTAssertFalse(m.showRename, "not the single-name prompt")
        XCTAssertEqual(request.items.map(\.name), ["a.jpg", "b.jpg"], "in pane order")
        XCTAssertTrue(request.existing.contains(".hidden"), "hidden names count as collisions")
        request.rule.mask = "pic[C][E]"
        XCTAssertEqual(request.preview.rows.map(\.newName), ["pic1.jpg", "pic2.jpg"])
        m.applyBulkRename()
        XCTAssertNil(m.bulkRename)
        await waitIdle(m)
        XCTAssertNil(m.errorMessage)
        XCTAssertNil(m.report)
        XCTAssertEqual(text("pic1.jpg"), "A")
        XCTAssertEqual(text("pic2.jpg"), "B")
        XCTAssertEqual(m.left.selection, [p("pic1.jpg"), p("pic2.jpg")])
        XCTAssertTrue(m.left.items.contains { $0.name == "pic1.jpg" }, "the pane reloads")
    }

    func testFailedApplyShowsAReport() async throws {
        try write("x", "1")
        try write("y", "2")
        let m = await model()
        m.left.selection = [p("x"), p("y")]
        await m.requestBulkRename()
        let request = try XCTUnwrap(m.bulkRename)
        request.rule.mask = "[N]-new"
        try write("y-new", "in the way")
        m.applyBulkRename()
        await waitIdle(m)
        XCTAssertEqual(m.report?.failures.count, 1)
        XCTAssertEqual(try listing(), ["x", "y", "y-new"])
    }

    func testReadOnlyPanesAreRefused() async throws {
        try write("f.txt", "x")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", p("a.zip"), "f.txt"]
        zip.currentDirectoryURL = root
        try zip.run(); zip.waitUntilExit()
        let m = await model()
        m.open(in: m.left, ids: [p("a.zip")])
        await waitIdle(m)
        XCTAssertTrue(m.left.isInArchive)
        m.left.selection = ["/f.txt"]
        await m.requestBulkRename()
        XCTAssertNil(m.bulkRename)
        XCTAssertTrue(m.errorMessage?.contains("read-only") == true, m.errorMessage ?? "no error")
    }
}
