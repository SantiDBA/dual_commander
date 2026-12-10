import XCTest
@testable import DualCommander

/// VE-4 / VE-6: stamps for the changed-on-disk check and in-place saves.
final class LocalWriteTests: XCTestCase {
    let local = LocalProvider()
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-lw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testFileStampReportsSizeAndMtime() async throws {
        let f = dir.appendingPathComponent("a.txt").path
        try Data("hello".utf8).write(to: URL(fileURLWithPath: f))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: f)
        let s = try await local.fileStamp(f)
        XCTAssertEqual(s, FileStamp(size: 5, mtime: 1_700_000_000))
    }

    func testWriteFileKeepsPermissions() async throws {
        let f = dir.appendingPathComponent("a.txt").path
        try Data("old".utf8).write(to: URL(fileURLWithPath: f))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f)
        try await local.writeFile(f, data: Data("new contents".utf8))
        XCTAssertEqual(FileManager.default.contents(atPath: f), Data("new contents".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o640)
    }

    func testWriteFileThroughSymlinkKeepsTheLink() async throws {
        let target = dir.appendingPathComponent("real.txt").path
        let link = dir.appendingPathComponent("link.txt").path
        try Data("old".utf8).write(to: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        try await local.writeFile(link, data: Data("new".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), target)
        XCTAssertEqual(FileManager.default.contents(atPath: target), Data("new".utf8))
    }
}
