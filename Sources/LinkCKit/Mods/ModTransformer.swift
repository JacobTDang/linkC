import Foundation
import JavaScriptCore

/// Strips a mod's TypeScript with the vendored Sucrase (`Resources/sucrase.js`) and turns its
/// `import`/`export` into CommonJS for the mod's own loader.
///
/// Sucrase runs in a context of its own, in a `JSVirtualMachine` of its own: no mod can reach it, and
/// the mods' 250 ms limit, which belongs to their machine, never cuts a transform short. Sucrase keeps
/// every line where it was, so a line in an error is a line in the mod's source.
///
/// It has a thread of its own too: the mods that load ask it from theirs, one at a time.
public final class ModTransformer: Sendable {
    /// Safe to hand between threads, though not marked so: the transformer uses it only on `thread`.
    private struct Sucrase: @unchecked Sendable {
        let context: JSContext
        let transform: JSValue
    }

    private let thread = ModThread(name: "linkC mod transform")
    private let sucrase: Sucrase

    /// The marker the bundle's missing-file and broken-file failures start with.
    static let startFailure = "the TypeScript transform could not start"

    public init(sucraseSource: String) throws {
        sucrase = try thread.sync { try Self.load(sucraseSource) }
    }

    private static func load(_ sucraseSource: String) throws -> Sucrase {
        guard let context = JSContext() else { throw ModFailure(message: "\(startFailure): no JavaScript context") }
        context.evaluateScript(sucraseSource, withSourceURL: URL(string: "sucrase.js"))
        if let exception = context.exception {
            throw ModFailure(message: "\(startFailure): \(exception.toString() ?? "unknown error")")
        }
        guard let transform = context.objectForKeyedSubscript("sucrase")?.objectForKeyedSubscript("transform"),
              transform.isObject else {
            throw ModFailure(message: "\(startFailure): the bundle does not define sucrase.transform")
        }
        return Sucrase(context: context, transform: transform)
    }

    /// The transformer over the Sucrase this build of linkC ships.
    public static func bundled() throws -> ModTransformer {
        try ModTransformer(sucraseSource: ModResources.sucraseSource())
    }

    /// `source` as plain CommonJS JavaScript. `file` is the path inside the mod folder, for errors.
    public func transform(_ source: String, file: String) throws -> String {
        let sucrase = sucrase
        return try thread.sync { try Self.transform(source, file: file, with: sucrase) }
    }

    private static func transform(_ source: String, file: String, with sucrase: Sucrase) throws -> String {
        let options: [String: Any] = [
            "transforms": ["typescript", "imports"],
            // JavaScriptCore runs modern syntax as it is.
            "disableESTransforms": true,
            "filePath": file,
        ]
        let result = sucrase.transform.call(withArguments: [source, options])
        if let exception = sucrase.context.exception {
            sucrase.context.exception = nil
            throw failure(from: exception, file: file)
        }
        guard let code = result?.forProperty("code")?.toString(), result?.forProperty("code")?.isString == true else {
            throw ModFailure(message: "the TypeScript transform returned no code", file: file)
        }
        return code
    }

    /// Sucrase's error: its message reads "Error transforming <file>: <what> (<line>:<column>)", and the
    /// position is also in `loc`.
    private static func failure(from exception: JSValue, file: String) -> ModFailure {
        var message = exception.forProperty("message")?.toString() ?? exception.toString() ?? "unknown error"
        let prefix = "Error transforming \(file): "
        if message.hasPrefix(prefix) { message.removeFirst(prefix.count) }
        var line: Int?
        if let loc = exception.forProperty("loc"), loc.isObject, let found = loc.forProperty("line"), found.isNumber {
            line = Int(found.toInt32())
            if let open = message.range(of: " (", options: .backwards), message.hasSuffix(")") {
                message.removeSubrange(open.lowerBound...)
            }
        }
        return ModFailure(message: message, file: file, line: line)
    }
}

/// Finds the files linkC ships beside its code.
enum ModResources {
    static let bundleName = "linkC_LinkCKit.bundle"

    /// Why a shipped file could not be read: not in the app, or unreadable.
    struct Problem: Error {
        let message: String
    }

    /// `sucrase.js` from the resource bundle SwiftPM builds for LinkCKit (see `text(of:)`).
    static func sucraseSource() throws -> String {
        do {
            return try text(of: "sucrase.js")
        } catch let problem as Problem {
            throw ModFailure(message: "\(ModTransformer.startFailure): \(problem.message)")
        }
    }

    /// `linkc.d.ts`, the types of `$`: what `linkc mod new` writes into a new mod.
    static func linkcTypes() throws -> String {
        do {
            return try text(of: "linkc.d.ts")
        } catch let problem as Problem {
            throw ModFailure(message: problem.message)
        }
    }

    /// Where `Bundle.main` says its resources are.
    static var mainBundleFolders: [URL] {
        [Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap { $0 }
    }

    /// The file `name` of the resource bundle SwiftPM builds for LinkCKit. In the app that bundle sits in
    /// `Contents/Resources` (`build-app.sh` puts it there). It is looked for by hand because SwiftPM's
    /// own `Bundle.module` checks only the app's root folder and the build machine's path, and
    /// crashes when it finds neither.
    ///
    /// `executable` is the program that is running. The command line tool is run through a link to the one in
    /// the app (`~/.local/bin/linkc`), and `Bundle.main` then takes the folder of the link for its own: the
    /// real file's folders are looked in first, and `main` (the folders `Bundle.main` names) after, so a bundle
    /// left beside the link does not hide the app's.
    static func text(of name: String, executable: URL? = Bundle.main.executableURL, main: [URL] = mainBundleFolders) throws -> String {
        var folders: [URL] = []
        if let real = executable?.resolvingSymlinksInPath() {
            let beside = real.deletingLastPathComponent()
            // `linkC.app/Contents/MacOS/linkc-cli` has its resources in `linkC.app/Contents/Resources`; a CLI
            // built by SwiftPM has the bundle beside it.
            folders.append(beside.deletingLastPathComponent().appendingPathComponent("Resources", isDirectory: true))
            folders.append(beside)
        }
        folders.append(contentsOf: main)
        #if DEBUG
        // A test run, or `swift run`: the bundle sits beside the build products.
        folders.append(Bundle.module.bundleURL.deletingLastPathComponent())
        #endif
        var searched: [String] = []
        for folder in folders {
            let file = folder.appendingPathComponent(bundleName).appendingPathComponent(name)
            guard !searched.contains(file.path) else { continue }
            searched.append(file.path)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                return try String(contentsOf: file, encoding: .utf8)
            } catch {
                throw Problem(message: "\(file.path) is unreadable: \(error.localizedDescription)")
            }
        }
        throw Problem(message: "\(name) is not in the app (looked in \(searched.joined(separator: ", ")))")
    }
}
