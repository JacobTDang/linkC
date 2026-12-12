import Foundation

/// linkC's bundled command line tool, `linkc-cli`: the one program a dsh terminal runs (`linkc-cli dsh`).
///
/// A Mac's disk ignores case, and the bundle holds `linkC` (the app) beside `linkc-cli` and `linkc-mcp`.
/// A link to `.../MacOS/linkc` therefore opens the app: each dsh tab then started a whole linkC, which
/// restored every session, dsh ones included, until the Mac ran out of processes. So a path is accepted
/// only when, links followed, the file it names on disk is called exactly `linkc-cli` and is not the
/// running program. Nothing else is ever run in its place.
public enum LinkCCLI {
    public static let binaryName = "linkc-cli"

    /// Where to look, in order: the CLI beside the running program (inside the running app's own bundle,
    /// or beside `linkc-mcp`), then the `~/.local/bin/linkc` link build-app.sh makes, then the installed
    /// app's. Each path once.
    public static func candidates(ownExecutable: URL?, home: String) -> [String] {
        var paths: [String] = []
        if let ownExecutable {
            paths.append(ownExecutable.resolvingSymlinksInPath().deletingLastPathComponent()
                .appendingPathComponent(binaryName).path)
        }
        for path in [home + "/.local/bin/linkc", "/Applications/linkC.app/Contents/MacOS/\(binaryName)"]
        where !paths.contains(path) {
            paths.append(path)
        }
        return paths
    }

    /// The real file `path` leads to, when it is linkC's program `named` (its CLI unless said otherwise);
    /// otherwise throws, saying what it leads to. `ownExecutable` is the running program, which is never
    /// accepted whatever its name.
    public static func validate(_ path: String, named name: String = binaryName, ownExecutable: String?,
                                fileManager: FileManager = .default) throws -> String {
        // `resolvingSymlinksInPath` gives the name as the disk stores it: a link to `MacOS/linkc` comes
        // back as `MacOS/linkC`.
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard fileManager.fileExists(atPath: real) else {
            throw LinkCError.process("\(path) does not exist")
        }
        guard (real as NSString).lastPathComponent == name else {
            throw LinkCError.process(
                "\(path) leads to \(real), not \(name): running it could start another copy of linkC")
        }
        guard fileManager.isExecutableFile(atPath: real) else {
            throw LinkCError.process("\(path) leads to \(real), which is not executable")
        }
        if let refusal = SelfLaunch.refusal(executable: real, ownExecutable: ownExecutable) {
            throw LinkCError.process(refusal)
        }
        return real
    }

    /// The first candidate that is linkC's CLI, as its real file. A candidate that exists but is not is
    /// logged and passed over; with none left the launch is refused, naming each one that was turned down.
    public static func resolve(candidates: [String], ownExecutable: String?, fileManager: FileManager = .default) throws -> String {
        var refused: [String] = []
        for path in candidates {
            // A missing candidate is only not installed there; a broken link is reported.
            let isLink = (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil
            guard isLink || fileManager.fileExists(atPath: path) else { continue }
            do {
                return try validate(path, ownExecutable: ownExecutable, fileManager: fileManager)
            } catch LinkCError.process(let reason) {
                NSLog("[linkC] not running %@ for DeepSeek: %@", path, reason)
                refused.append(reason)
            }
        }
        let looked = candidates.joined(separator: ", ")
        guard refused.isEmpty else {
            throw LinkCError.process(
                "DeepSeek needs linkC's \(binaryName), and none was usable (looked in \(looked)): "
                + refused.joined(separator: "; "))
        }
        throw LinkCError.process("DeepSeek needs linkC's \(binaryName), and none was found (looked in \(looked))")
    }
}

/// Neither the running program nor linkC's app is ever started as a subprocess: another linkC would
/// restore every session into more terminals.
public enum SelfLaunch {
    /// Why `executable` must not run, or nil: it is `ownExecutable` (the running program), or the executable
    /// of an app whose bundle id is linkC's. Links are followed; files are compared by device and inode, so
    /// a hard link, or a link whose name differs only in case, is caught too.
    public static func refusal(executable: String, ownExecutable: String? = Bundle.main.executablePath) -> String? {
        guard let target = identity(of: executable) else { return nil }
        if let ownExecutable, identity(of: ownExecutable) == target {
            return "\(executable) is linkC itself (\(ownExecutable)): starting it would start another copy of linkC"
        }
        if let app = linkCApp(running: executable, target: target) {
            return "\(executable) is linkC's app (\(app)): starting it would start another copy of linkC"
        }
        return nil
    }

    /// The app folder when `executable`, links followed, is the main executable of an app with linkC's
    /// bundle id. Its Info.plist is read from disk each time: `Bundle` caches.
    private static func linkCApp(running executable: String, target: Identity) -> String? {
        let macOS = URL(fileURLWithPath: executable).resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
              info["CFBundleIdentifier"] as? String == AppInstanceGuard.bundleIdentifier,
              let main = info["CFBundleExecutable"] as? String,
              identity(of: macOS.appendingPathComponent(main).path) == target
        else { return nil }
        return contents.deletingLastPathComponent().path
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    /// `stat` follows links.
    private static func identity(of path: String) -> Identity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }
}
