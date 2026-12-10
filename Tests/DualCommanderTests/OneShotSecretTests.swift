import Darwin
import XCTest
@testable import DualCommander

/// SEC-4: the password reaches ssh through a FIFO that yields it once, never through the environment.
final class OneShotSecretTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-fifo-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Reads the FIFO the way the askpass script does (`cat`), off the test thread.
    private func readAll(_ path: String) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let fd = open(path, O_RDONLY)
                guard fd >= 0 else { cont.resume(returning: nil); return }
                var out = Data(), buf = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    out.append(buf, count: n)
                }
                close(fd)
                cont.resume(returning: String(decoding: out, as: UTF8.self))
            }
        }
    }

    func testFirstReaderGetsSecretThenFifoIsGone() async throws {
        let s = try OneShotSecret(secret: "p@ss 'w\"rd", in: dir)
        var st = stat()
        XCTAssertEqual(lstat(s.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let got = await readAll(s.path)
        XCTAssertEqual(got, "p@ss 'w\"rd\n")
        s.waitUntilDone()
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.path))
        let second = await readAll(s.path)
        XCTAssertNil(second, "a second read must fail")
    }

    func testFinishWithoutReaderReturnsAndUnlinks() throws {
        let s = try OneShotSecret(secret: "never read", in: dir)
        let start = Date()
        s.finish()
        s.waitUntilDone()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.path))
    }

    func testAskpassScriptReadsFifoPathFromEnvironment() {
        XCTAssertFalse(OneShotSecret.askpassScript.contains("DCMD_SSH_PASS"))
        XCTAssertTrue(OneShotSecret.askpassScript.contains("\"$\(OneShotSecret.environmentKey)\""))
    }

    func testAskpassScriptPrintsSecretOnceThenFails() throws {
        let script = dir.appendingPathComponent("askpass.sh")
        try OneShotSecret.askpassScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let s = try OneShotSecret(secret: "hunter2", in: dir)

        func runAskpass() throws -> (Int32, String) {
            let p = Process(), out = Pipe()
            p.executableURL = script
            p.environment = [OneShotSecret.environmentKey: s.path]
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let first = try runAskpass()
        XCTAssertEqual(first.0, 0)
        XCTAssertEqual(first.1, "hunter2\n")
        s.waitUntilDone()
        let second = try runAskpass()
        XCTAssertNotEqual(second.0, 0)
        XCTAssertEqual(second.1, "")
    }
}
