import Foundation

/// What a process is called where the user reads it. An interpreter's own name says nothing (`node`, `python3.12`), so
/// it goes by the script or module it runs.
enum ProgramName {
    private static let interpreters = ["node", "python", "bun", "deno", "ruby", "perl"]
    /// File names that many programs share: the folder says more.
    private static let common: Set<String> = ["index", "main", "server", "cli", "__main__", "run", "start"]
    private static let folders: Set<String> = ["dist", "build", "bin", "src", "lib", "out"]

    static func isInterpreter(_ command: String) -> Bool {
        let command = command.lowercased()
        return interpreters.contains { command.hasPrefix($0) }
    }

    static func of(_ command: String, arguments: [String]) -> String {
        guard isInterpreter(command) else { return command }
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if argument == "-m", let module = rest.first { return module.split(separator: ".").first.map(String.init) ?? module }
            // Code given on the command line has no name.
            if argument == "-c" || argument == "-e" { return command }
            if argument.hasPrefix("-") { continue }
            return script(argument) ?? command
        }
        return command
    }

    private static func script(_ path: String) -> String? {
        var parts = path.split(separator: "/").map(String.init)
        guard let file = parts.popLast() else { return nil }
        let name = (file as NSString).deletingPathExtension
        guard common.contains(name) else { return name }
        return parts.last { !folders.contains($0) } ?? name
    }
}
