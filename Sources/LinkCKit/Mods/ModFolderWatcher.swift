import CoreServices
import Foundation

/// Watches a folder tree for changes. `stop()` ends it.
public protocol ModFolderWatching: AnyObject {
    func stop()
}

/// An `FSEvents` watch on a folder and everything under it, for hot reload. `onChange` runs on the
/// watcher's own queue, once per burst of changes, and says nothing about what changed: the host looks.
public final class FSEventsFolderWatcher: ModFolderWatching, @unchecked Sendable {
    /// Where the C callback finds `onChange`.
    private final class Callback {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    }

    private var stream: FSEventStreamRef?
    private let callback: Unmanaged<Callback>

    public init(directory: URL, onChange: @escaping @Sendable () -> Void) throws {
        callback = Unmanaged.passRetained(Callback(onChange))
        var context = FSEventStreamContext(
            version: 0, info: callback.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                guard let info else { return }
                Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().onChange()
            },
            &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            // The host waits out its own delay after the last event; this only batches a burst.
            0.05, flags) else {
            callback.release()
            throw ModFailure(message: "can't watch \(directory.path)")
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "linkC.mod-watcher"))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            callback.release()
            throw ModFailure(message: "can't watch \(directory.path)")
        }
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        callback.release()
    }

    deinit { stop() }
}
