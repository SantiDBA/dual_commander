import XCTest
@testable import DualCommander

/// USE-2: each existing item gets its own decision (Replace / Skip / Keep both / Replace if newer).
@MainActor
final class ConflictTests: XCTestCase {
    private func file(_ name: String, modified: TimeInterval = 0) -> FileItem {
        FileItem(name: name, path: "/s/" + name, isDirectory: false, modified: Date(timeIntervalSince1970: modified))
    }

    func testKeepBothNames() {
        XCTAssertEqual(ConflictPlan.keepBothName("a.txt", taken: ["a.txt"]), "a 2.txt")
        XCTAssertEqual(ConflictPlan.keepBothName("a.txt", taken: ["a.txt", "a 2.txt", "a 3.txt"]), "a 4.txt")
        XCTAssertEqual(ConflictPlan.keepBothName("dir", taken: ["dir"], isDirectory: true), "dir 2")
        XCTAssertEqual(ConflictPlan.keepBothName("v1.0", taken: ["v1.0"], isDirectory: true), "v1.0 2",
                       "folders keep dots in their name")
        XCTAssertEqual(ConflictPlan.keepBothName(".bashrc", taken: [".bashrc"]), ".bashrc 2")
        XCTAssertEqual(ConflictPlan.keepBothName("a.tar.gz", taken: ["a.tar.gz"]), "a.tar 2.gz")
    }

    func testActions() {
        var taken: Set<String> = ["a.txt"]
        let newer = file("a.txt", modified: 200), old = file("a.txt", modified: 100)
        XCTAssertEqual(ConflictPlan.action(newer, existing: old, .replace, taken: &taken), .replace("a.txt"))
        XCTAssertEqual(ConflictPlan.action(newer, existing: old, .skip, taken: &taken), .skip)
        XCTAssertEqual(ConflictPlan.action(newer, existing: old, .replaceIfNewer, taken: &taken), .replace("a.txt"))
        XCTAssertEqual(ConflictPlan.action(old, existing: newer, .replaceIfNewer, taken: &taken), .skip)
        XCTAssertEqual(ConflictPlan.action(old, existing: old, .replaceIfNewer, taken: &taken), .skip, "same age is not newer")
        XCTAssertEqual(ConflictPlan.action(newer, existing: old, .keepBoth, taken: &taken), .write("a 2.txt"))
        XCTAssertEqual(ConflictPlan.action(newer, existing: old, .keepBoth, taken: &taken), .write("a 3.txt"),
                       "a chosen name is taken for the next item")
    }

    // MARK: End to end on local temp folders

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-conflict-\(UUID().uuidString)")
        for d in ["src", "dst"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ rel: String, _ text: String, age: TimeInterval = 0) throws {
        let url = root.appendingPathComponent(rel)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
    }

    private func read(_ rel: String) -> String? { try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8) }

    private func model(answers: [ConflictAnswer?]) async -> (AppModel, () -> [String]) {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.appendingPathComponent("src").path)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.appendingPathComponent("dst").path)
        m.active = .left
        m.left.markAll()
        var queue = answers
        var asked: [String] = []
        m.conflictResolver = { q in asked.append(q.source.name); return queue.isEmpty ? nil : queue.removeFirst() }
        return (m, { asked })
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<400 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    func testEachConflictGetsItsOwnDecision() async throws {
        try write("src/a.txt", "new a"); try write("src/b.txt", "new b"); try write("src/c.txt", "new c")
        try write("dst/a.txt", "old a"); try write("dst/b.txt", "old b")
        let (m, asked) = await model(answers: [ConflictAnswer(choice: .keepBoth), ConflictAnswer(choice: .skip)])
        m.copySelection()
        await waitIdle(m)
        XCTAssertEqual(asked(), ["a.txt", "b.txt"], "only existing items are asked about")
        XCTAssertEqual(read("dst/a.txt"), "old a")
        XCTAssertEqual(read("dst/a 2.txt"), "new a")
        XCTAssertEqual(read("dst/b.txt"), "old b")
        XCTAssertEqual(read("dst/c.txt"), "new c")
        XCTAssertNil(m.errorMessage)
    }

    func testApplyToAllAsksOnce() async throws {
        // Both sources are older, so nothing is replaced (a local replace would use the real Trash).
        try write("src/a.txt", "new a", age: 3600); try write("src/b.txt", "new b", age: 3600)
        try write("dst/a.txt", "old a"); try write("dst/b.txt", "old b")
        let (m, asked) = await model(answers: [ConflictAnswer(choice: .replaceIfNewer, applyToAll: true)])
        m.copySelection()
        await waitIdle(m)
        XCTAssertEqual(asked().count, 1)
        XCTAssertEqual(read("dst/a.txt"), "old a", "older source is skipped")
        XCTAssertEqual(read("dst/b.txt"), "old b")
    }

    func testCancellingTheQuestionCopiesNothing() async throws {
        try write("src/a.txt", "new a"); try write("src/c.txt", "new c")
        try write("dst/a.txt", "old a")
        let (m, _) = await model(answers: [nil])
        m.copySelection()
        await waitIdle(m)
        XCTAssertNil(read("dst/c.txt"), "decisions come before any copy")
        XCTAssertEqual(read("dst/a.txt"), "old a")
        XCTAssertNil(m.errorMessage)
    }
}
