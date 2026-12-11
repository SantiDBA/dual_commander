import AppKit
import Foundation
import UniformTypeIdentifiers

/// FEAT-3: a remote file being edited in another app. The app edits a private local copy;
/// each save of that copy is uploaded back, unless the server copy changed in the meantime.
@MainActor
@Observable
final class ExternalEdit: Identifiable {
    enum State: Equatable {
        case watching
        case uploading
        /// The server copy changed since it was downloaded or last uploaded; nothing is
        /// uploaded until the user chooses to overwrite it or to stop.
        case conflict
        case failed(String)
    }

    let id = UUID()
    let provider: any FileSystemProvider
    let remotePath: String
    let local: URL
    var name: String { (remotePath as NSString).lastPathComponent }
    var state: State = .watching
    /// Successful uploads so far.
    var uploads = 0

    /// The server file as last downloaded or uploaded.
    @ObservationIgnored var serverStamp: FileStamp
    /// The local copy as last synced (size and sub-second mtime, so quick re-saves count).
    @ObservationIgnored var localStamp: LocalStamp?
    @ObservationIgnored var watcher: DirectoryWatcher?
    /// A save arrived while an upload was running; check again when it ends.
    @ObservationIgnored var recheck = false

    struct LocalStamp: Equatable {
        let size: Int64
        let mtime: TimeInterval

        init?(_ url: URL) {
            guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            size = (a[.size] as? NSNumber)?.int64Value ?? 0
            mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
    }

    init(provider: any FileSystemProvider, remotePath: String, local: URL, serverStamp: FileStamp) {
        self.provider = provider
        self.remotePath = remotePath
        self.local = local
        self.serverStamp = serverStamp
        self.localStamp = LocalStamp(local)
    }

    var stateText: String {
        switch state {
        case .watching: return uploads == 0 ? String(localized: "watching for saves") : String(localized: "uploaded \(uploads)×")
        case .uploading: return String(localized: "uploading…")
        case .conflict: return String(localized: "changed on the server")
        case .failed(let m): return String(localized: "upload failed: \(m)")
        }
    }

    /// Opens `url` with its default app, or, when the default app could run it (scripts,
    /// executables), with the default plain-text editor instead.
    static func open(_ url: URL, textOnly: Bool) {
        guard textOnly else { NSWorkspace.shared.open(url); return }
        let app = NSWorkspace.shared.urlForApplication(toOpen: .plainText)
            ?? URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
