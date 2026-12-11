import XCTest
@testable import DualCommander

/// FEAT-9b: with "Use sudo" on, every remote command and the sftp server run through
/// `sudo -n` (passwordless only). The test sshd runs as the current user, so a stub "sudo"
/// script stands in: it logs its arguments, insists on `-n`, and execs the rest.
final class SSHSudoTests: XCTestCase {
    var port: Int!
    var dir: URL!
    var root: URL!

    override func setUp() async throws {
        guard let p = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        port = p
        dir = URL(fileURLWithPath: "/tmp/dcmd-sudo-\(UUID().uuidString.prefix(8))")
        root = dir.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private var log: URL { dir.appendingPathComponent("sudo.log") }

    /// A stub sudo: logs "$*", refuses to run without -n, then execs the command.
    private func stub(_ name: String, body: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" | tr '\\n' ' ' >> '\(log.path)'; echo >> '\(log.path)'\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
        return url.path
    }

    private func passwordless() throws -> String {
        try stub("sudo-ok", body: """
            [ "$1" = "-n" ] || { echo "stub: -n required" >&2; exit 1; }
            shift
            [ "$1" = "--" ] && shift
            exec "$@"
            """)
    }

    private func provider(sudo: Bool = true, sudoCommand: String) -> SSHProvider {
        SSHProvider(SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port, sudo: sudo),
                    knownHostsFile: TestSSH.knownHosts, trustHostKey: { _ in true }, sudoCommand: sudoCommand)
    }

    private var logLines: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testEndpointAndTitleMarkSudo() {
        let plain = SSHConnectionInfo(host: "h", user: "u")
        var sudo = plain
        sudo.sudo = true
        XCTAssertEqual(SSHProvider.endpointID(for: plain), "ssh://u@h:22")
        XCTAssertEqual(SSHProvider.endpointID(for: sudo), "ssh://u@h:22?sudo")
        XCTAssertEqual(SSHProvider(sudo).title, "u@h (sudo)")
        let saved = SavedConnection(name: "x", host: "h", user: "u", hasPassword: false, sudo: true)
        XCTAssertTrue(saved.info(password: nil).sudo)
        XCTAssertEqual(saved.endpointID, "ssh://u@h:22?sudo")
    }

    func testRestoreReopensTheSudoConnectionNotThePlainOne() {
        let plain = SavedConnection(name: "p", host: "h", user: "u", hasPassword: false)
        let sudo = SavedConnection(name: "s", host: "h", user: "u", hasPassword: false, sudo: true)
        let pane = PaneSession(path: "/etc", endpoint: sudo.endpointID, sortColumn: .name, ascending: true, showHidden: false)
        XCTAssertEqual(RestorePlan.make(pane, saved: [plain, sudo], sshHosts: ["h"]), .saved(sudo, "/etc"))
    }

    func testSavedConnectionsWithoutTheFieldDecodeAsNoSudo() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"x","host":"h","hasPassword":false}"#
        let c = try JSONDecoder().decode(SavedConnection.self, from: Data(json.utf8))
        XCTAssertFalse(c.info(password: nil).sudo)
    }

    func testCommandsAndSftpRunThroughSudoN() async throws {
        let ssh = provider(sudoCommand: try passwordless())
        try await ssh.connect()
        defer { Task { await ssh.close() } }

        try await ssh.makeDirectory(root.appendingPathComponent("made").path)
        let names = try await ssh.list(root.path).map(\.name)
        XCTAssertEqual(names, ["made"])
        let file = dir.appendingPathComponent("up.txt")
        try Data("up".utf8).write(to: file)
        try await ssh.upload(file.path, to: root.appendingPathComponent("up.txt").path)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("up.txt"), encoding: .utf8), "up")
        let back = dir.appendingPathComponent("back.txt")
        try await ssh.download(root.appendingPathComponent("up.txt").path, to: back.path)
        XCTAssertEqual(try String(contentsOf: back, encoding: .utf8), "up")

        let lines = logLines
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("-n ") }, lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains { $0.contains("mkdir") }, lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains { $0.trimmingCharacters(in: .whitespaces).hasSuffix("sftp-server") }, "sftp server runs under sudo: \(lines)")
    }

    func testWithoutSudoTheStubIsNeverUsed() async throws {
        let ssh = provider(sudo: false, sudoCommand: try passwordless())
        try await ssh.connect()
        _ = try await ssh.list(root.path)
        await ssh.close()
        XCTAssertEqual(logLines, [])
    }

    func testSudoThatWantsAPasswordFailsClearlyAtConnect() async throws {
        let ask = try stub("sudo-ask", body: "echo 'sudo: a password is required' >&2\nexit 1")
        let ssh = provider(sudoCommand: ask)
        do {
            try await ssh.connect()
            XCTFail("expected an error")
        } catch {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("password"), text)
            XCTAssertTrue(text.contains("NOPASSWD"), text)
        }
        await ssh.close()
        XCTAssertTrue(logLines.allSatisfy { $0.hasPrefix("-n ") }, "never prompts: \(logLines)")
    }

    func testRealSudoWithoutNopasswdFailsClearly() async throws {
        // The real sudo with -n never prompts; for this user it either works or says a password
        // is required. Only the second outcome is checked.
        let probe = try await Shell.run("/usr/bin/sudo", ["-n", "true"])
        if probe.status == 0 { throw XCTSkip("this user has passwordless sudo") }
        let ssh = provider(sudoCommand: "sudo")
        do {
            try await ssh.connect()
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("NOPASSWD"), error.localizedDescription)
        }
        await ssh.close()
    }
}
