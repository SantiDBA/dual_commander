import AppKit
import Foundation
import Observation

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
    enum DeleteSummary: Equatable { case counting, done(TreeSummary), failed(String) }
    /// Filled in the background while the delete confirmation is open.
    private(set) var deleteSummary: DeleteSummary = .counting
    @ObservationIgnored private var deleteSummaryTask: Task<Void, Never>?

    var activePane: PaneModel { pane(active) }
    var otherPane: PaneModel { pane(active.other) }
    func pane(_ side: Side) -> PaneModel { side == .left ? left : right }

    /// Saved SFTP connections and folder bookmarks (passwords live in the Keychain).
    private(set) var saved = SavedState()
    private let store: ConnectionStore
    private let keychain: KeychainStore
    private let launch: LaunchOptions
    /// Set once `start()` has restored the panes, so the empty startup state is never saved.
    private(set) var sessionReady = false

    init(store: ConnectionStore = ConnectionStore(), keychain: KeychainStore = KeychainStore(),
         launch: LaunchOptions = .current) {
        self.store = store
        self.keychain = keychain
        self.launch = launch
    }

    /// Launch arguments open the panes on given folders and turn the session off entirely,
    /// so scripted checks never overwrite the user's last session.
    private var usesSession: Bool { launch == LaunchOptions() }

    func start() async {
        sshHosts = SSHConfigHosts.load()
        saved = store.load()
        let session = usesSession ? store.loadSession() : nil
        if let session {
            left.applySession(sortColumn: session.left.sortColumn, ascending: session.left.ascending,
                              showHidden: session.left.showHidden)
            right.applySession(sortColumn: session.right.sortColumn, ascending: session.right.ascending,
                               showHidden: session.right.showHidden)
        }
        let plans = session.map { s in
            (RestorePlan.make(s.left, saved: saved.connections, sshHosts: sshHosts),
             RestorePlan.make(s.right, saved: saved.connections, sshHosts: sshHosts))
        }
        let leftStart = launch.leftPath ?? Self.localStart(plans?.0)
        let rightStart = launch.rightPath ?? Self.localStart(plans?.1)
        async let a: Void = left.navigate(to: leftStart, record: false)
        async let b: Void = right.navigate(to: rightStart, record: false)
        _ = await (a, b)
        if let session { active = session.active }
        sessionReady = true
        left.autoRefresh = true
        right.autoRefresh = true
        // Remote panes reopen in the background; on failure they stay on the local home.
        if let plans {
            restore(.left, plans.0)
            restore(.right, plans.1)
        }
    }

    /// The local folder a pane opens on: the saved one if it still exists, else home.
    nonisolated private static func localStart(_ plan: PaneRestore?) -> String {
        var isDir: ObjCBool = false
        if case .local(let p)? = plan, FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
            return p
        }
        return NSHomeDirectory()
    }

    private func restore(_ side: Side, _ plan: PaneRestore) {
        switch plan {
        case .saved(let c, let path):
            var c = c
            c.initialPath = path
            connectSaved(side: side, c, activate: false)
        case .sshHost(let host, let path):
            run("Connecting to \(host)…", lane: .connect) { [self] in
                try await connect(side: side, info: SSHConnectionInfo(host: host, initialPath: path), activate: false)
            }
        case .local, .localHome:
            break
        }
    }

    /// Panes whose SSH master is gone offer Reconnect.
    private func markLostPanes() async {
        for p in [left, right] {
            if let ssh = p.provider as? SSHProvider, await ssh.isConnectionLost { p.markConnectionLost() }
        }
    }

    /// Reconnects a pane whose connection was lost and re-lists its folder (USE-13).
    func reconnect(side: Side) {
        let pane = pane(side)
        guard let ssh = pane.provider as? SSHProvider else { return }
        run("Reconnecting to \(ssh.title)…", lane: .connect) { [self] in
            try await ssh.reconnect()
            await pane.reload()
            // The other pane may show the same connection.
            for p in [left, right] where p !== pane && p.provider.endpointID == ssh.endpointID && p.connectionLost {
                await p.reload()
            }
        }
    }

    /// Remote folders cannot be watched; they are re-listed when the app becomes active.
    func refreshRemotePanes() async {
        for p in [left, right] where p.provider.isRemote { await p.refreshIfIdle() }
    }

    var session: AppSession { AppSession(left: left.session, right: right.session, active: active) }

    /// Writes the panes' state to `session.json`; a no-op before `start()` or with launch arguments.
    func saveSession() {
        guard usesSession, sessionReady else { return }
        try? store.saveSession(session)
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
        if jobs[i].lane == .files { transferProgress?.cancel(); answerConflict(nil) } else { answerHostKey(false) }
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
                if error is ConnectionLostError { await markLostPanes() }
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

    func connect(side: Side, info: SSHConnectionInfo, activate: Bool = true) async throws {
        try info.validate()
        let p = SSHProvider(info, trustHostKey: { [weak self] prompt in
            await self?.askHostKey(prompt) ?? false
        })
        do {
            try await p.connect()
            let home = try await p.homeDirectory()
            await pane(side).setProvider(p, home: home, initialPath: info.initialPath)
            if activate { active = side }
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
            initialPath: info.initialPath, hasPassword: password != nil,
            identityFile: info.identityFile.flatMap { $0.isEmpty ? nil : $0 },
            jumpHost: info.jumpHost.flatMap { $0.isEmpty ? nil : $0 }))
        do {
            if let password { try keychain.setPassword(password, account: c.id.uuidString) }
            else { keychain.delete(account: c.id.uuidString) }
        } catch {
            saved.addConnection({ var x = c; x.hasPassword = false; return x }())
            errorMessage = error.localizedDescription
        }
        persist()
    }

    func connectSaved(side: Side, _ c: SavedConnection, activate: Bool = true) {
        let password = c.hasPassword ? keychain.password(account: c.id.uuidString) : nil
        run("Connecting to \(c.name)…", lane: .connect) { [self] in
            try await connect(side: side, info: c.info(password: password), activate: activate)
        }
    }

    enum PasswordChange: Equatable { case keep, set(String), remove }

    /// The saved connection being edited (USE-12); drives the edit sheet.
    var editingConnection: SavedConnection?

    /// Saves an edited connection under the same id (so its Keychain item stays). Refuses
    /// invalid values and a user@host:port another saved connection already uses. Bookmarks
    /// follow a changed endpoint.
    func updateConnection(_ edited: SavedConnection, password: PasswordChange) throws {
        guard let i = saved.connections.firstIndex(where: { $0.id == edited.id }) else {
            throw AppError("This saved connection no longer exists.")
        }
        func clean(_ s: String?) -> String? {
            s.flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        }
        var c = edited
        c.host = c.host.trimmingCharacters(in: .whitespacesAndNewlines)
        c.user = clean(c.user)
        c.initialPath = clean(c.initialPath)
        c.identityFile = clean(c.identityFile)
        c.jumpHost = clean(c.jumpHost)
        try c.info(password: nil).validate()
        if saved.connections.contains(where: { $0.id != c.id && $0.endpointID == c.endpointID }) {
            throw AppError("Another saved connection already uses \(c.info(password: nil).display).")
        }
        c.name = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.name.isEmpty { c.name = c.info(password: nil).display }
        let account = c.id.uuidString
        switch password {
        case .keep: c.hasPassword = saved.connections[i].hasPassword
        case .set(let pw) where !pw.isEmpty:
            try keychain.setPassword(pw, account: account)
            c.hasPassword = true
        case .set: c.hasPassword = saved.connections[i].hasPassword
        case .remove:
            keychain.delete(account: account)
            c.hasPassword = false
        }
        let oldEndpoint = saved.connections[i].endpointID
        saved.connections[i] = c
        saved.moveBookmarks(from: oldEndpoint, to: c.endpointID)
        persist()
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
        if !startTransfer(items, from: src.provider, to: dst, move: move) && errorMessage == nil {
            errorMessage = "Source and destination are the same folder."
        }
    }

    /// Copies or moves `items` into the folder `dst` shows. Items already in that folder are
    /// dropped (nothing to do); a folder copied into itself is refused. False: nothing started.
    @discardableResult
    private func startTransfer(_ items: [FileItem], from srcProv: any FileSystemProvider,
                               to dst: PaneModel, move: Bool) -> Bool {
        let dstProv = dst.provider, dstDir = dst.path
        var items = items
        if srcProv.endpointID == dstProv.endpointID {
            let local = !dstProv.isRemote
            let key: (String) -> String = { local ? Self.resolved($0) : PathUtil.normalize($0) }
            let target = key(dstDir)
            items.removeAll { key(PathUtil.parent($0.path)) == target }
            if let bad = items.first(where: { item in
                let p = key(item.path)
                return item.isDirectory && (target == p || target.hasPrefix(p + "/"))
            }) {
                errorMessage = "Cannot \(move ? "move" : "copy") “\(bad.name)” into itself."
                return false
            }
        }
        guard !items.isEmpty else { return false }

        run("Checking destination…") { [self] in
            let plan = try await planTransfer(items, to: dstProv, in: dstDir)
            try await performTransfer(plan, from: srcProv, to: dstProv, in: dstDir, move: move)
        }
        return true
    }

    /// A local path with symlinks resolved (`/tmp` → `/private/tmp`); unchanged if missing.
    nonisolated private static func resolved(_ path: String) -> String {
        guard let rp = realpath(path, nil) else { return PathUtil.normalize(path) }
        defer { free(rp) }
        return PathUtil.normalize(String(cString: rp))
    }

    // MARK: Quick Look and Copy Path (USE-11)

    /// What the Quick Look panel shows; nil when it is closed.
    struct QuickLookState: Equatable {
        var urls: [URL]
        var current: URL?
    }
    var quickLook: QuickLookState?
    /// Remote files larger than this are not downloaded for a preview.
    var quickLookMaxRemoteBytes: Int64 = 50 * 1024 * 1024

    /// ⌘Y: previews the marked or selected items, or closes the preview. Local items are
    /// shown in place; remote files are downloaded (quarantined) like Open does.
    func toggleQuickLook() {
        if quickLook != nil { quickLook = nil; return }
        let pane = activePane
        let items = pane.selectedItems
        guard !items.isEmpty else { return }
        guard pane.provider.isRemote else {
            let urls = items.map { URL(fileURLWithPath: $0.path) }
            quickLook = QuickLookState(urls: urls, current: urls.first)
            return
        }
        guard let ssh = pane.provider as? SSHProvider else { return }
        let limit = quickLookMaxRemoteBytes
        let files = items.filter { !$0.isDirectory && $0.size <= limit }
        guard !files.isEmpty else {
            errorMessage = "Quick Look previews remote files up to "
                + ByteCountFormatter.string(fromByteCount: limit, countStyle: .file) + "; folders are not previewed."
            return
        }
        run("Preparing preview…") { [weak self] in
            let dir = try TempFiles.shared.makeOpenDirectory()
            var urls: [URL] = []
            for f in files {
                let local = dir.appendingPathComponent(f.name)
                try await ssh.download(f.path, to: local.path)
                try Quarantine.mark(local)
                urls.append(local)
            }
            self?.quickLook = QuickLookState(urls: urls, current: urls.first)
        }
    }

    /// ⌥⌘C: puts the full paths of the given items (default: marked or selected ones in the
    /// active pane) on the pasteboard, one per line. Returns false when there is nothing to copy.
    @discardableResult
    func copyPaths(_ items: [FileItem]? = nil, to pasteboard: NSPasteboard = .general) -> Bool {
        let list = (items ?? activePane.selectedItems).filter { !$0.isParent }
        guard !list.isEmpty else { return false }
        pasteboard.clearContents()
        pasteboard.setString(list.map(\.path).joined(separator: "\n"), forType: .string)
        return true
    }

    // MARK: Drag and drop (USE-10)

    /// Files dropped from Finder, another app, or a local pane. Copies unless `move`.
    @discardableResult
    func dropLocalFiles(_ urls: [URL], on side: Side, move: Bool) -> Bool {
        let items = urls.filter(\.isFileURL).compactMap { LocalProvider.item(atPath: $0.path) }
        guard !items.isEmpty else { return false }
        return startTransfer(items, from: LocalProvider(), to: pane(side), move: move)
    }

    /// Rows dragged from the other pane (remote ones; local rows arrive as file URLs).
    @discardableResult
    func dropFromPane(_ payloads: [PaneDragPayload], on side: Side, move: Bool) -> Bool {
        guard let first = payloads.first, first.side != side else { return false }
        let src = pane(first.side)
        guard payloads.allSatisfy({ $0.side == first.side && $0.endpoint == src.provider.endpointID }) else {
            return false   // the source pane switched endpoints since the drag began
        }
        let items = payloads.compactMap { p in src.items.first { $0.path == p.path && !$0.isParent } }
        guard !items.isEmpty else { return false }
        return startTransfer(items, from: src.provider, to: pane(side), move: move)
    }

    /// Everything one drop on `side` delivered.
    func handleDrop(urls: [URL], payloads: [PaneDragPayload], on side: Side, move: Bool) {
        active = side
        if !payloads.isEmpty { dropFromPane(payloads, on: side, move: move) }
        if !urls.isEmpty { dropLocalFiles(urls, on: side, move: move) }
    }

    // MARK: Conflicts

    /// Answers conflict questions; nil cancels the operation. Defaults to asking the user;
    /// tests script it.
    var conflictResolver: (@MainActor (ConflictQuestion) async -> ConflictAnswer?)?
    private(set) var conflictQuestion: ConflictQuestion?
    private var conflictAnswer: CheckedContinuation<ConflictAnswer?, Never>?

    private func askConflict(_ q: ConflictQuestion) async -> ConflictAnswer? {
        if let conflictResolver { return await conflictResolver(q) }
        answerConflict(nil)
        return await withCheckedContinuation { c in
            conflictAnswer = c
            conflictQuestion = q
        }
    }

    func answerConflict(_ answer: ConflictAnswer?) {
        let c = conflictAnswer
        conflictAnswer = nil
        conflictQuestion = nil
        c?.resume(returning: answer)
    }

    /// Decides every item before anything is written: names that already exist get a
    /// question each (or the "apply to all" answer). Cancelling a question stops the job.
    private func planTransfer(_ items: [FileItem], to dst: any FileSystemProvider,
                              in dir: String) async throws -> [(FileItem, TransferAction)] {
        let conflicts = try await dst.existing(items.map(\.name), in: dir)
        guard !conflicts.isEmpty else { return items.map { ($0, .write($0.name)) } }
        let listed = (try? await dst.list(dir)) ?? []
        let existing = Dictionary(listed.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var taken = conflicts.union(existing.keys).union(items.map(\.name))
        var remaining = items.filter { conflicts.contains($0.name) }.count
        var forAll: ConflictChoice?
        var plan: [(FileItem, TransferAction)] = []
        for item in items {
            guard conflicts.contains(item.name) else { plan.append((item, .write(item.name))); continue }
            remaining -= 1
            let choice: ConflictChoice
            if let forAll {
                choice = forAll
            } else {
                setStatus("Waiting for a decision on \(item.name)…")
                guard let a = await askConflict(ConflictQuestion(
                    source: item, existing: existing[item.name], destinationDir: dir, remaining: remaining))
                else { throw CancellationError() }
                try Task.checkCancellation()
                choice = a.choice
                if a.applyToAll { forAll = a.choice }
            }
            plan.append((item, ConflictPlan.action(item, existing: existing[item.name], choice, taken: &taken)))
        }
        return plan
    }

    private func performTransfer(_ plan: [(FileItem, TransferAction)], from src: any FileSystemProvider,
                                 to dst: any FileSystemProvider, in dir: String, move: Bool) async throws {
        let work: [(item: FileItem, name: String, replace: Bool)] = plan.compactMap { item, action in
            switch action {
            case .write(let n): return (item, n, false)
            case .replace(let n): return (item, n, true)
            case .skip: return nil
            }
        }
        guard !work.isEmpty else { return }
        let items = work.map(\.item)
        let verb = move ? "Moving" : "Copying"
        touched += PaneTouch.transfer(items, from: src.endpointID, to: dst.endpointID,
                                      destinationDir: dir, move: move,
                                      replaced: Set(work.filter(\.replace).map(\.name)))

        setStatus("Calculating size…")
        let sizes = try await Transfer.sizes(of: items, in: src)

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

        var failures: [OperationFailure] = []
        var failedPlan: [(FileItem, TransferAction)] = []
        for (i, w) in work.enumerated() {
            try Task.checkCancellation()
            setStatus("\(verb) \(w.item.name) (\(i + 1)/\(work.count))")
            progress.beginItem(name: w.item.name, index: i, count: work.count)
            let dest = PathUtil.join(dir, w.name)
            do {
                // A retry may find the old item already gone.
                if w.replace, try await dst.exists(dest) {
                    try await dst.delete([dest], toTrash: !dst.isRemote)
                }
                try await Transfer.run(item: w.item, size: sizes[i], from: src, to: dst,
                                       destination: dest, move: move, progress: progress)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                failures.append(OperationFailure(name: w.item.name, message: error.localizedDescription))
                failedPlan.append((w.item, w.replace ? .replace(w.name) : .write(w.name)))
            }
        }
        transfer = progress.snapshot()
        guard !failures.isEmpty else { return }
        report = OperationReport(title: "\(move ? "Move" : "Copy") finished with \(failures.count) error(s)",
                                 failures: failures, succeeded: work.count - failures.count) { [weak self] in
            self?.run("Retrying \(failedPlan.count) item(s)…") { [weak self] in
                try await self?.performTransfer(failedPlan, from: src, to: dst, in: dir, move: move)
            }
        }
    }

    // MARK: Operation report

    /// Items that failed in the last operation that had failures; shown with Retry.
    private(set) var report: OperationReport?

    func retryFailed() {
        guard let r = report else { return }
        report = nil
        r.retry()
    }

    func dismissReport() { report = nil }

    // MARK: Marks

    /// `+` (true) or `-` (false) asks for a pattern to mark or unmark in the active pane.
    /// Set by ⌘F; the pane on that side focuses its filter field and clears it.
    var focusFilter: Side?
    /// Set by ⌘L; the pane on that side swaps its path bar for an editable field.
    var focusPath: Side?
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
        startDeleteSummary(items, on: activePane.provider)
        showDeleteConfirm = true
    }

    private func startDeleteSummary(_ items: [FileItem], on prov: any FileSystemProvider) {
        deleteSummaryTask?.cancel()
        deleteSummary = .counting
        deleteSummaryTask = Task { [weak self] in
            let result: DeleteSummary
            do { result = .done(try await Transfer.summary(of: items, in: prov)) }
            catch { result = .failed(error.localizedDescription) }
            guard !Task.isCancelled, let self else { return }
            self.deleteSummary = result
        }
    }

    private func clearDeleteSummary() {
        deleteSummaryTask?.cancel()
        deleteSummaryTask = nil
        deleteSummary = .counting
    }

    func cancelDelete() {
        deleteCandidates = []
        clearDeleteSummary()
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
        let total: String
        switch deleteSummary {
        case .counting: total = "Counting…"
        case .done(let t): total = "In total: \(t.text)."
        case .failed(let e): total = "Size unknown: \(e)"
        }
        return "\(names)\(more)\n\n\(total)\n\n\(where_)"
    }

    func confirmDelete(toTrash: Bool) {
        let items = deleteCandidates
        let prov = activePane.provider
        deleteCandidates = []
        clearDeleteSummary()
        run("Deleting \(items.count) item(s)…") { [self] in
            try await performDelete(items, on: prov, toTrash: toTrash && !prov.isRemote)
        }
    }

    /// Deletes path by path so one failure does not stop the rest. Remote deletes try one
    /// batch first and go path by path only when it fails, to find out which ones failed.
    private func performDelete(_ items: [FileItem], on prov: any FileSystemProvider, toTrash: Bool) async throws {
        touched += PaneTouch.removal(items.map(\.path), on: prov.endpointID)
        if prov.isRemote, items.count > 1 {
            do { try await prov.delete(items.map(\.path), toTrash: false); return }
            catch { if error is CancellationError || Task.isCancelled { throw CancellationError() } }
        }
        var failures: [OperationFailure] = [], failed: [FileItem] = []
        for (i, item) in items.enumerated() {
            try Task.checkCancellation()
            setStatus("Deleting \(item.name) (\(i + 1)/\(items.count))")
            do {
                try await prov.delete([item.path], toTrash: toTrash)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                failures.append(OperationFailure(name: item.name, message: error.localizedDescription))
                failed.append(item)
            }
        }
        guard !failures.isEmpty else { return }
        report = OperationReport(title: "Delete finished with \(failures.count) error(s)",
                                 failures: failures, succeeded: items.count - failures.count) { [weak self] in
            self?.run("Retrying delete of \(failed.count) item(s)…") { [weak self] in
                try await self?.performDelete(failed, on: prov, toTrash: toTrash)
            }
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
