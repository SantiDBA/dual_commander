import Foundation

/// FEAT-8: how each new name is built, in order: mask, then find/replace, then case.
struct BulkRenameRule: Equatable, Sendable {
    enum CaseChange: String, CaseIterable, Identifiable, Sendable {
        case none = "Keep", lower = "lowercase", upper = "UPPERCASE", title = "Title Case"
        var id: String { rawValue }
        /// The English label (the raw value), which is also its localization key.
        var labelKey: String { rawValue }
        var label: String { String(localized: String.LocalizationValue(labelKey)) }
    }

    /// `[N]` name without extension, `[E]` extension with its dot, `[C]` counter. Other text is literal.
    var mask = "[N][E]"
    var find = ""
    var replace = ""
    /// `find` is an ICU regular expression and `replace` a template (`$1`).
    var regex = false
    var ignoreCase = false
    var caseChange: CaseChange = .none
    var counterStart = 1
    var counterStep = 1
    var counterDigits = 1
}

struct BulkRenameRow: Identifiable, Sendable {
    var id: String { item.id }
    let item: FileItem
    let newName: String
    var problem: String?
    var changed: Bool { newName != item.name }
}

struct BulkRenamePreview: Sendable {
    var rows: [BulkRenameRow]
    /// A rule-level error (an invalid regular expression); no row is usable then.
    var error: String?

    var changedCount: Int { rows.filter(\.changed).count }
    var problemCount: Int { rows.filter { $0.problem != nil }.count }
    var canApply: Bool { error == nil && problemCount == 0 && changedCount > 0 }
}

struct BulkRenameResult: Sendable {
    var renamed: [(from: String, to: String)] = []
    var failures: [OperationFailure] = []
}

extension OperationFailure: @unchecked Sendable {}

enum BulkRename {
    static let maxNameBytes = 255

    /// Name and extension: folders and names whose only dot is the first have no extension.
    static func split(_ item: FileItem) -> (base: String, ext: String) {
        guard !item.isDirectory || item.isPackage,
              let dot = item.name.lastIndex(of: "."), dot != item.name.startIndex else { return (item.name, "") }
        return (String(item.name[..<dot]), String(item.name[dot...]))
    }

    /// The new name of the `index`-th item. Throws when the regular expression is invalid.
    static func newName(for item: FileItem, index: Int, rule: BulkRenameRule) throws -> String {
        let (base, ext) = split(item)
        let n = rule.counterStart + index * rule.counterStep
        let digits = String(abs(n))
        let counter = (n < 0 ? "-" : "")
            + String(repeating: "0", count: max(0, rule.counterDigits - digits.count)) + digits
        var name = ""
        var rest = Substring(rule.mask)
        while !rest.isEmpty {
            if rest.hasPrefix("[N]") { name += base; rest = rest.dropFirst(3) }
            else if rest.hasPrefix("[E]") { name += ext; rest = rest.dropFirst(3) }
            else if rest.hasPrefix("[C]") { name += counter; rest = rest.dropFirst(3) }
            else { name.append(rest.removeFirst()) }
        }
        if !rule.find.isEmpty {
            if rule.regex {
                let re = try NSRegularExpression(pattern: rule.find, options: rule.ignoreCase ? [.caseInsensitive] : [])
                name = re.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name),
                                                   withTemplate: rule.replace)
            } else {
                name = name.replacingOccurrences(of: rule.find, with: rule.replace,
                                                 options: rule.ignoreCase ? [.caseInsensitive] : [])
            }
        }
        switch rule.caseChange {
        case .none: break
        case .lower: name = name.lowercased()
        case .upper: name = name.uppercased()
        case .title:
            // Words before the extension only: `capitalized` would also turn ".txt" into ".Txt".
            if let dot = name.lastIndex(of: "."), dot != name.startIndex {
                name = name[..<dot].capitalized + name[dot...]
            } else {
                name = name.capitalized
            }
        }
        return name
    }

    /// The key names collide by: macOS volumes ignore case and Unicode normalization.
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    /// Why `name` cannot be a file name, or nil.
    static func invalidReason(_ name: String) -> String? {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || PathUtil.hasControlCharacters(name) {
            return "“\(name)” is not a valid name."
        }
        if name.utf8.count > maxNameBytes { return "The name is longer than \(maxNameBytes) bytes." }
        return nil
    }

    /// Old → new for every item, with the problems that would stop the rename.
    /// `existing` is every name in the folder (the batch included, hidden ones too).
    static func preview(_ items: [FileItem], existing: [String], rule: BulkRenameRule) -> BulkRenamePreview {
        var rows: [BulkRenameRow] = []
        do {
            rows = try items.enumerated().map { i, item in
                BulkRenameRow(item: item, newName: try newName(for: item, index: i, rule: rule))
            }
        } catch {
            return BulkRenamePreview(rows: items.map { BulkRenameRow(item: $0, newName: $0.name) },
                                     error: "Invalid regular expression: \(error.localizedDescription)")
        }
        let batch = Set(items.map { key($0.name) })
        let others = Set(existing.map(key)).subtracting(batch)
        var count: [String: Int] = [:]
        for r in rows { count[key(r.newName), default: 0] += 1 }
        for i in rows.indices {
            let k = key(rows[i].newName)
            if let reason = invalidReason(rows[i].newName) {
                rows[i].problem = reason
            } else if count[k, default: 0] > 1 {
                rows[i].problem = "Another item gets the same name."
            } else if rows[i].changed, others.contains(k) {
                rows[i].problem = "“\(rows[i].newName)” already exists."
            }
        }
        return BulkRenamePreview(rows: rows)
    }

    /// Renames `pairs` (absolute paths, each within its folder) on `provider`.
    ///
    /// Items whose new name is a name the batch holds (a swap, a case-only change) move to a
    /// temporary name first. Every rename checks that its target is free, so nothing is
    /// overwritten. If a first-phase rename fails, everything done so far is undone and
    /// nothing is renamed; a failure in the second phase puts that item back where possible.
    static func perform(_ pairs: [(from: String, to: String)], on provider: any FileSystemProvider) async -> BulkRenameResult {
        var result = BulkRenameResult()
        let held = Set(pairs.map { key($0.from) })
        var done: [(from: String, to: String)] = []
        var staged: [(from: String, temp: String, to: String)] = []

        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        func step(_ from: String, _ to: String) async throws {
            if try await provider.exists(to) { throw AppError("“\(name(to))” already exists.") }
            try await provider.rename(from, to: to)
        }

        for pair in pairs {
            let temp = held.contains(key(pair.to))
                ? PathUtil.join(PathUtil.parent(pair.to), ".dcmd-rename-\(UUID().uuidString)") : nil
            do {
                try await step(pair.from, temp ?? pair.to)
                if let temp { staged.append((pair.from, temp, pair.to)) } else { done.append(pair) }
            } catch {
                result.failures.append(OperationFailure(name: name(pair.from), message: error.localizedDescription))
                let undo = done.map { ($0.to, $0.from) } + staged.map { ($0.temp, $0.from) }
                for (at, back) in undo.reversed() {
                    do { try await step(at, back) } catch {
                        result.failures.append(OperationFailure(
                            name: name(back), message: "Could not be put back; it is now “\(name(at))”."))
                    }
                }
                return result
            }
        }
        result.renamed = done
        for s in staged {
            do {
                try await step(s.temp, s.to)
                result.renamed.append((s.from, s.to))
            } catch {
                let message = error.localizedDescription
                do {
                    try await step(s.temp, s.from)
                    result.failures.append(OperationFailure(name: name(s.from), message: message))
                } catch {
                    result.failures.append(OperationFailure(
                        name: name(s.from), message: "\(message) It was left as “\(name(s.temp))”."))
                }
            }
        }
        return result
    }
}

/// The open Multi-Rename sheet: the batch, the folder's names, and the rule being edited.
@MainActor @Observable
final class BulkRenameRequest: Identifiable {
    let id = UUID()
    let pane: PaneModel
    let items: [FileItem]
    let existing: [String]
    var rule = BulkRenameRule()

    init(pane: PaneModel, items: [FileItem], existing: [String]) {
        self.pane = pane
        self.items = items
        self.existing = existing
    }

    var preview: BulkRenamePreview { BulkRename.preview(items, existing: existing, rule: rule) }
}
