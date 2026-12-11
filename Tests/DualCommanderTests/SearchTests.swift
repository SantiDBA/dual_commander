import XCTest
@testable import DualCommander

/// FEAT-4: recursive search by name and, optionally, by contents.
@MainActor
final class SearchTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-search-\(UUID().uuidString.prefix(8))")
        try write("Report.TXT", "Quarterly numbers")
        try write("notes.md", "nothing here")
        try write("a/b/deep notes.txt", "the NEEDLE is here")
        try write("a/it's.txt", "quote")
        try write("a/bin.dat", "needle\u{0}binary")
        try write(".hidden/secret.txt", "needle")
        try write("a/.dot.txt", "x")
        try write("Thing.app/Contents/inner.txt", "needle")
        try fm.createDirectory(atPath: p("a/txtdir"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }

    private func write(_ rel: String, _ text: String) throws {
        try fm.createDirectory(atPath: PathUtil.parent(p(rel)), withIntermediateDirectories: true)
        try text.write(toFile: p(rel), atomically: true, encoding: .utf8)
    }

    private func port() throws -> Int {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        return p
    }

    private func rels(_ r: SearchResult) -> [String] { r.hits.map(\.relativePath) }

    // MARK: Patterns

    func testPatternsAreCaseInsensitiveGlobsOrSubstrings() {
        XCTAssertEqual(SearchQuery(name: "txt").namePattern, "*txt*")
        XCTAssertEqual(SearchQuery(name: "  ").namePattern, "*")
        XCTAssertEqual(SearchQuery(name: "*.txt").namePattern, "*.txt")
        XCTAssertTrue(FileSearch.matches("Report.TXT", "*.txt"))
        XCTAssertTrue(FileSearch.matches("deep notes.txt", "*NOTES*"))
        XCTAssertFalse(FileSearch.matches("notes.md", "*.txt"))
        XCTAssertTrue(FileSearch.matches("a1", "a?"))
    }

    // MARK: Local

    func testLocalSearchByNameIsRecursiveAndSkipsHiddenAndPackages() async throws {
        let r = try await FileSearch.search(LocalProvider(), in: root.path, SearchQuery(name: "txt"))
        XCTAssertEqual(rels(r), ["a/b/deep notes.txt", "a/it's.txt", "a/txtdir", "Report.TXT"])
        XCTAssertEqual(r.hits.first { $0.relativePath == "a/txtdir" }?.isDirectory, true)
        XCTAssertFalse(r.truncated)

        let all = try await FileSearch.search(LocalProvider(), in: root.path, SearchQuery(name: "*.txt", includeHidden: true))
        XCTAssertEqual(rels(all), [".hidden/secret.txt", "a/.dot.txt", "a/b/deep notes.txt", "a/it's.txt", "Report.TXT"])
    }

    func testLocalSearchByContentSkipsBinaryFiles() async throws {
        let r = try await FileSearch.search(LocalProvider(), in: root.path, SearchQuery(name: "", text: "needle"))
        XCTAssertEqual(rels(r), ["a/b/deep notes.txt"], "case-insensitive; binary, hidden and package files skipped")
        let none = try await FileSearch.search(LocalProvider(), in: root.path, SearchQuery(name: "*.md", text: "needle"))
        XCTAssertTrue(none.hits.isEmpty)
    }

    func testContentMatchesAcrossReadChunks() throws {
        let url = root.appendingPathComponent("big.txt")
        try Data((String(repeating: "x", count: 10) + "NeedLe").utf8).write(to: url)
        XCTAssertTrue(try FileSearch.fileContains(url, Array("needle".utf8), chunkSize: 8))
        XCTAssertFalse(try FileSearch.fileContains(url, Array("needles".utf8), chunkSize: 8))
    }

    func testResultsStopAtTheLimit() async throws {
        let r = try await FileSearch.search(LocalProvider(), in: root.path, SearchQuery(name: "*"), maxHits: 2)
        XCTAssertEqual(r.hits.count, 2)
        XCTAssertTrue(r.truncated)
    }

    // MARK: Remote

    func testRemoteSearchMatchesLocal() async throws {
        let ssh = TestSSH.provider(port: try port())
        try await ssh.connect()
        for q in [SearchQuery(name: "txt"), SearchQuery(name: "*.txt", includeHidden: true),
                  SearchQuery(name: "", text: "needle"), SearchQuery(name: "it's")] {
            let local = try await FileSearch.search(LocalProvider(), in: root.path, q)
            let remote = try await FileSearch.search(ssh, in: root.path, q)
            // A remote host knows nothing of packages, so Thing.app's contents count there.
            XCTAssertEqual(rels(remote).filter { !$0.hasPrefix("Thing.app") }, rels(local), "\(q)")
            XCTAssertEqual(remote.hits.filter(\.isDirectory).map(\.relativePath), local.hits.filter(\.isDirectory).map(\.relativePath))
        }
        let quoted = try await FileSearch.search(ssh, in: root.path, SearchQuery(name: "", text: "it's; rm -rf"))
        XCTAssertTrue(quoted.hits.isEmpty, "the text is quoted, never run")
        await ssh.close()
    }

    // MARK: Model

    func testSearchFromThePaneAndGoToAHit() async throws {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        m.requestSearch()
        XCTAssertEqual(m.searchRequest?.dir, root.path)
        m.startSearch(SearchQuery(name: "deep"))
        for _ in 0..<500 where m.searchRequest?.isSearching == true { try? await Task.sleep(nanoseconds: 5_000_000) }
        guard case .done(let result) = m.searchRequest?.state else { return XCTFail("no result") }
        XCTAssertEqual(rels(result), ["a/b/deep notes.txt"])
        await m.goToSearchHit(result.hits[0])
        XCTAssertNil(m.searchRequest)
        XCTAssertEqual(m.left.path, p("a/b"))
        XCTAssertEqual(m.left.selectedItems.map(\.name), ["deep notes.txt"])
    }

    func testCancelStopsASearch() async throws {
        let m = AppModel()
        await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        m.requestSearch()
        m.startSearch(SearchQuery(name: "*"))
        m.cancelSearchRun()
        XCTAssertEqual(m.searchRequest?.isSearching, false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        if case .done = m.searchRequest?.state { XCTFail("a cancelled search must not report results") }
        m.closeSearch()
        XCTAssertNil(m.searchRequest)
    }
}
