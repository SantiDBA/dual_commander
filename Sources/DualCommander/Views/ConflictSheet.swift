import SwiftUI

/// Asks what to do with one item whose name already exists at the destination.
struct ConflictSheet: View {
    let question: ConflictQuestion
    let answer: (ConflictAnswer?) -> Void
    @State private var applyToAll = false

    private var incomingIsNewer: Bool? {
        guard let existing = question.existing else { return nil }
        if question.source.modified == existing.modified { return nil }
        return question.source.modified > existing.modified
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("“\(question.source.name)” already exists").font(.headline)
            Text(question.destinationDir)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Existing", question.existing, newer: incomingIsNewer == false)
                row("Incoming", question.source, newer: incomingIsNewer == true)
            }
            if question.remaining > 0 {
                Toggle("Apply to all \(question.remaining) remaining", isOn: $applyToAll)
            }
            HStack {
                Button("Cancel", role: .cancel) { answer(nil) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Keep Both") { pick(.keepBoth) }
                Button("Replace if Newer") { pick(.replaceIfNewer) }
                Button("Replace", role: .destructive) { pick(.replace) }
                Button("Skip") { pick(.skip) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 520)
    }

    private func pick(_ choice: ConflictChoice) { answer(ConflictAnswer(choice: choice, applyToAll: applyToAll)) }

    @ViewBuilder
    private func row(_ label: String, _ item: FileItem?, newer: Bool) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            if let item {
                Text(item.isDirectory ? "Folder" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .monospacedDigit()
                Text(item.modified == .distantPast ? "—" : item.modified.formatted(date: .numeric, time: .shortened))
                    .monospacedDigit()
                Text(newer ? "newer" : "").font(.caption).foregroundStyle(.orange)
            } else {
                Text("details unavailable").foregroundStyle(.secondary)
            }
        }
    }
}
