import AppKit
import Foundation
import Observation

struct PendingTransfer {
    let items: [FileItem]
    let source: any FileSystemProvider
    let destination: any FileSystemProvider
    let destinationDir: String
    let move: Bool
    let conflicts: Set<String>
}

@MainActor @Observable
final class AppModel {
    let left = PaneModel(side: .left)
    let right = PaneModel(side: .right)
    var active: Side = .left

    /// Live progress of the running copy/move (nil when no transfer is running).
    private(set) var transfer: TransferSnapshot?
    private var transferProgress: TransferProgress?
    var errorMessage: String?
    private(set) var sshHosts: [String] = []
    /// Files open in F3 viewer windows, keyed by the window's value.
    var viewers: [UUID: ViewerRequest] = [:]
    /// Files open in F4 editor windows, keyed by the window's value.
    var editors: [UUID: EditorDocument] = [:]

    // Prompts / dialogs
    var connectSide: Side?
    var showMkdir = false
    var showRename = false
    var promptText = ""
    private var renameTarget: FileItem?
    var showDeleteConfirm = false
    private(set) var deleteCandidates: [FileItem] = []
    var showOverwriteConfirm = false
    private(set) var pendingTransfer: PendingTransfer?

    var activePane: PaneModel { pane(active) }
    var otherPane: PaneModel { pane(active.other) }
    func pane(_ side: Side) -> PaneModel { side == .left ? left : right }

    /// Saved SFTP connections and folder bookmarks (passwords live in the Keychain).
    private(set) var saved = SavedState()
    private let store: ConnectionStore
    private let keychain: KeychainStore

    init(store: ConnectionStore = ConnectionStore(), keychain: KeychainStore = KeychainStore()) {
        self.store = store
        self.keychain = keychain
    }

    func start() async {
        sshHosts = SSHConfigHosts.load()
        saved = store.load()
        async let a: Void = left.navigate(to: NSHomeDirectory())
        async let b: Void = right.navigate(to: NSHomeDirectory())
        _ = await (a, b)
    }

    func switchPane() { active = active.other }

    // MARK: Jobs

    /// File operations run one at a time, in order (`files`); connects run beside them
    /// (`connect`) so a long copy never blocks opening a server.
    enum JobLane { case files, connect }

    struct Job: Identifiable {
        let id = UUID()
        let lane: JobLane
        var message: String
        var isRunning = false
    }

    /// Running and queued jobs, oldest first.
    private(set) var jobs: [Job] = []
    private var jobOps: [UUID: @MainActor () async throws -> Void] = [:]
    private var jobTasks: [UUID: Task<Void, Never>] = [:]

    var queuedJobs: [Job] { jobs.filter { !$0.isRunning } }
    /// The job the function bar shows: the running file job, else a running connect.
    var runningJob: Job? { jobs.first { $0.isRunning && $0.lane == .files } ?? jobs.first(where: \.isRunning) }
    var busyMessage: String? { runningJob?.message }
    var isBusy: Bool { runningJob != nil }

    /// Updates the status line of the running file job.
    private func setStatus(_ message: String) {
        if let i = jobs.firstIndex(where: { $0.isRunning && $0.lane == .files }) { jobs[i].message = message }
    }

    /// Cancels a queued job (never runs) or the running one (stops it; the next one starts).
    func cancelJob(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[i].isRunning else {
            jobs.remove(at: i)
            jobOps[id] = nil
            return
        }
        jobs[i].message = "Cancelling…"
        if jobs[i].lane == .files { transferProgress?.cancel() } else { answerHostKey(false) }
        jobTasks[id]?.cancel()
    }

    /// Cancels the running operation (transfer, download, connect…); Esc in the function bar.
    func cancelCurrentOperation() {
        answerHostKey(false)
        if let job = runningJob { cancelJob(job.id) }
    }

    /// Folders the running file job changed; it records them before acting so a failed or
    /// cancelled operation still refreshes what it may have partly changed.
    private var touched: [PaneTouch] = []

    /// Queues an operation. Errors are reported; afterwards only the panes showing a folder
    /// the operation touched reload.
    @discardableResult
    func enqueue(_ message: String, lane: JobLane = .files,
                 _ op: @escaping @MainActor () async throws -> Void) -> UUID {
        let job = Job(lane: lane, message: message)
        jobs.append(job)
        jobOps[job.id] = op
        startNext(lane)
        return job.id
    }

    private func startNext(_ lane: JobLane) {
        guard !jobs.contains(where: { $0.lane == lane && $0.isRunning }),
              let i = jobs.firstIndex(where: { $0.lane == lane }),
              let op = jobOps.removeValue(forKey: jobs[i].id) else { return }
        jobs[i].isRunning = true
        let id = jobs[i].id
        if lane == .files { touched = [] }
        jobTasks[id] = Task {
            do {
                try await op()
            } catch is CancellationError {
                // User cancelled: nothing to report.
            } catch {
                errorMessage = error.localizedDescription
            }
            jobs.removeAll { $0.id == id }
            jobTasks[id] = nil
            guard lane == .files else { startNext(lane); return }
            transfer = nil
            transferProgress = nil
            let t = touched
            touched = []
            startNext(lane)
            let affected = [left, right].filter {
                PaneTouch.affects(t, endpoint: $0.provider.endpointID, path: $0.path)
            }
            await withTaskGroup(of: Void.self) { g in
                for pane in affected { g.addTask { await pane.reload() } }
            }
        }
    }

    private func run(_ message: String, lane: JobLane = .files, _ op: @escaping @MainActor () async throws -> Void) {
        enqueue(message, lane: lane, op)
    }

    // MARK: Connections

    /// An unknown SSH host key waiting for the user's decision.
    private(set) var hostKeyQuestion: HostKeyPrompt?
    private var hostKeyAnswer: CheckedContinuation<Bool, Never>?

    /// Shows the host-key prompt and waits for Trust (true) or Cancel (false).
    func askHostKey(_ prompt: HostKeyPrompt) async -> Bool {
        answerHostKey(false)   // never leave an earlier question hanging
        return await withCheckedContinuation { c in
            hostKeyAnswer = c
            hostKeyQuestion = prompt
        }
    }

    func answerHostKey(_ trust: Bool) {
        let c = hostKeyAnswer
        hostKeyAnswer = nil
        hostKeyQuestion = nil
        c?.resume(returning: trust)
    }

    var hostKeyMessage: String {
        guard let q = hostKeyQuestion else { return "" }
        return """
            Dual Commander has never connected to \(q.host). Its key fingerprint is:

            \(q.fingerprints.joined(separator: "\n"))

            Compare it with the fingerprint the server's administrator gave you. Trusting saves it to \(q.knownHostsFile).
            """
    }

    func connect(side: Side, info: SSHConnectionInfo) async throws {
        let p = SSHProvider(info, trustHostKey: { [weak self] prompt in
            await self?.askHostKey(prompt) ?? false
        })
        do {
            try await p.connect()
            let home = try await p.homeDirectory()
            await pane(side).setProvider(p, home: home, initialPath: info.initialPath)
            active = side
        } catch {
            await p.close()
            throw error
        }
    }

    func quickConnect(side: Side, host: String) {
        run("Connecting to \(host)…", lane: .connect) { [self] in
            try await connect(side: side, info: SSHConnectionInfo(host: host))
        }
    }

    // MARK: Saved connections and bookmarks

    /// Saves (or updates) a connection after it connected. The password is kept only in the
    /// Keychain, and only when `rememberPassword` is on; otherwise any stored one is removed.
    func saveConnection(name: String, info: SSHConnectionInfo, rememberPassword: Bool) {
        let password = rememberPassword ? info.password.flatMap { $0.isEmpty ? nil : $0 } : nil
        let c = saved.addConnection(SavedConnection(
            name: name.isEmpty ? info.display : name, host: info.host, user: info.user, port: info.port,
            initialPath: info.initialPath, hasPassword: password != nil))
        do {
            if let password { try keychain.setPassword(password, account: c.id.uuidString) }
            else { keychain.delete(account: c.id.uuidString) }
        } catch {
            saved.addConnection({ var x = c; x.hasPassword = false; return x }())
            errorMessage = error.localizedDescription
        }
        persist()
    }

    func connectSaved(side: Side, _ c: SavedConnection) {
        let password = c.hasPassword ? keychain.password(account: c.id.uuidString) : nil
        run("Connecting to \(c.name)…", lane: .connect) { [self] in
            try await connect(side: side, info: c.info(password: password))
        }
    }

    func removeConnection(_ c: SavedConnection) {
        keychain.delete(account: c.id.uuidString)
        saved.removeConnection(c.id)
        persist()
    }

    func bookmarks(for pane: PaneModel) -> [Bookmark] { saved.bookmarks(for: pane.provider.endpointID) }

    /// Bookmarks the folder shown in the active pane (⌘D).
    func addBookmark() {
        let pane = activePane
        let name = pane.path == "/" ? "/" : (pane.path as NSString).lastPathComponent
        saved.addBookmark(name: name, path: pane.path, endpoint: pane.provider.endpointID)
        persist()
    }

    func removeBookmark(_ b: Bookmark) {
        saved.removeBookmark(b.id)
        persist()
    }

    private func persist() {
        do { try store.save(saved) } catch {
            errorMessage = "Could not save connections: \(error.localizedDescription)"
        }
    }

    func switchToLocal(side: Side) {
        let pane = pane(side)
        guard pane.provider.isRemote else { return }
        Task { await pane.setProvider(LocalProvider(), home: NSHomeDirectory(), initialPath: nil) }
    }

    // MARK: Open

    func open(in pane: PaneModel, ids: Set<FileItem.ID>) {
        guard ids.count == 1, let id = ids.first, let item = pane.item(withID: id) else { return }
        active = pane.side
        if item.isParent {
            Task { await pane.goUp() }
        } else if item.isDirectory && !item.isPackage {
            Task { await pane.navigate(to: item.path) }
        } else if pane.provider is SSHProvider {
            if OpenSafety.isRisky(name: item.name, permissions: item.permissions) {
                riskyOpen = (item, pane.provider)
            } else {
                downloadAndOpen(item, from: pane.provider)
            }
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
        }
    }

    /// A remote file that could run code when opened, waiting for the user's decision.
    var riskyOpen: (item: FileItem, provider: any FileSystemProvider)?

    var riskyOpenMessage: String {
        guard let r = riskyOpen else { return "" }
        return "“\(r.item.name)” from \(r.provider.title) is an app, script, installer or executable. Opening it may run code from that server. macOS will still check it before it runs."
    }

    func confirmRiskyOpen() {
        guard let r = riskyOpen else { return }
        riskyOpen = nil
        downloadAndOpen(r.item, from: r.provider)
    }

    /// "View as Text" from the risky-open prompt: registers an F3 viewer and returns its id.
    func viewRiskyOpen() -> UUID? {
        guard let r = riskyOpen else { return nil }
        riskyOpen = nil
        let v = ViewerRequest(provider: r.provider, path: r.item.path, name: r.item.name, size: r.item.size)
        viewers[v.id] = v
        return v.id
    }

    /// Downloads a remote file to a private temp folder, quarantines it so Gatekeeper checks
    /// it, and opens it with its default app. The copy is removed when the app quits.
    private func downloadAndOpen(_ item: FileItem, from provider: any FileSystemProvider) {
        guard let ssh = provider as? SSHProvider else { return }
        run("Downloading \(item.name)…") {
            let dir = try TempFiles.shared.makeOpenDirectory()
            let local = dir.appendingPathComponent(item.name)
            try await ssh.download(item.path, to: local.path)
            try Quarantine.mark(local)
            NSWorkspace.shared.open(local)
        }
    }

    /// Registers the item under the cursor for an F3 viewer window and returns its id
    /// (the caller opens the window). Directories and the parent entry are ignored.
    func requestView() -> UUID? {
        let pane = activePane
        guard let item = pane.selectedItems.first else { return nil }
        if item.isDirectory && !item.isPackage {
            Task { await pane.navigate(to: item.path) }
            return nil
        }
        guard !item.isDirectory else {
            errorMessage = "\(item.name) is a package; F3 views files only."
            return nil
        }
        let r = ViewerRequest(provider: pane.provider, path: item.path, name: item.name, size: item.size)
        viewers[r.id] = r
        return r.id
    }

    /// F4: opens the selected file in the editor, or returns the window already editing it.
    func requestEdit() -> UUID? {
        let pane = activePane
        guard let item = pane.selectedItems.first else { return nil }
        if item.isDirectory && !item.isPackage {
            Task { await pane.navigate(to: item.path) }
            return nil
        }
        guard !item.isDirectory else {
            errorMessage = "\(item.name) is a package; F4 edits files only."
            return nil
        }
        if let open = editors.values.first(where: {
            $0.provider.endpointID == pane.provider.endpointID && $0.path == item.path
        }) { return open.id }
        let doc = EditorDocument(provider: pane.provider, path: item.path)
        editors[doc.id] = doc
        return doc.id
    }

    /// Editors with unsaved changes (checked before quitting).
    var dirtyEditors: [EditorDocument] { editors.values.filter(\.isDirty) }

    /// Refreshes panes showing the folder of a file the editor just saved.
    func fileSaved(_ doc: EditorDocument) {
        let dir = PathUtil.parent(doc.path)
        for pane in [left, right]
        where pane.provider.endpointID == doc.provider.endpointID && pane.path == dir {
            Task { await pane.reload() }
        }
    }

    func revealInFinder(_ item: FileItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
    }

    // MARK: Copy / Move

    func copySelection() { prepareTransfer(move: false) }
    func moveSelection() { prepareTransfer(move: true) }

    private func prepareTransfer(move: Bool) {
        let src = activePane, dst = otherPane
        let items = src.selectedItems
        guard !items.isEmpty else { return }
        let srcProv = src.provider, dstProv = dst.provider, dstDir = dst.path

        if srcProv.endpointID == dstProv.endpointID {
            if src.path == dstDir {
                errorMessage = "Source and destination are the same folder."
                return
            }
            if let bad = items.first(where: { $0.isDirectory && (dstDir == $0.path || dstDir.hasPrefix($0.path + "/")) }) {
                errorMessage = "Cannot \(move ? "move" : "copy") “\(bad.name)” into itself."
                return
            }
        }

        run("Checking destination…") { [self] in
            let conflicts = try await dstProv.existing(items.map(\.name), in: dstDir)
            let pt = PendingTransfer(items: items, source: srcProv, destination: dstProv,
                                     destinationDir: dstDir, move: move, conflicts: conflicts)
            if conflicts.isEmpty {
                try await performTransfer(pt, replace: false)
            } else {
                pendingTransfer = pt
                showOverwriteConfirm = true
            }
        }
    }

    enum ConflictChoice { case replace, skip }

    func resolveConflicts(_ choice: ConflictChoice) {
        guard let pt = pendingTransfer else { return }
        pendingTransfer = nil
        run(pt.move ? "Moving…" : "Copying…") { [self] in
            try await performTransfer(pt, replace: choice == .replace)
        }
    }

    func cancelPendingTransfer() { pendingTransfer = nil }

    var conflictMessage: String {
        guard let pt = pendingTransfer else { return "" }
        let names = pt.conflicts.sorted().prefix(8).joined(separator: "\n")
        let more = pt.conflicts.count > 8 ? "\n…and \(pt.conflicts.count - 8) more" : ""
        return "These items already exist in \(pt.destinationDir):\n\n\(names)\(more)\n\nReplace removes the existing item first (local items go to the Trash)."
    }

    private func performTransfer(_ pt: PendingTransfer, replace: Bool) async throws {
        let items = replace ? pt.items : pt.items.filter { !pt.conflicts.contains($0.name) }
        guard !items.isEmpty else { return }
        let verb = pt.move ? "Moving" : "Copying"
        touched += PaneTouch.transfer(items, from: pt.source.endpointID, to: pt.destination.endpointID,
                                      destinationDir: pt.destinationDir, move: pt.move,
                                      replaced: replace ? pt.conflicts : [])

        setStatus("Calculating size…")
        let sizes = try await Transfer.sizes(of: items, in: pt.source)

        let progress = TransferProgress()
        progress.setTotal(sizes.reduce(0, +))
        transferProgress = progress
        transfer = progress.snapshot()
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.transfer = progress.snapshot()
            }
        }
        defer { ticker.cancel() }

        for (i, item) in items.enumerated() {
            try Task.checkCancellation()
            setStatus("\(verb) \(item.name) (\(i + 1)/\(items.count))")
            progress.beginItem(name: item.name, index: i, count: items.count)
            let dest = PathUtil.join(pt.destinationDir, item.name)
            if replace && pt.conflicts.contains(item.name) {
                try await pt.destination.delete([dest], toTrash: !pt.destination.isRemote)
            }
            try await Transfer.run(item: item, size: sizes[i], from: pt.source, to: pt.destination,
                                   destination: dest, move: pt.move, progress: progress)
        }
        transfer = progress.snapshot()
    }

    // MARK: Marks

    /// `+` (true) or `-` (false) asks for a pattern to mark or unmark in the active pane.
    /// Set by ⌘F; the pane on that side focuses its filter field and clears it.
    var focusFilter: Side?
    var markPatternAdds: Bool?
    var markPatternText = "*"

    func requestMarkPattern(_ adds: Bool) { markPatternAdds = adds }

    func confirmMarkPattern() {
        guard let adds = markPatternAdds else { return }
        markPatternAdds = nil
        activePane.mark(matching: markPatternText, adds)
    }

    // MARK: Delete

    func requestDelete() {
        let items = activePane.selectedItems
        guard !items.isEmpty else { return }
        deleteCandidates = items
        showDeleteConfirm = true
    }

    var deleteTitle: String {
        deleteCandidates.count == 1 ? "Delete “\(deleteCandidates[0].name)”?" : "Delete \(deleteCandidates.count) items?"
    }

    var deleteMessage: String {
        let where_ = activePane.provider.isRemote
            ? "This permanently deletes them on \(activePane.provider.title). It cannot be undone."
            : "Move to Trash can be undone from the Trash; Delete Permanently cannot."
        let names = deleteCandidates.prefix(8).map(\.name).joined(separator: "\n")
        let more = deleteCandidates.count > 8 ? "\n…and \(deleteCandidates.count - 8) more" : ""
        return "\(names)\(more)\n\n\(where_)"
    }

    func confirmDelete(toTrash: Bool) {
        let items = deleteCandidates
        let prov = activePane.provider
        deleteCandidates = []
        run("Deleting \(items.count) item(s)…") { [self] in
            touched += PaneTouch.removal(items.map(\.path), on: prov.endpointID)
            try await prov.delete(items.map(\.path), toTrash: toTrash && !prov.isRemote)
        }
    }

    // MARK: New folder / Rename

    func requestMkdir() {
        promptText = ""
        showMkdir = true
    }

    func confirmMkdir() {
        let name = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validName(name) else { return }
        let pane = activePane
        let path = PathUtil.join(pane.path, name)
        run("Creating \(name)…") { [self] in
            touched.append(.listing(pane.provider.endpointID, pane.path))
            try await pane.provider.makeDirectory(path)
            pane.selection = [path]
        }
    }

    func requestRename() {
        guard let item = activePane.selectedItems.first, activePane.selectedItems.count == 1 else { return }
        renameTarget = item
        promptText = item.name
        showRename = true
    }

    func confirmRename() {
        guard let item = renameTarget else { return }
        renameTarget = nil
        let name = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != item.name, validName(name) else { return }
        let pane = activePane
        let dest = PathUtil.join(PathUtil.parent(item.path), name)
        run("Renaming…") { [self] in
            if try await pane.provider.exists(dest) { throw AppError("“\(name)” already exists.") }
            touched += PaneTouch.removal([item.path], on: pane.provider.endpointID)
            try await pane.provider.rename(item.path, to: dest)
            pane.selection = [dest]
        }
    }

    private func validName(_ name: String) -> Bool {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || PathUtil.hasControlCharacters(name) {
            errorMessage = "“\(name)” is not a valid name."
            return false
        }
        return true
    }
}
