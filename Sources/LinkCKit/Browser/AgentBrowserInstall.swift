import Foundation

/// Where `agent-browser` is installed: the Browser tab needs it, as every agent's `linkc-browser`
/// server runs it.
public enum AgentBrowserInstall {
    public static let name = "agent-browser"

    /// The first executable `agent-browser` in the folders of `path` (a `PATH` value); nil when none has one.
    public static func locate(inPath path: String, fileManager: FileManager = .default) -> String? {
        path.split(separator: ":").lazy
            .map { ($0 as NSString).appendingPathComponent(name) }
            .first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// `agent-browser` on the user's login-shell `PATH`, the one their agents' terminals get. Throws
    /// when the login shell cannot be asked.
    public static func locateOnLoginShell() async throws -> String? {
        locate(inPath: try await LoginShellPath.read())
    }
}
