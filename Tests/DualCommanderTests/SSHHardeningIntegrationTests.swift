import XCTest
@testable import DualCommander

/// SEC-5 / SEC-6 against the throwaway sshd from `scripts/test_sshd.sh` (skipped otherwise).
final class SSHHardeningIntegrationTests: XCTestCase {
    var info: SSHConnectionInfo!
    var scratch: URL!
    let fm = FileManager.default

    override func setUp() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        info = SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port)
        scratch = URL(fileURLWithPath: "/tmp/dcmd-hard-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let scratch { try? fm.removeItem(at: scratch) }
    }

    private func mode(_ path: String) throws -> Int {
        (try fm.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber).intValue
    }

    // SEC-6

    func testControlDirectoryIsPrivatePerUserAndShort() async throws {
        let p = SSHProvider(info)
        try await p.connect()
        let dir = p.controlDirectory.path
        let tmp = fm.temporaryDirectory.resolvingSymlinksInPath().path
        XCTAssertTrue(URL(fileURLWithPath: dir).resolvingSymlinksInPath().path.hasPrefix(tmp), dir)
        XCTAssertEqual(try mode(dir), 0o700)
        XCTAssertTrue(p.controlPath.hasPrefix(dir + "/"))
        XCTAssertLessThan(p.controlPath.utf8.count, 104)
        XCTAssertTrue(fm.fileExists(atPath: p.controlPath))
        await p.close()
        XCTAssertFalse(fm.fileExists(atPath: dir))
    }

    func testControlDirectoryWithLooseModeIsRefused() async throws {
        let planted = scratch.appendingPathComponent("ctl")
        try fm.createDirectory(at: planted, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o755])
        let p = SSHProvider(info, controlDirectory: planted)
        do {
            try await p.connect()
            XCTFail("a group/world-accessible control directory must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("unsafe"), error.localizedDescription)
        }
        await p.close()
    }
}
