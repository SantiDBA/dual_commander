import Foundation

/// The table column a pane is sorted by.
enum SortColumn: String, Codable, Sendable {
    case name, size, modified, permissions
}

/// What one pane showed when the app last ran.
struct PaneSession: Codable, Equatable, Sendable {
    var path: String
    /// `"local"` or the provider's `endpointID`.
    var endpoint: String
    var sortColumn: SortColumn
    var ascending: Bool
    var showHidden: Bool
}

/// Both panes plus the active side, saved to `session.json` (USE-8).
/// `left`/`right` are always the current tabs, so a session written with tabs still opens
/// in a build without them; the tab lists are only written when a pane has more than one.
struct AppSession: Codable, Equatable, Sendable {
    var left: PaneSession
    var right: PaneSession
    var active: Side
    var leftTabs: [PaneSession]? = nil
    var leftTab: Int? = nil
    var rightTabs: [PaneSession]? = nil
    var rightTab: Int? = nil

    /// A pane's tabs, oldest session format included (one tab).
    func tabs(_ side: Side) -> [PaneSession] {
        let list = side == .left ? leftTabs : rightTabs
        guard let list, !list.isEmpty else { return [side == .left ? left : right] }
        return list
    }

    /// The current tab, clamped to the list.
    func tabIndex(_ side: Side) -> Int {
        let i = (side == .left ? leftTab : rightTab) ?? 0
        return min(max(i, 0), tabs(side).count - 1)
    }
}

extension Side: Codable {}

/// How a pane is reopened from its saved state.
enum PaneRestore: Equatable {
    case local(String)
    /// Back to the local home: the endpoint is no longer known.
    case localHome
    case saved(SavedConnection, String)
    /// A `~/.ssh/config` host alias.
    case sshHost(String, String)
    case s3(S3ConnectionInfo, String)
}

enum RestorePlan {
    /// Only endpoints the user can reconnect to without typing anything are reopened: saved
    /// connections and `~/.ssh/config` hosts. Ad-hoc connections fall back to the local home.
    static func make(_ p: PaneSession, saved: [SavedConnection], sshHosts: [String]) -> PaneRestore {
        if p.endpoint == "local" { return .local(p.path) }
        if let c = saved.first(where: { $0.endpointID == p.endpoint }) { return .saved(c, p.path) }
        if let host = sshHosts.first(where: { SSHProvider.endpointID(for: SSHConnectionInfo(host: $0)) == p.endpoint }) {
            return .sshHost(host, p.path)
        }
        // The session file is data: an S3 entry is reopened only when every value is still safe.
        if let info = S3Provider.info(fromEndpointID: p.endpoint), (try? info.validate()) != nil {
            return .s3(info, p.path)
        }
        return .localHome
    }
}

extension ConnectionStore {
    var sessionFile: URL { directory.appendingPathComponent("session.json") }

    /// nil when missing or unreadable (a session is a convenience, never an error).
    func loadSession() -> AppSession? {
        guard let data = FileManager.default.contents(atPath: sessionFile.path) else { return nil }
        return try? JSONDecoder().decode(AppSession.self, from: data)
    }

    func saveSession(_ s: AppSession) throws {
        try writePrivate(JSONEncoder().encode(s), to: sessionFile)
    }
}
