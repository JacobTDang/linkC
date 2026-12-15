import Foundation

/// The parts of the macOS workspace `$.open` uses. linkC's app hands in the real one. LinkCKit is also built
/// into the command line and the tool server, which never open an app, so it holds no way to open anything.
@MainActor
public protocol ModWorkspace: Sendable {
    /// Whether macOS shows the folder at `url` as one file (an app, a bundle, a package).
    func isPackage(_ url: URL) -> Bool
    /// Where the app with this bundle id is, or nil when no app has it.
    func app(bundleID: String) -> URL?
    /// The app that opens `url` by default, or nil when none does.
    func handler(for url: URL) -> URL?
    /// Opens `url` with the app at `app`, or the app itself when `url` is nil. The app was checked: open it and
    /// no other.
    func open(_ url: URL?, with app: URL) throws
}

/// The workspace of a linkC that opens nothing: the command line and the tool server. Every folder counts as a
/// package, so nothing could run, and every open throws.
public struct UnavailableModWorkspace: ModWorkspace {
    public init() {}

    public func isPackage(_ url: URL) -> Bool { true }
    public func app(bundleID: String) -> URL? { nil }
    public func handler(for url: URL) -> URL? { nil }
    public func open(_ url: URL?, with app: URL) throws {
        throw ModFailure(message: "this linkC opens nothing: only the linkC app opens links, files and apps")
    }
}

/// The folders an app `$.open` starts may be in: where macOS and the user install apps. An app anywhere else (a
/// repo, Downloads, a temporary folder) could be the repo's own code, so it is never started.
public struct ModAppRoots: Equatable, Sendable {
    public let folders: [String]

    public init(home: URL) {
        folders = [
            "/Applications", "/System/Applications", home.appendingPathComponent("Applications").path, "/System/Library/CoreServices",
            // /Applications/Safari.app is a link to here: the sealed system volume that holds Safari.
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
        ]
    }

    public static var standard: ModAppRoots { ModAppRoots(home: FileManager.default.homeDirectoryForCurrentUser) }

    /// How the trust prompt and the errors name the folders.
    static let said = "/Applications, /System/Applications, ~/Applications or /System/Library/CoreServices"

    /// Whether the app at `app`, links followed, is inside one of the folders.
    public func allows(_ app: URL) -> Bool {
        guard app.isFileURL else { return false }
        let real = app.standardizedFileURL.resolvingSymlinksInPath().path
        return folders.contains { folder in
            let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
            return real.hasPrefix(root + "/")
        }
    }
}

/// Opens what `$.open` asked for, once the runtime has checked it: the app that will open it is found, it must
/// be in one of `roots`, and that app, no other, opens it.
@MainActor
enum ModOpener {
    static func open(_ target: ModOpenTarget, workspace: any ModWorkspace, roots: ModAppRoots) throws {
        switch target {
        case .app(let bundleID):
            guard let app = workspace.app(bundleID: bundleID) else {
                throw ModFailure(message: #"no app has the bundle id "\#(bundleID)""#)
            }
            guard roots.allows(app) else {
                throw ModFailure(message: #"the app "\#(bundleID)" is not opened: it is not in \#(ModAppRoots.said) but at \#(app.path)"#)
            }
            try workspace.open(nil, with: app)
        case .web(let url), .file(let url):
            let said = url.isFileURL ? url.path : url.absoluteString
            guard let app = workspace.handler(for: url) else { throw ModFailure(message: #"no app opens "\#(said)""#) }
            guard roots.allows(app) else {
                throw ModFailure(
                    message: #"not opened: the app that opens it is not in \#(ModAppRoots.said) but at \#(app.path) ("\#(said)")"#)
            }
            try workspace.open(url, with: app)
        }
    }
}
