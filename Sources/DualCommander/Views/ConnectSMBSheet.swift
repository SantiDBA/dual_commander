import SwiftUI

/// FEAT-9c: mounts an SMB share into a private folder and opens it in the pane.
/// The password is passed to macOS in memory only and is never stored by the app.
struct ConnectSMBSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let side: Side

    @State private var host = ""
    @State private var share = ""
    @State private var user = ""
    @State private var domain = ""
    @State private var port = ""
    @State private var password = ""
    @State private var error: String?
    @State private var connecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(side == .left ? LocalizedStringKey("Connect left pane to an SMB share") : LocalizedStringKey("Connect right pane to an SMB share"))
                .font(.headline)

            Form {
                TextField("Server", text: $host, prompt: Text("nas.local or 10.0.0.5"))
                TextField("Share", text: $share, prompt: Text("e.g. Media"))
                TextField("User", text: $user, prompt: Text("optional; empty for guest"))
                TextField("Domain", text: $domain, prompt: Text("optional"))
                TextField("Port", text: $port, prompt: Text("445"))
                SecureField("Password", text: $password, prompt: Text("optional; macOS asks when empty"))
            }
            Text("The share is mounted in a private temporary folder and unmounted on Disconnect or quit. Shares that are already mounted are reused and left mounted. The password is never saved by the app.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error {
                Text(error)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                if connecting { ProgressView().controlSize(.small); Text("Mounting…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(connecting)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func connect() {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        let portText = t(port)
        if !portText.isEmpty && Int(portText) == nil { error = String(localized: "Port must be a number."); return }
        let info = SMBConnectionInfo(host: t(host), share: t(share),
                                     user: t(user).isEmpty ? nil : t(user),
                                     domain: t(domain).isEmpty ? nil : t(domain),
                                     port: Int(portText))
        let pw = password.isEmpty ? nil : password
        connecting = true
        error = nil
        Task {
            do {
                try await model.connectSMB(side: side, info: info, password: pw)
                password = ""
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            connecting = false
        }
    }
}
