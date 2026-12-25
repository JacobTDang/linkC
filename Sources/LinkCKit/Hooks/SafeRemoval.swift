import Foundation

/// Whether a shell command that deletes can be accepted without asking: every path it deletes can be worked out from
/// its text, and is something inside a project or a temporary folder.
///
/// It reads a small part of the shell. Whatever it does not follow (a variable that may be empty, a path made by
/// another command, a removal by `find`, `git` or a script) is a no, and the user is asked.
struct SafeRemoval {
    /// Where the command runs; nil when that is not known.
    let cwd: String?
    /// The folders whose contents may go, never the folders themselves.
    private let projects: [String]
    private let temporary: [String]
    private let home: String

    init(cwd: String?, roots: [String], home: String = NSHomeDirectory(), temporary: [String] = Self.temporaryFolders) {
        self.cwd = cwd
        let home = Self.real(home)
        self.home = home
        // A session in the home folder, or above it, has no project to stay inside.
        projects = roots.map(Self.real).filter { $0 != "/" && !(home + "/").hasPrefix($0 + "/") }
        self.temporary = temporary.map(Self.real)
    }

    static let temporaryFolders = ["/tmp", NSTemporaryDirectory()]
    private static let removers: Set<String> = ["rm", "/bin/rm", "rmdir", "/bin/rmdir", "unlink"]
    /// What zsh and bash do themselves, but for what is known to change nothing here: it may set a variable, change the
    /// folder, or run what it is given.
    private static let notFollowed: Set<String> = Set("""
        . alias autoload bg bind bindkey builtin bye caller case chdir compadd comparguments compcall compctl compdescribe compfiles \
        compgen compgroups complete compquote compset comptags comptry compvalues coproc declare disable echotc echoti emulate enable \
        end esac eval exec fc float foreach function functions getln getopts hash integer let limit local log mapfile nocorrect noglob \
        popd private pushln r readarray readonly repeat sched select setopt shopt source suspend trap ttyctl typeset unalias \
        unfunction unhash unlimit unset unsetopt vared zcompile zformat zle zmodload zparseopts zregexparse zstyle
        """.split(separator: " ").map(String.init))
    /// Set, they change how a shell reads the rest.
    private static let readsDifferently: Set<String> = ["IFS", "CDPATH", "cdpath"]
    private static let mostFolders = 16

    func allows(_ command: String) -> Bool {
        guard let script = ShellScript(command) else { return false }
        // Every folder a statement may run in: a `cd` may fail, and one in a subshell ends with it. nil when not known.
        var folders = cwd.map { [$0] }
        var scope = Scope(script: script, home: home)
        var targets: [(path: ShellWord.Resolved, folders: [String]?)] = []
        var rest = ShellScript.characters(of: command)

        for (index, statement) in script.statements.enumerated() {
            guard let word = statement.command, let name = statement.name else {
                if statement.assignments.contains(where: { Self.readsDifferently.contains($0.name) }) { return false }
                scope.assign(statement.assignments, at: index, folders: folders)
                continue
            }
            scope.forget(statement.assignments.map(\.name))
            // `$TOOL x` may be anything; with a slash in it, it is a program, which changes nothing here.
            let isProgram = word.hasSlash || scope.resolve(word, at: index, folders: folders)?.allSatisfy { $0.text.contains("/") } == true
            guard word.literal != nil || isProgram, Self.follows(statement, name: name) else { return false }
            // The next time round, or where the function is called, it is in the folder a later `cd` went to.
            let moves = statement.isRepeated && script.statements[index...].contains { ["cd", "pushd"].contains($0.name) }
            let from = moves ? nil : folders
            switch name {
            case "export":
                scope.assign(statement.arguments.compactMap(\.assignment), at: index, folders: folders)
            case "for":
                scope.loop(over: statement.arguments, at: index, folders: from)
            case "cd", "pushd":
                folders = self.folders(after: statement, at: index, from: folders, in: scope)
            case _ where Self.removers.contains(name):
                let before = statement.isRepeated ? script.statements[...] : script.statements[..<index]
                guard !before.contains(where: Self.putsThingsThere),
                      let paths = removed(by: statement, at: index, from: from, in: scope) else { return false }
                targets += paths.map { ($0, from) }
                for at in word.range { rest[at] = " " }
            default: break
            }
        }
        // A removal anywhere else in the text is one that was not read.
        guard !targets.isEmpty, !PermissionPrompt.deletes(String(rest)) else { return false }
        return targets.allSatisfy { target in
            if target.path.text.hasPrefix("/") { return isInside(target.path, from: "") }
            return target.folders?.allSatisfy { isInside(target.path, from: $0 + "/") } ?? false
        }
    }

    /// Whether what `statement` does to the ones after it is known.
    private static func follows(_ statement: ShellScript.Statement, name: String) -> Bool {
        // `time -p x` leaves its option as the name, and `NAME+=x` and `NAME[0]=x` are no commands.
        if notFollowed.contains(name) || name.hasPrefix("-") { return false }
        // To bash `{cd,x}` is `cd x`.
        if statement.command?.hasBrace == true, name != "}" { return false }
        if case .text(let start, quoted: false)? = statement.command?.pieces.first,
           start.range(of: #"^[A-Za-z_]\w*(\+=|\[)"#, options: .regularExpression) != nil { return false }
        if statement.definesFunction, removers.contains(name) || ["cd", "pushd", "export"].contains(name) { return false }
        let set = statement.assignments.map(\.name)
        if set.contains(where: { readsDifferently.contains($0) && !($0 == "IFS" && name == "read") }) { return false }
        let words = statement.arguments.map(\.literal)
        switch name {
        case "command": return ["-v", "-V"].contains(words.first)
        case "set": return words.allSatisfy { $0?.range(of: "^([-+][euxo]+|pipefail|errexit|nounset|xtrace)$", options: .regularExpression) != nil }
        case "print", "printf": return words.first != .some(nil) && !words.contains { $0?.hasPrefix("-") == true && $0?.contains("v") == true }
        case "for": return !words.prefix { $0 != "in" }.contains { $0.map(readsDifferently.contains) ?? true }
        case "read": return !words.contains(nil) && readsDifferently.isDisjoint(with: statement.namesRead)
        case "wait": return !words.contains { $0?.hasPrefix("-") == true }
        case "export":
            return statement.arguments.allSatisfy { argument in
                if let assignment = argument.assignment { return !readsDifferently.contains(assignment.name) }
                return argument.literal.map { ShellScript.isName($0) || $0 == "-p" } ?? false
            }
        default: return true
        }
    }

    /// Whether it may put a folder that matters, or a way to one, where a removal then finds it.
    private static func putsThingsThere(_ statement: ShellScript.Statement) -> Bool {
        // As another command's words too: `sudo mv`, `git mv`, `xargs mv`.
        let words = statement.words.compactMap { $0.literal?.split(separator: "/").last }
        return words.contains { ["mv", "ln", "--remove-source-files"].contains($0) } || words.first == "git" && words.contains("worktree")
    }

    private func folders(after statement: ShellScript.Statement, at index: Int, from folders: [String]?, in scope: Scope) -> [String]? {
        guard let folders else { return nil }
        // With `-` or no name it goes to one of them, or home.
        let places = statement.arguments.filter { !($0.literal ?? "").hasPrefix("-") }
        guard let place = places.first else { return scope.isHomeKnown ? folders + [home] : nil }
        guard places.count == 1, let paths = scope.resolve(place, at: index, folders: folders),
              !paths.contains(where: { $0.hasGlob || $0.text.contains("..") || statement.isRepeated && !$0.text.hasPrefix("/") }) else { return nil }
        let next = paths.flatMap { path in path.text.hasPrefix("/") ? [path.text] : folders.map { "\($0)/\(path.text)" } }
        let all = Array(Set(folders + next))
        return all.count <= Self.mostFolders ? all : nil
    }

    /// The paths a removal names; nil when one is not certain, or when it names none.
    private func removed(by statement: ShellScript.Statement, at index: Int, from folders: [String]?, in scope: Scope) -> [ShellWord.Resolved]? {
        var paths: [ShellWord.Resolved] = []
        var takesOptions = true
        for argument in statement.arguments {
            if takesOptions, let text = argument.literal, text.hasPrefix("-") {
                // After the first path it is another one.
                guard !text.contains("/") else { return nil }
                if text == "--" { takesOptions = false }
                continue
            }
            guard let named = scope.resolve(argument, at: index, folders: folders) else { return nil }
            paths += named
        }
        return paths.isEmpty ? nil : paths
    }

    // MARK: - Paths

    private func isInside(_ target: ShellWord.Resolved, from folder: String) -> Bool {
        let parts = (folder + target.text).split(separator: "/").map(String.init).filter { $0 != "." }
        guard !target.text.isEmpty, !parts.contains(where: { $0.contains("..") }) else { return false }
        let takesContents = target.text.hasSuffix("/") || target.text.hasSuffix("/.") || target.text == "."
        guard target.hasGlob, let first = parts.firstIndex(where: { $0.contains(where: ShellWord.isGlob) }) else {
            return isInside(parts[...], takesContents: takesContents)
        }
        // What it could match: `build/*` takes all of `build`, `*.log` only files beside it.
        let isNamed = parts[first].replacingOccurrences(of: #"\[[^]]*\]"#, with: "", options: .regularExpression).contains { $0.isLetter || $0.isNumber }
        guard isInside(parts[..<(isNamed ? first + 1 : first)], takesContents: !isNamed) else { return false }
        // What it does match: a checkout, or something behind a link.
        guard let matches = Self.matches(of: "/" + parts.joined(separator: "/")) else { return false }
        return matches.allSatisfy { isInside($0.split(separator: "/").map(String.init)[...], takesContents: takesContents) }
    }

    private func isInside(_ parts: ArraySlice<String>, takesContents: Bool) -> Bool {
        guard let last = parts.last else { return false }
        // A link is deleted itself; its folder, and what a slash after it asks for, are where they lead.
        let path = takesContents ? Self.real("/" + parts.joined(separator: "/"))
            : Self.real("/" + parts.dropLast().joined(separator: "/")) + "/" + last

        // Neither a project, nor a worktree of its repo, nor a folder with one of them in it.
        let kept = projects + projects.flatMap(Self.worktrees)
        guard !kept.contains(where: { ($0 + "/").hasPrefix(path + "/") }) else { return false }
        if let project = projects.first(where: { path.hasPrefix($0 + "/") }) {
            let below = path.dropFirst(project.count).split(separator: "/")
            return !below.contains { $0.lowercased() == ".git" } && !Self.holdsCheckout(path)
        }
        // The CLI keeps every session's files in one folder there; one session's are below it.
        return temporary.contains { path.hasPrefix($0 + "/") }
            && path.range(of: #"/claude-\d+(/s)?$"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Where git made the worktrees of the repo `folder` is in, however deep in it they are.
    private static func worktrees(ofRepoWith folder: String) -> [String] {
        func line(_ path: String) -> String? { (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let files = FileManager.default
        var top = folder
        while !top.isEmpty, !files.fileExists(atPath: top + "/.git") { top = String(top[..<(top.lastIndex(of: "/") ?? top.startIndex)]) }
        var list = top + "/.git/worktrees"
        // In a worktree `.git` is a file that names the worktree's own entry in that list.
        if let link = line(top + "/.git"), link.hasPrefix("gitdir: ") {
            let entry = String(link.dropFirst("gitdir: ".count))
            list = ((entry.hasPrefix("/") ? entry : "\(top)/\(entry)") as NSString).deletingLastPathComponent
        }
        return ((try? files.contentsOfDirectory(atPath: list)) ?? []).compactMap { name in
            line("\(list)/\(name)/gitdir").map { git in
                let git = git.hasPrefix("/") ? git : "\(list)/\(name)/\(git)"
                return real((git as NSString).standardizingPath.replacing(/\/\.git$/, with: ""))
            }
        }
    }

    /// The paths a pattern matches; nil when they are too many to look at, or when it goes any number of folders deep.
    private static func matches(of pattern: String) -> [String]? {
        guard !pattern.contains("**"), !pattern.contains("\\") else { return nil }
        var found = glob_t()
        defer { globfree(&found) }
        let result = glob(pattern, GLOB_NOSORT, nil, &found)
        if result == GLOB_NOMATCH { return [] }
        guard result == 0, found.gl_pathc <= 1000 else { return nil }
        return (0..<Int(found.gl_pathc)).compactMap { found.gl_pathv[$0].map { String(cString: $0) } }
    }

    /// Whether `path` is a checkout of its own, or a folder of them: it may hold work that was never committed.
    private static func holdsCheckout(_ path: String) -> Bool {
        let files = FileManager.default
        if files.fileExists(atPath: path + "/.git") { return true }
        var isFolder: ObjCBool = false
        guard files.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return false }
        // One that cannot be looked into may hold anything.
        guard let inside = try? files.contentsOfDirectory(atPath: path) else { return true }
        return inside.contains { files.fileExists(atPath: "\(path)/\($0)/.git") }
    }

    /// `path`, a whole one, with every link in the part of it that exists followed.
    private static func real(_ path: String) -> String {
        var there = path, missing: [String] = []
        while !there.isEmpty {
            if let found = realpath(there, nil) {
                defer { free(found) }
                let base = String(cString: found)
                return missing.isEmpty ? base : ([base == "/" ? "" : base] + missing.reversed()).joined(separator: "/")
            }
            guard let slash = there.lastIndex(of: "/") else { return path }
            missing.append(String(there[there.index(after: slash)...]))
            there = String(there[..<slash])
        }
        return path
    }

    // MARK: - Variables

    /// What the variables of a script may be at each of its statements, for those that are certain.
    private struct Scope {
        let script: ShellScript
        let home: String
        /// The names set to more than one thing, by something else than an assignment, or by the shell itself.
        private var uncertain: Set<String> = ["_", "REPLY", "reply", "MATCH", "match", "BASH_REMATCH", "OPTARG", "PWD", "OLDPWD", "HOME"]
        private var values: [String: (paths: [ShellWord.Resolved], since: Int, isLoop: Bool)] = [:]
        private let setsHome: Bool
        var isHomeKnown: Bool { !setsHome }

        init(script: ShellScript, home: String) {
            self.script = script
            self.home = home
            setsHome = script.statements.contains { Self.sets("HOME", $0) }
            for statement in script.statements where statement.name == "read" {
                uncertain.formUnion(statement.namesRead)
            }
        }

        /// Set for one command alone, which may be a function of this script.
        mutating func forget(_ names: [String]) { uncertain.formUnion(names) }

        mutating func assign(_ assignments: [(name: String, value: ShellWord)], at index: Int, folders: [String]?) {
            for (name, word) in assignments {
                let isPlain = script.statements[index].blocks.isEmpty && !word.hasBrace
                let paths = isPlain ? resolve(word, at: index, folders: folders) : nil
                set(name, to: paths?.contains(where: \.hasGlob) == true ? nil : paths, at: index, isLoop: false)
            }
        }

        /// `for NAME in …`: in the loop it is each of the words in turn.
        mutating func loop(over words: [ShellWord], at index: Int, folders: [String]?) {
            let names = words.prefix { $0.literal != "in" }.compactMap(\.literal)
            let paths = words.dropFirst(names.count + 1).map { resolve($0, at: index, folders: folders) }
            guard names.count == 1, !paths.isEmpty, !paths.contains(where: { $0 == nil }) else { return forget(names) }
            set(names[0], to: paths.flatMap { $0 ?? [] }, at: index, isLoop: true)
        }

        private mutating func set(_ name: String, to paths: [ShellWord.Resolved]?, at index: Int, isLoop: Bool) {
            guard let paths, !paths.contains(where: { $0.text.isEmpty || $0.text.contains(where: \.isWhitespace) }),
                  values[name] == nil || values[name]?.paths == paths && values[name]?.isLoop == false && !isLoop else {
                uncertain.insert(name)
                return
            }
            if values[name] == nil { values[name] = (paths, index, isLoop) }
        }

        func resolve(_ word: ShellWord, at index: Int, folders: [String]?) -> [ShellWord.Resolved]? {
            word.resolved(home: setsHome ? nil : home) { name in
                switch name {
                case "HOME": return setsHome ? nil : [ShellWord.Resolved(text: home, hasGlob: false)]
                case "PWD" where !script.statements.contains { Self.sets("PWD", $0) }:
                    return folders?.map { ShellWord.Resolved(text: $0, hasGlob: false) }
                default: break
                }
                // A loop, or a function called later, may bring a later assignment back to `index`.
                guard !uncertain.contains(name), !script.statements[(index + 1)...].contains(where: { Self.sets(name, $0) }),
                      let value = values[name] else { return nil }
                let holds = value.isLoop ? script.isInLoop(value.since, at: index) : script.holds(value.since, at: index)
                return holds ? value.paths : nil
            }
        }

        private static func sets(_ name: String, _ statement: ShellScript.Statement) -> Bool {
            if statement.assignments.contains(where: { $0.name == name }) { return true }
            switch statement.name {
            case "for": return statement.arguments.prefix { $0.literal != "in" }.contains { $0.literal == name }
            case "export": return statement.arguments.contains { $0.assignment?.name == name }
            case "read": return statement.namesRead.contains(name)
            default: return false
            }
        }
    }
}

private extension ShellScript.Statement {
    /// The variables `read` sets, among its other words. zsh also takes `NAME?prompt`.
    var namesRead: Set<String> { Set(arguments.compactMap { $0.literal.map { String($0.prefix { $0 != "?" }) } }) }
}
