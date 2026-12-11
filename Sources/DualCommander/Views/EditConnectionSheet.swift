import AppKit
import SwiftUI

/// A private key path with a file chooser that starts in ~/.ssh.
struct IdentityFileField: View {
    @Binding var path: String

    var body: some View {
        HStack {
            TextField("Identity file", text: $path, prompt: Text("default keys / agent"))
            Button("Choose…") { choose() }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let home = NSHomeDirectory()
        path = url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }
}

/// Edits a saved connection (USE-12). The id, and so the Keychain item, stays the same.
struct EditConnectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum PasswordMode: String, CaseIterable, Identifiable {
        case keep = "Keep", change = "Change", remove = "Remove"
        var id: String { rawValue }
    }

    let original: SavedConnection
    @State private var name: String
    @State private var host: String
    @State private var user: String
    @State private var port: String
    @State private var path: String
    @State private var identity: String
    @State private var jump: String
    @State private var sudo: Bool
    @State private var passwordMode = PasswordMode.keep
    @State private var password = ""
    @State private var error: String?

    init(connection c: SavedConnection) {
        original = c
        _name = State(initialValue: c.name)
        _host = State(initialValue: c.host)
        _user = State(initialValue: c.user ?? "")
        _port = State(initialValue: c.port.map(String.init) ?? "")
        _path = State(initialValue: c.initialPath ?? "")
        _identity = State(initialValue: c.identityFile ?? "")
        _jump = State(initialValue: c.jumpHost ?? "")
        _sudo = State(initialValue: c.sudo ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit “\(original.name)”").font(.headline)
            Form {
                TextField("Name", text: $name, prompt: Text("shown in the pane menu"))
                TextField("Host", text: $host)
                TextField("User", text: $user, prompt: Text("default from ssh config"))
                TextField("Port", text: $port, prompt: Text("22"))
                TextField("Start path", text: $path, prompt: Text("home directory"))
                IdentityFileField(path: $identity)
                TextField("Jump host", text: $jump, prompt: Text("[user@]host[:port], keys / agent only"))
                Toggle("Use sudo (passwordless sudo -n only)", isOn: $sudo)
                    .help("Runs every command and the sftp server as root through sudo -n. Needs NOPASSWD in sudoers; a password is never sent.")
                Picker("Password", selection: $passwordMode) {
                    Text("Keep").tag(PasswordMode.keep)
                    Text("Change").tag(PasswordMode.change)
                    Text("Remove").tag(PasswordMode.remove).disabled(!original.hasPassword)
                }
                .pickerStyle(.segmented)
                if passwordMode == .change {
                    SecureField("New password", text: $password, prompt: Text("stored in the Keychain"))
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty
                              || (passwordMode == .change && password.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func save() {
        let p = port.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty, Int(p) == nil { error = String(localized: "Port must be a number."); return }
        var c = original
        c.name = name
        c.host = host
        c.user = user
        c.port = p.isEmpty ? nil : Int(p)
        c.initialPath = path
        c.identityFile = identity
        c.jumpHost = jump
        c.sudo = sudo ? true : nil
        let change: AppModel.PasswordChange
        switch passwordMode {
        case .keep: change = .keep
        case .change: change = .set(password)
        case .remove: change = .remove
        }
        do {
            try model.updateConnection(c, password: change)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
