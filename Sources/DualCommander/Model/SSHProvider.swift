import Foundation

struct SSHConnectionInfo: Hashable, Sendable {
    var host: String
    var user: String?
    var port: Int?
    var password: String?
    var initialPath: String?
    /// Private key for this server (`IdentityFile`); `~` is expanded.
    var identityFile: String?
    /// `[user@]host[:port]` reached first; the connection is tunnelled through it (`-W`).
    var jumpHost: String?
    /// FEAT-9b: run every command and the sftp server through `sudo -n` (passwordless only).
    var sudo = false

    var display: String {
        var s = host
        if let user, !user.isEmpty { s = "\(user)@\(s)" }
        if let port { s += ":\(port)" }
        return s
    }

    /// Refuses values that ssh would read as options or that cannot be quoted safely, before
    /// any ssh process runs.
    func validate() throws {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { throw AppError("Host is required.") }
        guard !h.hasPrefix("-"), !h.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue.map { $0 < 32 } == true })
        else { throw AppError("Host “\(host)” is not valid.") }
        if let user, user.hasPrefix("-") || user.contains(where: { $0.isWhitespace || $0.isNewline }) {
            throw AppError("User “\(user)” is not valid.")
        }
        if let port, !(1...65535).contains(port) { throw AppError("Port \(port) is out of range (1–65535).") }
        if let f = identityFile, !f.isEmpty {
            if f.contains("\"") || f.contains("\\") || f.contains(where: \.isNewline) {
                throw AppError("Identity file “\(f)” cannot contain quotes, backslashes or line breaks.")
            }
            var isDir: ObjCBool = false
            let path = Self.expandTilde(f)
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                throw AppError("Identity file “\(f)” is not a file.")
            }
        }
        if let j = jumpHost, !j.isEmpty, JumpHost(j) == nil {
            throw AppError("Jump host “\(j)” is not valid: use [user@]host[:port].")
        }
    }

    nonisolated static func expandTilde(_ path: String) -> String {
        if path == "~" { return NSHomeDirectory() }
        if path.hasPrefix("~/") { return NSHomeDirectory() + path.dropFirst(1) }
        return path
    }
}

/// A parsed `[user@]host[:port]` jump host. Names may not start with `-`, so nothing reads
/// as an ssh option.
struct JumpHost: Equatable, Sendable {
    var user: String?
    var host: String
    var port: Int?

    init?(_ text: String) {
        let name = "[A-Za-z0-9._][A-Za-z0-9._-]*"
        let pattern = "^(?:(\(name))@)?(\(name))(?::([0-9]{1,5}))?$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        user = group(1)
        host = group(2) ?? ""
        if let p = group(3) {
            guard let n = Int(p), (1...65535).contains(n) else { return nil }
            port = n
        }
    }
}

/// The master connection ended after it had worked (network drop, sleep, server restart).
/// Nothing reconnects silently: a new master could prompt for a host key or re-authenticate
/// in the middle of an operation, so the user chooses Reconnect.
struct ConnectionLostError: LocalizedError, Sendable {
    let display: String
    var errorDescription: String? {
        "The connection to \(display) was lost. Choose Reconnect in the pane to connect again."
    }
}

/// A server's host key that is not in known_hosts yet, offered to the user before trusting it.
struct HostKeyPrompt: Sendable {
    /// What the user typed (alias or host, with port when not 22).
    let host: String
    /// `ssh-keygen -l` lines, e.g. `256 SHA256:… [host]:2222 (ED25519)`.
    let fingerprints: [String]
    /// Where the key is saved when trusted.
    let knownHostsFile: String
}

/// Asks whether to trust a host key; true saves it and connects.
typealias HostKeyTrust = @Sendable (HostKeyPrompt) async -> Bool

/// Remote file system over the system OpenSSH client (`/usr/bin/ssh` + `/usr/bin/sftp`).
///
/// One ControlMaster connection is kept per provider; every listing/command/transfer
/// is multiplexed over it, so authentication happens once and the user's
/// `~/.ssh/config`, keys and agent are honored. A password (if given) is fed to the
/// master once through SSH_ASKPASS and a one-shot FIFO, and kept only in memory.
actor SSHProvider: FileSystemProvider {
    nonisolated let info: SSHConnectionInfo
    nonisolated let endpointID: String
    nonisolated let title: String
    nonisolated let isRemote = true

    /// Private 0700 directory holding the ControlMaster socket, askpass helper and logs.
    nonisolated let controlDirectory: URL
    nonisolated let controlPath: String
    private var workDir: URL { controlDirectory }
    /// True once `controlDirectory` was created or verified as ours (so close() may remove it).
    private var ownsControlDirectory = false
    private var master: Process?
    private var connecting: Task<Void, Error>?

    private static let ssh = "/usr/bin/ssh"
    private static let sftp = "/usr/bin/sftp"

    nonisolated static func endpointID(for info: SSHConnectionInfo) -> String {
        "ssh://\(info.user ?? "")@\(info.host):\(info.port ?? 22)" + (info.sudo ? "?sudo" : "")
    }

    /// The sudo program on the remote host (tests point it at a stub).
    private let sudoCommand: String
    /// The remote sftp-server path, found once sudo is known to work without a password.
    private var sudoSftpServer: String?

    /// known_hosts override (tests); nil = the user's ssh configuration.
    private let knownHostsFile: String?
    private let trustHostKey: HostKeyTrust?

    init(_ info: SSHConnectionInfo, controlDirectory: URL? = nil,
         knownHostsFile: String? = nil, trustHostKey: HostKeyTrust? = nil, sudoCommand: String = "sudo") {
        self.info = info
        self.sudoCommand = sudoCommand
        self.knownHostsFile = knownHostsFile
        self.trustHostKey = trustHostKey
        self.endpointID = Self.endpointID(for: info)
        self.title = info.display + (info.sudo ? " (sudo)" : "")
        self.controlDirectory = controlDirectory ?? Self.makeControlDirectoryURL()
        self.controlPath = self.controlDirectory.appendingPathComponent("m.sock").path
    }

    /// `$TMPDIR/dcmd-<8hex>` — the per-user temp dir, not the shared `/tmp`. Unix socket paths
    /// are limited to 104 bytes; an unusually long `$TMPDIR` falls back to a uid-named `/tmp` dir
    /// (still verified as owner-only before use).
    nonisolated static func makeControlDirectoryURL() -> URL {
        let tag = UUID().uuidString.prefix(8).lowercased()
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("dcmd-\(tag)")
        if d.appendingPathComponent("m.sock").path.utf8.count < 100 { return d }
        return URL(fileURLWithPath: "/tmp/dcmd-\(getuid())-\(tag)")
    }

    /// Creates the control directory 0700, or accepts an existing one only when it is a real
    /// directory owned by this user with no group/other access.
    private func prepareControlDirectory() throws {
        let path = controlDirectory.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw AppError("Cannot create \(path): \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
              st.st_mode & 0o077 == 0 else {
            throw AppError("Refusing to use \(path) for the SSH connection: it is unsafe (not a private directory owned by you).")
        }
        ownsControlDirectory = true
    }

    // MARK: Connection

    /// Port, user and timeouts. ssh keeps the FIRST value given for an option, so host-key
    /// options are passed before these and never repeated.
    private var commonOptions: [String] {
        var o = ["-o", "ServerAliveInterval=30",
                 "-o", "ServerAliveCountMax=4",
                 "-o", "ConnectTimeout=15"]
        if let port = info.port { o += ["-o", "Port=\(port)"] }
        if let user = info.user, !user.isEmpty { o += ["-o", "User=\(user)"] }
        return o + Self.routeOptions(for: info, hostKeyOptions: hostKeyOptions)
    }

    /// `IdentityFile` and, for a jump host, a `ProxyCommand` running our own ssh to it.
    /// Not `-J`: ProxyJump does not pass our host-key options (or the known_hosts override)
    /// to the jump hop, so it would follow the user's config instead of our policy.
    nonisolated static func routeOptions(for info: SSHConnectionInfo, hostKeyOptions: [String]) -> [String] {
        // ssh expands % tokens in IdentityFile.
        let identity = info.identityFile.flatMap { f -> String? in
            f.isEmpty ? nil : "IdentityFile=\"\(SSHConnectionInfo.expandTilde(f).replacingOccurrences(of: "%", with: "%%"))\""
        }
        var o: [String] = []
        if let identity { o += ["-o", identity] }
        guard let text = info.jumpHost, !text.isEmpty, let jump = JumpHost(text) else { return o }
        var args = ["-o", "ControlPath=none", "-o", "ControlMaster=no", "-o", "BatchMode=yes"] + hostKeyOptions
            + ["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=4", "-o", "ConnectTimeout=15"]
        if let port = jump.port { args += ["-o", "Port=\(port)"] }
        if let user = jump.user { args += ["-o", "User=\(user)"] }
        if let identity { args += ["-o", identity] }
        // The command line runs through /bin/sh after ssh expands % tokens in it.
        let quoted = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let command = "\(ssh) " + quoted.replacingOccurrences(of: "%", with: "%%") + " -W %h:%p -- '\(jump.host)'"
        return o + ["-o", "ProxyCommand=\(command)"]
    }

    /// Never trust a host key silently: unknown keys go through `trustHostKey` first.
    private var hostKeyOptions: [String] {
        var o = ["-o", "StrictHostKeyChecking=yes"]
        if let knownHostsFile {
            o += ["-o", "UserKnownHostsFile=\(knownHostsFile)", "-o", "GlobalKnownHostsFile=/dev/null"]
        }
        return o
    }

    private var baseOptions: [String] {
        ["-o", "ControlPath=\(controlPath)"] + hostKeyOptions + commonOptions
    }

    /// Options for commands that ride the existing master connection.
    private var muxOptions: [String] {
        baseOptions + ["-o", "ControlMaster=no", "-o", "BatchMode=yes"]
    }

    func connect() async throws { try await ensureMaster() }

    /// FEAT-7: an interactive ssh session in `path`, as a new connection (not the app's
    /// multiplexed one, so it survives the app) with the same host-key policy and route.
    func terminalArguments(path: String) -> [String] {
        [Self.ssh, "-t", "-o", "ControlPath=none", "-o", "ControlMaster=no"] + hostKeyOptions + commonOptions
            + ["--", info.host, TerminalLauncher.remoteCommand(cd: path)]
    }

    /// True once a working master ended; cleared by `reconnect()`.
    private(set) var isConnectionLost = false
    private var everConnected = false

    /// The running master's pid (tests use it to simulate a dropped connection).
    var masterProcessIdentifier: Int32? {
        guard let m = master, m.isRunning else { return nil }
        return m.processIdentifier
    }

    /// Drops the old master, if any, and connects again with the same settings.
    func reconnect() async throws {
        if let m = master {
            if m.isRunning { m.terminate() }
            SSHMasterRegistry.shared.remove(m)
        }
        master = nil
        everConnected = false
        isConnectionLost = false
        do {
            try await ensureMaster()
        } catch {
            everConnected = true   // still lost: Reconnect stays offered
            isConnectionLost = true
            throw error
        }
    }

    private func ensureMaster() async throws {
        if let m = master, m.isRunning { return }
        if everConnected { throw connectionDropped() }
        if let t = connecting { return try await t.value }
        let t = Task { try await self.startMaster() }
        connecting = t
        defer { connecting = nil }
        try await t.value
        everConnected = true
        if info.sudo && sudoSftpServer == nil { try await probeSudo() }
    }

    /// FEAT-9b: checks that `sudo -n` works (never answering a password prompt) and finds the
    /// sftp-server to run under it.
    private func probeSudo() async throws {
        let find = "for p in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server "
            + "/usr/libexec/sftp-server /usr/lib/ssh/sftp-server /usr/lib/sftp-server "
            + "/usr/local/libexec/sftp-server; do [ -x \"$p\" ] && { echo \"$p\"; exit 0; }; done; exit 0"
        remoteCommandCount += 1
        let r = try await Shell.run(Self.ssh, muxOptions + ["--", info.host, sudoWrapped(find)])
        try checkLost(r)
        guard r.status == 0 else {
            let detail = r.stderrTrimmed
            let needsPassword = detail.range(of: "password", options: .caseInsensitive) != nil
                || detail.range(of: "terminal is required", options: .caseInsensitive) != nil
            if needsPassword {
                throw AppError("sudo on \(info.display) asks for a password. Dual Commander only supports passwordless sudo (NOPASSWD in sudoers); turn off “Use sudo” or allow it without a password.\n\(detail)")
            }
            throw AppError("sudo -n failed on \(info.display) (status \(r.status)). Only passwordless sudo (NOPASSWD) is supported.\n\(detail)")
        }
        guard let server = r.stdoutString.split(separator: "\n").last.map(String.init), server.hasPrefix("/") else {
            throw AppError("No sftp-server found on \(info.display), so files cannot be transferred with sudo.")
        }
        sudoSftpServer = server
    }

    /// `command` as given, or run by sh under `sudo -n` when the connection uses sudo.
    private func sudoWrapped(_ command: String) -> String {
        info.sudo ? "\(sudoCommand) -n -- sh -c \(sq(command))" : command
    }

    private func connectionDropped() -> ConnectionLostError {
        if let m = master { SSHMasterRegistry.shared.remove(m) }
        master = nil
        isConnectionLost = true
        return ConnectionLostError(display: info.display)
    }

    /// ssh exits 255 when the connection fails; with the master gone that is a lost connection.
    private func checkLost(_ r: ProcessResult) throws {
        if r.status == 255, everConnected, master?.isRunning != true { throw connectionDropped() }
    }

    private func startMaster() async throws {
        do {
            try await launchMaster()
        } catch let e as HostKeyUnknown {
            try await trustUnknownHostKey(after: e.log)
            try await launchMaster()
        }
    }

    private struct HostKeyUnknown: Error { let log: String }

    private func launchMaster() async throws {
        let fm = FileManager.default
        try prepareControlDirectory()
        try? fm.removeItem(atPath: controlPath)

        var args = baseOptions + ["-o", "ControlMaster=yes", "-o", "ControlPersist=no", "-N"]
        var env = ProcessInfo.processInfo.environment
        var secret: OneShotSecret?
        defer { secret?.finish() }
        if let pw = info.password, !pw.isEmpty {
            let askpass = workDir.appendingPathComponent("askpass.sh")
            try OneShotSecret.askpassScript.write(to: askpass, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
            let s = try OneShotSecret(secret: pw, in: workDir)
            secret = s
            env["SSH_ASKPASS"] = askpass.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = env["DISPLAY"] ?? ":0"
            env[OneShotSecret.environmentKey] = s.path
            args += ["-o", "NumberOfPasswordPrompts=1"]
        } else {
            args += ["-o", "BatchMode=yes"]
        }
        args += ["--", info.host]

        let log = workDir.appendingPathComponent("master.log")
        fm.createFile(atPath: log.path, contents: nil)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.ssh)
        p.arguments = args
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = try FileHandle(forWritingTo: log)
        try p.run()
        master = p
        SSHMasterRegistry.shared.add(p)

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if !p.isRunning {
                master = nil
                SSHMasterRegistry.shared.remove(p)
                let msg = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if msg.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                    throw AppError("""
                        The host key of \(info.display) has changed since you last connected. \
                        Someone could be intercepting the connection, or the server was reinstalled. \
                        Dual Commander will not connect. If the change is expected, remove the old key \
                        with `ssh-keygen -R <host>` and connect again.
                        """)
                }
                if msg.contains("Host key verification failed") { throw HostKeyUnknown(log: msg) }
                throw AppError(msg.isEmpty
                    ? "ssh to \(info.display) exited with status \(p.terminationStatus)"
                    : "ssh to \(info.display) failed:\n\(msg)")
            }
            if fm.fileExists(atPath: controlPath) {
                let r = try await Shell.run(Self.ssh, baseOptions + ["-O", "check", "--", info.host])
                if r.status == 0 { return }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        p.terminate()
        master = nil
        SSHMasterRegistry.shared.remove(p)
        throw AppError("Timed out connecting to \(info.display)")
    }

    // MARK: Host keys

    /// Fetches the server's key with a connection that authenticates nothing, shows its
    /// fingerprint, and on trust appends it to the user's known_hosts.
    private func trustUnknownHostKey(after log: String) async throws {
        let notTrusted = "The host key of \(info.display) is not trusted, so Dual Commander did not connect."
        guard let trustHostKey else { throw AppError(notTrusted) }

        let probe = workDir.appendingPathComponent("probe_known_hosts")
        FileManager.default.createFile(atPath: probe.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: probe) }
        let probeArgs = ["-o", "ControlPath=none", "-o", "ControlMaster=no",
                         "-o", "UserKnownHostsFile=\(probe.path)", "-o", "GlobalKnownHostsFile=/dev/null",
                         "-o", "StrictHostKeyChecking=accept-new", "-o", "UpdateHostKeys=no",
                         "-o", "BatchMode=yes", "-o", "PreferredAuthentications=none",
                         "-o", "PubkeyAuthentication=no", "-o", "PasswordAuthentication=no",
                         "-o", "KbdInteractiveAuthentication=no", "-o", "GSSAPIAuthentication=no",
                         "-o", "HostbasedAuthentication=no"]
            + commonOptions + ["--", info.host, "true"]
        let r = try await Shell.run(Self.ssh, probeArgs)   // fails at auth by design
        let lines = (try? String(contentsOf: probe, encoding: .utf8)) ?? ""
        guard !lines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError("Could not read the host key of \(info.display):\n\(r.stderrTrimmed.isEmpty ? log : r.stderrTrimmed)")
        }
        let fp = try await Shell.run("/usr/bin/ssh-keygen", ["-lf", probe.path])
        let fingerprints = fp.stdoutString.split(separator: "\n").map(String.init)
        guard fp.status == 0, !fingerprints.isEmpty else { throw AppError("Could not fingerprint the host key of \(info.display)") }

        let target = try await userKnownHostsFile()
        guard await trustHostKey(HostKeyPrompt(host: info.display, fingerprints: fingerprints,
                                               knownHostsFile: target)) else {
            throw AppError(notTrusted)
        }
        try Self.append(lines, toKnownHosts: target)
    }

    /// The first UserKnownHostsFile ssh would use for this host (from `ssh -G`).
    private func userKnownHostsFile() async throws -> String {
        if let knownHostsFile { return knownHostsFile }
        let r = try await Shell.run(Self.ssh, ["-G"] + commonOptions + ["--", info.host])
        let line = r.stdoutString.split(separator: "\n").first { $0.hasPrefix("userknownhostsfile ") }
        let value = line.map { String($0.dropFirst("userknownhostsfile ".count)) } ?? ""
        // One path with spaces, or several space-separated paths: prefer an existing whole value.
        let path = FileManager.default.fileExists(atPath: value) ? value : String(value.split(separator: " ").first ?? "")
        guard path.hasPrefix("/"), path != "/dev/null" else {
            throw AppError("Your ssh configuration has no known_hosts file to save the host key of \(info.display) in.")
        }
        return path
    }

    nonisolated static func append(_ lines: String, toKnownHosts path: String) throws {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        if !fm.fileExists(atPath: dir) {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if !fm.fileExists(atPath: path) {
            guard fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw AppError("Cannot create \(path)")
            }
        }
        let h = try FileHandle(forUpdating: URL(fileURLWithPath: path))
        defer { try? h.close() }
        let end = try h.seekToEnd()
        var text = lines.hasSuffix("\n") ? lines : lines + "\n"
        if end > 0 {
            try h.seek(toOffset: end - 1)
            if h.readData(ofLength: 1) != Data("\n".utf8) { text = "\n" + text }
            try h.seekToEnd()
        }
        try h.write(contentsOf: Data(text.utf8))
    }

    func close() async {
        if let m = master {
            if m.isRunning { m.terminate() }
            SSHMasterRegistry.shared.remove(m)
        }
        master = nil
        everConnected = false
        if ownsControlDirectory {
            try? FileManager.default.removeItem(at: controlDirectory)
            ownsControlDirectory = false
        }
    }

    // MARK: Command helpers

    /// Remote commands (ssh and sftp) run so far; tests use it to check batching.
    private(set) var remoteCommandCount = 0

    private func runRemote(_ command: String, input: Data? = nil) async throws -> ProcessResult {
        try await ensureMaster()
        remoteCommandCount += 1
        let r = try await Shell.run(Self.ssh, muxOptions + ["--", info.host, sudoWrapped(command)], input: input)
        try checkLost(r)
        return r
    }

    @discardableResult
    private func checked(_ command: String, input: Data? = nil) async throws -> ProcessResult {
        let r = try await runRemote(command, input: input)
        guard r.status == 0 else {
            throw AppError(r.stderr.isEmpty ? "Remote command failed (status \(r.status))" : r.stderrTrimmed)
        }
        return r
    }

    private func sftpBatch(_ commands: [String]) async throws {
        try await ensureMaster()
        remoteCommandCount += 1
        let input = commands.joined(separator: "\n") + "\n"
        // A -s value containing "/" is run as the server command instead of a subsystem.
        let server = info.sudo ? ["-s", "\(sudoCommand) -n \(sq(sudoSftpServer ?? "/usr/libexec/sftp-server"))"] : []
        let r = try await Shell.run(Self.sftp, muxOptions + server + ["-b", "-", "--", info.host],
                                    input: Data(input.utf8))
        try checkLost(r)
        guard r.status == 0 else {
            throw AppError(r.stderr.isEmpty ? "sftp failed (status \(r.status))" : r.stderrTrimmed)
        }
    }

    /// Single-quotes a string for the remote POSIX shell.
    private func sq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Double-quotes a path for an sftp batch command. Batches are line-based, so a name with
    /// a control character (newline above all) cannot be expressed and is refused.
    nonisolated static func sftpQuote(_ s: String) throws -> String {
        guard !PathUtil.hasControlCharacters(s) else {
            throw AppError("“\((s as NSString).lastPathComponent.debugDescription.dropFirst().dropLast())” contains a control character and cannot be transferred over SFTP.")
        }
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: FileSystemProvider

    private var home: String?

    func homeDirectory() async throws -> String {
        let r = try await checked("pwd")
        let h = r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        home = h.hasPrefix("/") ? h : "/"
        return home!
    }

    private func cachedHome() async throws -> String {
        if let home { return home }
        return try await homeDirectory()
    }

    /// nil = not probed yet; false = remote `find` lacks -printf (BSD/macOS/busybox) → use perl.
    private var gnuFind: Bool?

    private static let findFormat = "'%y\\t%Y\\t%s\\t%T@\\t%M\\t%f\\0'"
    private static let perlLister = """
        perl -e 'opendir(my $d, ".") or die "$!\\n"; while (defined(my $n = readdir $d)) { next if $n eq "." or $n eq ".."; my @s = lstat($n) or next; my $t = -l _ ? "l" : -d _ ? "d" : "f"; my $T = $t eq "l" ? (-d $n ? "d" : "f") : $t; printf "%s\\t%s\\t%d\\t%d\\t#%o\\t%s\\0", $t, $T, $s[7], $s[9], $s[2] & 07777, $n; }'
        """

    func list(_ path: String) async throws -> [FileItem] {
        // NUL-separated records so any file name (spaces, tabs, newlines) survives.
        // Fields: type, symlink-target type, size, mtime epoch, perms, name.
        var r: ProcessResult
        if gnuFind != false {
            r = try await runRemote("cd \(sq(path)) && find . -mindepth 1 -maxdepth 1 -printf \(Self.findFormat)")
            if r.status != 0 && r.stdout.isEmpty && r.stderr.contains("printf") {
                gnuFind = false
                r = try await runRemote("cd \(sq(path)) && \(Self.perlLister)")
            } else if r.status == 0 || !r.stdout.isEmpty {
                gnuFind = true
            }
        } else {
            r = try await runRemote("cd \(sq(path)) && \(Self.perlLister)")
        }
        if r.status != 0 && r.stdout.isEmpty {
            throw AppError(r.stderr.isEmpty ? "Cannot list \(path)" : r.stderrTrimmed)
        }
        var items: [FileItem] = []
        for record in r.stdout.split(separator: 0) {
            let line = String(decoding: record, as: UTF8.self)
            let f = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false)
            guard f.count == 6 else { continue }
            let isLink = f[0] == "l"
            let isDir = f[0] == "d" || (isLink && f[1] == "d")
            let name = String(f[5])
            var perms = String(f[4])
            if perms.hasPrefix("#"), let mode = Int(perms.dropFirst(), radix: 8) {
                perms = PathUtil.permissionString(mode: mode, isDirectory: f[0] == "d", isSymlink: isLink)
            }
            items.append(FileItem(
                name: name, path: PathUtil.join(path, name), isDirectory: isDir, isSymlink: isLink,
                size: Int64(f[2]) ?? 0,
                modified: Date(timeIntervalSince1970: Double(f[3]) ?? 0),
                permissions: perms))
        }
        return items
    }

    func exists(_ path: String) async throws -> Bool {
        try await runRemote("test -e \(sq(path)) || test -L \(sq(path))").status == 0
    }

    /// Names per remote command; keeps the command line far below any server's ARG_MAX.
    private static let batchSize = 400

    /// One `sh` loop per batch prints the names that exist, NUL-separated.
    func existing(_ names: [String], in dir: String) async throws -> Set<String> {
        var found = Set<String>()
        for start in stride(from: 0, to: names.count, by: Self.batchSize) {
            let chunk = names[start..<min(start + Self.batchSize, names.count)]
            let script = "cd \(sq(dir)) 2>/dev/null || exit 0; for n in \(chunk.map(sq).joined(separator: " ")); do "
                + "if test -e \"$n\" || test -L \"$n\"; then printf '%s\\0' \"$n\"; fi; done"
            let r = try await checked("sh -c \(sq(script))")
            for record in r.stdout.split(separator: 0) { found.insert(String(decoding: record, as: UTF8.self)) }
        }
        return found
    }

    func makeDirectory(_ path: String) async throws {
        try await checked("mkdir \(sq(path))")
    }

    /// `mv` would overwrite an existing file or move into an existing folder, so an existing
    /// target (or a dangling symlink) is refused first.
    func rename(_ from: String, to: String) async throws {
        let taken = "“\((to as NSString).lastPathComponent)” already exists."
        try await checked("if [ -e \(sq(to)) ] || [ -L \(sq(to)) ]; then echo \(sq(taken)) >&2; exit 1; fi; "
                          + "mv -- \(sq(from)) \(sq(to))")
    }

    /// Remote `cp -Rp`. Cancelling the task kills the remote `cp` (its PID is
    /// written to a pidfile) instead of leaving it running on the server.
    /// The pidfile comes from remote `mktemp` (created exclusively, 0600, unpredictable name), so
    /// another user cannot plant a file or symlink at it beforehand or swap it (sticky `/tmp`).
    func copyWithin(_ from: String, to: String) async throws {
        let made = try await checked("umask 077; mktemp \"${TMPDIR:-/tmp}/dcmd.XXXXXXXXXX\"")
        let pidfile = made.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pidfile.hasPrefix("/"), !PathUtil.hasControlCharacters(pidfile) else {
            throw AppError("Remote mktemp returned an unexpected path")
        }
        let script = "echo $$ > \(sq(pidfile)) || exit 1; exec cp -Rp \(sq(from)) \(sq(to))"
        do {
            try await checked("sh -c \(sq(script))")
            _ = try? await runRemote("rm -f \(sq(pidfile))")
        } catch {
            // Runs in a fresh task: the current one may be cancelled.
            let cleanup = "test -f \(sq(pidfile)) && kill $(cat \(sq(pidfile))) 2>/dev/null; rm -f \(sq(pidfile))"
            _ = await Task { try? await self.runRemote(cleanup) }.value
            throw error
        }
    }

    /// Sum of regular-file sizes under `path` (symlinks not followed); 0 if missing.
    /// FEAT-4: recursive search with one remote `find`. Its exit status is ignored: an
    /// unreadable subfolder makes find fail but still yields every other match. Cancelling
    /// the task terminates the ssh client.
    func search(in dir: String, _ query: SearchQuery, maxHits: Int) async throws -> SearchResult {
        let r = try await runRemote(FileSearch.remoteCommand(in: dir, query, quote: sq))
        try Task.checkCancellation()
        return FileSearch.parseRemote(r.stdout, in: dir, contentSearch: !query.contentText.isEmpty, maxHits: maxHits)
    }

    func treeSize(_ path: String) async throws -> Int64 {
        try await treeSizes([path])[0]
    }

    /// `treeSize` of every path, in order, with one remote command per batch.
    /// Files, folders and bytes under `paths` in one round trip per batch; see
    /// `LocalCopier.treeSummary` for what counts. Unreadable subtrees are skipped.
    func treeSummary(_ paths: [String]) async throws -> TreeSummary {
        if gnuFind == nil {
            let probe = try await runRemote("find / -maxdepth 0 -printf x")
            gnuFind = probe.status == 0 && probe.stdoutString == "x"
        }
        var out = TreeSummary()
        for start in stride(from: 0, to: paths.count, by: Self.batchSize) {
            let chunk = paths[start..<min(start + Self.batchSize, paths.count)]
            let args = chunk.map(sq).joined(separator: " ")
            let command: String
            if gnuFind == true {
                let pipe = "for p in \(args); do [ -e \"$p\" ] || [ -L \"$p\" ] && find \"$p\" -printf '%y %s\\n' 2>/dev/null; done"
                    + " | awk '{ if ($1 == \"d\") d++; else { f++; if ($1 == \"f\") s += $2 } } END { printf \"%d %d %.0f\\n\", f, d, s }'"
                command = "sh -c \(sq(pipe))"
            } else {
                command = "perl -MFile::Find -e 'my ($f, $d, $s) = (0, 0, 0); my $w = sub { lstat($_) or return; if (-d _) { $d++ } else { $f++; $s += -s _ if -f _ } };"
                    + " for my $p (@ARGV) { next unless lstat($p); if (-d _ && !-l $p) { find({wanted => $w, no_chdir => 1}, $p) } else { local $_ = $p; $w->() } }"
                    + " print \"$f $d $s\\n\"' \(args)"
            }
            let r = try await runRemote(command)
            let fields = r.stdoutString.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int64($0) }
            guard r.status == 0, fields.count == 3 else {
                throw AppError(r.stderr.isEmpty ? "Cannot count \(chunk.first ?? "")" : r.stderrTrimmed)
            }
            out.files += Int(fields[0]); out.folders += Int(fields[1]); out.bytes += fields[2]
        }
        return out
    }

    func treeSizes(_ paths: [String]) async throws -> [Int64] {
        // `find -printf` failing on BSD prints nothing to awk, which prints 0 — probe first.
        if gnuFind == nil {
            let probe = try await runRemote("find / -maxdepth 0 -printf x")
            gnuFind = probe.status == 0 && probe.stdoutString == "x"
        }
        var out: [Int64] = []
        for start in stride(from: 0, to: paths.count, by: Self.batchSize) {
            let chunk = paths[start..<min(start + Self.batchSize, paths.count)]
            let args = chunk.map(sq).joined(separator: " ")
            let command: String
            if gnuFind == true {
                let loop = "for p in \(args); do find \"$p\" -type f -printf '%s\\n' 2>/dev/null | awk '{s+=$1} END {printf \"%.0f\\n\", s}'; done"
                command = "sh -c \(sq(loop))"
            } else {
                command = "perl -MFile::Find -e 'for my $p (@ARGV) { my $s = 0; find({wanted => sub { $s += -s $_ if -f $_ && !-l $_ }, no_chdir => 1}, $p) if -e $p || -l $p; print \"$s\\n\" }' \(args)"
            }
            let r = try await runRemote(command)
            let lines = r.stdoutString.split(separator: "\n").compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
            guard r.status == 0, lines.count == chunk.count else {
                throw AppError(r.stderr.isEmpty ? "Cannot size \(chunk.first ?? "")" : r.stderrTrimmed)
            }
            out += lines
        }
        return out
    }

    func delete(_ paths: [String], toTrash: Bool) async throws {
        guard !paths.isEmpty else { return }
        let home = try await cachedHome()
        for p in paths where PathUtil.isProtectedFromDelete(p, home: home) {
            throw AppError("Refusing to delete \(p.isEmpty ? "an empty path" : p)")
        }
        try await checked("rm -rf " + paths.map(sq).joined(separator: " "))
    }

    // MARK: Transfers

    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool) {
        // One byte more than the cap tells whether the file is longer. `head -c` exists on
        // GNU, BSD and busybox; stdout carries the raw bytes over the mux connection.
        // `[ -f ]` first: a FIFO or device would block `head` forever.
        let r = try await checked("[ -f \(sq(path)) ] || { echo 'not a regular file' >&2; exit 1; }; head -c \(maxBytes + 1) -- \(sq(path))")
        let data = r.stdout
        return data.count > maxBytes ? (data.prefix(maxBytes), true) : (data, false)
    }

    func fileStamp(_ path: String) async throws -> FileStamp {
        // GNU/busybox `stat -c`, else BSD `stat -f`. `sh -c` because the login shell may not be POSIX.
        let script = "stat -L -c '%s %Y' -- \(sq(path)) 2>/dev/null || stat -L -f '%z %m' -- \(sq(path))"
        let r = try await checked("sh -c \(sq(script))")
        let f = r.stdoutString.split(whereSeparator: \.isWhitespace)
        guard f.count == 2, let size = Int64(f[0]), let mtime = Int64(f[1]) else {
            throw AppError("Cannot read the size and date of \((path as NSString).lastPathComponent)")
        }
        return FileStamp(size: size, mtime: mtime)
    }

    // MARK: Get Info (FEAT-5)

    func fileInfo(_ path: String) async throws -> FileInfo {
        // GNU/busybox `stat -c`, else BSD `stat -f` (`%Mp%Lp` = setuid/sticky digit + rwx digits).
        let script = "stat -L -c '%a %u %g %U %G %s %Y %F' -- \(sq(path)) 2>/dev/null"
            + " || stat -L -f '%Mp%Lp %u %g %Su %Sg %z %m %HT' -- \(sq(path))"
        let r = try await checked("sh -c \(sq(script))")
        guard let info = Self.parseInfo(r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AppError("Cannot read the details of \((path as NSString).lastPathComponent)")
        }
        return info
    }

    func setPermissions(_ path: String, mode: Int) async throws {
        try await checked("chmod -- \(String(mode & 0o7777, radix: 8)) \(sq(path))")
    }

    func setOwner(_ path: String, owner: String?, group: String?) async throws {
        switch (owner, group) {
        case let (o?, g?): try await checked("chown -- \(sq(o + ":" + g)) \(sq(path))")
        case let (o?, nil): try await checked("chown -- \(sq(o)) \(sq(path))")
        case let (nil, g?): try await checked("chgrp -- \(sq(g)) \(sq(path))")
        case (nil, nil): return
        }
    }

    /// `sha256sum` (GNU), else `shasum -a 256` (macOS/BSD). The file is read from stdin, so
    /// odd names never reach the output.
    func checksum(_ path: String) async throws -> String {
        let script = "if command -v sha256sum >/dev/null 2>&1; then sha256sum < \(sq(path));"
            + " else shasum -a 256 < \(sq(path)); fi"
        let r = try await checked("sh -c \(sq(script))")
        guard let hash = r.stdoutString.split(whereSeparator: \.isWhitespace).first, Self.isSHA256(hash) else {
            throw AppError("Cannot compute the checksum of \((path as NSString).lastPathComponent)")
        }
        return hash.lowercased()
    }

    /// Streams `data` into a remote temp file, checks it arrived whole, then copies it over the
    /// target with `cat >` so the target keeps its inode, mode, owner and symlinks. A dropped
    /// connection therefore never leaves the target half-written.
    func writeFile(_ path: String, data: Data) async throws {
        let p = sq(path)
        let script = """
            [ ! -e \(p) ] || [ -f \(p) ] || { echo 'not a regular file' >&2; exit 1; }
            t=$(mktemp) || exit 1
            trap 'rm -f "$t"' EXIT
            cat > "$t" || exit 1
            n=$(wc -c < "$t")
            [ $n -eq \(data.count) ] || { echo "upload incomplete ($n of \(data.count) bytes)" >&2; exit 1; }
            cat "$t" > \(p)
            """
        try await checked("sh -c \(sq(script))", input: data)
    }

    private var tarAvailable: Bool?

    /// Whether the remote host has `tar` (needed to stream to another host).
    func hasTar() async -> Bool {
        if let tarAvailable { return tarAvailable }
        let ok = (try? await runRemote("sh -c 'command -v tar'"))?.status == 0
        tarAvailable = ok
        return ok
    }

    /// The `ssh` invocation that runs `command` over this provider's master, for piping
    /// one host into another.
    func streamCommand(_ command: String) async throws -> (String, [String]) {
        try await ensureMaster()
        remoteCommandCount += 1
        return (Self.ssh, muxOptions + ["--", info.host, info.sudo ? sudoWrapped(command) : "sh -c \(sq(command))"])
    }

    /// Streams `name` from `sourceDir` on `src` into `destDir` here, tar to tar, without a
    /// local copy. Permissions, times and symlinks are kept.
    func receiveStream(of name: String, in sourceDir: String, from src: SSHProvider, into destDir: String) async throws {
        let pack = try await src.streamCommand("cd \(sq(sourceDir)) && exec tar cf - \(sq("./" + name))")
        let unpack = try await streamCommand("cd \(sq(destDir)) && exec tar xpf -")
        let (rs, rd) = try await Shell.pipe(pack, unpack)
        if rs.status != 0 {
            throw AppError(rs.stderr.isEmpty ? "Reading \(name) on \(src.title) failed (status \(rs.status))" : rs.stderrTrimmed)
        }
        if rd.status != 0 {
            throw AppError(rd.stderr.isEmpty ? "Writing \(name) on \(title) failed (status \(rd.status))" : rd.stderrTrimmed)
        }
    }

    func upload(_ localPath: String, to remotePath: String) async throws {
        try await sftpBatch(["put -r -p \(try Self.sftpQuote(localPath)) \(try Self.sftpQuote(remotePath))"])
    }

    func download(_ remotePath: String, to localPath: String) async throws {
        try await sftpBatch(["get -r -p \(try Self.sftpQuote(remotePath)) \(try Self.sftpQuote(localPath))"])
    }
}

/// Tracks live ControlMaster processes so they can be killed when the app quits.
final class SSHMasterRegistry: @unchecked Sendable {
    static let shared = SSHMasterRegistry()
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func add(_ p: Process) { lock.lock(); processes[ObjectIdentifier(p)] = p; lock.unlock() }
    func remove(_ p: Process) { lock.lock(); processes[ObjectIdentifier(p)] = nil; lock.unlock() }
    func terminateAll() {
        lock.lock(); let all = Array(processes.values); processes.removeAll(); lock.unlock()
        for p in all where p.isRunning { p.terminate() }
    }
}

/// Host aliases from ~/.ssh/config (wildcard patterns excluded).
enum SSHConfigHosts {
    static func load() -> [String] {
        let path = (NSHomeDirectory() as NSString).appendingPathComponent(".ssh/config")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var hosts: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count >= 2, parts[0].lowercased() == "host" else { continue }
            for h in parts.dropFirst() where !h.contains("*") && !h.contains("?") && !h.hasPrefix("!") {
                if !hosts.contains(String(h)) { hosts.append(String(h)) }
            }
        }
        return hosts
    }
}

// MARK: - Process runner

struct ProcessResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: String
    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrTrimmed: String { stderr.trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum Shell {
    /// Runs a process to completion. Cancelling the calling task terminates the
    /// process and throws `CancellationError`.
    ///
    /// Nothing blocks a thread while the process runs: output arrives through readability
    /// handlers, input is written as the pipe accepts it, and exit through the termination
    /// handler. Many concurrent commands therefore never exhaust the GCD thread pool.
    /// `environment` replaces the inherited environment when given (nil inherits it).
    static func run(_ executable: String, _ args: [String], input: Data? = nil,
                    environment: [String: String]? = nil) async throws -> ProcessResult {
        try await run(executable, args, stdin: input.map(Input.data) ?? .none, stdout: nil, environment: environment)
    }

    /// Runs `a | b` (`a`'s stdout feeds `b`'s stdin). Cancelling the calling task terminates
    /// both. The pipe's stdout is not captured, so `a`'s result has empty stdout.
    static func pipe(_ a: (String, [String]), _ b: (String, [String])) async throws -> (ProcessResult, ProcessResult) {
        let link = Pipe()
        async let ra = run(a.0, a.1, stdin: .none, stdout: link)
        async let rb = run(b.0, b.1, stdin: .pipe(link), stdout: nil)
        return try await (ra, rb)
    }

    enum Input { case none, data(Data), pipe(Pipe) }

    private static func run(_ executable: String, _ args: [String], stdin: Input,
                            stdout redirect: Pipe?, environment: [String: String]? = nil) async throws -> ProcessResult {
        try Task.checkCancellation()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let environment { p.environment = environment }
        let result: ProcessResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let run = Collector(cont, streams: redirect == nil ? 2 : 1)
                let out = redirect ?? Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                if redirect == nil { run.read(out.fileHandleForReading, into: \.out) }
                run.read(err.fileHandleForReading, into: \.err)
                var inp: Pipe?
                switch stdin {
                case .none: p.standardInput = FileHandle.nullDevice
                case .data: inp = Pipe(); p.standardInput = inp
                case .pipe(let link): p.standardInput = link
                }
                p.terminationHandler = { run.exited($0.terminationStatus) }
                do {
                    try p.run()
                } catch {
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    // The other end of a pipe would otherwise wait forever for EOF.
                    if let redirect { try? redirect.fileHandleForWriting.close() }
                    if case .pipe(let link) = stdin { try? link.fileHandleForReading.close() }
                    run.fail(error)
                    return
                }
                // Drop the parent's copy of the child's pipe end so the peer sees EOF / EPIPE.
                if let redirect { try? redirect.fileHandleForWriting.close() }
                if case .pipe(let link) = stdin { try? link.fileHandleForReading.close() }
                if let inp, case .data(let input) = stdin { Writer.start(inp.fileHandleForWriting, input) }
            }
        } onCancel: {
            Self.terminate(p)
        }
        // Covers a cancel that raced with process launch.
        if Task.isCancelled { throw CancellationError() }
        return result
    }

    /// Gathers stdout, stderr and the exit status; resumes once all three are in.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<ProcessResult, Error>?
        var out = Data(), err = Data()
        private var open: Int
        private var status: Int32?

        init(_ c: CheckedContinuation<ProcessResult, Error>, streams: Int) { cont = c; open = streams }

        func read(_ h: FileHandle, into field: ReferenceWritableKeyPath<Collector, Data>) {
            h.readabilityHandler = { [self] h in
                let chunk = h.availableData
                lock.lock()
                if chunk.isEmpty {
                    h.readabilityHandler = nil
                    open -= 1
                } else {
                    self[keyPath: field].append(chunk)
                }
                let done = finishLocked()
                lock.unlock()
                done?()
            }
        }

        func exited(_ s: Int32) {
            lock.lock(); status = s; let done = finishLocked(); lock.unlock(); done?()
        }

        func fail(_ error: Error) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(throwing: error)
        }

        /// Caller holds the lock; returns the resume to run after unlocking.
        private func finishLocked() -> (() -> Void)? {
            guard open == 0, let status, let c = cont else { return nil }
            cont = nil
            let r = ProcessResult(status: status, stdout: out, stderr: String(decoding: err, as: UTF8.self))
            return { c.resume(returning: r) }
        }
    }

    /// Feeds `data` into a pipe without blocking: non-blocking writes from the writeability
    /// handler. A reader that exits early just ends the write (no SIGPIPE).
    private final class Writer: @unchecked Sendable {
        private let data: Data
        private var offset = 0

        private init(_ d: Data) { data = d }

        static func start(_ h: FileHandle, _ data: Data) {
            let fd = h.fileDescriptor
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let w = Writer(data)
            if data.isEmpty { try? h.close(); return }
            h.writeabilityHandler = { h in
                if w.pump(fd) { h.writeabilityHandler = nil; try? h.close() }
            }
        }

        /// Writes what the pipe takes; true when finished (all written or the reader is gone).
        private func pump(_ fd: Int32) -> Bool {
            while offset < data.count {
                let n = data.withUnsafeBytes { buf in
                    Darwin.write(fd, buf.baseAddress! + offset, data.count - offset)
                }
                if n > 0 { offset += n; continue }
                return !(n < 0 && (errno == EAGAIN || errno == EINTR))
            }
            return true
        }
    }

    private static func terminate(_ p: Process) {
        // The process may not be launched yet; retry briefly until it is, then SIGTERM.
        DispatchQueue.global().async {
            for _ in 0..<50 {
                if p.isRunning { p.terminate(); return }
                if p.processIdentifier != 0 { return }   // already exited
                usleep(20_000)
            }
        }
    }
}
