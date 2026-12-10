import Foundation
@testable import DualCommander

/// In-memory provider whose listings can be held until the test releases them, to
/// reproduce slow directories. Each listed path returns one file named after the path.
final class FakeProvider: FileSystemProvider, @unchecked Sendable {
    let endpointID: String
    let title = "Fake"
    let isRemote: Bool
    private let lock = NSLock()
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var _listed: [String] = []
    /// Fixed listings by path; other paths return one file named after the path.
    var listings: [String: [FileItem]] = [:]

    init(endpointID: String = "fake", isRemote: Bool = false) {
        self.endpointID = endpointID
        self.isRemote = isRemote
    }

    var listed: [String] { lock.lock(); defer { lock.unlock() }; return _listed }

    /// Listings of `path` wait until `release(path)`.
    func hold(_ path: String) { lock.lock(); held.insert(path); lock.unlock() }

    func release(_ path: String) {
        lock.lock()
        held.remove(path)
        let w = waiting.removeValue(forKey: path) ?? []
        lock.unlock()
        w.forEach { $0.resume() }
    }

    /// Waits until a listing of `path` has started.
    func waitForListing(_ path: String) async {
        while !listed.contains(path) { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func list(_ path: String) async throws -> [FileItem] {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            _listed.append(path)
            if held.contains(path) { waiting[path, default: []].append(c); lock.unlock() }
            else { lock.unlock(); c.resume() }
        }
        if let fixed = lock.withLock({ listings[path] }) { return fixed }
        let name = "\(endpointID)" + path.replacingOccurrences(of: "/", with: "_")
        return [FileItem(name: name, path: PathUtil.join(path, name), isDirectory: false)]
    }

    func homeDirectory() async throws -> String { "/" }
    func exists(_ path: String) async throws -> Bool { false }
    func makeDirectory(_ path: String) async throws {}
    func rename(_ from: String, to: String) async throws {}
    func copyWithin(_ from: String, to: String) async throws {}
    func delete(_ paths: [String], toTrash: Bool) async throws {}
    func readPrefix(_ path: String, maxBytes: Int) async throws -> (data: Data, truncated: Bool) { (Data(), false) }
    func fileStamp(_ path: String) async throws -> FileStamp { FileStamp(size: 0, mtime: 0) }
    func writeFile(_ path: String, data: Data) async throws {}
    func close() async {}
}
