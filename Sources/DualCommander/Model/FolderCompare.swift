import Foundation

/// FEAT-2: how two folder listings differ, matched by name.
struct FolderDiff: Equatable {
    var leftOnly: [String] = []
    var rightOnly: [String] = []
    var leftNewer: [String] = []
    var rightNewer: [String] = []
    /// Same name, but neither side can be called newer: equal times with different sizes,
    /// or a file on one side and a folder on the other. Sync never touches these.
    var conflicts: [String] = []
    var identical: [String] = []
    /// Real folders (not packages or symlinks) present on both sides; only a recursive
    /// sync looks inside them.
    var commonFolders: [String] = []

    /// Names to mark on each side: what that side has and the other lacks or has older.
    var leftMarks: [String] { leftOnly + leftNewer }
    var rightMarks: [String] { rightOnly + rightNewer }

    var summary: String {
        var parts = ["\(leftMarks.count) newer or only on the left",
                     "\(rightMarks.count) newer or only on the right",
                     "\(identical.count) identical"]
        if !conflicts.isEmpty { parts.append("\(conflicts.count) differ but cannot be ordered") }
        if !commonFolders.isEmpty { parts.append("\(commonFolders.count) folder(s) on both sides not compared") }
        return parts.joined(separator: ", ") + "."
    }
}

enum SyncDirection: String, CaseIterable, Identifiable {
    case leftToRight, rightToLeft, both
    var id: String { rawValue }
    /// The English label, which is also its localization key.
    var labelKey: String {
        switch self {
        case .leftToRight: return "Left → Right"
        case .rightToLeft: return "Right → Left"
        case .both: return "Both ways"
        }
    }
    var label: String { String(localized: String.LocalizationValue(labelKey)) }
    var toRight: Bool { self != .rightToLeft }
    var toLeft: Bool { self != .leftToRight }
}

/// One item to copy: into `destinationDir`, replacing the older item of the same name.
struct SyncStep: Equatable {
    let item: FileItem
    let destinationDir: String
    let replace: Bool
}

/// What a sync copies. It never deletes anything that exists on only one side.
struct SyncPlan: Equatable {
    var toRight: [SyncStep] = []
    var toLeft: [SyncStep] = []
    /// Paths relative to the compared folders that are skipped (see `FolderDiff.conflicts`).
    var conflicts: [String] = []

    var isEmpty: Bool { toRight.isEmpty && toLeft.isEmpty }

    var summary: String {
        func count(_ s: [SyncStep]) -> String {
            let r = s.filter(\.replace).count
            return "\(s.count) item(s)" + (r > 0 ? " (\(r) replacing older)" : "")
        }
        var lines: [String] = []
        if !toRight.isEmpty { lines.append("Copy \(count(toRight)) to the right.") }
        if !toLeft.isEmpty { lines.append("Copy \(count(toLeft)) to the left.") }
        if isEmpty { lines.append("Nothing to copy: the folders are in sync.") }
        if !conflicts.isEmpty {
            lines.append("Skip \(conflicts.count) item(s) that differ but cannot be ordered: "
                         + conflicts.prefix(5).joined(separator: ", ") + (conflicts.count > 5 ? ", …" : "") + ".")
        }
        return lines.joined(separator: "\n")
    }
}

enum FolderCompare {
    /// Times within this many seconds count as equal (FAT, SMB and some servers keep 1–2 s).
    static let tolerance: TimeInterval = 2

    private static func isFolder(_ i: FileItem) -> Bool { i.isDirectory && !i.isPackage && !i.isSymlink }

    static func diff(_ left: [FileItem], _ right: [FileItem]) -> FolderDiff {
        func byName(_ items: [FileItem]) -> [String: FileItem] {
            Dictionary(items.filter { !$0.isParent }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        }
        let l = byName(left), r = byName(right)
        var d = FolderDiff()
        for name in Set(l.keys).union(r.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard let a = l[name] else { d.rightOnly.append(name); continue }
            guard let b = r[name] else { d.leftOnly.append(name); continue }
            if isFolder(a) && isFolder(b) { d.commonFolders.append(name); continue }
            if a.isDirectory != b.isDirectory || isFolder(a) != isFolder(b) { d.conflicts.append(name); continue }
            let dt = a.modified.timeIntervalSince(b.modified)
            if abs(dt) <= tolerance {
                if a.size == b.size || a.isDirectory { d.identical.append(name) } else { d.conflicts.append(name) }
            } else if dt > 0 {
                d.leftNewer.append(name)
            } else {
                d.rightNewer.append(name)
            }
        }
        return d
    }

    /// Walks both folders (into common subfolders when `recursive`) and lists what to copy.
    /// Hidden items take part only when `includeHidden`.
    static func plan(left: any FileSystemProvider, _ leftDir: String,
                     right: any FileSystemProvider, _ rightDir: String,
                     direction: SyncDirection, recursive: Bool, includeHidden: Bool) async throws -> SyncPlan {
        var plan = SyncPlan()
        try await walk(left, leftDir, right, rightDir, rel: "", direction, recursive, includeHidden, &plan)
        return plan
    }

    private static func walk(_ lp: any FileSystemProvider, _ ld: String,
                             _ rp: any FileSystemProvider, _ rd: String, rel: String,
                             _ direction: SyncDirection, _ recursive: Bool, _ hidden: Bool,
                             _ plan: inout SyncPlan) async throws {
        try Task.checkCancellation()
        let keep: (FileItem) -> Bool = { hidden || !$0.isHidden }
        let li = try await lp.list(ld).filter(keep), ri = try await rp.list(rd).filter(keep)
        let l = Dictionary(li.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let r = Dictionary(ri.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let d = diff(li, ri)
        if direction.toRight {
            plan.toRight += d.leftOnly.compactMap { l[$0] }.map { SyncStep(item: $0, destinationDir: rd, replace: false) }
            plan.toRight += d.leftNewer.compactMap { l[$0] }.map { SyncStep(item: $0, destinationDir: rd, replace: true) }
        }
        if direction.toLeft {
            plan.toLeft += d.rightOnly.compactMap { r[$0] }.map { SyncStep(item: $0, destinationDir: ld, replace: false) }
            plan.toLeft += d.rightNewer.compactMap { r[$0] }.map { SyncStep(item: $0, destinationDir: ld, replace: true) }
        }
        plan.conflicts += d.conflicts.map { rel + $0 }
        guard recursive else { return }
        for name in d.commonFolders {
            try await walk(lp, PathUtil.join(ld, name), rp, PathUtil.join(rd, name), rel: rel + name + "/",
                           direction, recursive, hidden, &plan)
        }
    }
}
