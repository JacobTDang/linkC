import Foundation

/// `linkc mod new <name> [--repo]` and `linkc mod check [path]`: the tools for writing a linkC mod. Parsing
/// and running are here, with the folders passed in; the executable only reads the arguments and prints.
public enum ModCommand {
    public static let usage = """
        Usage: linkc mod new <name> [--repo]
               linkc mod check [path]

        Tools for writing a linkC mod.
          new <name>     make a mod folder with mod.json, an index.ts that shows one tab, linkc.d.ts (the
                         types of the `$` API) and a tsconfig.json. It goes in
                         ~/Library/Application Support/linkC/mods/<name>, where it runs for every project;
                         with --repo, in <this git repo>/.linkc/mods/<name> (this folder if it is not in a
                         repo), where it runs only for that project, once its owner trusts it.
          check [path]   load the mod in <path> (default: this folder) the way linkC does, with every
                         permission it declares granted: run its register and draw every tab, section and
                         widget once. Prints "ok <name> <version>: ..." and exits 0, or prints each error with
                         its file and line and exits 1. It never touches linkC's own data or asks about trust.
          -h, --help     show this help
        """

    public enum Parsed: Equatable, Sendable {
        case help
        case new(name: String, repo: Bool)
        case check(path: String?)
    }

    public struct UsageError: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// What a run says and how it ends: the output goes to stdout when `status` is 0, else to stderr.
    public struct Outcome: Equatable, Sendable {
        public let status: Int32
        public let output: String
    }

    /// `arguments` are the ones after `mod`.
    public static func parse(_ arguments: [String]) throws -> Parsed {
        guard let command = arguments.first else { throw UsageError(description: "needs a command: new or check") }
        if ["--help", "-h", "help"].contains(command) { return .help }
        guard command == "new" || command == "check" else {
            throw UsageError(description: #"unknown command "\#(command)": use new or check"#)
        }
        var positional: [String] = []
        var repo = false
        for argument in arguments.dropFirst() {
            switch argument {
            case "--help", "-h": return .help
            case "--repo" where command == "new": repo = true
            default:
                if argument.hasPrefix("-") { throw UsageError(description: "unknown option \(argument)") }
                positional.append(argument)
            }
        }
        if positional.count > 1 { throw UsageError(description: #"unexpected argument "\#(positional[1])""#) }
        if command == "check" { return .check(path: positional.first) }
        guard let name = positional.first else { throw UsageError(description: "new needs a name") }
        return .new(name: name, repo: repo)
    }

    @MainActor
    public static func run(_ parsed: Parsed, currentDirectory: String, userMods: URL = ModLoader.defaultUserModsDirectory) async -> Outcome {
        switch parsed {
        case .help:
            return Outcome(status: 0, output: usage)
        case .new(let name, let repo):
            do {
                let folder = try ModScaffold.create(name: name, repo: repo, currentDirectory: currentDirectory, userMods: userMods)
                let next = repo
                    ? "Edit index.ts, then run `linkc mod check` in that folder. linkC asks you to trust a repo mod before it runs, and again after each change to its code."
                    : "Edit index.ts: linkC loads the mod when you save it. To check it without linkC, run `linkc mod check` in that folder."
                return Outcome(status: 0, output: "\(folder.path)\n\(next)")
            } catch let refusal as ModScaffold.Refusal {
                return Outcome(status: 1, output: "linkc mod new: \(refusal)")
            } catch {
                return Outcome(status: 1, output: "linkc mod new: \(error)")
            }
        case .check(let path):
            let given = path ?? "."
            let absolute = given.hasPrefix("/") ? given : (currentDirectory as NSString).appendingPathComponent(given)
            let report = await ModCheck.run(folder: URL(fileURLWithPath: absolute))
            if let summary = report.summary { return Outcome(status: 0, output: summary) }
            return Outcome(status: 1, output: report.errors.joined(separator: "\n"))
        }
    }

    /// `linkc mod ...` as the process runs it. `arguments` are the ones after `mod`. Returns the exit status.
    @MainActor
    public static func main(arguments: [String]) async -> Int32 {
        let parsed: Parsed
        do {
            parsed = try parse(arguments)
        } catch {
            FileHandle.standardError.write(Data("linkc mod: \(error)\n\n\(usage)\n".utf8))
            return 2
        }
        let outcome = await run(parsed, currentDirectory: FileManager.default.currentDirectoryPath)
        let stream = outcome.status == 0 ? FileHandle.standardOutput : FileHandle.standardError
        stream.write(Data((outcome.output + "\n").utf8))
        return outcome.status
    }
}
