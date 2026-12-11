import Foundation

/// FEAT-9a: where an S3 pane connects. Credentials never pass through the app: the AWS CLI
/// reads them from `~/.aws` (profiles, SSO, credential processes) as it always does.
struct S3ConnectionInfo: Codable, Hashable, Sendable {
    /// nil uses the CLI's default profile (or `AWS_PROFILE`).
    var profile: String?
    /// nil uses the profile's region.
    var region: String?
    /// An S3-compatible service (MinIO, Ceph…); nil is AWS.
    var endpoint: String?
    /// Opened first; also listed at the root when the credentials cannot list buckets.
    var bucket: String?

    init(profile: String? = nil, region: String? = nil, endpoint: String? = nil, bucket: String? = nil) {
        func clean(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        self.profile = clean(profile)
        self.region = clean(region)
        self.endpoint = clean(endpoint)
        self.bucket = clean(bucket)
    }

    /// Every value becomes a CLI argument, so each must be a plain value, never an option.
    func validate() throws {
        func plain(_ s: String, _ allowed: CharacterSet) -> Bool {
            !s.hasPrefix("-") && s.unicodeScalars.allSatisfy(allowed.contains)
        }
        let ascii = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        if let profile, !plain(profile, ascii.union(CharacterSet(charactersIn: "_.-@+"))) {
            throw AppError("“\(profile)” is not a valid profile name.")
        }
        if let region, !plain(region, CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")) {
            throw AppError("“\(region)” is not a valid region.")
        }
        if let endpoint {
            guard let url = URL(string: endpoint), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !(url.host ?? "").isEmpty, endpoint.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
            else { throw AppError("“\(endpoint)” is not a valid endpoint URL (http:// or https://).") }
        }
        if let bucket, bucket.count > 255 || !plain(bucket, ascii.union(CharacterSet(charactersIn: "._-"))) {
            throw AppError("“\(bucket)” is not a valid bucket name.")
        }
    }
}

/// Browses S3 buckets through the AWS CLI (`aws s3`, `aws s3api`).
///
/// Paths are `/bucket/key`; `/` lists the buckets. Folders are key prefixes ending in `/`;
/// an empty folder is a zero-byte "marker" object named `folder/`, as the S3 console makes.
/// The CLI's recursive `cp`/`mv` skip markers, so they are copied here explicitly.
final class S3Provider: FileSystemProvider, Sendable {
    let info: S3ConnectionInfo
    let endpointID: String
    /// Same credentials and service: copies between two such panes stay on the server.
    let accountID: String
    let isRemote = true
    let title: String
    private let awsPath: String?
    private let environment: [String: String]

    /// `environment` replaces the inherited one (tests use a throwaway `~/.aws`).
    init(_ info: S3ConnectionInfo, awsPath: String? = nil, environment: [String: String]? = nil) {
        self.info = info
        self.endpointID = Self.endpointID(for: info)
        var account = info
        account.bucket = nil
        self.accountID = Self.endpointID(for: account)
        self.awsPath = awsPath
        var env = environment ?? ProcessInfo.processInfo.environment
        env["AWS_PAGER"] = ""
        env["AWS_CLI_AUTO_PROMPT"] = "off"
        self.environment = env
        var t = "S3 " + (info.profile ?? "default")
        if let e = info.endpoint, let host = URL(string: e)?.host { t += " @ \(host)" }
        self.title = t
    }

    // MARK: Identity

    private static let keys = ["profile", "region", "endpoint", "bucket"]

    /// `s3:profile=…&region=…&endpoint=…&bucket=…`, each value percent-encoded; parsed back
    /// by `info(fromEndpointID:)` to restore a session.
    static func endpointID(for info: S3ConnectionInfo) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let values = [info.profile, info.region, info.endpoint, info.bucket]
        let parts = zip(keys, values).compactMap { k, v in
            v.map { "\(k)=\($0.addingPercentEncoding(withAllowedCharacters: safe) ?? "")" }
        }
        return "s3:" + parts.joined(separator: "&")
    }

    static func info(fromEndpointID id: String) -> S3ConnectionInfo? {
        guard id.hasPrefix("s3:") else { return nil }
        var values: [String: String] = [:]
        for part in id.dropFirst(3).split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2, keys.contains(kv[0]), let v = kv[1].removingPercentEncoding else { return nil }
            values[kv[0]] = v
        }
        return S3ConnectionInfo(profile: values["profile"], region: values["region"],
                                endpoint: values["endpoint"], bucket: values["bucket"])
    }

    /// The CLI options every command gets.
    var baseArguments: [String] {
        var a: [String] = []
        if let p = info.profile { a += ["--profile", p] }
        if let r = info.region { a += ["--region", r] }
        if let e = info.endpoint { a += ["--endpoint-url", e] }
        return a
    }

    /// `aws` is usually in Homebrew, which an app launched from Finder has no PATH for.
    static func findAWS(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in path + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] where dir.hasPrefix("/") {
            let candidate = (dir as NSString).appendingPathComponent("aws")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Profile names for the connect sheet: `[profile x]` / `[default]` sections of the config
    /// file and `[x]` sections of the credentials file. Names `validate()` would refuse are left out.
    static func profiles(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let config = environment["AWS_CONFIG_FILE"] ?? "\(home)/.aws/config"
        let credentials = environment["AWS_SHARED_CREDENTIALS_FILE"] ?? "\(home)/.aws/credentials"
        func sections(_ path: String) -> [String] {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
            return text.split(whereSeparator: \.isNewline).compactMap { raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
                return line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            }
        }
        var names = Set<String>()
        for s in sections(config) {
            if s == "default" { names.insert(s); continue }
            let parts = s.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 2, parts[0] == "profile" { names.insert(String(parts[1])) }
        }
        for s in sections(credentials) where !s.contains(" ") { names.insert(s) }
        return names.filter { (try? S3ConnectionInfo(profile: $0).validate()) != nil }.sorted()
    }

    // MARK: Paths

    /// `/bucket/key/parts` → ("bucket", "key/parts"); the root has no bucket.
    static func location(_ path: String) throws -> (bucket: String, key: String) {
        let parts = PathUtil.normalize(path).split(separator: "/").map(String.init)
        guard let bucket = parts.first else { throw AppError("Choose a bucket first.") }
        return (bucket, parts.dropFirst().joined(separator: "/"))
    }

    private static func uri(_ bucket: String, _ key: String, folder: Bool = false) -> String {
        "s3://\(bucket)/\(key)\(folder && !key.isEmpty ? "/" : "")"
    }

    // MARK: Running the CLI

    private func aws(_ args: [String]) async throws -> ProcessResult {
        guard let exe = awsPath ?? Self.findAWS(environment: environment) ?? Self.findAWS() else {
            throw AppError("The AWS CLI (aws) was not found. Install it, for example with “brew install awscli”.")
        }
        return try await Shell.run(exe, baseArguments + args, environment: environment)
    }

    /// Runs a command that must succeed.
    @discardableResult
    private func check(_ args: [String]) async throws -> ProcessResult {
        let r = try await aws(args)
        guard r.status == 0 else { throw AppError(Self.message(r)) }
        return r
    }

    /// The CLI's own explanation: its last non-empty stderr line.
    static func message(_ r: ProcessResult) -> String {
        let lines = r.stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.last { !$0.isEmpty } ?? "aws exited with status \(r.status)."
    }

    private static func notFound(_ r: ProcessResult) -> Bool {
        r.stderr.contains("(404)") || r.stderr.contains("Not Found") || r.stderr.contains("NoSuchKey")
            || r.stderr.contains("NoSuchBucket")
    }

    private func api(_ args: [String]) async throws -> [String: Any] {
        let r = try await check(["s3api"] + args + ["--output", "json"])
        return Self.object(r.stdout)
    }

    private static func object(_ data: Data) -> [String: Any] {
        guard !data.isEmpty, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return o
    }

    private static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    // MARK: Listing

    func homeDirectory() async throws -> String {
        info.bucket.map { "/" + $0 } ?? "/"
    }

    func list(_ path: String) async throws -> [FileItem] {
        let dir = PathUtil.normalize(path)
        if dir == "/" { return try await buckets() }
        let (bucket, key) = try Self.location(dir)
        let prefix = key.isEmpty ? "" : key + "/"
        var args = ["list-objects-v2", "--bucket", bucket, "--delimiter", "/"]
        if !prefix.isEmpty { args += ["--prefix", prefix] }
        let o = try await api(args)
        let contents = o["Contents"] as? [[String: Any]] ?? []
        let prefixes = o["CommonPrefixes"] as? [[String: Any]] ?? []
        if !prefix.isEmpty, contents.isEmpty, prefixes.isEmpty {
            throw AppError("“\((dir as NSString).lastPathComponent)” does not exist.")
        }
        var items: [String: FileItem] = [:]
        func usable(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("/")
        }
        for c in contents {
            guard let k = c["Key"] as? String, k.hasPrefix(prefix) else { continue }
            let name = String(k.dropFirst(prefix.count))
            guard usable(name) else { continue }   // the folder's own marker, or odd keys
            items[name] = FileItem(name: name, path: PathUtil.join(dir, name), isDirectory: false,
                                   size: (c["Size"] as? NSNumber)?.int64Value ?? 0,
                                   modified: Self.date(c["LastModified"]) ?? .distantPast)
        }
        for p in prefixes {
            guard let k = p["Prefix"] as? String, k.hasPrefix(prefix), k.hasSuffix("/") else { continue }
            let name = String(k.dropFirst(prefix.count).dropLast())
            guard usable(name) else { continue }
            // A file and a folder may share a name in S3; the folder is shown.
            items[name] = FileItem(name: name, path: PathUtil.join(dir, name), isDirectory: true)
        }
        return Array(items.values)
    }

    private func buckets() async throws -> [FileItem] {
        do {
            let o = try await api(["list-buckets"])
            return (o["Buckets"] as? [[String: Any]] ?? []).compactMap { b in
                guard let name = b["Name"] as? String, !name.isEmpty, !name.contains("/") else { return nil }
                return FileItem(name: name, path: "/" + name, isDirectory: true,
                                modified: Self.date(b["CreationDate"]) ?? .distantPast)
            }
        } catch {
            // Credentials scoped to one bucket often cannot list buckets.
            guard let b = info.bucket else { throw error }
            return [FileItem(name: b, path: "/" + b, isDirectory: true)]
        }
    }

    private enum Kind { case none, file(size: Int64, modified: Date), folder }

    private func kind(_ path: String) async throws -> Kind {
        let dir = PathUtil.normalize(path)
        if dir == "/" { return .folder }
        let (bucket, key) = try Self.location(dir)
        if key.isEmpty {
            let r = try await aws(["s3api", "head-bucket", "--bucket", bucket])
            if r.status == 0 { return .folder }
            if Self.notFound(r) { return .none }
            throw AppError(Self.message(r))
        }
        let o = try await api(["list-objects-v2", "--bucket", bucket, "--prefix", key + "/", "--max-items", "1"])
        if !(o["Contents"] as? [Any] ?? []).isEmpty { return .folder }
        let r = try await aws(["s3api", "head-object", "--bucket", bucket, "--key", key, "--output", "json"])
        if r.status == 0 {
            let h = Self.object(r.stdout)
            return .file(size: (h["ContentLength"] as? NSNumber)?.int64Value ?? 0,
                         modified: Self.date(h["LastModified"]) ?? .distantPast)
        }
        if Self.notFound(r) { return .none }
        throw AppError(Self.message(r))
    }

    func exists(_ path: String) async throws -> Bool {
        if case .none = try await kind(path) { return false }
        return true
    }

    func existing(_ names: [String], in dir: String) async throws -> Set<String> {
        let present = Set(try await list(dir).map(\.name))
        return Set(names.filter(present.contains))
    }

    /// Every key under the folder `key` (recursive), markers included.
    private func tree(_ bucket: String, _ key: String) async throws -> [(key: String, size: Int64)] {
        var args = ["list-objects-v2", "--bucket", bucket]
        if !key.isEmpty { args += ["--prefix", key + "/"] }
        let o = try await api(args)
        return (o["Contents"] as? [[String: Any]] ?? []).compactMap { c in
            guard let k = c["Key"] as? String else { return nil }
            return (k, (c["Size"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    private func markers(_ bucket: String, _ key: String) async throws -> [String] {
        try await tree(bucket, key).map(\.key).filter { $0.hasSuffix("/") }
    }

    // MARK: Changing

    func makeDirectory(_ path: String) async throws {
        let (bucket, key) = try Self.location(path)
        guard !key.isEmpty else { throw AppError("Buckets cannot be created here; create them in the AWS console or CLI.") }
        if try await exists(path) { throw AppError("“\((key as NSString).lastPathComponent)” already exists.") }
        try await check(["s3api", "put-object", "--bucket", bucket, "--key", key + "/"])
    }

    func rename(_ from: String, to: String) async throws {
        try await copy(from, to: to, move: true)
    }

    func copyWithin(_ from: String, to: String) async throws {
        try await copy(from, to: to, move: false)
    }

    /// Server-side copy or move, between buckets too. The target must be free.
    private func copy(_ from: String, to: String, move: Bool) async throws {
        let (sb, sk) = try Self.location(from)
        let (db, dk) = try Self.location(to)
        guard !sk.isEmpty, !dk.isEmpty else { throw AppError("Buckets cannot be renamed, copied or moved.") }
        if try await exists(to) { throw AppError("“\((dk as NSString).lastPathComponent)” already exists.") }
        switch try await kind(from) {
        case .none:
            throw AppError("“\((sk as NSString).lastPathComponent)” does not exist.")
        case .file:
            try await check(["s3", move ? "mv" : "cp", Self.uri(sb, sk), Self.uri(db, dk), "--only-show-errors"])
        case .folder:
            if sb == db, (dk + "/").hasPrefix(sk + "/") { throw AppError("A folder cannot be copied into itself.") }
            let marks = try await markers(sb, sk)
            try await check(["s3", move ? "mv" : "cp", Self.uri(sb, sk, folder: true), Self.uri(db, dk, folder: true),
                             "--recursive", "--only-show-errors"])
            for m in marks {
                try await check(["s3api", "put-object", "--bucket", db, "--key", dk + "/" + m.dropFirst(sk.count + 1)])
            }
            if move { try await deleteKeys(sb, marks) }
        }
    }

    private func deleteKeys(_ bucket: String, _ keys: [String]) async throws {
        var rest = keys[...]
        while !rest.isEmpty {
            let batch = rest.prefix(1000)
            rest = rest.dropFirst(batch.count)
            let objects = batch.map { ["Key": $0] }
            let json = try JSONSerialization.data(withJSONObject: ["Objects": objects, "Quiet": true])
            try await check(["s3api", "delete-objects", "--bucket", bucket, "--delete", String(decoding: json, as: UTF8.self)])
        }
    }

    /// Deletes are permanent: S3 has no Trash (versioned buckets keep older versions).
    func delete(_ paths: [String], toTrash: Bool) async throws {
        let places = try paths.map { try Self.location($0) }
        if places.contains(where: { $0.key.isEmpty }) {
            throw AppError("Buckets are not deleted from here; empty or delete them in the AWS console or CLI.")
        }
        for (path, (bucket, key)) in zip(paths, places) {
            switch try await kind(path) {
            case .none: continue
            case .file: try await check(["s3api", "delete-object", "--bucket", bucket, "--key", key])
            case .folder:
                try await check(["s3", "rm", Self.uri(bucket, key, folder: true), "--recursive", "--only-show-errors"])
            }
        }
    }

    // MARK: File contents

    func fileStamp(_ path: String) async throws -> FileStamp {
        guard case .file(let size, let modified) = try await fileKind(path) else {
            throw AppError("“\((path as NSString).lastPathComponent)” does not exist.")
        }
        return FileStamp(size: size, mtime: Int64(modified.timeIntervalSince1970))
    }

    /// head-object only: a file, or none.
    private func fileKind(_ path: String) async throws -> Kind {
        let (bucket, key) = try Self.location(path)
        guard !key.isEmpty else { return .none }
        let r = try await aws(["s3api", "head-object", "--bucket", bucket, "--key", key, "--output", "json"])
        if r.status != 0 {
            if Self.notFound(r) { return .none }
            throw AppError(Self.message(r))
        }
        let h = Self.object(r.stdout)
        return .file(size: (h["ContentLength"] as? NSNumber)?.int64Value ?? 0,
                     modified: Self.date(h["LastModified"]) ?? .distantPast)
    }

    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool) {
        let size = try await fileStamp(path).size
        // A ranged read of an empty object is an error (416).
        guard size > 0, maxBytes > 0 else { return (Data(), size > 0) }
        let (bucket, key) = try Self.location(path)
        let dir = try TempFiles.shared.makeOpenDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("part").path
        let last = min(Int64(maxBytes), size) - 1
        try await check(["s3api", "get-object", "--bucket", bucket, "--key", key, "--range", "bytes=0-\(last)",
                         "--output", "json", out])
        let data = FileManager.default.contents(atPath: out) ?? Data()
        return (data.prefix(maxBytes), size > Int64(maxBytes))
    }

    /// S3 objects are replaced whole; there are no permissions or owners to keep.
    func writeFile(_ path: String, data: Data) async throws {
        let (bucket, key) = try Self.location(path)
        guard !key.isEmpty else { throw AppError("Choose a file inside a bucket.") }
        let dir = try TempFiles.shared.makeOpenDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = dir.appendingPathComponent("body")
        try data.write(to: body)
        try await check(["s3api", "put-object", "--bucket", bucket, "--key", key, "--body", body.path, "--output", "json"])
    }

    // MARK: Transfers

    func download(_ remotePath: String, to localPath: String) async throws {
        let (bucket, key) = try Self.location(remotePath)
        switch try await kind(remotePath) {
        case .none:
            throw AppError("“\((remotePath as NSString).lastPathComponent)” does not exist.")
        case .file:
            try await check(["s3", "cp", Self.uri(bucket, key), localPath, "--only-show-errors"])
        case .folder:
            let keys = try await tree(bucket, key).map(\.key)
            let base = key.isEmpty ? "" : key + "/"
            let rels = keys.map { String($0.dropFirst(base.count)) }
            // A key such as "a/../../x" would land outside the destination folder.
            if let bad = rels.first(where: { $0.split(separator: "/").contains { $0 == ".." || $0 == "." } }) {
                throw AppError("“\(bad)” has a “.” or “..” path component; the folder was not downloaded.")
            }
            try FileManager.default.createDirectory(atPath: localPath, withIntermediateDirectories: true)
            try await check(["s3", "cp", Self.uri(bucket, key, folder: true), localPath, "--recursive", "--only-show-errors"])
            // Markers are skipped by the CLI: they become (empty) local folders.
            for rel in rels where rel.hasSuffix("/") && rel != "/" {
                try FileManager.default.createDirectory(atPath: PathUtil.join(localPath, String(rel.dropLast())),
                                                        withIntermediateDirectories: true)
            }
        }
    }

    func upload(_ localPath: String, to remotePath: String) async throws {
        let (bucket, key) = try Self.location(remotePath)
        guard !key.isEmpty else { throw AppError("Choose a folder inside a bucket.") }
        let attrs = try FileManager.default.attributesOfItem(atPath: localPath)
        switch attrs[.type] as? FileAttributeType {
        case .typeRegular?:
            try await check(["s3", "cp", localPath, Self.uri(bucket, key), "--only-show-errors"])
        case .typeDirectory?:
            try await check(["s3", "cp", localPath, Self.uri(bucket, key, folder: true), "--recursive",
                             "--no-follow-symlinks", "--only-show-errors"])
            // The CLI uploads files only: the folder itself and its empty folders get markers.
            var marks = [key + "/"]
            let fm = FileManager.default
            if let walker = fm.enumerator(atPath: localPath) {
                for case let rel as String in walker {
                    let full = PathUtil.join(localPath, rel)
                    guard (try? fm.attributesOfItem(atPath: full)[.type] as? FileAttributeType) == .typeDirectory
                    else { continue }
                    let children = (try? fm.contentsOfDirectory(atPath: full)) ?? []
                    let kept = children.contains { child in
                        let t = try? fm.attributesOfItem(atPath: PathUtil.join(full, child))[.type] as? FileAttributeType
                        return t == .typeRegular || t == .typeDirectory
                    }
                    if !kept { marks.append(key + "/" + rel + "/") }
                }
            }
            for m in marks { try await check(["s3api", "put-object", "--bucket", bucket, "--key", m]) }
        default:
            throw AppError("Only files and folders can be uploaded to S3 (“\((localPath as NSString).lastPathComponent)” is not).")
        }
    }

    func treeSize(_ path: String) async throws -> Int64 {
        let (bucket, key) = try Self.location(path)
        switch try await kind(path) {
        case .none: return 0
        case .file(let size, _): return size
        case .folder: return try await tree(bucket, key).reduce(0) { $0 + $1.size }
        }
    }

    func treeSizes(_ paths: [String]) async throws -> [Int64] {
        var out: [Int64] = []
        for p in paths { out.append(try await treeSize(p)) }
        return out
    }

    func treeSummary(_ paths: [String]) async throws -> TreeSummary {
        var s = TreeSummary()
        for path in paths {
            switch try await kind(path) {
            case .none: continue
            case .file(let size, _):
                s.files += 1
                s.bytes += size
            case .folder:
                let (bucket, key) = try Self.location(path)
                let base = key.isEmpty ? "" : key + "/"
                var folders = Set<String>()
                for (k, size) in try await tree(bucket, key) {
                    let parts = k.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: false)
                    let dirs = k.hasSuffix("/") ? parts.count - 1 : parts.count - 1
                    for i in stride(from: 1, through: dirs, by: 1) {
                        let d = parts[0..<i].joined(separator: "/")
                        if !d.isEmpty { folders.insert(d) }
                    }
                    if !k.hasSuffix("/") {
                        s.files += 1
                        s.bytes += size
                    }
                }
                s.folders += 1 + folders.count
            }
        }
        return s
    }

    func close() async {}
}
