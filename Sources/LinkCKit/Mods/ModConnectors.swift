import AppKit
import Foundation
import UniformTypeIdentifiers

/// What `$.open` asks linkC to open, once the runtime has checked it.
public enum ModOpenTarget: Equatable, Sendable {
    /// An `http` or `https` link, for the default browser.
    case web(URL)
    /// A file or folder inside what `$.fs` reaches, links followed, that opening cannot run.
    case file(URL)
    /// An app, by bundle id.
    case app(bundleID: String)
}

/// The limits on what a mod's connectors may cost.
public struct ModConnectorLimits: Equatable, Sendable {
    /// Seconds a `$.http.fetch` may take, redirects and body included.
    public var fetchTimeout: TimeInterval = 30
    /// The largest response body, and the largest request body, in bytes.
    public var fetchBodyLimit = 5 * 1024 * 1024
    /// Requests one mod may have in flight.
    public var fetchesInFlight = 4
    /// Seconds a program `$.exec` runs may take before it is killed.
    public var execTimeout: TimeInterval = 60
    /// The most output kept of each stream, in bytes: a program that writes more is killed.
    public var execOutputLimit = 2 * 1024 * 1024
    /// Programs one mod may have running.
    public var execsAtOnce = 2

    public init() {}
}

/// A request `$.http.fetch` makes, after the runtime has checked it.
public struct ModHTTPRequest: Equatable, Sendable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data?

    public init(url: URL, method: String, headers: [String: String], body: Data?) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
    }
}

/// What came back: the status, the headers (names in lowercase) and the body.
public struct ModHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// The network as `$.http.fetch` reaches it. The runtime has checked the request against the mod's hosts; the
/// transport holds every redirect to `allowRedirect`, the time and size limits, and sends no credential of
/// linkC's or the system's. It throws a `ModFailure` that says what went wrong, and stops when its task is
/// cancelled.
public protocol ModHTTPTransport: Sendable {
    func send(_ request: ModHTTPRequest, limits: ModConnectorLimits, allowRedirect: @escaping @Sendable (URL) -> Bool) async throws -> ModHTTPResponse
}

/// How a program `$.exec` ran ended: its exit code and what it wrote.
public struct ModExecResult: Equatable, Sendable {
    public let code: Int32
    public let stdout: Data
    public let stderr: Data

    public init(code: Int32, stdout: Data, stderr: Data) {
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Starts the programs `$.exec` runs: `executable` (an absolute path) with `arguments` as its argv, never
/// through a shell, in `folder`, with `path` as its `PATH` when given and nothing else of the mod's in its
/// environment. It kills the program at the time limit or when its output passes the limit, throwing a
/// `ModFailure` that says so, and kills it when its task is cancelled.
public protocol ModProcessLauncher: Sendable {
    func run(_ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits) async throws -> ModExecResult
}

/// What a mod's connectors reach, as linkC reaches it: the workspace, the network and the programs on this
/// Mac. Tests hand the host their own.
public struct ModConnectors: Sendable {
    public var open: @MainActor (ModOpenTarget) throws -> Void
    public var http: any ModHTTPTransport
    public var exec: any ModProcessLauncher
    /// The `PATH` of the user's login shell: where a bare `exec` command is found.
    public var loginPath: @Sendable () async throws -> String
    public var limits: ModConnectorLimits

    public init(
        open: @escaping @MainActor (ModOpenTarget) throws -> Void, http: any ModHTTPTransport, exec: any ModProcessLauncher,
        loginPath: @escaping @Sendable () async throws -> String, limits: ModConnectorLimits = ModConnectorLimits()
    ) {
        self.open = open
        self.http = http
        self.exec = exec
        self.loginPath = loginPath
        self.limits = limits
    }

    public static var live: ModConnectors {
        ModConnectors(open: openInWorkspace, http: URLSessionModTransport(), exec: LiveModProcessLauncher(), loginPath: LoginShellPath.read)
    }

    /// Opens a checked target with `NSWorkspace`. A target the workspace cannot open throws.
    @MainActor
    static func openInWorkspace(_ target: ModOpenTarget) throws {
        let workspace = NSWorkspace.shared
        switch target {
        case .web(let url), .file(let url):
            guard workspace.open(url) else { throw ModFailure(message: "macOS could not open \(url.absoluteString)") }
        case .app(let bundleID):
            guard let app = workspace.urlForApplication(withBundleIdentifier: bundleID) else {
                throw ModFailure(message: #"no app has the bundle id "\#(bundleID)""#)
            }
            guard workspace.open(app) else { throw ModFailure(message: "macOS could not open \(app.path)") }
        }
    }
}

/// The checks `$.open` makes before anything is opened.
enum ModOpenRules {
    /// `com.apple.iCal`: two or more parts of letters, digits and dashes, joined by dots.
    static func isValidBundleID(_ id: String) -> Bool {
        id.count <= 255 && id.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z"#, options: .regularExpression) != nil
    }

    /// The scheme a target starts with (`https` in `https://x`), lowercased, or nil for a path.
    static func scheme(of target: String) -> String? {
        guard let match = target.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) else { return nil }
        return target[match].dropLast().lowercased()
    }

    /// Extensions macOS runs, installs, or follows elsewhere when such a file is opened.
    static let runnableExtensions: Set<String> = [
        "action", "app", "applescript", "bundle", "command", "configprofile", "definition", "dmg", "fileloc", "inetloc", "jar",
        "kext", "mobileconfig", "mpkg", "osax", "pkg", "plugin", "prefpane", "qlgenerator", "saver", "scpt", "scptd", "service",
        "shortcut", "terminal", "tool", "url", "webloc", "wflow", "workflow", "xpc",
    ]

    /// Types whose files run, install or lead elsewhere when opened.
    static let runnableTypes: [UTType] = [
        .executable, .script, .shellScript, .application, .applicationBundle, .unixExecutable, .package, .bundle,
        .pluginBundle, .systemPreferencesPane, .internetLocation, .urlBookmarkData,
    ]

    /// Whether opening the file or folder at `url` (links followed already) could run code: an app or other
    /// bundle, a script, a program, an installer, a link file, or anything the user may execute.
    static func couldRun(_ url: URL, isFolder: Bool) -> Bool {
        let ext = url.pathExtension.lowercased()
        if runnableExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext), !ext.isEmpty, runnableTypes.contains(where: type.conforms(to:)) { return true }
        if isFolder { return NSWorkspace.shared.isFilePackage(atPath: url.path) }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// Whether a file is a kind linkC opens: no extension (opened as text), or content macOS shows (text,
    /// pictures, sound, video, documents).
    static func isOpenableContent(_ url: URL) -> Bool {
        let ext = url.pathExtension
        guard !ext.isEmpty else { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .content)
    }
}
