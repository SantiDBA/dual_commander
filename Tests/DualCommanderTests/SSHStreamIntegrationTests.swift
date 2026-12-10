import XCTest
@testable import DualCommander

/// PERF-4: a copy between two different SSH endpoints streams tar → tar with no local staging.
/// Both endpoints are the test sshd ("127.0.0.1" and "localhost"), so results are checked locally.
final class SSHStreamIntegrationTests: XCTestCase {
    var a: SSHProvider!
    var b: SSHProvider!
    var root: URL!
    let fm = FileManager.default

    override func setUp() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        a = TestSSH.provider(port: port)
        b = TestSSH.provider(port: port, host: "localhost")
        try await a.connect()
        try await b.connect()
        XCTAssertNotEqual(a.endpointID, b.endpointID)
        root = URL(fileURLWithPath: "/tmp/dcmd-stream-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root.appendingPathComponent("src/it's a dir/sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("dst"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await a?.close()
        await b?.close()
        if let root { try? fm.removeItem(at: root) }
    }

    private func path(_ rel: String) -> String { root.appendingPathComponent(rel).path }

    func testDirectoryStreamsBetweenHostsWithoutStaging() async throws {
        var blob = Data(count: 3 << 20)
        blob.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, 3 << 20) }
        try blob.write(to: URL(fileURLWithPath: path("src/it's a dir/sub/big.bin")))
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path("src/it's a dir/run.sh")))
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: path("src/it's a dir/run.sh"))
        try fm.createSymbolicLink(atPath: path("src/it's a dir/link"), withDestinationPath: "sub")

        let item = FileItem(name: "it's a dir", path: path("src/it's a dir"), isDirectory: true)
        let stagesBefore = TempFiles.shared.stagesMade
        let progress = TransferProgress()
        try await Transfer.run(item: item, size: Int64(blob.count), from: a, to: b,
                               destination: path("dst/it's a dir"), move: false, progress: progress)

        XCTAssertEqual(TempFiles.shared.stagesMade, stagesBefore, "a local staging dir was used")
        XCTAssertEqual(fm.contents(atPath: path("dst/it's a dir/sub/big.bin")), blob)
        let perms = try fm.attributesOfItem(atPath: path("dst/it's a dir/run.sh"))[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o750)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: path("dst/it's a dir/link")), "sub")
        XCTAssertTrue(fm.fileExists(atPath: path("src/it's a dir")), "copy kept the source")
    }

    func testFileMoveStreamsAndRemovesSource() async throws {
        try Data("hello".utf8).write(to: URL(fileURLWithPath: path("src/-dash.txt")))
        let item = FileItem(name: "-dash.txt", path: path("src/-dash.txt"), isDirectory: false, size: 5)
        let stagesBefore = TempFiles.shared.stagesMade
        try await Transfer.run(item: item, size: 5, from: a, to: b, destination: path("dst/-dash.txt"),
                               move: true, progress: TransferProgress())
        XCTAssertEqual(TempFiles.shared.stagesMade, stagesBefore)
        XCTAssertEqual(fm.contents(atPath: path("dst/-dash.txt")), Data("hello".utf8))
        XCTAssertFalse(fm.fileExists(atPath: path("src/-dash.txt")))
    }

    func testMissingSourceFailsAndLeavesNothing() async throws {
        let item = FileItem(name: "gone", path: path("src/gone"), isDirectory: true)
        do {
            try await Transfer.run(item: item, size: 0, from: a, to: b, destination: path("dst/gone"),
                                   move: false, progress: TransferProgress())
            XCTFail("expected an error")
        } catch {}
        XCTAssertFalse(fm.fileExists(atPath: path("dst/gone")))
    }
}
