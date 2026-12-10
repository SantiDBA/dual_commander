import Foundation

/// A file open in the F4 editor. The text view owns the live text; this object owns the
/// file's identity (provider, path, encoding, on-disk stamp) and the load/save rules.
@MainActor @Observable
final class EditorDocument: Identifiable {
    enum State: Equatable { case loading, ready, failed(String) }
    enum SaveResult: Equatable { case saved, changedOnDisk, failed(String) }

    let id = UUID()
    let provider: any FileSystemProvider
    let path: String
    let name: String
    private let limit: Int

    private(set) var state: State = .loading
    /// The text as last loaded from disk.
    private(set) var text = ""
    private(set) var format: TextFormat = .utf8(bom: false)
    /// Size and mtime when loaded or last saved; a different value at save time means
    /// someone else changed the file.
    private(set) var stamp: FileStamp?
    private(set) var isDirty = false
    private(set) var isSaving = false
    /// Bumped on every edit, so a save that finishes after more typing leaves the document dirty.
    private var generation = 0

    init(provider: any FileSystemProvider, path: String, limit: Int = FileDocumentLoader.viewerLimit) {
        self.provider = provider
        self.path = path
        self.name = (path as NSString).lastPathComponent
        self.limit = limit
    }

    func markEdited() {
        generation += 1
        isDirty = true
    }

    func load() async {
        do {
            // Stamp before reading: a change during the read then shows up as a conflict.
            let s = try await provider.fileStamp(path)
            let r = try await provider.readPrefix(path, maxBytes: limit)
            guard !r.truncated else {
                let f = ByteCountFormatter()
                state = .failed("\(name) is larger than \(f.string(fromByteCount: Int64(limit))); open it with F3 instead.")
                return
            }
            guard let (t, fmt) = await Task.detached(operation: { TextFormat.decode(r.data) }).value else {
                state = .failed("\(name) is a binary file; open it with F3 instead.")
                return
            }
            text = t
            format = fmt
            stamp = s
            state = .ready
        } catch is CancellationError {
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Writes `newText` in the file's original encoding. Unless `overwrite`, refuses when
    /// the file changed on disk since it was loaded or last saved.
    func save(_ newText: String, overwrite: Bool = false) async -> SaveResult {
        guard state == .ready, !isSaving else { return .failed("The file is not ready to save.") }
        guard let data = format.encode(newText) else {
            return .failed("The text has characters that \(format.displayName) cannot store. Remove them to save.")
        }
        isSaving = true
        defer { isSaving = false }
        let started = generation
        do {
            if !overwrite {
                let current = try? await provider.fileStamp(path)
                if current != stamp { return .changedOnDisk }
            }
            try await provider.writeFile(path, data: data)
            stamp = try? await provider.fileStamp(path)
            text = newText
            if generation == started { isDirty = false }
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
