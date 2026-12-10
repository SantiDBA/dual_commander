import XCTest
@testable import DualCommander

final class LocalCopierTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func randomData(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }
        return d
    }

    /// src/ b.txt (1 MiB, 0640, fixed mtime), sub/c.bin (3 MiB), link -> b.txt, empty/
    private func makeFixture() throws -> String {
        let fm = FileManager.default
        let src = root.appendingPathComponent("src")
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let b = src.appendingPathComponent("b.txt")
        try randomData(1 << 20).write(to: b)
        try fm.setAttributes([.posixPermissions: 0o640,
                              .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: b.path)
        try randomData(3 << 20).write(to: src.appendingPathComponent("sub/c.bin"))
        try fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "b.txt")
        return src.path
    }

    func testTreeSizeCountsRegularFilesOnly() throws {
        let src = try makeFixture()
        XCTAssertEqual(LocalCopier.treeSize(src), Int64(4 << 20))
        XCTAssertEqual(LocalCopier.treeSize(src + "/b.txt"), Int64(1 << 20))
        XCTAssertEqual(LocalCopier.treeSize(root.appendingPathComponent("missing").path), 0)
    }

    func testCopyTreeIsIdenticalAndReportsAllBytes() throws {
        let src = try makeFixture()
        let dst = root.appendingPathComponent("dst").path
        let p = TransferProgress()
        p.setTotal(LocalCopier.treeSize(src))
        p.beginItem(name: "src", index: 0, count: 1)
        try LocalCopier.copy(src, to: dst, progress: p)

        let fm = FileManager.default
        for rel in ["b.txt", "sub/c.bin"] {
            XCTAssertEqual(fm.contents(atPath: "\(src)/\(rel)"), fm.contents(atPath: "\(dst)/\(rel)"), rel)
        }
        XCTAssertTrue(fm.fileExists(atPath: dst + "/empty"))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dst + "/link"), "b.txt")
        let attrs = try fm.attributesOfItem(atPath: dst + "/b.txt")
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, 1_600_000_000, accuracy: 1)
        XCTAssertEqual(p.snapshot().done, Int64(4 << 20))
    }

    func testCancelBeforeStartThrowsAndCreatesNothing() throws {
        let src = try makeFixture()
        let dst = root.appendingPathComponent("dst").path
        let p = TransferProgress()
        p.cancel()
        XCTAssertThrowsError(try LocalCopier.copy(src, to: dst, progress: p)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst))
    }

    func testCancelMidCopyThrows() throws {
        let big = root.appendingPathComponent("big.bin")
        try randomData(256 << 20).write(to: big)
        let dst = root.appendingPathComponent("big-copy.bin").path
        let p = TransferProgress()
        p.setTotal(256 << 20)
        // Cancel as soon as the first bytes are reported.
        let watcher = Thread {
            let deadline = Date().addingTimeInterval(10)
            while p.snapshot().done == 0 && Date() < deadline { usleep(200) }
            p.cancel()
        }
        watcher.start()
        XCTAssertThrowsError(try LocalCopier.copy(big.path, to: dst, progress: p, clone: false)) {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        XCTAssertLessThan(p.snapshot().done, Int64(256 << 20))
    }

    func testMoveSameVolumeRenames() throws {
        let src = try makeFixture()
        let dst = root.appendingPathComponent("moved").path
        try LocalCopier.move(src, to: dst, progress: TransferProgress())
        XCTAssertFalse(FileManager.default.fileExists(atPath: src))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/sub/c.bin"))
    }

    func testMoveRefusesToOverwrite() throws {
        let src = try makeFixture()
        let dst = root.appendingPathComponent("taken")
        try Data("x".utf8).write(to: dst)
        XCTAssertThrowsError(try LocalCopier.move(src, to: dst.path, progress: TransferProgress()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src))
    }
}
