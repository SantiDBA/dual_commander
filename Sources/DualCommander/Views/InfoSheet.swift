import SwiftUI

/// FEAT-5: Get Info — details of one item, its permissions, owner and group, folder size and SHA-256.
struct InfoSheet: View {
    @Environment(AppModel.self) private var model
    let panel: InfoPanel
    @State private var mode = 0
    @State private var octalText = ""
    @State private var owner = ""
    @State private var group = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: panel.item.isDirectory ? "folder" : "doc").font(.title2)
                VStack(alignment: .leading) {
                    Text(panel.item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(panel.item.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
            if let info = panel.info {
                details(info)
                Divider()
                permissions
                Divider()
                extras(info)
            } else if panel.error == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let error = panel.error {
                Text(error).foregroundStyle(.red).font(.caption).lineLimit(3)
            }
            HStack {
                Spacer()
                Button("Close", role: .cancel) { model.closeInfo() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") { Task { await model.applyInfo(mode: mode, owner: owner, group: group) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!changed || panel.applying)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onChange(of: panel.info) { _, info in reset(to: info) }
        .onAppear { reset(to: panel.info) }
    }

    private var changed: Bool {
        guard let info = panel.info else { return false }
        return mode != info.mode || owner.trimmingCharacters(in: .whitespaces) != info.owner
            || group.trimmingCharacters(in: .whitespaces) != info.group
    }

    private func reset(to info: FileInfo?) {
        guard let info else { return }
        mode = info.mode
        octalText = FileInfo.octal(info.mode)
        owner = info.owner
        group = info.group
    }

    private func details(_ info: FileInfo) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("Kind").foregroundStyle(.secondary)
                Text(info.isDirectory ? String(localized: "Folder") : info.isRegular ? String(localized: "File") : String(localized: "Special file"))
            }
            if !info.isDirectory {
                GridRow {
                    Text("Size").foregroundStyle(.secondary)
                    Text("\(ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)) (\(info.size) bytes)")
                }
            }
            GridRow {
                Text("Modified").foregroundStyle(.secondary)
                Text(Date(timeIntervalSince1970: TimeInterval(info.mtime)).formatted(date: .abbreviated, time: .standard))
            }
            GridRow {
                Text("Owner").foregroundStyle(.secondary)
                TextField("user", text: $owner).frame(width: 180)
            }
            GridRow {
                Text("Group").foregroundStyle(.secondary)
                TextField("group", text: $group).frame(width: 180)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Permissions").font(.subheadline.bold())
                Spacer()
                Text(FileInfo.modeText(mode)).font(.body.monospaced())
                TextField("0644", text: $octalText)
                    .font(.body.monospaced()).frame(width: 60)
                    .onSubmit { if let m = FileInfo.parseOctal(octalText) { mode = m } else { octalText = FileInfo.octal(mode) } }
                    .help("Octal mode; press Return to apply it to the checkboxes")
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 2) {
                GridRow {
                    Text("")
                    Text("Read").font(.caption)
                    Text("Write").font(.caption)
                    Text("Execute").font(.caption)
                }
                ForEach(Array([String(localized: "Owner"), String(localized: "Group"), String(localized: "Others")].enumerated()), id: \.offset) { row, label in
                    GridRow {
                        Text(label)
                        ForEach(0..<3) { col in
                            Toggle("", isOn: bit(1 << (8 - (row * 3 + col)))).labelsHidden()
                        }
                    }
                }
            }
            if mode & 0o7000 != 0 {
                Text("Setuid/setgid/sticky bits are kept.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func bit(_ flag: Int) -> Binding<Bool> {
        Binding(get: { mode & flag != 0 }, set: {
            mode = $0 ? mode | flag : mode & ~flag
            octalText = FileInfo.octal(mode)
        })
    }

    @ViewBuilder private func extras(_ info: FileInfo) -> some View {
        if info.isDirectory {
            HStack {
                Text("Contents").foregroundStyle(.secondary)
                if let s = panel.folderSummary { Text(s.text).textSelection(.enabled) }
                Spacer()
                if panel.sizing { ProgressView().controlSize(.small) }
                Button("Calculate") { panel.computeSize() }.disabled(panel.sizing)
            }
        } else if info.isRegular {
            HStack {
                Text("SHA-256").foregroundStyle(.secondary)
                if let h = panel.checksum {
                    Text(h).font(.caption.monospaced()).lineLimit(2).textSelection(.enabled)
                }
                Spacer()
                if panel.hashing { ProgressView().controlSize(.small) }
                if panel.checksum == nil { Button("Compute") { panel.computeChecksum() }.disabled(panel.hashing) }
            }
        }
    }
}
