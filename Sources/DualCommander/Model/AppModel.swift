import AppKit
import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    /// Each side holds one or more tabs (FEAT-1); `left`/`right` are the current ones.
    private var tabSets: [Side: [PaneModel]] = [.left: [PaneModel(side: .left)], .right: [PaneModel(side: .right)]]
    private var tabCurrent: [Side: Int] = [.left: 0, .right: 0]
    var left: PaneModel { pane(.left) }
    var right: PaneModel { pane(.right) }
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
    func pane(_ side: Side) -> PaneModel { tabs(side)[tabIndex(side)] }

    // MARK: Tabs (FEAT-1)

    func tabs(_ side: Side) -> [PaneModel] { tabSets[side] ?? [] }
    func tabIndex(_ side: Side) -> Int { tabCurrent[side] ?? 0 }
    /// Every tab on both sides, current or not.
    var allPanes: [PaneModel] { tabs(.left) + tabs(.right) }

    private func makePane(_ side: Side) -> PaneModel {
        let p = PaneModel(side: side)
        wire(p)
        return p
    }

    private func wire(_ p: PaneModel) {
        p.isProviderShared = { [weak self] provider in self?.isInUse(provider) ?? false }
    }

    /// A provider is in use while any tab shows it.
    private func isInUse(_ provider: any FileSystemProvider) -> Bool {
        allPanes.contains { pane in
            PaneModel.same(pane.provider, provider) || pane.archiveLevels.contains { PaneModel.same($0.provider, provider) }
        }
            || externalEdits.contains { PaneModel.same($0.provider, provider) }
    }

    /// Opens a tab after the current one, on the same folder and connection.
    func newTab(side: Side) async {
        let current = pane(side)
        let tab = makePane(side)
        let s = current.session
        tab.applySession(sortColumn: s.sortColumn, ascending: s.ascending, showHidden: s.showHidden)
        var list = tabs(side)
        let i = tabIndex(side) + 1
        list.insert(tab, at: i)
        tabSets[side] = list
        tabCurrent[side] = i
        active = side
        let base = current.baseLocation   // a tab opened inside an archive starts outside it
        await tab.setProvider(base.provider, home: base.home, initialPath: base.path)
        tab.autoRefresh = current.autoRefresh
    }

    /// Closes the current tab of a side; the last one stays. Its connection closes once no
    /// other tab uses it (after the running jobs, which may still need it).
    @discardableResult
    func closeTab(side: Side) -> Bool {
        var list = tabs(side)
        guard list.count > 1 else { return false }
        let i = tabIndex(side)
        let tab = list.remove(at: i)
        tabSets[side] = list
        tabCurrent[side] = min(i, list.count - 1)
        tab.detach()
        release(tab.provider)
        for level in tab.archiveLevels { release(level.provider) }
        return true
    }

    /// ⌘W: closes the active pane's tab; false when it is the last one (the window closes).
    func closeTabForShortcut() -> Bool { closeTab(side: active) }

    func selectTab(side: Side, index: Int) {
        guard tabs(side).indices.contains(index) else { return }
        tabCurrent[side] = index
        active = side
        // Local tabs keep watching in the background; remote ones are re-listed when shown.
        let p = pane(side)
        if p.provider.isRemote { Task { await p.refreshIfIdle() } }
    }

    func nextTab() { stepTab(1) }
    func previousTab() { stepTab(-1) }

    private func stepTab(_ by: Int) {
        let n = tabs(active).count
        guard n > 1 else { return }
        selectTab(side: active, index: (tabIndex(active) + by + n) % n)
    }

    /// Providers of closed tabs waiting for the running jobs to finish.
    @ObservationIgnored private var retiredProviders: [any FileSystemProvider] = []

    private func release(_ provider: any FileSystemProvider) {
        guard !isInUse(provider) else { return }
        if jobs.isEmpty { Task { await provider.close() } } else { retiredProviders.append(provider) }
    }

    private func closeRetiredProviders() {
        let done = retiredProviders.filter { !isInUse($0) }
        retiredProviders.removeAll { p in done.contains { PaneModel.same($0, p) } }
        for p in done { Task { await p.close() } }
    }

    /// Builds the SSH provider for a connect; tests point it at the test sshd's known_hosts.
    @ObservationIgnored var makeSSHProvider: @MainActor (SSHConnectionInfo, @escaping HostKeyTrust) -> SSHProvider = {
        SSHProvider($0, trustHostKey: $1)
    }

    /// Builds the S3 provider for a connect; tests point it at the fake S3 server.
    @ObservationIgnored var makeS3Provider: @MainActor (S3ConnectionInfo) -> S3Provider = { S3Provider($0) }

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
        for p in allPanes { wire(p) }
    }

    /// Launch arguments open the panes on given folders and turn the session off entirely,
    /// so scripted checks never overwrite the user's last session.
    private var usesSession: Bool { launch == LaunchOptions() }

    func start() async {
        sshHosts = SSHConfigHosts.load()
        saved = store.load()
        let session = usesSession ? store.loadSession() : nil
        var starts: [(PaneModel, String)] = []
        var plans: [(PaneModel, PaneRestore)] = []
        for side in [Side.left, .right] {
            guard let session else {
                let path = side == .left ? launch.leftPath : launch.rightPath
                starts.append((pane(side), path ?? Self.localStart(nil)))
                continue
            }
            let entries = session.tabs(side)
            let panes = entries.indices.map { $0 == 0 ? tabs(side)[0] : makePane(side) }
            tabSets[side] = panes
            tabCurrent[side] = session.tabIndex(side)
            for (p, e) in zip(panes, entries) {
                p.applySession(sortColumn: e.sortColumn, ascending: e.ascending, showHidden: e.showHidden)
                let plan = RestorePlan.make(e, saved: saved.connections, sshHosts: sshHosts)
                starts.append((p, Self.localStart(plan)))
                plans.append((p, plan))
            }
        }
        await withTaskGroup(of: Void.self) { g in
            for (p, path) in starts { g.addTask { await p.navigate(to: path, record: false) } }
        }
        if let session { active = session.active }
        sessionReady = true
        for p in allPanes { p.autoRefresh = true }
        // Remote tabs reopen in the background, one at a time so tabs on the same server share
        // one connection; on failure they stay on the local home.
        for (p, plan) in plans { restore(p, plan) }
    }

    /// The local folder a pane opens on: the saved one if it still exists, else home.
    nonisolated private static func localStart(_ plan: PaneRestore?) -> String {
        var isDir: ObjCBool = false
        if case .local(let p)? = plan, FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
            return p
        }
        return NSHomeDirectory()
    }

    private func restore(_ pane: PaneModel, _ plan: PaneRestore) {
        switch plan {
        case .saved(let c, let path):
            var c = c
            c.initialPath = path
            connectSaved(pane: pane, c, activate: false, reuse: true)
        case .sshHost(let host, let path):
            run("Connecting to \(host)…", lane: .connect) { [self] in
                try await connect(pane: pane, info: SSHConnectionInfo(host: host, initialPath: path),
                                  activate: false, reuse: true)
            }
        case .s3(let info, let path):
            run("Connecting to S3…", lane: .connect) { [self] in
                try await connectS3(pane: pane, info: info, path: path, activate: false)
            }
        case .local, .localHome:
            break
        }
    }

    /// Panes whose SSH master is gone offer Reconnect.
    private func markLostPanes() async {
        for p in allPanes {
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
            for p in allPanes where p !== pane && p.provider.endpointID == ssh.endpointID && p.connectionLost {
                await p.reload()
            }
        }
    }

    /// Remote folders cannot be watched; they are re-listed when the app becomes active.
    func refreshRemotePanes() async {
        for p in [left, right] where p.provider.isRemote { await p.refreshIfIdle() }
    }

    var session: AppSession {
        var s = AppSession(left: left.session, right: right.session, active: active)
        if tabs(.left).count > 1 { s.leftTabs = tabs(.left).map(\.session); s.leftTab = tabIndex(.left) }
        if tabs(.right).count > 1 { s.rightTabs = tabs(.right).map(\.session); s.rightTab = tabIndex(.right) }
        return s
    }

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
            if jobs.isEmpty { closeRetiredProviders() }
            guard lane == .files else { startNext(lane); return }
            transfer = nil
            transferProgress = nil
            let t = touched
            touched = []
            startNext(lane)
            let affected = allPanes.filter {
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
        try await connect(pane: pane(side), info: info, activate: activate)
    }

    /// Connects one tab. `reuse` (session restore) shares a live connection another tab
    /// already has to the same endpoint instead of opening a second one.
    func connect(pane target: PaneModel, info: SSHConnectionInfo, activate: Bool = true,
                 reuse: Bool = false) async throws {
        try info.validate()
        if reuse, let (shared, home) = await liveConnection(to: SSHProvider.endpointID(for: info)) {
            await target.setProvider(shared, home: home, initialPath: info.initialPath)
            return
        }
        let p = makeSSHProvider(info, { [weak self] prompt in
            await self?.askHostKey(prompt) ?? false
        })
        do {
            try await p.connect()
            let home = try await p.homeDirectory()
            guard allPanes.contains(where: { $0 === target }) else {
                await p.close()   // the tab was closed while connecting
                return
            }
            await target.setProvider(p, home: home, initialPath: info.initialPath)
            if activate { active = target.side }
        } catch {
            await p.close()
            throw error
        }
    }

    /// A tab's working SSH connection to an endpoint, with that tab's home folder.
    private func liveConnection(to endpoint: String) async -> (SSHProvider, String)? {
        for p in allPanes {
            guard let ssh = p.provider as? SSHProvider, ssh.endpointID == endpoint else { continue }
            if await !ssh.isConnectionLost { return (ssh, p.home) }
        }
        return nil
    }

    /// FEAT-9a: points a tab at S3. The first listing proves the CLI, the credentials and the
    /// endpoint work before the pane switches; `path` (session restore) opens that folder.
    func connectS3(side: Side, info: S3ConnectionInfo, activate: Bool = true) async throws {
        try await connectS3(pane: pane(side), info: info, path: nil, activate: activate)
    }

    func connectS3(pane target: PaneModel, info: S3ConnectionInfo, path: String?, activate: Bool = true) async throws {
        try info.validate()
        let p = makeS3Provider(info)
        let home = try await p.homeDirectory()
        _ = try await p.list(home)
        guard allPanes.contains(where: { $0 === target }) else { return }
        await target.setProvider(p, home: home, initialPath: path)
        if activate { active = target.side }
    }

    /// The sheet's request; drives the Connect S3 sheet.
    var s3ConnectSide: Side?

    func beginConnectS3(side: Side) { s3ConnectSide = side }

    // MARK: SMB (FEAT-9c)

    @ObservationIgnored var smbMounter: any SMBMounting = NetFSMounter()
    @ObservationIgnored var smbMountTable: () -> [SMBMountEntry] = { SMBMounts.current() }
    /// Shares opened in this session.
    private(set) var smbMounts: [SMBMount] = []
    /// The sheet's request; drives the Connect SMB sheet.
    var smbConnectSide: Side?

    func beginConnectSMB(side: Side) { smbConnectSide = side }

    func smbMount(containing path: String) -> SMBMount? {
        smbMounts.first { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }
    }

    /// Mounts the share into a private folder (or reuses an existing mount of it) and opens it
    /// in a local pane: an SMB folder is a local file system to the rest of the app.
    func connectSMB(side: Side, info: SMBConnectionInfo, password: String?) async throws {
        try info.validate()
        let target = pane(side)
        let mount: SMBMount
        if let path = SMBMounts.existing(for: info, in: smbMountTable()) {
            mount = smbMounts.first { $0.path == path } ?? SMBMount(info: info, path: path, owned: false, base: nil)
        } else {
            let url = try info.url()
            let (base, point) = try SMBMounts.makeMountPoint(share: info.share)
            let user = info.user.flatMap { $0.isEmpty ? nil : $0 }
            do {
                let path = try await smbMounter.mount(url, at: point, user: user,
                                                      password: password.flatMap { $0.isEmpty ? nil : $0 })
                mount = SMBMount(info: info, path: path, owned: true, base: base)
            } catch {
                SMBMounts.removeMountPoint(base: base, point: point)
                throw error
            }
        }
        if !smbMounts.contains(where: { $0.path == mount.path }) { smbMounts.append(mount) }
        // A local tab keeps its home, so Disconnect returns there.
        let home = target.provider.isRemote || target.provider is ArchiveProvider ? NSHomeDirectory() : target.home
        await target.setProvider(LocalProvider(), home: home, initialPath: mount.path)
        active = side
    }

    /// Leaves the share the pane is in: every tab inside it goes home, then an owned mount is
    /// unmounted and its private folder removed. Shares the app did not mount stay mounted.
    func disconnectSMB(side: Side) async throws {
        guard let mount = smbMount(containing: pane(side).path) else {
            throw SMBError("This pane is not inside an SMB share opened by Dual Commander.")
        }
        for p in allPanes where !p.provider.isRemote && smbMount(containing: p.path) == mount {
            let home = smbMount(containing: p.home) == mount ? NSHomeDirectory() : p.home
            await p.navigate(to: home, record: false)
        }
        if mount.owned {
            try smbMounter.unmount(mount.path)
            if let base = mount.base { SMBMounts.removeMountPoint(base: base, point: mount.path) }
        }
        smbMounts.removeAll { $0 == mount }
    }

    /// On quit: unmounts the shares this app mounted (best effort).
    func unmountOwnedSMB() {
        for m in smbMounts where m.owned {
            try? smbMounter.unmount(m.path)
            if let base = m.base { SMBMounts.removeMountPoint(base: base, point: m.path) }
        }
        smbMounts.removeAll { $0.owned }
    }

    func requestDisconnectSMB(side: Side) {
        run("Disconnecting share…", lane: .connect) { [self] in try await disconnectSMB(side: side) }
    }

    func quickConnect(side: Side, host: String) {
        let target = pane(side)
        run("Connecting to \(host)…", lane: .connect) { [self] in
            try await connect(pane: target, info: SSHConnectionInfo(host: host))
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
            jumpHost: info.jumpHost.flatMap { $0.isEmpty ? nil : $0 },
            sudo: info.sudo ? true : nil))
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
        connectSaved(pane: pane(side), c, activate: activate)
    }

    private func connectSaved(pane target: PaneModel, _ c: SavedConnection, activate: Bool, reuse: Bool = false) {
        let password = c.hasPassword ? keychain.password(account: c.id.uuidString) : nil
        run("Connecting to \(c.name)…", lane: .connect) { [self] in
            try await connect(pane: target, info: c.info(password: password), activate: activate, reuse: reuse)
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
        } else if !item.isDirectory && !item.isSymlink && ArchiveProvider.isArchive(item.name) {
            enterArchive(item, in: pane)
        } else if pane.provider is any RemoteTransferring || pane.provider is ArchiveProvider {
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
        let source = r.provider is ArchiveProvider ? "that archive" : "that server"
        return "“\(r.item.name)” from \(r.provider.title) is an app, script, installer or executable. Opening it may run code from \(source). macOS will still check it before it runs."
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
        run("\(provider is ArchiveProvider ? "Extracting" : "Downloading") \(item.name)…") { [self] in
            NSWorkspace.shared.open(try await localCopy(of: item, from: provider))
        }
    }

    /// A private local copy of a remote or archived item, removed when the app quits. Files
    /// from a server, or from a quarantined archive, are quarantined so Gatekeeper checks them.
    func localCopy(of item: FileItem, from provider: any FileSystemProvider) async throws -> URL {
        let dir = try TempFiles.shared.makeOpenDirectory()
        let local = dir.appendingPathComponent(item.name)
        switch provider {
        case let remote as any RemoteTransferring:
            try await remote.download(item.path, to: local.path)
            try Quarantine.mark(local)
        case let a as ArchiveProvider:
            let stage = try TempFiles.shared.makeStageDirectory()
            defer { try? FileManager.default.removeItem(at: stage) }
            let staged = try await a.extract(item.path, into: stage.path)
            try FileManager.default.moveItem(atPath: staged, toPath: local.path)
            if a.quarantined { try Quarantine.mark(local) }
        default:
            return URL(fileURLWithPath: item.path)
        }
        return local
    }

    // MARK: Terminal (FEAT-7)

    /// Runs `/usr/bin/open` with these arguments (tests record them instead).
    @ObservationIgnored
    var openCommand: ([String]) async throws -> Void = { args in
        let r = try await Shell.run("/usr/bin/open", args)
        guard r.status == 0 else { throw AppError("Cannot open Terminal: \(r.stderrTrimmed)") }
    }

    /// ⌥⌘T: Terminal in the active pane's folder (inside an archive: the folder holding it).
    func openTerminal() async {
        let base = activePane.baseLocation
        do {
            if base.provider is LocalProvider {
                try await openCommand(["-a", TerminalLauncher.app, base.path])
            } else if let ssh = base.provider as? SSHProvider {
                let script = try TerminalLauncher.writeScript(await ssh.terminalArguments(path: base.path))
                try await openCommand(["-a", TerminalLauncher.app, script.path])
            } else {
                throw AppError("Open in Terminal is not available for \(base.provider.title).")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Archives (FEAT-6)

    /// Remote archives larger than this are not downloaded for browsing.
    var archiveMaxRemoteBytes: Int64 = 1024 * 1024 * 1024

    /// Return on a zip or tar: browses it in the pane, read-only. Archives on a server, or
    /// inside another archive, are browsed from a private local copy removed on leaving.
    func enterArchive(_ item: FileItem, in pane: PaneModel) {
        let provider = pane.provider
        if provider is any RemoteTransferring, item.size > archiveMaxRemoteBytes {
            errorMessage = "Archives on a server are browsed up to "
                + ByteCountFormatter.string(fromByteCount: archiveMaxRemoteBytes, countStyle: .file) + "."
            return
        }
        run("Opening \(item.name)…") {
            let archive: ArchiveProvider
            switch provider {
            case is LocalProvider:
                archive = try await ArchiveProvider.open(item.path)
            case let remote as any RemoteTransferring:
                let dir = try TempFiles.shared.makeStageDirectory()
                do {
                    let local = dir.appendingPathComponent(item.name).path
                    try await remote.download(item.path, to: local)
                    archive = try await ArchiveProvider.open(local, quarantined: true, ownedDirectory: dir)
                } catch { try? FileManager.default.removeItem(at: dir); throw error }
            case let outer as ArchiveProvider:
                let dir = try TempFiles.shared.makeStageDirectory()
                do {
                    let local = try await outer.extract(item.path, into: dir.path)
                    archive = try await ArchiveProvider.open(local, quarantined: outer.quarantined, ownedDirectory: dir)
                } catch { try? FileManager.default.removeItem(at: dir); throw error }
            default:
                throw AppError("Archives cannot be opened from \(provider.title)")
            }
            guard PaneModel.same(pane.provider, provider) else { await archive.close(); return }
            await pane.enterArchive(archive, from: item.path)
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
        guard !pane.provider.isReadOnly else {
            errorMessage = "“\(pane.provider.title)” is read-only: copy the file out to edit it."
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
        for pane in allPanes
        where pane.provider.endpointID == doc.provider.endpointID && pane.path == dir {
            Task { await pane.reload() }
        }
    }

    // MARK: External edit (FEAT-3)

    /// Remote files open in another app whose saves are uploaded back.
    private(set) var externalEdits: [ExternalEdit] = []
    /// The external edit whose server copy changed, waiting for Overwrite or Stop.
    var externalConflict: ExternalEdit?
    /// Opens a file in another app; `textOnly` asks for a text editor instead of the default
    /// app. Tests replace it so no app is launched.
    @ObservationIgnored var externalOpener: @MainActor (URL, Bool) -> Void = { ExternalEdit.open($0, textOnly: $1) }
    @ObservationIgnored var externalEditMaxBytes: Int64 = 50 * 1024 * 1024

    /// ⇧F4: opens the selected file in its default app (a text editor for scripts and
    /// executables). A remote file is downloaded to a private copy that is watched, and each
    /// save is uploaded back.
    func editExternally() {
        let pane = activePane
        guard let item = pane.selectedItems.first, !item.isParent else { return }
        guard !item.isDirectory else {
            errorMessage = "\(item.name) is a folder or package; Edit Externally works on files only."
            return
        }
        let textOnly = OpenSafety.isRisky(name: item.name, permissions: item.permissions)
        guard let ssh = pane.provider as? any RemoteTransferring else {
            externalOpener(URL(fileURLWithPath: item.path), textOnly)
            return
        }
        if let open = externalEdits.first(where: { $0.provider.endpointID == ssh.endpointID && $0.remotePath == item.path }) {
            externalOpener(open.local, textOnly)
            return
        }
        guard item.size <= externalEditMaxBytes else {
            errorMessage = "\(item.name) is larger than \(ByteCountFormatter.string(fromByteCount: externalEditMaxBytes, countStyle: .file)); copy it to a local pane to edit it."
            return
        }
        run("Downloading \(item.name) for editing…") { [weak self] in
            let stamp = try await ssh.fileStamp(item.path)
            let dir = try TempFiles.shared.makeOpenDirectory()
            let local = dir.appendingPathComponent(item.name)
            try await ssh.download(item.path, to: local.path)
            try Quarantine.mark(local)
            guard let self else { return }
            let edit = ExternalEdit(provider: ssh, remotePath: item.path, local: local, serverStamp: stamp)
            edit.watcher = DirectoryWatcher(path: dir.path) { [weak self, weak edit] in
                guard let self, let edit else { return }
                self.externalCopyChanged(edit)
            }
            self.externalEdits.append(edit)
            self.externalOpener(local, textOnly)
        }
    }

    /// The watched folder changed: uploads the copy when it was saved since the last sync.
    private func externalCopyChanged(_ edit: ExternalEdit) {
        guard externalEdits.contains(where: { $0 === edit }) else { return }
        switch edit.state {
        case .uploading: edit.recheck = true; return
        case .conflict: return
        case .watching, .failed: break
        }
        guard let now = ExternalEdit.LocalStamp(edit.local), now != edit.localStamp else { return }
        uploadExternal(edit, overwrite: false)
    }

    private func uploadExternal(_ edit: ExternalEdit, overwrite: Bool) {
        edit.state = .uploading
        edit.recheck = false
        Task { [weak self] in
            do {
                let before = ExternalEdit.LocalStamp(edit.local)
                if !overwrite, try await edit.provider.fileStamp(edit.remotePath) != edit.serverStamp {
                    edit.state = .conflict
                    if self?.externalEdits.contains(where: { $0 === edit }) == true { self?.externalConflict = edit }
                    return
                }
                let data = try Data(contentsOf: edit.local)
                try await edit.provider.writeFile(edit.remotePath, data: data)
                edit.serverStamp = try await edit.provider.fileStamp(edit.remotePath)
                edit.localStamp = before
                edit.uploads += 1
                edit.state = .watching
                self?.externalUploaded(edit)
            } catch {
                edit.state = .failed(error.localizedDescription)
            }
            if edit.recheck { self?.externalCopyChanged(edit) }
        }
    }

    private func externalUploaded(_ edit: ExternalEdit) {
        let dir = PathUtil.parent(edit.remotePath)
        for pane in allPanes where pane.provider.endpointID == edit.provider.endpointID && pane.path == dir {
            Task { await pane.reload() }
        }
    }

    /// Overwrite uploads the local copy over the changed server file; otherwise the server
    /// copy is kept and the file is no longer watched.
    func resolveExternalConflict(_ edit: ExternalEdit, overwrite: Bool) {
        if externalConflict === edit { externalConflict = nil }
        if overwrite { uploadExternal(edit, overwrite: true) } else { stopExternalEdit(edit) }
    }

    /// Uploads again after a failure (the server-change check still applies).
    func retryExternalEdit(_ edit: ExternalEdit) {
        guard case .failed = edit.state else { return }
        uploadExternal(edit, overwrite: false)
    }

    /// Stops watching the copy. The copy itself stays until the app quits, because the other
    /// app may still have it open.
    func stopExternalEdit(_ edit: ExternalEdit) {
        edit.watcher = nil
        externalEdits.removeAll { $0 === edit }
        if externalConflict === edit { externalConflict = nil }
        release(edit.provider)
    }

    // MARK: Get Info (FEAT-5)

    var infoPanel: InfoPanel?

    /// Opens Get Info for the one marked or selected item of the active pane.
    func requestInfo() {
        let items = activePane.selectedItems
        guard !items.isEmpty else { return }
        guard items.count == 1 else {
            errorMessage = "Get Info shows one item at a time; select a single item."
            return
        }
        infoPanel?.cancel()
        let panel = InfoPanel(side: active, provider: activePane.provider, item: items[0])
        infoPanel = panel
        panel.load()
    }

    func closeInfo() {
        infoPanel?.cancel()
        infoPanel = nil
    }

    /// Applies what changed: mode, then owner and/or group. Refreshes the details and the
    /// panes showing the item's folder.
    func applyInfo(mode: Int, owner: String, group: String) async {
        guard let panel = infoPanel, let info = panel.info, !panel.applying else { return }
        panel.applying = true
        panel.error = nil
        defer { panel.applying = false }
        let o = owner.trimmingCharacters(in: .whitespaces), g = group.trimmingCharacters(in: .whitespaces)
        do {
            if mode != info.mode { try await panel.provider.setPermissions(panel.item.path, mode: mode) }
            let newOwner = o != info.owner && !o.isEmpty ? o : nil
            let newGroup = g != info.group && !g.isEmpty ? g : nil
            if newOwner != nil || newGroup != nil {
                try await panel.provider.setOwner(panel.item.path, owner: newOwner, group: newGroup)
            }
        } catch {
            panel.error = error.localizedDescription
        }
        if let fresh = try? await panel.provider.fileInfo(panel.item.path) { panel.info = fresh }
        let dir = PathUtil.parent(panel.item.path)
        for pane in allPanes where pane.provider.endpointID == panel.provider.endpointID && pane.path == dir {
            await pane.reload()
        }
    }

    // MARK: Search (FEAT-4)

    struct SearchRequest: Identifiable {
        enum State { case idle, searching, done(SearchResult), failed(String) }
        let id = UUID()
        let side: Side
        let provider: any FileSystemProvider
        let dir: String
        var query = SearchQuery(name: "")
        var state: State = .idle
        var isSearching: Bool { if case .searching = state { return true }; return false }
    }

    var searchRequest: SearchRequest?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// Opens the search sheet on the active pane's folder.
    func requestSearch() {
        let pane = activePane
        searchRequest = SearchRequest(side: active, provider: pane.provider, dir: pane.path)
    }

    func startSearch(_ query: SearchQuery) {
        guard var r = searchRequest else { return }
        searchTask?.cancel()
        r.query = query
        r.state = .searching
        searchRequest = r
        let id = r.id, provider = r.provider, dir = r.dir
        searchTask = Task { [weak self] in
            let state: SearchRequest.State
            do {
                state = .done(try await FileSearch.search(provider, in: dir, query))
            } catch {
                state = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.searchRequest?.id == id else { return }
            self.searchRequest?.state = state
        }
    }

    /// Stops a running search; the query stays for another try.
    func cancelSearchRun() {
        searchTask?.cancel()
        searchTask = nil
        if searchRequest?.isSearching == true { searchRequest?.state = .idle }
    }

    func closeSearch() {
        cancelSearchRun()
        searchRequest = nil
    }

    /// Shows a hit in the pane the search ran from: opens its folder and selects it.
    func goToSearchHit(_ hit: SearchHit) async {
        guard let r = searchRequest else { return }
        let pane = pane(r.side)
        guard PaneModel.same(pane.provider, r.provider) else {
            errorMessage = "That pane now shows another location."
            return
        }
        closeSearch()
        if hit.isHidden && !pane.showHidden { pane.showHidden = true }
        active = r.side
        await pane.navigate(to: PathUtil.parent(hit.path), select: PathUtil.normalize(hit.path))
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
        if dstProv.isReadOnly { errorMessage = "“\(dstProv.title)” is read-only."; return false }
        if move && srcProv.isReadOnly {
            errorMessage = "“\(srcProv.title)” is read-only: copy instead of moving."
            return false
        }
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
        let provider = pane.provider
        guard provider is any RemoteTransferring || provider is ArchiveProvider else { return }
        let limit = quickLookMaxRemoteBytes
        let files = items.filter { !$0.isDirectory && $0.size <= limit }
        guard !files.isEmpty else {
            errorMessage = "Quick Look previews remote files up to "
                + ByteCountFormatter.string(fromByteCount: limit, countStyle: .file) + "; folders are not previewed."
            return
        }
        run("Preparing preview…") { [weak self] in
            var urls: [URL] = []
            for f in files {
                guard let self else { return }
                urls.append(try await self.localCopy(of: f, from: provider))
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
        try await performTransfer(plan.map { ($0.0, $0.1, dir) }, from: src, to: dst, move: move)
    }

    /// Like the single-folder form, but each item names its own destination folder (sync).
    private func performTransfer(_ plan: [(FileItem, TransferAction, String)], from src: any FileSystemProvider,
                                 to dst: any FileSystemProvider, move: Bool) async throws {
        let work: [(item: FileItem, name: String, replace: Bool, dir: String)] = plan.compactMap { item, action, dir in
            switch action {
            case .write(let n): return (item, n, false, dir)
            case .replace(let n): return (item, n, true, dir)
            case .skip: return nil
            }
        }
        guard !work.isEmpty else { return }
        let items = work.map(\.item)
        let verb = move ? "Moving" : "Copying"
        for (dir, group) in Dictionary(grouping: work, by: \.dir) {
            touched += PaneTouch.transfer(group.map(\.item), from: src.endpointID, to: dst.endpointID,
                                          destinationDir: dir, move: move,
                                          replaced: Set(group.filter(\.replace).map(\.name)))
        }

        setStatus("Calculating size…")
        let sizes = try await Transfer.sizes(of: items, in: src)

        let progress = TransferProgress()
        progress.setTotal(sizes.reduce(0, +))
        transferProgress = progress
        transfer = progress.snapshot()
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                // Cancellation wakes the sleep early; writing now would resurrect the
                // progress bar after the job has already cleared it.
                if Task.isCancelled { break }
                self?.transfer = progress.snapshot()
            }
        }
        defer { ticker.cancel() }

        var failures: [OperationFailure] = []
        var failedPlan: [(FileItem, TransferAction, String)] = []
        for (i, w) in work.enumerated() {
            try Task.checkCancellation()
            setStatus("\(verb) \(w.item.name) (\(i + 1)/\(work.count))")
            progress.beginItem(name: w.item.name, index: i, count: work.count)
            let dest = PathUtil.join(w.dir, w.name)
            do {
                // A retry may find the old item already gone.
                if w.replace, try await dst.exists(dest) {
                    try await dst.delete([dest], toTrash: replaceToTrash && !dst.isRemote)
                }
                try await Transfer.run(item: w.item, size: sizes[i], from: src, to: dst,
                                       destination: dest, move: move, progress: progress)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                failures.append(OperationFailure(name: w.item.name, message: error.localizedDescription))
                failedPlan.append((w.item, w.replace ? .replace(w.name) : .write(w.name), w.dir))
            }
        }
        transfer = progress.snapshot()
        guard !failures.isEmpty else { return }
        report = OperationReport(title: "\(move ? "Move" : "Copy") finished with \(failures.count) error(s)",
                                 failures: failures, succeeded: work.count - failures.count) { [weak self] in
            self?.run("Retrying \(failedPlan.count) item(s)…") { [weak self] in
                try await self?.performTransfer(failedPlan, from: src, to: dst, move: move)
            }
        }
    }

    // MARK: Compare and sync (FEAT-2)

    /// A replaced local item goes to the Trash; tests turn this off.
    @ObservationIgnored var replaceToTrash = true
    /// The result of the last Compare Folders, shown in an alert.
    var compareMessage: String?

    /// Marks, in each pane, the shown items the other pane lacks or has older (by name,
    /// size and modification time). F5 then copies them across.
    func compareFolders() {
        let d = FolderCompare.diff(left.items, right.items)
        left.setMarks(names: d.leftMarks)
        right.setMarks(names: d.rightMarks)
        compareMessage = d.summary
    }

    enum SyncPreview: Equatable { case counting, ready(SyncPlan), failed(String) }

    /// The open Synchronize sheet: options, the providers and folders it compares, and the preview.
    struct SyncRequest: Identifiable {
        let id = UUID()
        var direction: SyncDirection = .both
        var recursive = true
        var preview: SyncPreview = .counting
        let left: any FileSystemProvider, leftDir: String
        let right: any FileSystemProvider, rightDir: String
        let includeHidden: Bool
    }
    var syncRequest: SyncRequest?
    private var syncPreviewTask: Task<Void, Never>?

    /// Opens the Synchronize sheet for the two panes' folders. Refuses one folder inside
    /// the other on the same endpoint: the walk would copy a folder into itself.
    func requestSync() {
        let l = left, r = right
        if l.provider.endpointID == r.provider.endpointID {
            let local = !l.provider.isRemote
            let key: (String) -> String = { local ? Self.resolved($0) : PathUtil.normalize($0) }
            let a = key(l.path), b = key(r.path)
            if a == b || a.hasPrefix(b == "/" ? "/" : b + "/") || b.hasPrefix(a == "/" ? "/" : a + "/") {
                errorMessage = a == b ? "Both panes show the same folder."
                    : "One folder is inside the other; synchronize two separate folders."
                return
            }
        }
        syncRequest = SyncRequest(left: l.provider, leftDir: l.path, right: r.provider, rightDir: r.path,
                                  includeHidden: l.showHidden && r.showHidden)
        refreshSyncPreview()
    }

    func setSyncOptions(direction: SyncDirection, recursive: Bool) {
        guard syncRequest != nil else { return }
        syncRequest?.direction = direction
        syncRequest?.recursive = recursive
        refreshSyncPreview()
    }

    private func refreshSyncPreview() {
        guard let req = syncRequest else { return }
        syncPreviewTask?.cancel()
        syncRequest?.preview = .counting
        syncPreviewTask = Task { [weak self] in
            let result: SyncPreview
            do {
                result = .ready(try await FolderCompare.plan(
                    left: req.left, req.leftDir, right: req.right, req.rightDir,
                    direction: req.direction, recursive: req.recursive, includeHidden: req.includeHidden))
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.syncRequest?.id == req.id else { return }
            self.syncRequest?.preview = result
        }
    }

    func cancelSync() {
        syncPreviewTask?.cancel()
        syncRequest = nil
    }

    /// Copies what the preview listed, as one job: left → right first, then right → left.
    func confirmSync() {
        guard let req = syncRequest, case .ready(let plan) = req.preview else { return }
        cancelSync()
        guard !plan.isEmpty else { return }
        run("Synchronizing…") { [self] in
            let steps = { (s: [SyncStep]) in s.map { ($0.item, $0.replace ? TransferAction.replace($0.item.name) : .write($0.item.name), $0.destinationDir) } }
            try await performTransfer(steps(plan.toRight), from: req.left, to: req.right, move: false)
            try await performTransfer(steps(plan.toLeft), from: req.right, to: req.left, move: false)
        }
    }

    // MARK: Operation report

    /// Items that failed in the last operation that had failures; shown with Retry.
    private(set) var report: OperationReport?
    /// FEAT-8: the open Multi-Rename sheet.
    var bulkRename: BulkRenameRequest?

    func retryFailed() {
        guard let r = report else { return }
        report = nil
        r.retry?()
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
        guard !items.isEmpty, !refusedAsReadOnly("nothing in it can be deleted") else { return }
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

    /// Archives are read-only: say so before a dialog asks for anything (F7, F2, F8).
    private func refusedAsReadOnly(_ reason: String) -> Bool {
        guard activePane.provider.isReadOnly else { return false }
        errorMessage = "“\(activePane.provider.title)” is read-only: \(reason)."
        return true
    }

    func requestMkdir() {
        guard !refusedAsReadOnly("copy it out to change it") else { return }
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
        if activePane.selectedItems.count > 1 { Task { await requestBulkRename() }; return }
        guard let item = activePane.selectedItems.first, activePane.selectedItems.count == 1,
              !refusedAsReadOnly("nothing in it can be renamed") else { return }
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

    // MARK: Multi-Rename (FEAT-8)

    /// Opens Multi-Rename for the marked/selected items. The folder is listed again so names
    /// the pane hides (hidden files, a filter) still count as collisions.
    func requestBulkRename() async {
        let pane = activePane
        let items = pane.selectedItems
        guard !items.isEmpty else { return }
        guard !pane.provider.isReadOnly else {
            errorMessage = "“\(pane.provider.title)” is read-only: nothing in it can be renamed."
            return
        }
        do {
            let folders = Set(items.map { PathUtil.parent($0.path) })
            var names: [String] = []
            for folder in folders { names += try await pane.provider.list(folder).filter { !$0.isParent }.map(\.name) }
            bulkRename = BulkRenameRequest(pane: pane, items: items, existing: names)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func closeBulkRename() { bulkRename = nil }

    /// Renames what the preview shows; failures (and what was undone) go to the report sheet.
    func applyBulkRename() {
        guard let request = bulkRename else { return }
        let preview = request.preview
        guard preview.canApply else { return }
        bulkRename = nil
        let pane = request.pane
        let rows = preview.rows.filter(\.changed)
        let pairs = rows.map { ($0.item.path, PathUtil.join(PathUtil.parent($0.item.path), $0.newName)) }
        let kept = preview.rows.filter { !$0.changed }.map(\.item.path)
        run("Renaming \(pairs.count) item(s)…") { [self] in
            touched += PaneTouch.removal(pairs.map(\.0), on: pane.provider.endpointID)
            let result = await BulkRename.perform(pairs.map { (from: $0.0, to: $0.1) }, on: pane.provider)
            pane.clearMarks()
            pane.selection = Set(result.renamed.map(\.to) + kept + (result.renamed.isEmpty ? pairs.map(\.0) : []))
            guard !result.failures.isEmpty else { return }
            report = OperationReport(title: "Rename finished with \(result.failures.count) error(s)",
                                     failures: result.failures, succeeded: result.renamed.count)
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
