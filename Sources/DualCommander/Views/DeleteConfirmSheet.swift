import SwiftUI

/// The F8 confirmation. A sheet, not an `.alert`: a macOS alert copies its message when it
/// is presented, so the total that the background count fills in later (USE-14) never showed.
struct DeleteConfirmSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "trash").font(.title2).foregroundStyle(.red)
                Text(model.deleteTitle).font(.headline)
            }
            Text(model.deleteMessage)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack {
                Button("Cancel", role: .cancel) { model.cancelDelete(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if !model.activePane.provider.isRemote {
                    Button("Move to Trash", role: .destructive) { model.confirmDelete(toTrash: true); dismiss() }
                        .fixedSize()
                }
                // Spanish labels are longer; never truncate a destructive button's name.
                Button("Delete Permanently", role: .destructive) { model.confirmDelete(toTrash: false); dismiss() }
                    .fixedSize()
            }
        }
        .padding(20)
        .frame(minWidth: 480)
    }
}
