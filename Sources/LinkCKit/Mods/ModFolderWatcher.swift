import CoreServices
import Foundation

/// Watches a folder tree for changes. `stop()` ends it.
public protocol ModFolderWatching: AnyObject {
    func stop()
}

/// Which changed paths are worth the host looking at. FSEvents reports everything under a folder; most of
/// it is no business of a mod.
public struct ModWatchFilter: Sendable {
    private enum Rule: Sendable {
        /// A folder of mod folders: anything in a mod, except what linkC itself or a tool writes there.
        case mods
        /// A project folder, watched only to see its `.linkc/mods` folder appear.
        case projectRoot
        /// A folder a mod watches with `$.fs.watch`: everything in it, except what a tool churns.
        case inside
    }

    private let root: String
    private let rule: Rule

    /// A mods folder (`~/Library/Application Support/linkC/mods`, `<project>/.linkc/mods`). Hidden files, a
    /// Claude Code mod's `.claude-plugin` folder (its engine writes there while it runs) and `node_modules`
    /// are not linkC mods' files: what `ModCode` leaves out of a mod's code.
    public static func mods(in folder: URL) -> ModWatchFilter { ModWatchFilter(root: folder.path, rule: .mods) }

    /// A project folder that has no `.linkc/mods` yet: only `.linkc` and what is in `.linkc/mods` matter.
    /// The rest of `.linkc` (the inbox, the board) is written all the time.
    public static func projectRoot(_ folder: URL) -> ModWatchFilter { ModWatchFilter(root: folder.path, rule: .projectRoot) }

    /// A folder a mod asked to watch. `.git` and `node_modules` below it are not the mod's business.
    public static func inside(_ folder: URL) -> ModWatchFilter { ModWatchFilter(root: folder.path, rule: .inside) }

    public func isRelevant(_ path: String) -> Bool {
        let resolved = path.hasPrefix("/private/") && !root.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        guard resolved == root || resolved.hasPrefix(root + "/") else { return false }
        let below = resolved.dropFirst(root.count).split(separator: "/")
        switch rule {
        case .mods:
            return !ModCode.isExcluded(path: resolved.dropFirst(root.count))
        case .projectRoot:
            return below.first == ".linkc" && (below.count == 1 || below[1] == "mods")
        case .inside:
            return !below.contains { $0 == ".git" || $0 == "node_modules" }
        }
    }
}

/// An `FSEvents` watch on a folder and everything under it, for hot reload. `onChange` runs on the
/// watcher's own queue, once per burst of changes that `filter` finds relevant, and says nothing about what
/// changed: the host looks.
public final class FSEventsFolderWatcher: ModFolderWatching, @unchecked Sendable {
    /// What the C callback reaches through the stream's context.
    private final class Callback {
        let filter: ModWatchFilter
        let onChange: @Sendable () -> Void
        init(filter: ModWatchFilter, onChange: @escaping @Sendable () -> Void) {
            self.filter = filter
            self.onChange = onChange
        }
    }

    private var stream: FSEventStreamRef?
    /// The queue the stream calls back on. Ending the stream on it means no callback is running while the
    /// stream, and the context it keeps alive, are let go.
    private let queue = DispatchQueue(label: "linkC.mod-watcher")

    public init(directory: URL, filter: ModWatchFilter, onChange: @escaping @Sendable () -> Void) throws {
        let callback = Callback(filter: filter, onChange: onChange)
        // The stream retains its `info` through these two when it copies the context, and lets go of it
        // when the stream is released: nothing here has to balance a retain by hand.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Callback>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Callback>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, count, paths, _, _ in
                guard let info else { return }
                let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
                let changed = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                if changed.prefix(count).contains(where: callback.filter.isRelevant) { callback.onChange() }
            },
            &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            // The host waits out its own delay after the last event; this only batches a burst.
            0.05, flags) else {
            throw ModFailure(message: "can't watch \(directory.path)")
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            throw ModFailure(message: "can't watch \(directory.path)")
        }
    }

    /// Ends the watch. When this returns no change will be reported any more. The watcher's own queue
    /// only filters paths and hands off to the host, so waiting for it cannot stall.
    public func stop() {
        guard let stream else { return }
        self.stream = nil
        queue.sync {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    deinit { stop() }
}
