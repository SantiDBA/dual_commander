import SwiftUI

struct ConnectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let side: Side

    @State private var host = ""
    @State private var user = ""
    @State private var port = ""
    @State private var password = ""
    @State private var path = ""
    @State private var identity = ""
    @State private var jump = ""
    @State private var sudo = false
    @State private var error: String?
    @State private var connecting = false
    @State private var saveIt = false
    @State private var name = ""
    @State private var rememberPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(side == .left ? LocalizedStringKey("Connect left pane via SFTP") : LocalizedStringKey("Connect right pane via SFTP"))
                .font(.headline)

            Form {
                HStack {
                    TextField("Host", text: $host, prompt: Text("hostname or ~/.ssh/config alias"))
                    if !model.sshHosts.isEmpty {
                        Menu("Hosts") {
                            ForEach(model.sshHosts, id: \.self) { h in Button(h) { host = h } }
                        }
                        .fixedSize()
                    }
                }
                TextField("User", text: $user, prompt: Text("default from ssh config"))
                TextField("Port", text: $port, prompt: Text("22"))
                SecureField("Password", text: $password, prompt: Text("empty = SSH keys / agent"))
                TextField("Start path", text: $path, prompt: Text("home directory"))
                IdentityFileField(path: $identity)
                TextField("Jump host", text: $jump, prompt: Text("[user@]host[:port], keys / agent only"))
                Toggle("Use sudo (passwordless sudo -n only)", isOn: $sudo)
                    .help("Runs every command and the sftp server as root through sudo -n. Needs NOPASSWD in sudoers; a password is never sent.")
                Toggle("Save connection", isOn: $saveIt)
                if saveIt {
                    TextField("Name", text: $name, prompt: Text(host.isEmpty ? String(localized: "shown in the pane menu") : host))
                    Toggle("Remember password in Keychain", isOn: $rememberPassword)
                        .disabled(password.isEmpty)
                }
            }

            if let error {
                ScrollView {
                    Text(error)
                        .font(.caption.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 36, maxHeight: 90)   // without a minimum it collapses to zero height
            }

            HStack {
                if connecting { ProgressView().controlSize(.small); Text("Connecting…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { model.answerHostKey(false); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || connecting)
            }
        }
        .padding(20)
        .frame(width: 460)
        .hostKeyPrompt(model)
    }

    private func connect() {
        let trimmed = { (s: String) -> String? in
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        guard let h = trimmed(host) else { return }
        if let p = trimmed(port), Int(p) == nil {
            error = String(localized: "Port must be a number.")
            return
        }
        let info = SSHConnectionInfo(host: h, user: trimmed(user), port: trimmed(port).flatMap(Int.init),
                                     password: password.isEmpty ? nil : password, initialPath: trimmed(path),
                                     identityFile: trimmed(identity), jumpHost: trimmed(jump), sudo: sudo)
        connecting = true
        error = nil
        Task {
            do {
                try await model.connect(side: side, info: info)
                // Saved only once it worked, so typos never end up in the menu.
                if saveIt {
                    model.saveConnection(name: name.trimmingCharacters(in: .whitespaces), info: info,
                                         rememberPassword: rememberPassword && !password.isEmpty)
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            connecting = false
        }
    }
}
