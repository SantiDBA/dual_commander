import XCTest
@testable import DualCommander

/// FEAT-7: Open in Terminal at the active pane's folder.
@MainActor
final class TerminalTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var opened: [[String]] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-term-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        opened = []
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }

    /// A model whose `open` calls are recorded instead of launching Terminal.
    private func model(_ provider: any FileSystemProvider, at path: String) async -> AppModel {
        let m = AppModel()
        m.openCommand = { [weak self] args in self?.opened.append(args) }
        await m.left.setProvider(provider, home: path, initialPath: path)
        await m.right.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        m.active = .left
        return m
    }

    private func run(_ exe: String, _ args: [String], input: String) async throws -> ProcessResult {
        try await Shell.run(exe, args, input: Data(input.utf8))
    }

    func testQuoting() {
        XCTAssertEqual(TerminalLauncher.quote("a b"), "'a b'")
        XCTAssertEqual(TerminalLauncher.quote("it's"), "'it'\\''s'")
        XCTAssertEqual(TerminalLauncher.quote("$(rm -rf ~)"), "'$(rm -rf ~)'")
    }

    func testLocalPaneOpensTerminalInItsFolder() async throws {
        let m = await model(LocalProvider(), at: root.path)
        await m.openTerminal()
        XCTAssertNil(m.errorMessage)
        XCTAssertEqual(opened, [["-a", "Terminal", root.path]])
    }

    func testInsideAnArchiveOpensTheFolderHoldingIt() async throws {
        try "x".write(toFile: p("f.txt"), atomically: true, encoding: .utf8)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", p("a.zip"), "f.txt"]
        zip.currentDirectoryURL = root
        try zip.run(); zip.waitUntilExit()
        let m = await model(LocalProvider(), at: root.path)
        m.open(in: m.left, ids: [p("a.zip")])
        for _ in 0..<2000 where !(m.left.provider is ArchiveProvider) { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(m.left.isInArchive)
        await m.openTerminal()
        XCTAssertEqual(opened, [["-a", "Terminal", root.path]])
    }

    func testFailureToLaunchIsReported() async throws {
        let m = await model(LocalProvider(), at: root.path)
        m.openCommand = { _ in throw AppError("no Terminal") }
        await m.openTerminal()
        XCTAssertEqual(m.errorMessage, "no Terminal")
    }

    func testRemotePaneRunsASelfDeletingSSHScript() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let dir = p("it's a \"dir\" $(x)")
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let ssh = TestSSH.provider(port: port)
        try await ssh.connect()
        let m = await model(ssh, at: dir)
        await m.openTerminal()
        XCTAssertNil(m.errorMessage)
        let args = try XCTUnwrap(opened.first)
        XCTAssertEqual(Array(args.prefix(2)), ["-a", "Terminal"])
        let script = try XCTUnwrap(args.last)
        XCTAssertTrue(script.hasSuffix(".command"))
        let attrs = try fm.attributesOfItem(atPath: script)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let text = try String(contentsOfFile: script, encoding: .utf8)
        XCTAssertTrue(text.contains("UserKnownHostsFile=\(TestSSH.knownHosts)"), "same host-key policy as the pane")
        XCTAssertTrue(text.contains("StrictHostKeyChecking=yes"))
        XCTAssertFalse(text.contains("ControlPath=\(ssh.controlPath)"), "independent of the app's connection")

        // What Terminal would do: run it. The remote login shell reads "pwd" from stdin.
        let r = try await run("/bin/sh", [script], input: "pwd\n")
        XCTAssertEqual(r.status, 0, r.stderrTrimmed)
        XCTAssertTrue(r.stdoutString.contains(dir), r.stdoutString)
        XCTAssertFalse(fm.fileExists(atPath: script), "the script removes itself")
        XCTAssertFalse(fm.fileExists(atPath: p("x")), "nothing in the path was run")
        await ssh.close()
    }

    func testRemoteFolderThatIsGoneStillOpensAShell() async throws {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let ssh = TestSSH.provider(port: port)
        try await ssh.connect()
        let args = await ssh.terminalArguments(path: p("gone"))
        XCTAssertEqual(args.first, "/usr/bin/ssh")
        let r = try await run(args[0], Array(args.dropFirst()), input: "echo alive\n")
        XCTAssertTrue(r.stdoutString.contains("alive"), r.stdoutString + r.stderrTrimmed)
        XCTAssertTrue(r.stderrTrimmed.contains("cannot open"), r.stderrTrimmed)
        await ssh.close()
    }
}
