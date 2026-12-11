import Foundation

/// FEAT-4: what to look for. The name is a case-insensitive glob; without a wildcard it
/// matches anywhere in the name. An empty `text` searches names only.
struct SearchQuery: Equatable, Sendable {
    var name: String
    var text: String = ""
    var includeHidden = false

    var namePattern: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "*" }
        return n.contains(where: { "*?[".contains($0) }) ? n : "*\(n)*"
    }

    var contentText: String { text }
}

struct SearchHit: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    /// Path below the folder searched, `/`-separated.
    let relativePath: String
    let isDirectory: Bool
    var name: String { (path as NSString).lastPathComponent }
    /// Some component below the searched folder starts with a dot.
    var isHidden: Bool { relativePath.split(separator: "/").contains { $0.hasPrefix(".") } }
}

struct SearchResult: Equatable, Sendable {
    var hits: [SearchHit]
    /// More matches exist than `hits` holds.
    var truncated: Bool
}

enum FileSearch {
    static let defaultMaxHits = 2000

    /// Case-insensitive glob match on one name.
    static func matches(_ name: String, _ pattern: String) -> Bool {
        fnmatch(pattern, name, FNM_CASEFOLD) == 0
    }

    /// Searches `dir` and everything below it. Symlinks are not followed; local packages
    /// (apps, bundles) are matched by name but not entered; hidden items are skipped, with
    /// their contents, unless asked for. Content search reads regular text files only.
    static func search(_ provider: any FileSystemProvider, in dir: String, _ query: SearchQuery,
                       maxHits: Int = defaultMaxHits) async throws -> SearchResult {
        if let ssh = provider as? SSHProvider {
            return try await ssh.search(in: dir, query, maxHits: maxHits)
        }
        guard provider is LocalProvider else { throw AppError("Search is not available here") }
        return try searchLocal(in: dir, query, maxHits: maxHits)
    }

    static func sorted(_ hits: [SearchHit]) -> [SearchHit] {
        hits.sorted { $0.relativePath.lowercased() < $1.relativePath.lowercased() }
    }

    private static func searchLocal(in dir: String, _ query: SearchQuery, maxHits: Int) throws -> SearchResult {
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: dir) else { throw AppError("Cannot read \(dir)") }
        let pattern = query.namePattern
        let needle = Array(query.contentText.utf8)
        var hits: [SearchHit] = []
        var seen = 0
        while let rel = walker.nextObject() as? String {
            seen += 1
            if seen % 256 == 0 { try Task.checkCancellation() }
            let name = (rel as NSString).lastPathComponent
            let type = walker.fileAttributes?[.type] as? FileAttributeType
            let isDir = type == .typeDirectory
            if !query.includeHidden && name.hasPrefix(".") {
                if isDir { walker.skipDescendants() }
                continue
            }
            let path = PathUtil.join(dir, rel)
            if isDir && name.contains(".") && isPackage(path) { walker.skipDescendants() }
            guard matches(name, pattern) else { continue }
            if !needle.isEmpty {
                guard type == .typeRegular,
                      (try? fileContains(URL(fileURLWithPath: path), needle)) == true else { continue }
            }
            if hits.count == maxHits { return SearchResult(hits: sorted(hits), truncated: true) }
            hits.append(SearchHit(path: path, relativePath: rel, isDirectory: isDir))
        }
        try Task.checkCancellation()
        return SearchResult(hits: sorted(hits), truncated: false)
    }

    private static func isPackage(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    private static func fold(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }

    /// Whether the file contains `needle`, ASCII letters compared case-insensitively. A NUL
    /// byte in the first 8 KB marks the file as binary, which never matches (like `grep -I`).
    /// Reads in chunks, so big files are never loaded whole.
    static func fileContains(_ url: URL, _ needle: [UInt8], chunkSize: Int = 1 << 20) throws -> Bool {
        let n = needle.map(fold)
        guard !n.isEmpty else { return true }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var carry: [UInt8] = []
        var first = true
        while let data = try handle.read(upToCount: max(chunkSize, 1)), !data.isEmpty {
            if first {
                if data.prefix(8192).contains(0) { return false }
                first = false
            }
            let buf = carry + data.map(fold)
            if buf.count >= n.count {
                let last = buf.count - n.count
                var i = 0
                while i <= last {
                    if buf[i] == n[0] && buf[i..<(i + n.count)].elementsEqual(n) { return true }
                    i += 1
                }
            }
            carry = Array(buf.suffix(n.count - 1))
        }
        return false
    }

    // MARK: Remote

    /// One `find` that works with GNU and BSD find. Each hit is printed as `d` or `f`
    /// followed by its path and a NUL, so any name survives.
    static func remoteCommand(in dir: String, _ query: SearchQuery, quote: (String) -> String) -> String {
        var cmd = "find \(quote(dir)) -mindepth 1"
        if !query.includeHidden { cmd += " \\( -name '.*' -prune \\) -o" }
        cmd += " \\( -iname \(quote(query.namePattern))"
        if query.contentText.isEmpty {
            cmd += " \\( -type d -exec printf 'd%s\\0' {} + -o -exec printf 'f%s\\0' {} + \\)"
        } else {
            cmd += " -type f -exec grep -lIFi --null -e \(quote(query.contentText)) -- {} +"
        }
        return cmd + " \\) 2>/dev/null"
    }

    static func parseRemote(_ out: Data, in dir: String, contentSearch: Bool, maxHits: Int) -> SearchResult {
        let base = dir.hasSuffix("/") ? dir : dir + "/"
        var hits: [SearchHit] = []
        for field in out.split(separator: 0, omittingEmptySubsequences: true) {
            guard var s = String(data: Data(field), encoding: .utf8) else { continue }
            var isDir = false
            if !contentSearch {
                isDir = s.hasPrefix("d")
                s.removeFirst()
            }
            guard s.hasPrefix(base) else { continue }
            if hits.count == maxHits { return SearchResult(hits: sorted(hits), truncated: true) }
            hits.append(SearchHit(path: s, relativePath: String(s.dropFirst(base.count)), isDirectory: isDir))
        }
        return SearchResult(hits: sorted(hits), truncated: false)
    }
}
