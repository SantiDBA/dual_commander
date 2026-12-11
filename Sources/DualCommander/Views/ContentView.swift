import QuickLook
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @FocusState private var focus: Side?

    private func side(_ side: Side) -> some View {
        VStack(spacing: 0) {
            if model.tabs(side).count > 1 {
                TabBar(side: side)
                Divider()
            }
            PaneView(pane: model.pane(side), focus: $focus)
                .id(model.pane(side).id)
        }
        .frame(minWidth: 380)
    }

    private func refocus(_ side: Side) {
        guard model.active == side else { return }
        focus = nil
        DispatchQueue.main.async { focus = side }
    }

    private var markTitle: String {
        model.markPatternAdds == false ? String(localized: "Unmark Files") : String(localized: "Mark Files")
    }

    private var markButton: String {
        model.markPatternAdds == false ? String(localized: "Unmark") : String(localized: "Mark")
    }

    private var compareText: String {
        (model.compareMessage ?? "") + String(localized: "\nThe marked items are newer or missing on the other side; F5 copies them.")
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HSplitView {
                side(.left)
                side(.right)
            }
            Divider()
            FunctionBar()
        }
        .frame(minWidth: 820, minHeight: 480)
        .onChange(of: focus) { _, new in if let new { model.active = new } }
        .onChange(of: model.active) { _, new in if focus != new { focus = new } }
        .onChange(of: model.session) { _, _ in model.saveSession() }
        // A tab switch builds a new pane view; give it the keyboard focus.
        .onChange(of: model.left.id) { _, _ in refocus(.left) }
        .onChange(of: model.right.id) { _, _ in refocus(.right) }
        .quickLookPreview(Binding(get: { model.quickLook?.current },
                                  set: { url in
                                      if let url { model.quickLook?.current = url } else { model.quickLook = nil }
                                  }),
                          in: model.quickLook?.urls ?? [])
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshRemotePanes() }
        }
        .task {
            await model.start()
            focus = .left
        }
        .sheet(item: $model.connectSide) { side in
            ConnectSheet(side: side)
        }
        .sheet(item: $model.s3ConnectSide) { side in
            ConnectS3Sheet(side: side)
        }
        .sheet(item: $model.smbConnectSide) { side in
            ConnectSMBSheet(side: side)
        }
        .sheet(item: $model.editingConnection) { c in
            EditConnectionSheet(connection: c)
        }
        .alert("New Folder", isPresented: $model.showMkdir) {
            TextField("Folder name", text: $model.promptText)
            Button("Create") { model.confirmMkdir() }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create in \(model.activePane.path)")
        }
        .alert("Rename", isPresented: $model.showRename) {
            TextField("New name", text: $model.promptText)
            Button("Rename") { model.confirmRename() }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
        .alert(markTitle, isPresented: Binding(
            get: { model.markPatternAdds != nil },
            set: { if !$0 { model.markPatternAdds = nil } })) {
            TextField("Pattern, e.g. *.txt; *.log", text: $model.markPatternText)
            Button(markButton) { model.confirmMarkPattern() }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Case-insensitive; separate several patterns with ;")
        }
        .alert(model.deleteTitle, isPresented: $model.showDeleteConfirm) {
            if model.activePane.provider.isRemote {
                Button("Delete Permanently", role: .destructive) { model.confirmDelete(toTrash: false) }
            } else {
                Button("Move to Trash", role: .destructive) { model.confirmDelete(toTrash: true) }
                Button("Delete Permanently", role: .destructive) { model.confirmDelete(toTrash: false) }
            }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text(model.deleteMessage)
        }
        .sheet(item: Binding(get: { model.conflictQuestion },
                             set: { if $0 == nil { model.answerConflict(nil) } })) { q in
            ConflictSheet(question: q) { model.answerConflict($0) }
        }
        .sheet(item: Binding(get: { model.report }, set: { if $0 == nil { model.dismissReport() } })) { r in
            ReportSheet(report: r, retry: { model.retryFailed() }, close: { model.dismissReport() })
        }
        .sheet(item: Binding(get: { model.syncRequest }, set: { if $0 == nil { model.cancelSync() } })) { r in
            SyncSheet(request: r)
        }
        .searchSheet(model)
        .infoSheet(model)
        .bulkRenameSheet(model)
        .externalConflictPrompt(model)
        .alert("Compare Folders", isPresented: Binding(
            get: { model.compareMessage != nil },
            set: { if !$0 { model.compareMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(compareText)
        }
        .alert("Open a file that can run code?", isPresented: Binding(
            get: { model.riskyOpen != nil },
            set: { if !$0 { model.riskyOpen = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("View as Text") { if let id = model.viewRiskyOpen() { openWindow(id: "viewer", value: id) } }
            Button("Open Anyway", role: .destructive) { model.confirmRiskyOpen() }
        } message: {
            Text(model.riskyOpenMessage)
        }
        // While the connect sheet is up it presents the prompt itself (a sheet blocks alerts here).
        .hostKeyPrompt(model, when: model.connectSide == nil)
        .alert("Error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

/// Norton Commander–style bottom bar.
struct FunctionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 4) {
            Group {
                key("F2", "Rename") { model.requestRename() }
                key("F3", "View") { if let id = model.requestView() { openWindow(id: "viewer", value: id) } }
                key("F4", "Edit") { if let id = model.requestEdit() { openWindow(id: "editor", value: id) } }
                key("F5", "Copy") { model.copySelection() }
                key("F6", "Move") { model.moveSelection() }
                key("F7", "New Folder") { model.requestMkdir() }
                key("F8", "Delete") { model.requestDelete() }
            }
            Spacer()
            if !model.externalEdits.isEmpty {
                Menu("\(model.externalEdits.count) edited externally") {
                    ForEach(model.externalEdits) { edit in
                        Section("\(edit.name) — \(edit.stateText)") {
                            if edit.state == .conflict {
                                Button("Overwrite Server Copy") { model.resolveExternalConflict(edit, overwrite: true) }
                            }
                            if case .failed = edit.state {
                                Button("Retry Upload") { model.retryExternalEdit(edit) }
                            }
                            Button("Stop Watching") { model.stopExternalEdit(edit) }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.caption)
                .help("Remote files open in other apps; each save is uploaded back")
            }
            if !model.queuedJobs.isEmpty {
                Menu("\(model.queuedJobs.count) queued") {
                    ForEach(model.queuedJobs) { job in
                        Button("Cancel “\(job.message)”") { model.cancelJob(job.id) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.caption)
                .help("Operations waiting for the current one to finish")
            }
            if let t = model.transfer {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(model.busyMessage ?? t.name).font(.caption).lineLimit(1).truncationMode(.middle)
                    Text(t.detailText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: t.fraction).frame(width: 160)
                cancelButton
            } else if let msg = model.busyMessage {
                ProgressView().controlSize(.small)
                Text(msg).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                cancelButton
            } else {
                Text("Tab switch pane · ⏎ open · ⌫ up · Space mark · + − * by pattern")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var cancelButton: some View {
        Button("Cancel") { model.cancelCurrentOperation() }
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
            .help("Cancel (Esc)")
    }

    private func key(_ k: String, _ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(k).font(.caption.monospaced().bold()).foregroundStyle(.secondary)
                Text(title)
            }
        }
        .controlSize(.small)
    }
}

extension View {
    /// FEAT-8: the Multi-Rename sheet.
    func bulkRenameSheet(_ model: AppModel) -> some View {
        sheet(item: Binding(get: { model.bulkRename }, set: { if $0 == nil { model.closeBulkRename() } })) { r in
            BulkRenameSheet(request: r)
        }
    }

    /// FEAT-5: the Get Info sheet.
    func infoSheet(_ model: AppModel) -> some View {
        sheet(item: Binding(get: { model.infoPanel }, set: { if $0 == nil { model.closeInfo() } })) { p in
            InfoSheet(panel: p)
        }
    }

    /// FEAT-4: the Find Files sheet.
    func searchSheet(_ model: AppModel) -> some View {
        sheet(item: Binding(get: { model.searchRequest }, set: { if $0 == nil { model.closeSearch() } })) { r in
            SearchSheet(request: r)
        }
    }

    /// FEAT-3: an external edit whose server copy changed since it was downloaded.
    func externalConflictPrompt(_ model: AppModel) -> some View {
        alert("“\(model.externalConflict?.name ?? "")” changed on the server", isPresented: Binding(
            get: { model.externalConflict != nil },
            set: { if !$0 { model.externalConflict = nil } }), presenting: model.externalConflict) { e in
            Button("Overwrite") { model.resolveExternalConflict(e, overwrite: true) }
            Button("Keep Server Copy", role: .destructive) { model.resolveExternalConflict(e, overwrite: false) }
            Button("Later", role: .cancel) {}
        } message: { _ in
            Text("Your saved copy was not uploaded. Overwrite replaces the server file with it; Keep Server Copy stops watching it. Later keeps it on hold (see the bottom bar).")
        }
    }

    /// The "Unknown host key" question an SSH connection is waiting on.
    func hostKeyPrompt(_ model: AppModel, when enabled: Bool = true) -> some View {
        alert("Unknown host key", isPresented: Binding(
            get: { enabled && model.hostKeyQuestion != nil },
            set: { if !$0 { model.answerHostKey(false) } })) {
            Button("Cancel", role: .cancel) { model.answerHostKey(false) }
            Button("Trust and Connect") { model.answerHostKey(true) }
        } message: {
            Text(model.hostKeyMessage)
        }
    }
}
