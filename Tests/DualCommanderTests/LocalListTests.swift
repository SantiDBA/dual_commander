import XCTest
@testable import DualCommander

/// PERF-5: the local listing reads each entry with one lstat and gives the same results as
/// the old URL-resource-values listing (kept here as the oracle).
final class LocalListTests: XCTestCase {
    var dir: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-list-\(UUID().uuidString.prefix(6))")
        try fm.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Thing.app/Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("plain.dir"), withIntermediateDirectories: true)
        try Data(count: 1234).write(to: dir.appendingPathComponent("file.txt"))
        try Data("x".utf8).write(to: dir.appendingPathComponent(".hidden"))
        try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("run.sh"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("run.sh").path)
        try Data().write(to: dir.appendingPathComponent("flagged"))
        XCTAssertEqual(chflags(dir.appendingPathComponent("flagged").path, UInt32(UF_HIDDEN)), 0)
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("to-folder").path, withDestinationPath: "folder")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("to-file").path, withDestinationPath: "file.txt")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("broken").path, withDestinationPath: "/nonexistent/x")
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: dir) }

    private struct Row: Equatable, CustomStringConvertible {
        var name: String, isDir: Bool, isLink: Bool, isPackage: Bool, isHidden: Bool
        var size: Int64, mtime: Int64, perms: String
        var description: String { "\(name) d=\(isDir) l=\(isLink) p=\(isPackage) h=\(isHidden) s=\(size) m=\(mtime) \(perms)" }
        init(_ i: FileItem) {
            name = i.name; isDir = i.isDirectory; isLink = i.isSymlink; isPackage = i.isPackage
            isHidden = i.isHidden; size = i.size; mtime = Int64(i.modified.timeIntervalSince1970); perms = i.permissions
        }
    }

    /// The pre-PERF-5 implementation.
    private func oracle(_ path: String) throws -> [FileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey, .isHiddenKey, .isPackageKey]
        let urls = try fm.contentsOfDirectory(at: URL(fileURLWithPath: path, isDirectory: true),
                                              includingPropertiesForKeys: keys, options: [])
        return urls.map { u in
            let name = u.lastPathComponent
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isLink = v?.isSymbolicLink ?? false
            var isDir = v?.isDirectory ?? false
            if isLink {
                isDir = (try? u.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            }
            let full = PathUtil.join(path, name)
            let mode = ((try? fm.attributesOfItem(atPath: full))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            return FileItem(name: name, path: full, isDirectory: isDir, isSymlink: isLink,
                            isPackage: v?.isPackage ?? false,
                            isHidden: name.hasPrefix(".") || (v?.isHidden ?? false),
                            size: Int64(v?.fileSize ?? 0),
                            modified: v?.contentModificationDate ?? .distantPast,
                            permissions: PathUtil.permissionString(mode: mode, isDirectory: isDir, isSymlink: isLink))
        }
    }

    func testListingMatchesTheOldImplementation() async throws {
        let new = try await LocalProvider().list(dir.path).map(Row.init).sorted { $0.name < $1.name }
        let old = try oracle(dir.path).map(Row.init).sorted { $0.name < $1.name }
        XCTAssertEqual(new, old)
        XCTAssertEqual(new.count, 10)
    }

    func testOneMetadataReadPerPlainEntry() async throws {
        let before = LocalProvider.metadataReads
        _ = try await LocalProvider().list(dir.path)
        // 10 lstats, plus one follow-up stat for each of the 3 symlinks, plus one package
        // lookup for each of the 2 directories with an extension.
        XCTAssertEqual(LocalProvider.metadataReads - before, 15)
    }

    func testLargeSystemFoldersMatch() async throws {
        for path in ["/System/Library/Frameworks", "/usr/bin"] {
            let new = try await LocalProvider().list(path).map(Row.init).sorted { $0.name < $1.name }
            let old = try oracle(path).map(Row.init).sorted { $0.name < $1.name }
            XCTAssertEqual(new, old, path)
            // Warm caches were filled above; time 5 runs of each.
            var t = Date()
            for _ in 0..<5 { _ = try await LocalProvider().list(path) }
            let newMs = Date().timeIntervalSince(t) * 200
            t = Date()
            for _ in 0..<5 { _ = try oracle(path) }
            let oldMs = Date().timeIntervalSince(t) * 200
            print("PERF-5 list \(path) (\(new.count) entries): new \(Int(newMs)) ms, old \(Int(oldMs)) ms")
        }
    }
}
