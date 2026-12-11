import SwiftUI

/// FEAT-9a: points a pane at S3 (or an S3-compatible endpoint) through the `aws` CLI.
/// Credentials stay with the CLI's own profiles; the sheet never asks for keys.
struct ConnectS3Sheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let side: Side

    @State private var profile = ""
    @State private var region = ""
    @State private var bucket = ""
    @State private var endpoint = ""
    @State private var error: String?
    @State private var connecting = false
    @State private var profiles: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(side == .left ? LocalizedStringKey("Connect left pane to S3") : LocalizedStringKey("Connect right pane to S3"))
                .font(.headline)

            Form {
                HStack {
                    TextField("Profile", text: $profile, prompt: Text("default"))
                    if !profiles.isEmpty {
                        Menu("Profiles") {
                            ForEach(profiles, id: \.self) { p in Button(p) { profile = p } }
                        }
                        .fixedSize()
                    }
                }
                TextField("Region", text: $region, prompt: Text("from the profile"))
                TextField("Bucket", text: $bucket, prompt: Text("optional; needed when buckets cannot be listed"))
                TextField("Endpoint URL", text: $endpoint, prompt: Text("optional, e.g. http://127.0.0.1:9000"))
            }
            Text("Uses the aws CLI and its profiles (~/.aws/config, SSO, env); no keys are stored by the app.")
                .font(.caption).foregroundStyle(.secondary)

            if let error {
                ScrollView {
                    Text(error)
                        .font(.caption.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 36, maxHeight: 90)
            }

            HStack {
                if connecting { ProgressView().controlSize(.small); Text("Connecting…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(connecting)
            }
        }
        .padding(20)
        .frame(width: 460)
        .task { profiles = S3Provider.profiles() }
    }

    private func connect() {
        let info = S3ConnectionInfo(profile: profile.trimmingCharacters(in: .whitespaces),
                                    region: region.trimmingCharacters(in: .whitespaces),
                                    endpoint: endpoint.trimmingCharacters(in: .whitespaces),
                                    bucket: bucket.trimmingCharacters(in: .whitespaces))
        connecting = true
        error = nil
        Task {
            do {
                try await model.connectS3(side: side, info: info)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            connecting = false
        }
    }
}
