import Foundation

/// What an operation changed, so only the panes showing it reload (PERF-6).
/// - `listing`: the folder's own entries changed (a pane showing exactly it reloads).
/// - `tree`: the folder itself was removed or replaced (panes showing it or anything inside reload).
enum PaneTouch: Equatable {
    case listing(String, String)
    case tree(String, String)

    static func affects(_ touches: [PaneTouch], endpoint: String, path: String) -> Bool {
        let p = PathUtil.normalize(path)
        return touches.contains { t in
            switch t {
            case let .listing(e, dir):
                return e == endpoint && PathUtil.normalize(dir) == p
            case let .tree(e, root):
                let r = PathUtil.normalize(root)
                return e == endpoint && (p == r || p.hasPrefix(r == "/" ? "/" : r + "/"))
            }
        }
    }

    /// Items removed from their folders: the parents' listings and the items' own trees.
    static func removal(_ paths: [String], on endpoint: String) -> [PaneTouch] {
        paths.flatMap { [.listing(endpoint, PathUtil.parent($0)), .tree(endpoint, $0)] }
    }

    /// A copy changes the destination folder; a move also removes the sources;
    /// replaced destination items lose their old trees.
    static func transfer(_ items: [FileItem], from src: String, to dst: String, destinationDir: String,
                         move: Bool, replaced: Set<String>) -> [PaneTouch] {
        var t: [PaneTouch] = [.listing(dst, destinationDir)]
        if move { t += removal(items.map(\.path), on: src) }
        t += replaced.map { .tree(dst, PathUtil.join(destinationDir, $0)) }
        return t
    }
}
