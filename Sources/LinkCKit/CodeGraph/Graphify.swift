import Foundation

/// Graphify (`graphify`), the local code-graph CLI behind `linkc_code_graph`. linkC does not install
/// it: the user does, with `installCommand`.
public enum Graphify {
    public static let binaryName = "graphify"

    /// How the user installs it; it lands in `~/.local/bin`.
    public static let installCommand = #"uv tool install "graphifyy[mcp]""#

    /// Where to look, in order: the directories of `path`, then the user bin directories a
    /// Finder-launched app's `PATH` lacks, each once. A relative `path` entry is skipped: it names
    /// a folder of whatever directory the process runs in, which a repository could fill.
    public static func searchDirectories(path: String?, home: String) -> [String] {
        let onPath = (path ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        var directories: [String] = []
        for directory in onPath + [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        where !directories.contains(directory) {
            directories.append(directory)
        }
        return directories
    }

    /// The first `graphify` in `directories` that `isExecutable` accepts, or nil.
    public static func resolve(in directories: [String], isExecutable: (String) -> Bool) -> String? {
        directories.map { "\($0)/\(binaryName)" }.first(where: isExecutable)
    }

    /// The `graphify` this process can run, found the way linkC finds the other CLIs.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default
    ) -> String? {
        resolve(in: searchDirectories(path: environment["PATH"], home: home), isExecutable: fileManager.isExecutableFile(atPath:))
    }

    /// The line under the Code graph switch in Settings: what it does, and where Graphify is or
    /// how to get it.
    public static func settingsDetail(foundAt path: String?) -> String {
        guard let path else {
            return "Graphify was not found, so agents are not offered the tool. Install it with: \(installCommand)"
        }
        return "Agents ask a local graph of the code where things are and what calls them, instead of reading files. "
            + "Graphify is at \((path as NSString).abbreviatingWithTildeInPath)."
    }
}
