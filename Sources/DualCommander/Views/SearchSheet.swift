import SwiftUI

/// FEAT-4: Find Files — search the active pane's folder and its subfolders, then jump to a hit.
struct SearchSheet: View {
    @Environment(AppModel.self) private var model
    let request: AppModel.SearchRequest
    @State private var name = ""
    @State private var text = ""
    @State private var includeHidden = false
    @State private var picked: SearchHit.ID?

    private var query: SearchQuery { SearchQuery(name: name, text: text, includeHidden: includeHidden) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Find Files").font(.headline)
            Text(request.dir).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Form {
                TextField("Name", text: $name, prompt: Text("part of the name, or a pattern like *.log"))
                TextField("Containing", text: $text, prompt: Text("optional text inside text files"))
                Toggle("Include hidden files and folders", isOn: $includeHidden)
            }
            .onSubmit { model.startSearch(query) }
            results
            HStack {
                status
                Spacer()
                Button("Close", role: .cancel) { model.closeSearch() }
                    .keyboardShortcut(.cancelAction)
                if request.isSearching {
                    Button("Stop") { model.cancelSearchRun() }
                } else {
                    Button("Show in Pane") { go() }
                        .disabled(selectedHit == nil)
                }
                Button("Search") { model.startSearch(query) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(request.isSearching)
            }
        }
        .padding(16)
        .frame(width: 560, height: 460)
        .onAppear {
            name = request.query.name
            text = request.query.text
            includeHidden = request.query.includeHidden
        }
    }

    private var hits: [SearchHit] {
        if case .done(let r) = request.state { return r.hits }
        return []
    }

    private var selectedHit: SearchHit? { hits.first { $0.id == picked } }

    private func go() {
        guard let hit = selectedHit else { return }
        Task { await model.goToSearchHit(hit) }
    }

    private var results: some View {
        List(hits, selection: $picked) { hit in
            HStack(spacing: 6) {
                Image(systemName: hit.isDirectory ? "folder" : "doc").foregroundStyle(.secondary)
                Text(hit.relativePath).lineLimit(1).truncationMode(.middle)
            }
            .tag(hit.id)
        }
        .contextMenu(forSelectionType: SearchHit.ID.self) { _ in
            Button("Show in Pane") { go() }
        } primaryAction: { ids in
            picked = ids.first
            go()
        }
        .frame(minHeight: 200)
    }

    @ViewBuilder private var status: some View {
        switch request.state {
        case .idle: Text("Name matching ignores case; folders are searched recursively.")
                .font(.caption).foregroundStyle(.secondary)
        case .searching: HStack { ProgressView().controlSize(.small); Text("Searching…") }
        case .done(let r):
            Text(r.hits.isEmpty ? String(localized: "No matches") :
                    String(localized: "\(r.hits.count) match(es)") + (r.truncated ? String(localized: " (first \(r.hits.count) shown)") : ""))
                .font(.caption)
        case .failed(let message): Text(message).foregroundStyle(.red).font(.caption).lineLimit(2)
        }
    }
}
