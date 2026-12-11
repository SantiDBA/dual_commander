import Foundation

/// FEAT-7: opens Terminal at a pane's folder.
///
/// A local folder is handed to Terminal directly (`open -a Terminal DIR`). For a server the app
/// writes a private, self-deleting `.command` script that runs ssh with the pane's host, user,
/// port, key, jump host and host-key policy; it is a new connection, so it outlives the app.
enum TerminalLauncher {
    static let app = "Terminal"

    /// POSIX single quotes: the shell takes everything inside literally.
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Run by the remote login shell: enter `path` (or say why not), then start the user's shell.
    static func remoteCommand(cd path: String) -> String {
        "cd -- \(quote(path)) || echo \(quote("Dual Commander: cannot open \(path)")) >&2; exec \"$SHELL\" -l"
    }

    /// A `/bin/sh` script that deletes itself, then becomes `arguments` (each one quoted).
    static func script(_ arguments: [String]) -> String {
        "#!/bin/sh\nrm -f -- \"$0\"\nexec " + arguments.map(quote).joined(separator: " ") + "\n"
    }

    /// Writes `script(arguments)` as an owner-only `.command` file in a fresh private folder.
    static func writeScript(_ arguments: [String]) throws -> URL {
        let file = try TempFiles.shared.makeOpenDirectory().appendingPathComponent("ssh.command")
        try Data(script(arguments).utf8).write(to: file, options: .withoutOverwriting)
        guard chmod(file.path, 0o700) == 0 else {
            throw AppError("Cannot prepare the Terminal script: \(String(cString: strerror(errno)))")
        }
        return file
    }
}
