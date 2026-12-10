import XCTest
@testable import DualCommander

/// PERF-2: conflict checks and size calculation for N items use one remote command each.
final class SSHBatchIntegrationTests: XCTestCase {
    var ssh: SSHProvider!
    var root: URL!

    override func setUp() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        ssh = TestSSH.provider(port: port)
        try await ssh.connect()
        root = URL(fileURLWithPath: "/tmp/dcmd-batch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await ssh?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testExistingChecksManyNamesInOneCommand() async throws {
        let fm = FileManager.default
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data().write(to: root.appendingPathComponent("it's \"odd\" $x.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("dir"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("broken").path, withDestinationPath: "/nonexistent")
        var names = ["a.txt", "it's \"odd\" $x.txt", "dir", "broken", "-n", "missing"]
        names += (0..<40).map { "absent-\($0)" }

        _ = try await ssh.homeDirectory()   // warm up any probes
        let before = await ssh.remoteCommandCount
        let found = try await ssh.existing(names, in: root.path)
        let after = await ssh.remoteCommandCount

        XCTAssertEqual(found, ["a.txt", "it's \"odd\" $x.txt", "dir", "broken"])
        XCTAssertEqual(after - before, 1)
    }

    func testTreeSizesSizesManyPathsInOneCommand() async throws {
        let fm = FileManager.default
        for (i, dir) in ["d1", "d2", "d 3"].enumerated() {
            let d = root.appendingPathComponent(dir)
            try fm.createDirectory(at: d, withIntermediateDirectories: false)
            try Data(count: (i + 1) * 1000).write(to: d.appendingPathComponent("f"))
        }
        let paths = ["d1", "d2", "d 3", "missing"].map { root.appendingPathComponent($0).path }
        _ = try await ssh.treeSize(root.path)   // probe find flavour first
        let before = await ssh.remoteCommandCount
        let sizes = try await ssh.treeSizes(paths)
        let after = await ssh.remoteCommandCount
        XCTAssertEqual(sizes, [1000, 2000, 3000, 0])
        XCTAssertEqual(after - before, 1)
    }

    func testTransferSizesBatchesRemoteDirectories() async throws {
        let fm = FileManager.default
        for dir in ["x", "y"] {
            let d = root.appendingPathComponent(dir)
            try fm.createDirectory(at: d, withIntermediateDirectories: false)
            try Data(count: 500).write(to: d.appendingPathComponent("f"))
        }
        let items = [
            FileItem(name: "x", path: root.appendingPathComponent("x").path, isDirectory: true),
            FileItem(name: "file", path: root.appendingPathComponent("file").path, isDirectory: false, size: 7),
            FileItem(name: "y", path: root.appendingPathComponent("y").path, isDirectory: true),
        ]
        _ = try await ssh.treeSize(root.path)
        let before = await ssh.remoteCommandCount
        let sizes = try await Transfer.sizes(of: items, in: ssh)
        let after = await ssh.remoteCommandCount
        XCTAssertEqual(sizes, [500, 7, 500])
        XCTAssertEqual(after - before, 1)
    }
}
