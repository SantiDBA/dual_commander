import Foundation

/// What to do with an item whose name already exists at the destination.
enum ConflictChoice: Equatable {
    case replace, skip, keepBoth, replaceIfNewer
}

/// The user's answer for one conflict; `applyToAll` reuses it for the remaining ones.
struct ConflictAnswer: Equatable {
    var choice: ConflictChoice
    var applyToAll = false
}

/// One conflict waiting for a decision.
struct ConflictQuestion: Identifiable {
    let id = UUID()
    let source: FileItem
    /// The destination item, when its details could be read.
    let existing: FileItem?
    let destinationDir: String
    /// Conflicts after this one (for "Apply to all").
    let remaining: Int
}

/// How one item is written to the destination.
enum TransferAction: Equatable {
    /// Write under this name (nothing is there).
    case write(String)
    /// Remove the existing item with this name first.
    case replace(String)
    case skip
}

enum ConflictPlan {
    static func action(_ source: FileItem, existing: FileItem?, _ choice: ConflictChoice,
                       taken: inout Set<String>) -> TransferAction {
        switch choice {
        case .replace: return .replace(source.name)
        case .skip: return .skip
        case .replaceIfNewer:
            guard let existing else { return .replace(source.name) }
            return source.modified > existing.modified ? .replace(source.name) : .skip
        case .keepBoth:
            let name = keepBothName(source.name, taken: taken, isDirectory: source.isDirectory)
            taken.insert(name)
            return .write(name)
        }
    }

    /// "name 2.ext", "name 3.ext"… — the first not in `taken`. Folders and dot-files
    /// without another dot get the number at the end.
    static func keepBothName(_ name: String, taken: Set<String>, isDirectory: Bool = false) -> String {
        var base = name, ext = ""
        if !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex {
            base = String(name[..<dot])
            ext = String(name[dot...])
        }
        var n = 2
        while taken.contains("\(base) \(n)\(ext)") { n += 1 }
        return "\(base) \(n)\(ext)"
    }
}

/// One item an operation could not handle.
struct OperationFailure: Identifiable {
    let id = UUID()
    let name: String
    let message: String
}

/// What an operation that kept going past errors could not do, with a way to retry it.
struct OperationReport: Identifiable {
    let id = UUID()
    let title: String
    let failures: [OperationFailure]
    let succeeded: Int
    /// nil when retrying makes no sense (the sheet then offers Close only).
    var retry: (@MainActor () -> Void)? = nil
}
