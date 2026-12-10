import AppKit
import UniformTypeIdentifiers

/// A remote row dragged from a pane. Local rows are dragged as file URLs instead, so Finder
/// and other apps accept them.
struct PaneDragPayload: Codable, Equatable, Sendable {
    var side: Side
    /// The source pane's endpoint when the drag began; a drop is refused if it changed.
    var endpoint: String
    var path: String
}

enum DragDrop {
    /// Declared in Info.plist; only visible inside this process (Finder never sees it).
    static let paneItemType = UTType(exportedAs: "local.dualcommander.pane-item")

    static func provider(for item: FileItem, side: Side, endpoint: String, isRemote: Bool) -> NSItemProvider {
        guard isRemote else { return NSItemProvider(object: URL(fileURLWithPath: item.path) as NSURL) }
        let data = (try? JSONEncoder().encode(PaneDragPayload(side: side, endpoint: endpoint, path: item.path))) ?? Data()
        let p = NSItemProvider()
        p.registerDataRepresentation(forTypeIdentifier: paneItemType.identifier, visibility: .ownProcess) { done in
            done(data, nil)
            return nil
        }
        p.suggestedName = item.name
        return p
    }

    /// Reads what was dropped, keeping the drop order. Unreadable entries are skipped.
    static func collect(_ providers: [NSItemProvider]) async -> (urls: [URL], payloads: [PaneDragPayload]) {
        var urls: [URL] = [], payloads: [PaneDragPayload] = []
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(paneItemType.identifier) {
                if let data = await loadData(p, paneItemType.identifier),
                   let payload = try? JSONDecoder().decode(PaneDragPayload.self, from: data) {
                    payloads.append(payload)
                }
            } else if p.canLoadObject(ofClass: NSURL.self), let url = await loadURL(p) {
                urls.append(url)
            }
        }
        return (urls, payloads)
    }

    private static func loadData(_ p: NSItemProvider, _ type: String) async -> Data? {
        await withCheckedContinuation { c in
            _ = p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in c.resume(returning: data) }
        }
    }

    private static func loadURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: NSURL.self) { obj, _ in c.resume(returning: (obj as? NSURL) as URL?) }
        }
    }
}
