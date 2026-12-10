import CoreServices
import Foundation

/// Calls `onChange` (on the main actor) when the entries of one local folder change: files
/// added, removed, renamed or written. Changes inside subfolders are ignored, so watching a
/// large tree's root costs nothing extra. Events are coalesced over `latency` seconds.
@MainActor
final class DirectoryWatcher {
    /// The folder as the pane shows it.
    let path: String
    /// The same folder with symlinks resolved (`/tmp` → `/private/tmp`), as FSEvents reports it.
    private let realPath: String
    private let onChange: @MainActor () -> Void
    nonisolated(unsafe) private var stream: FSEventStreamRef?

    /// The stream holds this box, not the watcher, so a callback already queued when the
    /// watcher goes away finds `nil` instead of a freed object.
    private final class Box { weak var watcher: DirectoryWatcher? }

    init?(path: String, latency: TimeInterval = 0.3, onChange: @escaping @MainActor () -> Void) {
        self.path = PathUtil.normalize(path)
        guard let rp = realpath(path, nil) else { return nil }
        realPath = PathUtil.normalize(String(cString: rp))
        free(rp)
        self.onChange = onChange

        let box = Box()
        var ctx = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(box).toOpaque(), retain: nil,
            release: { info in if let info { Unmanaged<Box>.fromOpaque(info).release() } },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let list = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            let flagList = Array(UnsafeBufferPointer(start: flags, count: count))
            MainActor.assumeIsolated { box.watcher?.handle(list, flagList) }
        }
        let createFlags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagNoDefer
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [realPath] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                          FSEventStreamCreateFlags(createFlags)) else {
            Unmanaged<Box>.fromOpaque(ctx.info!).release()
            return nil
        }
        stream = s
        box.watcher = self
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
    }

    deinit {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
    }

    private func handle(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
        let relevant = zip(paths, flags).contains { p, f in
            f & rescan != 0 || PathUtil.normalize(p) == realPath
        }
        if relevant { onChange() }
    }
}
