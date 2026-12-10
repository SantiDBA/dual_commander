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
        let p = SSHProvider(info, knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true })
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
        let p = SSHProvider(info, controlDirectory: planted, knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true })
        do {
            try await p.connect()
            XCTFail("a group/world-accessible control directory must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("unsafe"), error.localizedDescription)
        }
        await p.close()
    }

    // SEC-5

    private func run(_ exe: String, _ args: [String]) async throws -> String {
        let r = try await Shell.run(exe, args)
        XCTAssertEqual(r.status, 0, r.stderr)
        return r.stdoutString
    }

    /// SHA256 fingerprint of the test sshd's host key, straight from its public key file.
    private func serverFingerprint() async throws -> String {
        let out = try await run("/usr/bin/ssh-keygen", ["-lf", "/tmp/dcmd-test-sshd/host_key.pub"])
        return String(out.split(separator: " ")[1])
    }

    func testUnknownHostKeyIsOfferedThenSavedOnTrust() async throws {
        let kh = scratch.appendingPathComponent("known_hosts").path
        let rec = HostKeyRecorder(reply: true)
        let p = SSHProvider(info, knownHostsFile: kh, trustHostKey: rec.handler)
        try await p.connect()
        _ = try await p.homeDirectory()
        await p.close()

        XCTAssertEqual(rec.prompts.count, 1)
        let fp = try await serverFingerprint()
        XCTAssertTrue(rec.prompts[0].fingerprints.contains { $0.contains(fp) }, "\(rec.prompts[0].fingerprints) vs \(fp)")
        XCTAssertEqual(rec.prompts[0].knownHostsFile, kh)
        let saved = try await run("/usr/bin/ssh-keygen", ["-lf", kh])
        XCTAssertTrue(saved.contains(fp), saved)

        let again = HostKeyRecorder(reply: false)
        let p2 = SSHProvider(info, knownHostsFile: kh, trustHostKey: again.handler)
        try await p2.connect()
        await p2.close()
        XCTAssertTrue(again.prompts.isEmpty, "a saved key must not prompt again")
    }

    func testRejectedHostKeyFailsAndSavesNothing() async throws {
        let kh = scratch.appendingPathComponent("known_hosts").path
        let rec = HostKeyRecorder(reply: false)
        let p = SSHProvider(info, knownHostsFile: kh, trustHostKey: rec.handler)
        do {
            try await p.connect()
            XCTFail("an untrusted host key must not connect")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not trusted"), error.localizedDescription)
        }
        await p.close()
        XCTAssertEqual(rec.prompts.count, 1)
        XCTAssertEqual((try? Data(contentsOf: URL(fileURLWithPath: kh)))?.count ?? 0, 0)
    }

    func testNoTrustHandlerRefusesUnknownKey() async throws {
        let kh = scratch.appendingPathComponent("known_hosts").path
        let p = SSHProvider(info, knownHostsFile: kh)
        do {
            try await p.connect()
            XCTFail("without a trust handler an unknown key must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not trusted"), error.localizedDescription)
        }
        await p.close()
    }

    func testChangedHostKeyIsReportedWithoutPrompt() async throws {
        let key = scratch.appendingPathComponent("other").path
        _ = try await run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key])
        let pub = try String(contentsOfFile: key + ".pub", encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
        let kh = scratch.appendingPathComponent("known_hosts").path
        try "[127.0.0.1]:\(info.port!) \(pub)\n".write(toFile: kh, atomically: true, encoding: .utf8)

        let rec = HostKeyRecorder(reply: true)
        let p = SSHProvider(info, knownHostsFile: kh, trustHostKey: rec.handler)
        do {
            try await p.connect()
            XCTFail("a changed host key must not connect")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed"), error.localizedDescription)
        }
        await p.close()
        XCTAssertTrue(rec.prompts.isEmpty, "a changed key is never offered for trust")
    }
}
