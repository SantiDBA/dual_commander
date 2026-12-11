import SwiftUI

struct PaneView: View {
    @Environment(AppModel.self) private var model
    @Bindable var pane: PaneModel
    var focus: FocusState<Side?>.Binding
    @FocusState private var filterFocused: Bool
    @FocusState private var pathFocused: Bool
    @State private var editingPath = false
    @State private var pathBarWidth: CGFloat = 0
    @State private var dropTargeted = false

    private var isActive: Bool { model.active == pane.side }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            table
            Divider()
            footer
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(isActive ? Color.accentColor : .clear)
                .frame(height: 2)
        }
        .onChange(of: model.focusFilter) { _, side in
            guard side == pane.side else { return }
            filterFocused = true
            model.focusFilter = nil
        }
        .onChange(of: model.focusPath) { _, side in
            guard side == pane.side else { return }
            startEditingPath()
            model.focusPath = nil
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            sourceMenu
            Button { Task { await pane.goBack() } } label: { Image(systemName: "chevron.left") }
                .disabled(!pane.canGoBack)
                .help("Back (⌘[)")
            Button { Task { await pane.goForward() } } label: { Image(systemName: "chevron.right") }
                .disabled(!pane.canGoForward)
                .help("Forward (⌘])")
            if editingPath { pathEditor } else { pathBar }
            Button { Task { await pane.goUp() } } label: { Image(systemName: "arrow.up") }
                .help("Parent folder (Backspace)")
            Button { Task { await pane.reload() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh (⌘R)")
            filterField
            Toggle(isOn: $pane.showHidden) { Image(systemName: pane.showHidden ? "eye" : "eye.slash") }
                .toggleStyle(.button)
                .help("Show hidden files (⌘⇧.)")
        }
        .buttonStyle(.borderless)
        .padding(6)
        .background(isActive ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    // MARK: Path bar (USE-7)

    /// One button per folder; clicking the empty space after them (or ⌘L) edits the path.
    private var pathBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    let crumbs = PathUtil.breadcrumbs(pane.path, home: pane.home)
                    ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                        if index > 0 && crumbs[index - 1].name != "/" {
                            Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                        }
                        Button(crumb.name) {
                            model.active = pane.side
                            let child = index + 1 < crumbs.count ? crumbs[index + 1].path : nil
                            Task { await pane.navigate(to: crumb.path, select: child) }
                        }
                        .buttonStyle(.borderless)
                        .fontWeight(index == crumbs.count - 1 ? .semibold : .regular)
                        .foregroundStyle(index == crumbs.count - 1 ? .primary : .secondary)
                        .padding(.horizontal, 3)
                        .help(crumb.path)
                        .id(crumb.id)
                    }
                    // The empty space after the last folder edits the path.
                    Color.clear
                        .frame(minWidth: 30, maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { startEditingPath() }
                }
                .padding(.horizontal, 4)
                .frame(minWidth: pathBarWidth, maxHeight: .infinity, alignment: .leading)
            }
            .onAppear { proxy.scrollTo(PathUtil.normalize(pane.path), anchor: .trailing) }
            .onChange(of: pane.path) { _, p in proxy.scrollTo(PathUtil.normalize(p), anchor: .trailing) }
        }
        .font(.system(.body, design: .monospaced))
        .frame(height: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { pathBarWidth = g.size.width }
                .onChange(of: g.size.width) { _, w in pathBarWidth = w }
        })
        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
        .help("Click a folder to open it; click the empty space or press ⌘L to type a path")
    }

    private var pathEditor: some View {
        TextField("Path", text: $pane.pathField)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .focused($pathFocused)
            .onSubmit {
                editingPath = false
                focus.wrappedValue = pane.side
                Task { await pane.goToTypedPath() }
            }
            .onKeyPress(.escape) {
                stopEditingPath()
                return .handled
            }
            .onChange(of: pathFocused) { _, focused in if !focused { editingPath = false } }
    }

    private func startEditingPath() {
        pane.pathField = pane.path
        editingPath = true
        DispatchQueue.main.async { pathFocused = true }
    }

    private func stopEditingPath() {
        editingPath = false
        pane.pathField = pane.path
        focus.wrappedValue = pane.side
    }

    private var filterField: some View {
        TextField("Filter", text: $pane.filterText)
            .textFieldStyle(.roundedBorder)
            .frame(width: pane.filterText.isEmpty && !filterFocused ? 70 : 130)
            .focused($filterFocused)
            .onSubmit { focus.wrappedValue = pane.side }
            .onKeyPress(.escape) {
                pane.filterText = ""
                focus.wrappedValue = pane.side
                return .handled
            }
            .help("Show only names containing this text (⌘F, Esc clears)")
    }

    private var sourceMenu: some View {
        Menu {
            Button("Local Disk") { model.switchToLocal(side: pane.side) }
            if !pane.provider.isRemote {
                Section("Go to") {
                    ForEach(localPlaces, id: \.1) { place in
                        Button(place.0) { Task { await pane.navigate(to: place.1) } }
                    }
                }
            }
            bookmarkItems
            Divider()
            Button("Connect SFTP…") { model.connectSide = pane.side }
            Button("Connect S3…") { model.beginConnectS3(side: pane.side) }
            Button("Connect SMB…") { model.beginConnectSMB(side: pane.side) }
            if model.smbMount(containing: pane.path) != nil {
                Button("Disconnect SMB Share") { model.requestDisconnectSMB(side: pane.side) }
            }
            if !model.saved.connections.isEmpty {
                Section("Saved connections") {
                    ForEach(model.saved.connections) { c in
                        Button(c.name) { model.connectSaved(side: pane.side, c) }
                    }
                }
            }
            if !model.sshHosts.isEmpty {
                Section("~/.ssh/config") {
                    ForEach(model.sshHosts, id: \.self) { host in
                        Button(host) { model.quickConnect(side: pane.side, host: host) }
                    }
                }
            }
            if pane.provider.isRemote {
                Divider()
                Button("Disconnect") { model.switchToLocal(side: pane.side) }
            }
            removeMenu
        } label: {
            Label(pane.provider.title, systemImage: pane.provider.isRemote ? "network" : "internaldrive")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder private var bookmarkItems: some View {
        let marks = model.bookmarks(for: pane)
        Section("Bookmarks") {
            ForEach(marks) { b in
                Button(b.name) { Task { await pane.navigate(to: b.path) } }
            }
            Button("Bookmark This Folder") { model.active = pane.side; model.addBookmark() }
                .disabled(marks.contains { $0.path == PathUtil.normalize(pane.path) })
        }
    }

    @ViewBuilder private var removeMenu: some View {
        let marks = model.bookmarks(for: pane)
        if !model.saved.connections.isEmpty {
            Divider()
            Menu("Edit Connection") {
                ForEach(model.saved.connections) { c in
                    Button(c.name == c.info(password: nil).display ? c.name
                           : "\(c.name) — \(c.info(password: nil).display)") { model.editingConnection = c }
                }
            }
        }
        if !marks.isEmpty || !model.saved.connections.isEmpty {
            if model.saved.connections.isEmpty { Divider() }
            Menu("Remove") {
                if !marks.isEmpty {
                    Section("Bookmarks") {
                        ForEach(marks) { b in Button("\(b.name) — \(b.path)") { model.removeBookmark(b) } }
                    }
                }
                if !model.saved.connections.isEmpty {
                    Section("Saved connections") {
                        ForEach(model.saved.connections) { c in
                            Button(c.name == c.info(password: nil).display ? c.name
                                   : "\(c.name) — \(c.info(password: nil).display)") { model.removeConnection(c) }
                        }
                    }
                }
            }
        }
    }

    private var localPlaces: [(String, String)] {
        let home = NSHomeDirectory()
        var places = [(String(localized: "Home"), home), (String(localized: "Desktop"), home + "/Desktop"), (String(localized: "Documents"), home + "/Documents"),
                      (String(localized: "Downloads"), home + "/Downloads"), (String(localized: "Applications"), "/Applications"), ("/", "/")]
        let vols = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        places += vols.sorted().map { (String(localized: "Volume: \($0)"), "/Volumes/\($0)") }
        return places
    }

    // MARK: Table

    private var table: some View {
        Table(of: FileItem.self, selection: $pane.selection, sortOrder: $pane.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                let isMarked = pane.marked.contains(item.id)
                HStack(spacing: 6) {
                    Image(systemName: isMarked ? "checkmark.circle.fill" : item.iconName)
                        .foregroundStyle(isMarked ? Color.orange : item.isDirectory ? Color.accentColor : .secondary)
                        .frame(width: 16)
                    Text(item.name)
                        .fontWeight(isMarked ? .semibold : .regular)
                        .foregroundStyle(isMarked ? Color.orange : item.isHidden ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .width(min: 160, ideal: 280)

            TableColumn("Size", value: \.size) { item in
                Text(item.isParent ? "" : item.isDirectory ? "<DIR>" :
                        ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)

            TableColumn("Modified", value: \.modified) { item in
                Text(item.isParent || item.modified == .distantPast ? "" :
                        item.modified.formatted(date: .numeric, time: .shortened))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)

            TableColumn("Perms", value: \.permissions) { item in
                Text(item.permissions)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 85)
        } rows: {
            ForEach(pane.items) { item in
                TableRow(item).itemProvider { dragProvider(for: item) }
            }
        }
        // Drop from Finder or the other pane: copy, or move with ⌘ held (as in Finder).
        .onDrop(of: [.fileURL, DragDrop.paneItemType], isTargeted: $dropTargeted) { providers in
            let move = NSEvent.modifierFlags.contains(.command)
            let side = pane.side
            Task {
                let got = await DragDrop.collect(providers)
                model.handleDrop(urls: got.urls, payloads: got.payloads, on: side, move: move)
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu(forSelectionType: FileItem.ID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            model.open(in: pane, ids: ids)
        }
        .focused(focus, equals: pane.side)
        // Commander marks: Space/Insert toggle, + and - by pattern, * inverts.
        .onKeyPress(keys: [.space, KeyEquivalent("\u{F727}")]) { _ in
            pane.toggleMark()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+-*")) { press in
            model.active = pane.side
            switch press.characters {
            case "*": pane.invertMarks()
            case "+": model.requestMarkPattern(true)
            default: model.requestMarkPattern(false)
            }
            return .handled
        }
        .onKeyPress(.escape) {
            guard !pane.filterText.isEmpty else { return .ignored }
            pane.filterText = ""
            return .handled
        }
        // Type-ahead: printable keys without ⌘/⌃/⌥ jump to the first matching name.
        .onKeyPress(phases: .down) { press in
            guard press.modifiers.isSubset(of: [.shift]), Self.isTypeAheadKey(press.characters) else { return .ignored }
            pane.typeAhead(press.characters)
            return .handled
        }
        .onKeyPress(.tab) {
            model.switchPane()
            return .handled
        }
        .onKeyPress(keys: [.delete]) { press in
            if press.modifiers.contains(.command) {
                model.active = pane.side
                model.requestDelete()
            } else {
                Task { await pane.goUp() }
            }
            return .handled
        }
        .overlay {
            if pane.isLoading && pane.items.isEmpty { ProgressView() }
        }
    }

    /// Local rows drag as file URLs (Finder copies them); remote rows as an in-app payload.
    private func dragProvider(for item: FileItem) -> NSItemProvider? {
        guard !item.isParent else { return nil }
        return DragDrop.provider(for: item, side: pane.side, endpoint: pane.provider.endpointID,
                                 isRemote: pane.provider.isRemote)
    }

    /// One printable character that is not a marking key (Space, +, -, *).
    static func isTypeAheadKey(_ chars: String) -> Bool {
        guard chars.count == 1, !"+-* ".contains(chars) else { return false }
        let printable = CharacterSet.alphanumerics.union(.punctuationCharacters).union(.symbols)
        return chars.unicodeScalars.allSatisfy { printable.contains($0) && !(0xF700...0xF8FF).contains($0.value) }
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<FileItem.ID>) -> some View {
        let items = ids.compactMap { pane.item(withID: $0) }.filter { !$0.isParent }
        if !items.isEmpty {
            Button("Open") { model.open(in: pane, ids: ids) }.disabled(items.count != 1)
            Button("Edit Externally (⇧F4)") { model.active = pane.side; model.editExternally() }
                .disabled(items.count != 1 || items[0].isDirectory)
            Divider()
            Button("Copy to Other Pane (F5)") { model.active = pane.side; model.copySelection() }
            Button("Move to Other Pane (F6)") { model.active = pane.side; model.moveSelection() }
            Button("Rename… (F2)") { model.active = pane.side; model.requestRename() }.disabled(items.count != 1)
            Button("Multi-Rename… (⇧F2)") { model.active = pane.side; Task { await model.requestBulkRename() } }
                .disabled(items.isEmpty)
            Divider()
            Button("Get Info… (⌘I)") { model.active = pane.side; model.requestInfo() }.disabled(items.count != 1)
            Button("Copy Path (⌥⌘C)") { model.copyPaths(items.sorted { $0.name < $1.name }) }
            Button("Open in Terminal (⌥⌘T)") { model.active = pane.side; Task { await model.openTerminal() } }
            if !pane.provider.isRemote, items.count == 1 {
                Button("Reveal in Finder") { model.revealInFinder(items[0]) }
            }
            Button("Delete… (F8)", role: .destructive) { model.active = pane.side; model.requestDelete() }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if let err = pane.loadError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(err)
                if pane.connectionLost {
                    Button("Reconnect") { model.reconnect(side: pane.side) }
                        .controlSize(.small)
                        .disabled(model.isBusy)
                }
            } else {
                Text(pane.summary).foregroundStyle(.secondary)
            }
            Spacer()
            if pane.isLoading { ProgressView().controlSize(.small) }
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}
