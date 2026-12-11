import Foundation
import Observation

enum Side: String, Identifiable, Hashable {
    case left, right
    var id: String { rawValue }
    var other: Side { self == .left ? .right : .left }
}

@MainActor @Observable
final class PaneModel {
    let side: Side
    private(set) var provider: any FileSystemProvider = LocalProvider()
    private(set) var path: String = NSHomeDirectory()
    private(set) var home: String = NSHomeDirectory()
    var pathField: String = NSHomeDirectory()

    private var allItems: [FileItem] = []
    private(set) var items: [FileItem] = []
    var selection = Set<FileItem.ID>()
    /// Commander-style marks (Space/Insert, +, -, *). When any shown item is marked,
    /// operations act on the marks instead of the table selection.
    private(set) var marked = Set<FileItem.ID>()
    var sortOrder: [KeyPathComparator<FileItem>] = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)] {
        didSet { applySort() }
    }
    var showHidden = false { didSet { applySort() } }
    /// Quick filter: shows only names containing this text (case-insensitive). Cleared when
    /// the folder changes; the parent entry always stays.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            applySort()
            selection.formIntersection(items.map(\.id))
        }
    }
    private(set) var isLoading = false
    var loadError: String?
    /// The remote connection behind this pane was lost (USE-13); the footer offers Reconnect.
    private(set) var connectionLost = false
    func markConnectionLost() { connectionLost = true }

    init(side: Side) { self.side = side }

    // MARK: Tabs (FEAT-1)

    /// Tabs may share one provider (one SSH connection). The app answers whether a provider
    /// is still shown by any tab, so switching this tab away never closes it under another.
    @ObservationIgnored var isProviderShared: @MainActor (any FileSystemProvider) -> Bool = { _ in false }

    /// True once the tab was closed: it stops watching and never lists again.
    private(set) var isDetached = false

    func detach() {
        isDetached = true
        autoRefresh = false
        generation += 1
    }

    /// The folder name the tab bar shows.
    var tabTitle: String {
        path == "/" ? (isInArchive ? provider.title : "/") : (path as NSString).lastPathComponent
    }

    /// Two providers are the same connection when they are the same object.
    static func same(_ a: any FileSystemProvider, _ b: any FileSystemProvider) -> Bool {
        (a as AnyObject) === (b as AnyObject)
    }

    var selectedItems: [FileItem] {
        let shownMarks = items.filter { marked.contains($0.id) }
        if !shownMarks.isEmpty { return shownMarks }
        return items.filter { selection.contains($0.id) && !$0.isParent }
    }

    func item(withID id: FileItem.ID) -> FileItem? { items.first { $0.id == id } }

    var summary: String {
        let entries = items.filter { !$0.isParent }
        let sel = selectedItems
        if sel.isEmpty {
            return String(localized: "\(entries.count) items") + (filterText.isEmpty ? "" : String(localized: " (filtered)"))
        }
        let bytes = sel.filter { !$0.isDirectory }.reduce(Int64(0)) { $0 + $1.size }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return items.contains { marked.contains($0.id) }
            ? String(localized: "\(sel.count) of \(entries.count) marked · \(size)")
            : String(localized: "\(sel.count) of \(entries.count) selected · \(size)")
    }

    // MARK: Navigation

    /// Bumped by every navigation and provider switch. A listing that finishes after a newer
    /// one started is stale and dropped, so a slow folder never replaces the one now shown.
    private var generation = 0

    func navigate(to newPath: String, select: String? = nil, keepSelection: Bool = false,
                  record: Bool = true) async {
        guard !isDetached else { return }
        generation += 1
        let gen = generation
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        let target = PathUtil.normalize(newPath)
        do {
            let list = try await provider.list(target)
            guard gen == generation else { return }
            let previous = selection
            if target != path {
                marked = []
                filterText = ""
                if record { remember(path) }
            }
            path = target
            pathField = target
            updateWatcher()
            allItems = list
            loadError = nil
            connectionLost = false
            applySort()
            marked.formIntersection(allItems.map(\.id))
            if let select {
                selection = [select]
            } else if keepSelection {
                let ids = Set(items.map(\.id))
                selection = previous.intersection(ids)
            } else {
                selection = []
            }
        } catch {
            guard gen == generation else { return }
            loadError = error.localizedDescription
            connectionLost = error is ConnectionLostError
            pathField = path
        }
    }

    func reload() async { await navigate(to: path, keepSelection: true) }

    // MARK: Auto-refresh (USE-9)

    /// Watches the shown local folder and reloads it when its entries change. Off by
    /// default so model tests stay deterministic; the app turns it on.
    var autoRefresh = false { didSet { if isDetached && autoRefresh { autoRefresh = false }; updateWatcher() } }
    private var watcher: DirectoryWatcher?
    var watchedPath: String? { watcher?.path }

    /// A reload that never cancels a navigation the user started (it would win the
    /// generation race and leave the pane on the old folder).
    /// Events that arrive during its own reload are not lost: one more reload follows.
    func refreshIfIdle() async {
        guard !isLoading else { refreshPending = true; return }
        repeat {
            refreshPending = false
            await reload()
        } while refreshPending && !isLoading
    }
    private var refreshPending = false

    private func updateWatcher() {
        guard autoRefresh, !provider.isRemote else { watcher = nil; return }
        let target = PathUtil.normalize(path)
        guard watcher?.path != target else { return }
        watcher = DirectoryWatcher(path: target) { [weak self] in
            guard let self else { return }
            Task { await self.refreshIfIdle() }
        }
    }

    func goUp() async {
        guard path != "/" else { await leaveArchive(); return }
        await navigate(to: PathUtil.parent(path), select: path)
    }

    func goToTypedPath() async {
        await navigate(to: PathUtil.resolve(pathField, base: path, home: home))
    }

    func setProvider(_ p: any FileSystemProvider, home: String, initialPath: String?) async {
        let old = provider
        let held = archiveLevels.map(\.provider)
        archiveLevels = []
        swapProvider(p, home: home)
        let start = initialPath.flatMap { $0.isEmpty ? nil : PathUtil.resolve($0, base: home, home: home) } ?? home
        await navigate(to: start, record: false)
        if loadError != nil && start != home { await navigate(to: home, record: false) }
        for o in held + [old] where !Self.same(o, p) && (o.endpointID != p.endpointID || o.isRemote)
            && !isProviderShared(o) {
            await o.close()
        }
    }

    // MARK: Archives (FEAT-6)

    /// What the tab showed before it entered an archive (outermost first).
    struct ArchiveLevel {
        let provider: any FileSystemProvider
        let home: String
        let folder: String
        let archivePath: String
        let back: [String]
        let forward: [String]
    }
    private(set) var archiveLevels: [ArchiveLevel] = []
    var isInArchive: Bool { !archiveLevels.isEmpty }

    /// The provider, home and folder outside every archive: what sessions and new tabs use.
    var baseLocation: (provider: any FileSystemProvider, home: String, path: String) {
        archiveLevels.first.map { ($0.provider, $0.home, $0.folder) } ?? (provider, home, path)
    }

    /// Shows `archive`'s root; the current provider stays open underneath.
    func enterArchive(_ archive: any FileSystemProvider, from archivePath: String) async {
        archiveLevels.append(ArchiveLevel(provider: provider, home: home, folder: path, archivePath: archivePath,
                                          back: backStack, forward: forwardStack))
        swapProvider(archive, home: "/")
        await navigate(to: "/", record: false)
    }

    /// Back to the folder holding the archive, with the archive under the cursor.
    func leaveArchive() async {
        guard let level = archiveLevels.popLast() else { return }
        let archive = provider
        swapProvider(level.provider, home: level.home)
        await navigate(to: level.folder, select: level.archivePath, record: false)
        backStack = level.back
        forwardStack = level.forward
        if !isProviderShared(archive) { await archive.close() }
    }

    private func swapProvider(_ p: any FileSystemProvider, home: String) {
        generation += 1   // results still coming from the old provider are dropped
        provider = p
        watcher = nil
        self.home = home
        allItems = []
        items = []
        selection = []
        marked = []
        filterText = ""
        connectionLost = false
        backStack = []
        forwardStack = []
    }

    // MARK: History

    /// Folders left by navigating (newest last); cleared when the provider changes.
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    static let historyLimit = 100

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    private func remember(_ old: String) {
        backStack.append(old)
        if backStack.count > Self.historyLimit { backStack.removeFirst() }
        forwardStack = []
    }

    func goBack() async {
        guard let target = backStack.popLast() else { return }
        let from = path
        await navigate(to: target, select: PathUtil.parent(from) == target ? from : nil, record: false)
        if path != from { forwardStack.append(from) } else { backStack.append(target) }
    }

    func goForward() async {
        guard let target = forwardStack.popLast() else { return }
        let from = path
        await navigate(to: target, record: false)
        if path != from { backStack.append(from) } else { forwardStack.append(target) }
    }

    // MARK: Marks

    /// Space/Insert: toggles the mark on the cursor row and moves the cursor down.
    func toggleMark() {
        guard let i = items.lastIndex(where: { selection.contains($0.id) }) else { return }
        let id = items[i].id
        if !items[i].isParent {
            if marked.contains(id) { marked.remove(id) } else { marked.insert(id) }
        }
        if i + 1 < items.count { selection = [items[i + 1].id] }
    }

    /// `+` / `-`: marks or unmarks shown items whose name matches any of the
    /// `;`-separated, case-insensitive glob patterns.
    func mark(matching pattern: String, _ on: Bool) {
        let globs = pattern.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let ids = items.filter { item in
            !item.isParent && globs.contains { fnmatch($0, item.name, FNM_CASEFOLD) == 0 }
        }.map(\.id)
        if on { marked.formUnion(ids) } else { marked.subtract(ids) }
    }

    func markAll() { marked.formUnion(items.filter { !$0.isParent }.map(\.id)) }

    /// `*`: inverts the marks of the shown items.
    func invertMarks() {
        for item in items where !item.isParent {
            if marked.contains(item.id) { marked.remove(item.id) } else { marked.insert(item.id) }
        }
    }

    func clearMarks() { marked = [] }

    /// Replaces the marks with the shown items called one of `names` (Compare Folders).
    func setMarks(names: [String]) {
        let wanted = Set(names)
        marked = Set(items.filter { !$0.isParent && wanted.contains($0.name) }.map(\.id))
    }

    // MARK: Type-ahead

    private var typeBuffer = ""
    private var lastTyped = Date.distantPast
    /// Typing pause after which a new search starts.
    static let typeAheadReset: TimeInterval = 1

    /// Moves the cursor to the first shown name starting with the typed text. A pause
    /// starts a new search; when the grown text matches nothing, the new character alone
    /// is tried. Returns false (cursor unchanged) when nothing matches.
    @discardableResult
    func typeAhead(_ chars: String, at now: Date = Date()) -> Bool {
        if now.timeIntervalSince(lastTyped) > Self.typeAheadReset { typeBuffer = "" }
        lastTyped = now
        for candidate in [typeBuffer + chars, chars] {
            if let hit = items.first(where: { !$0.isParent && $0.name.lowercased().hasPrefix(candidate.lowercased()) }) {
                typeBuffer = candidate
                selection = [hit.id]
                return true
            }
        }
        typeBuffer = ""
        return false
    }

    // MARK: Sorting

    // MARK: Session (USE-8)

    var session: PaneSession {
        let first = sortOrder.first
        let column: SortColumn
        switch first?.keyPath {
        case \FileItem.size: column = .size
        case \FileItem.modified: column = .modified
        case \FileItem.permissions: column = .permissions
        default: column = .name
        }
        let base = baseLocation
        return PaneSession(path: PathUtil.normalize(base.path), endpoint: base.provider.endpointID, sortColumn: column,
                           ascending: first?.order != .reverse, showHidden: showHidden)
    }

    /// Restores the sort and hidden-file settings (the path is restored by navigating).
    func applySession(sortColumn: SortColumn, ascending: Bool, showHidden: Bool) {
        let order: SortOrder = ascending ? .forward : .reverse
        switch sortColumn {
        case .name: sortOrder = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard, order: order)]
        case .size: sortOrder = [KeyPathComparator(\FileItem.size, order: order)]
        case .modified: sortOrder = [KeyPathComparator(\FileItem.modified, order: order)]
        case .permissions: sortOrder = [KeyPathComparator(\FileItem.permissions, order: order)]
        }
        self.showHidden = showHidden
    }

    private func applySort() {
        var list = allItems.filter { showHidden || !$0.isHidden }
        if !filterText.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(filterText) } }
        let order = sortOrder
        list.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            for c in order {
                let r = c.compare(a, b)
                if r != .orderedSame { return r == .orderedAscending }
            }
            return false
        }
        if path != "/" || isInArchive { list.insert(FileItem.parentEntry(of: path), at: 0) }
        items = list
    }
}

/// Tabs are identified by their model object.
extension PaneModel: Identifiable {}
