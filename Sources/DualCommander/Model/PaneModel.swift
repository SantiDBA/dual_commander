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
    var sortOrder: [KeyPathComparator<FileItem>] = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)] {
        didSet { applySort() }
    }
    var showHidden = false { didSet { applySort() } }
    private(set) var isLoading = false
    var loadError: String?

    init(side: Side) { self.side = side }

    var selectedItems: [FileItem] {
        items.filter { selection.contains($0.id) && !$0.isParent }
    }

    func item(withID id: FileItem.ID) -> FileItem? { items.first { $0.id == id } }

    var summary: String {
        let entries = items.filter { !$0.isParent }
        let sel = selectedItems
        if sel.isEmpty { return "\(entries.count) items" }
        let bytes = sel.filter { !$0.isDirectory }.reduce(Int64(0)) { $0 + $1.size }
        return "\(sel.count) of \(entries.count) selected · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    // MARK: Navigation

    /// Bumped by every navigation and provider switch. A listing that finishes after a newer
    /// one started is stale and dropped, so a slow folder never replaces the one now shown.
    private var generation = 0

    func navigate(to newPath: String, select: String? = nil, keepSelection: Bool = false) async {
        generation += 1
        let gen = generation
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        let target = PathUtil.normalize(newPath)
        do {
            let list = try await provider.list(target)
            guard gen == generation else { return }
            let previous = selection
            path = target
            pathField = target
            allItems = list
            loadError = nil
            applySort()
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
            pathField = path
        }
    }

    func reload() async { await navigate(to: path, keepSelection: true) }

    func goUp() async {
        guard path != "/" else { return }
        await navigate(to: PathUtil.parent(path), select: path)
    }

    func goToTypedPath() async {
        await navigate(to: PathUtil.resolve(pathField, base: path, home: home))
    }

    func setProvider(_ p: any FileSystemProvider, home: String, initialPath: String?) async {
        let old = provider
        generation += 1   // results still coming from the old provider are dropped
        provider = p
        self.home = home
        allItems = []
        items = []
        selection = []
        let start = initialPath.flatMap { $0.isEmpty ? nil : PathUtil.resolve($0, base: home, home: home) } ?? home
        await navigate(to: start)
        if loadError != nil && start != home { await navigate(to: home) }
        if old.endpointID != p.endpointID || old.isRemote { await old.close() }
    }

    // MARK: Sorting

    private func applySort() {
        var list = allItems.filter { showHidden || !$0.isHidden }
        let order = sortOrder
        list.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            for c in order {
                let r = c.compare(a, b)
                if r != .orderedSame { return r == .orderedAscending }
            }
            return false
        }
        if path != "/" { list.insert(FileItem.parentEntry(of: path), at: 0) }
        items = list
    }
}
