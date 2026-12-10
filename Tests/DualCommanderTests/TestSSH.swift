import Foundation
@testable import DualCommander

/// Test SSH providers never touch the user's real `~/.ssh/known_hosts`: they record the test
/// sshd's key in a file inside its throwaway directory and trust it without asking.
enum TestSSH {
    static let knownHosts = "/tmp/dcmd-test-sshd/known_hosts"

    static func provider(port: Int) -> SSHProvider {
        SSHProvider(SSHConnectionInfo(host: "127.0.0.1", user: NSUserName(), port: port),
                    knownHostsFile: knownHosts, trustHostKey: { _ in true })
    }
}

/// Records host-key prompts and answers them with a fixed reply.
final class HostKeyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _prompts: [HostKeyPrompt] = []
    let reply: Bool
    init(reply: Bool) { self.reply = reply }
    var prompts: [HostKeyPrompt] { lock.lock(); defer { lock.unlock() }; return _prompts }
    var handler: HostKeyTrust {
        { [self] p in lock.lock(); _prompts.append(p); lock.unlock(); return reply }
    }
}
