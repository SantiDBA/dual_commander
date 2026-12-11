import SwiftUI

/// FEAT-2: Synchronize Folders — choose the direction, preview what gets copied, then run it.
struct SyncSheet: View {
    @Environment(AppModel.self) private var model
    let request: AppModel.SyncRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Synchronize Folders").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                folder(String(localized: "Left"), request.leftDir, request.left)
                folder(String(localized: "Right"), request.rightDir, request.right)
            }
            Picker("Direction", selection: Binding(
                get: { request.direction },
                set: { model.setSyncOptions(direction: $0, recursive: request.recursive) })) {
                ForEach(SyncDirection.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Include subfolders", isOn: Binding(
                get: { request.recursive },
                set: { model.setSyncOptions(direction: request.direction, recursive: $0) }))
            Text("Missing items are copied and older ones replaced (local ones go to the Trash). Nothing that exists on only one side is deleted.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            GroupBox {
                Group {
                    switch request.preview {
                    case .counting: HStack { ProgressView().controlSize(.small); Text("Comparing…") }
                    case .ready(let plan): Text(plan.summary)
                    case .failed(let message): Text(message).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            HStack {
                Button("Cancel", role: .cancel) { model.cancelSync() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Synchronize") { model.confirmSync() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canRun)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var canRun: Bool {
        if case .ready(let plan) = request.preview { return !plan.isEmpty }
        return false
    }

    @ViewBuilder
    private func folder(_ label: String, _ path: String, _ provider: any FileSystemProvider) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(provider.isRemote ? "\(provider.endpointID): \(path)" : path)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}
