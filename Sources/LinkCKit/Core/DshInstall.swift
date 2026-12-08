import Foundation

/// DeepSeek Harness's own CLI (`dsh`, from `npm i -g @deepseek-ai/dsh`). linkC does not install it:
/// the user does, and keeps its OpenRouter key in dsh's own files. A dsh session runs linkC's REPL
/// (`DshCommand`), which runs `dsh` once per message, so "installed" means `dsh` resolves.
public enum DshInstall {
    public static let binaryName = "dsh"

    /// How the user installs it.
    public static let installCommand = "npm i -g @deepseek-ai/dsh"

    /// Where to look, in order: the directories of `path`, then the folders a Finder-launched app's
    /// `PATH` lacks and a node install puts a global bin in, each once. A relative `path` entry is
    /// skipped: it names a folder of whatever directory the process runs in, which a repository
    /// could fill.
    public static func searchDirectories(path: String?, home: String) -> [String] {
        let onPath = (path ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let usual = [
            "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.npm-global/bin",
            home + "/.volta/bin", home + "/.bun/bin",
        ]
        var directories: [String] = []
        for directory in onPath + usual where !directories.contains(directory) {
            directories.append(directory)
        }
        return directories
    }

    /// The first `dsh` in `directories` that `isExecutable` accepts, or nil.
    public static func resolve(in directories: [String], isExecutable: (String) -> Bool) -> String? {
        directories.map { "\($0)/\(binaryName)" }.first(where: isExecutable)
    }

    /// The `dsh` this process can run, found the way linkC finds the other CLIs.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default
    ) -> String? {
        resolve(in: searchDirectories(path: environment["PATH"], home: home),
                isExecutable: fileManager.isExecutableFile(atPath:))
    }
}
