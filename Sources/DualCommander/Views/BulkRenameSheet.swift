import SwiftUI

/// FEAT-8: Multi-Rename. Edits the rule and shows old → new for every item before renaming.
struct BulkRenameSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable var request: BulkRenameRequest

    var body: some View {
        let preview = request.preview
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename \(request.items.count) item(s)").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Mask")
                    HStack {
                        TextField("[N][E]", text: $request.rule.mask)
                            .font(.body.monospaced())
                            .help("[N] name, [E] extension with its dot, [C] counter; other text is kept as typed")
                        ForEach(["[N]", "[E]", "[C]"], id: \.self) { token in
                            Button(token) { request.rule.mask += token }.font(.caption.monospaced())
                        }
                    }
                }
                GridRow {
                    Text("Find")
                    HStack {
                        TextField("text to find", text: $request.rule.find).font(.body.monospaced())
                        Toggle("Regex", isOn: $request.rule.regex)
                        Toggle("Ignore case", isOn: $request.rule.ignoreCase)
                    }
                }
                GridRow {
                    Text("Replace")
                    TextField(request.rule.regex ? String(localized: "replacement ($1, $2 …)") : String(localized: "replacement"),
                              text: $request.rule.replace).font(.body.monospaced())
                }
                GridRow {
                    Text("Case")
                    HStack(spacing: 16) {
                        Picker("", selection: $request.rule.caseChange) {
                            ForEach(BulkRenameRule.CaseChange.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().frame(width: 140)
                        Stepper("Counter from \(request.rule.counterStart)", value: $request.rule.counterStart, in: 0...999_999)
                        Stepper("step \(request.rule.counterStep)", value: $request.rule.counterStep, in: 1...1000)
                        Stepper("digits \(request.rule.counterDigits)", value: $request.rule.counterDigits, in: 1...9)
                    }
                }
            }
            Table(preview.rows) {
                TableColumn("Name") { row in Text(row.item.name).lineLimit(1).truncationMode(.middle) }
                TableColumn("New name") { row in
                    Text(row.newName).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(row.problem != nil ? .red : row.changed ? .primary : .secondary)
                }
                TableColumn("") { row in
                    Text(row.problem ?? "").font(.caption).foregroundStyle(.red).lineLimit(1).help(row.problem ?? "")
                }
            }
            .frame(minHeight: 220)
            HStack {
                Group {
                    if let error = preview.error {
                        Text(error).foregroundStyle(.red)
                    } else if preview.problemCount > 0 {
                        Text("\(preview.problemCount) name(s) cannot be used.").foregroundStyle(.red)
                    } else {
                        Text("\(preview.changedCount) of \(preview.rows.count) will be renamed.").foregroundStyle(.secondary)
                    }
                }
                .font(.caption).lineLimit(2)
                Spacer()
                Button("Cancel") { model.closeBulkRename() }.keyboardShortcut(.cancelAction)
                Button("Rename") { model.applyBulkRename() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!preview.canApply)
            }
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 480)
    }
}
