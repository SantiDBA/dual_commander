import XCTest
@testable import DualCommander

/// Runs against the throwaway sshd from `scripts/test_sshd.sh` (skipped otherwise).
/// The "remote" host is localhost, so remote paths can be checked with FileManager.
final class SSHTransferIntegrationTests: XCTestCase {
    var ssh: SSHProvider!
    let local = LocalProvider()
    var root: URL!

    override func setUp() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        ssh = SSHProvider(SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port))
        try await ssh.connect()
        root = URL(fileURLWithPath: "/tmp/dcmd-it-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/sub"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await ssh?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func write(_ rel: String, mib: Int) throws {
        var d = Data(count: mib << 20)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, mib << 20) }
        try d.write(to: root.appendingPathComponent(rel))
    }

    private func dirItem(_ path: String) -> FileItem {
        FileItem(name: (path as NSString).lastPathComponent, path: path, isDirectory: true)
    }

    func testRemoteReadPrefixIsByteExactAndReportsTruncation() async throws {
        try write("src/a.bin", mib: 1)
        let path = root.appendingPathComponent("src/a.bin").path
        let full = try await ssh.readPrefix(path, maxBytes: 1 << 20)
        XCTAssertFalse(full.truncated)
        XCTAssertEqual(full.data, FileManager.default.contents(atPath: path))

        let cut = try await ssh.readPrefix(path, maxBytes: 1000)
        XCTAssertTrue(cut.truncated)
        XCTAssertEqual(cut.data, FileManager.default.contents(atPath: path)?.prefix(1000))

        let odd = root.appendingPathComponent("src/it's a file.txt").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: odd))
        let small = try await ssh.readPrefix(odd, maxBytes: 10)
        XCTAssertEqual(small.data, Data("x".utf8))
    }

    func testRemoteReadPrefixRejectsNonRegularFiles() async throws {
        // A FIFO would block `head` forever; the viewer must refuse it instead.
        let fifo = root.appendingPathComponent("src/pipe").path
        try FileManager.default.createDirectory(atPath: root.appendingPathComponent("src").path,
                                                withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(fifo, 0o644), 0)
        do {
            _ = try await ssh.readPrefix(fifo, maxBytes: 10)
            XCTFail("expected an error for a FIFO")
        } catch {}
    }

    func testRemoteTreeSize() async throws {
        try write("src/a.bin", mib: 2)
        try write("src/sub/b.bin", mib: 1)
        let n = try await ssh.treeSize(root.appendingPathComponent("src").path)
        XCTAssertEqual(n, 3 << 20)
        let missing = try await ssh.treeSize(root.appendingPathComponent("nope").path)
        XCTAssertEqual(missing, 0)
    }

    func testUploadAndDownloadReportAllBytes() async throws {
        try write("src/a.bin", mib: 8)
        try write("src/sub/b.bin", mib: 4)
        let src = dirItem(root.appendingPathComponent("src").path)
        let size = try await Transfer.size(of: src, in: local)
        XCTAssertEqual(size, 12 << 20)

        let up = TransferProgress(); up.setTotal(size); up.beginItem(name: "src", index: 0, count: 1)
        let remote = root.appendingPathComponent("up").path
        try await Transfer.run(item: src, size: size, from: local, to: ssh, destination: remote, move: false, progress: up)
        XCTAssertEqual(up.snapshot().done, size)
        XCTAssertEqual(FileManager.default.contents(atPath: remote + "/sub/b.bin"),
                       FileManager.default.contents(atPath: src.path + "/sub/b.bin"))

        let down = TransferProgress(); down.setTotal(size); down.beginItem(name: "up", index: 0, count: 1)
        let back = root.appendingPathComponent("down").path
        let rsize = try await Transfer.size(of: dirItem(remote), in: ssh)
        XCTAssertEqual(rsize, size)
        try await Transfer.run(item: dirItem(remote), size: rsize, from: ssh, to: local, destination: back, move: false, progress: down)
        XCTAssertEqual(down.snapshot().done, size)
        XCTAssertEqual(LocalCopier.treeSize(back), size)
    }

    func testCancelUploadRemovesPartialDestination() async throws {
        try write("src/a.bin", mib: 512)
        let item = FileItem(name: "a.bin", path: root.appendingPathComponent("src/a.bin").path, isDirectory: false, size: 512 << 20)
        let dest = root.appendingPathComponent("partial.bin").path
        let progress = TransferProgress(); progress.setTotal(item.size)
        let task = Task { [ssh, local] in
            try await Transfer.run(item: item, size: item.size, from: local, to: ssh!, destination: dest, move: true, progress: progress)
        }
        // Wait until data is flowing, then cancel.
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: dest) && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        progress.cancel(); task.cancel()
        do { try await task.value; XCTFail("expected cancellation") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest), "partial upload not removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.path), "move source must survive a cancel")
    }

    func testCancelRemoteCopyKillsCp() async throws {
        try write("src/a.bin", mib: 1024)
        let src = FileItem(name: "a.bin", path: root.appendingPathComponent("src/a.bin").path, isDirectory: false, size: 1 << 30)
        let dest = root.appendingPathComponent("copy.bin").path
        let progress = TransferProgress(); progress.setTotal(src.size)
        let task = Task { [ssh] in
            try await Transfer.run(item: src, size: src.size, from: ssh!, to: ssh!, destination: dest, move: false, progress: progress)
        }
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: dest) && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        task.cancel()
        do { try await task.value; XCTFail("expected cancellation (copy finished too fast?)") } catch is CancellationError {}
        try await Task.sleep(nanoseconds: 300_000_000)
        let pg = try await Shell.run("/usr/bin/pgrep", ["-f", "cp -Rp \(src.path)"])
        XCTAssertNotEqual(pg.status, 0, "remote cp still running: \(pg.stdoutString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest), "partial copy not removed")
    }
}

extension SSHTransferIntegrationTests {
    func testRemoteFileStampMatchesLocalAttributes() async throws {
        let f = root.appendingPathComponent("src/it's.txt").path
        try Data("hello".utf8).write(to: URL(fileURLWithPath: f))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: f)
        let s = try await ssh.fileStamp(f)
        XCTAssertEqual(s, FileStamp(size: 5, mtime: 1_700_000_000))
        do {
            _ = try await ssh.fileStamp(root.appendingPathComponent("nope").path)
            XCTFail("expected an error for a missing file")
        } catch {}
    }

    func testRemoteWriteFileReplacesContentsAndKeepsPermissions() async throws {
        let f = root.appendingPathComponent("src/it's.txt").path
        try Data("old".utf8).write(to: URL(fileURLWithPath: f))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f)
        var payload = Data(count: 3 << 20)
        payload.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, 3 << 20) }
        try await ssh.writeFile(f, data: payload)
        XCTAssertEqual(FileManager.default.contents(atPath: f), payload)
        let mode = try FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o640)
        let s = try await ssh.fileStamp(f)
        XCTAssertEqual(s.size, Int64(3 << 20))
    }

    // SEC-1: downloads from a server are quarantined, recursively.
    func testDownloadedItemsAreQuarantined() async throws {
        try write("src/a.bin", mib: 1)
        let script = root.appendingPathComponent("src/sub/run.command")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: script)
        XCTAssertEqual(chmod(script.path, 0o755), 0)
        let src = dirItem(root.appendingPathComponent("src").path)
        let size = try await Transfer.size(of: src, in: ssh)
        let dest = root.appendingPathComponent("dl").path
        try await Transfer.run(item: src, size: size, from: ssh, to: local, destination: dest,
                               move: false, progress: TransferProgress())
        for rel in ["dl", "dl/a.bin", "dl/sub", "dl/sub/run.command"] {
            let v = Quarantine.value(root.appendingPathComponent(rel))
            XCTAssertTrue(v?.hasPrefix("0081;") ?? false, "\(rel): \(v ?? "nil")")
        }
        XCTAssertNil(Quarantine.value(script), "the server-side original is untouched")
    }

    // SEC-3: a name with a newline is refused before sftp runs; nothing is executed.
    func testControlCharacterNameIsRefusedAndRunsNothing() async throws {
        // sftp's `!` runs locally in the current directory; a name cannot contain "/".
        let tag = "dcmd-pwned-\(UUID().uuidString.prefix(8))"
        let marker = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(tag)
        let evil = root.appendingPathComponent("src/x\n!touch \(tag)")
        try Data("x".utf8).write(to: evil)
        let item = FileItem(name: evil.lastPathComponent, path: evil.path, isDirectory: false, size: 1)
        do {
            try await Transfer.run(item: item, size: 1, from: ssh, to: local,
                                   destination: root.appendingPathComponent("out").path,
                                   move: false, progress: TransferProgress())
            XCTFail("expected a control-character error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("control character"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    // SEC-7: the remote provider refuses protected paths too.
    func testRemoteDeleteRefusesProtectedPaths() async throws {
        let home = try await ssh.homeDirectory()
        for p in [home, "/tmp", "/", root.path + "/../x"] {
            do {
                try await ssh.delete([p], toTrash: false)
                XCTFail("expected refusal for \(p)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Refusing"), error.localizedDescription)
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home))
    }
}
