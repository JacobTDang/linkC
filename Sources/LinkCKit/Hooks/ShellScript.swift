import Foundation

/// A word of a shell command: text, and the variables in it.
struct ShellWord {
    enum Piece: Equatable {
        case text(String, quoted: Bool)
        case variable(String)
        /// What another command prints, or an expansion that is not a plain variable.
        case unknown
    }

    struct Resolved: Hashable {
        var text: String
        /// It names whatever matches: `*`, `?` or `[` outside quotes.
        var hasGlob: Bool
    }

    var pieces: [Piece] = []
    /// Where it stands in the command, in characters.
    var range = 0..<0

    static func isGlob(_ character: Character) -> Bool { "*?[".contains(character) }
    private static func isBrace(_ character: Character) -> Bool { "{}".contains(character) }

    /// Its text, when that is all there is to it.
    var literal: String? {
        var text = ""
        for piece in pieces {
            guard case .text(let part, _) = piece else { return nil }
            text += part
        }
        return text
    }

    var hasSlash: Bool {
        pieces.contains { if case .text(let part, _) = $0 { part.contains("/") } else { false } }
    }

    /// `NAME=value`, as a shell reads it. `NAME+=` and `NAME[0]=` are not.
    var assignment: (name: String, value: ShellWord)? {
        guard case .text(let first, quoted: false)? = pieces.first, let equals = first.firstIndex(of: "=") else { return nil }
        let name = String(first[..<equals])
        guard ShellScript.isName(name) else { return nil }
        let after = String(first[first.index(after: equals)...])
        return (name, ShellWord(pieces: (after.isEmpty ? [] : [.text(after, quoted: false)]) + pieces.dropFirst(), range: range))
    }

    /// Whether it holds a brace outside quotes: names of a list anywhere but in an assignment, where it is itself.
    var hasBrace: Bool {
        pieces.contains { if case .text(let part, quoted: false) = $0 { part.contains(where: Self.isBrace) } else { false } }
    }

    /// The paths it may stand for, one for each way its variables may be and each name in its braces; nil when that is
    /// not certain. `home` is nil when `~` may be another folder.
    func resolved(home: String?, values: (String) -> [Resolved]?) -> [Resolved]? {
        var all = [Resolved(text: "", hasGlob: false)]
        for (index, piece) in pieces.enumerated() {
            let next: [Resolved]
            switch piece {
            case .unknown: return nil
            case .variable(let name):
                guard let values = values(name) else { return nil }
                next = values
            case .text(let part, quoted: true):
                // A name with a star in it is rare, and further on it would read as a glob.
                guard !part.contains(where: Self.isGlob) else { return nil }
                next = [Resolved(text: part, hasGlob: false)]
            case .text(var part, quoted: false):
                if index == 0, part.hasPrefix("~") {
                    part.removeFirst()
                    guard let home, part.hasPrefix("/") || part.isEmpty && pieces.count == 1 else { return nil }
                    part = home + part
                }
                // To zsh `=ls` is where `ls` is.
                guard index > 0 || !part.hasPrefix("="), let names = Self.expanded(part) else { return nil }
                next = names.map { Resolved(text: $0, hasGlob: $0.contains(where: Self.isGlob)) }
            }
            all = all.flatMap { start in next.map { Resolved(text: start.text + $0.text, hasGlob: start.hasGlob || $0.hasGlob) } }
            guard all.count <= Self.mostPaths else { return nil }
        }
        return all
    }

    private static let mostPaths = 100

    /// `text` with each `{a,b}` of plain names spelled out; nil for braces that are anything else.
    private static func expanded(_ text: String) -> [String]? {
        guard text.contains(where: isBrace) else { return [text] }
        guard let list = text.range(of: #"\{[\w-][\w.-]*(,[\w-][\w.-]*)+\}"#, options: .regularExpression),
              !text[..<list.lowerBound].contains(where: isBrace), let ends = expanded(String(text[list.upperBound...])) else { return nil }
        let names = text[list].dropFirst().dropLast().split(separator: ",")
        guard names.count * ends.count <= mostPaths else { return nil }
        return names.flatMap { name in ends.map { text[..<list.lowerBound] + name + $0 } }
    }
}

/// A shell command cut into its statements. It follows quoting, redirections and here-documents, and what joins one
/// statement to the next; it gives up (nil) on anything it could read otherwise than zsh or bash would.
struct ShellScript {
    enum Joint: Equatable { case always, and, or, pipe }

    /// A subshell, a loop, a group or a condition.
    struct Block: Equatable {
        let id: Int
        /// The word that ends it.
        let end: String
        /// A loop, or what may be a function's body: it may run more than once, and after what is written below it.
        let isRepeated: Bool
    }

    struct Statement {
        /// What joins it to the statement before.
        var joint: Joint
        /// The blocks it is in, the outermost first.
        var blocks: [Block]
        var words: [ShellWord] = []
        var definesFunction = false
        /// It runs in a shell of its own, so what it sets stays there.
        var isApart = false

        var isRepeated: Bool { blocks.contains(where: \.isRepeated) }
        /// The assignments it starts with.
        var assignments: [(name: String, value: ShellWord)] { words.prefix { $0.assignment != nil }.compactMap(\.assignment) }
        /// nil for one that only assigns.
        var command: ShellWord? { words.first { $0.assignment == nil } }
        /// The command's name; "?" when it is not plain text.
        var name: String? { command.map { $0.literal ?? "?" } }
        var arguments: [ShellWord] { Array(words.drop { $0.assignment != nil }.dropFirst()) }
    }

    let statements: [Statement]

    static func isName(_ text: String) -> Bool { text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil }

    /// A command's characters as a shell counts them: an accent after a quote does not make the quote another one.
    static func characters(of command: String) -> [Character] { command.unicodeScalars.map(Character.init) }

    /// Whether an assignment made at `since` holds at `index`: it was sure to run, or `index` runs only if it did.
    func holds(_ since: Int, at index: Int) -> Bool {
        guard since < index, !statements[since].isApart else { return false }
        if statements[since].joint == .always { return true }
        return statements[since].joint == .and && statements[(since + 1)...index].allSatisfy { $0.joint == .and && $0.blocks.isEmpty }
    }

    /// Whether `index` is in the loop that starts at `loop`.
    func isInLoop(_ loop: Int, at index: Int) -> Bool { loop < index && statements[index].blocks.starts(with: statements[loop].blocks) }

    init?(_ command: String) {
        // A carriage return is part of a word to a shell, and Swift takes the last two for `;` and a backtick.
        guard !command.unicodeScalars.contains(where: { ["\r", "\0", "\u{37E}", "\u{1FEF}"].contains($0) }) else { return nil }
        var reader = Reader(text: Self.characters(of: command))
        guard reader.read() else { return nil }
        statements = reader.statements
    }

    private struct Reader {
        let text: [Character]
        private(set) var statements: [Statement] = []
        private var at = 0
        private var current = Statement(joint: .always, blocks: [])
        private var blocks: [Block] = []
        private var blockCount = 0
        private var startsBody = false
        private var hereDocuments: [(end: String, stripsTabs: Bool, expands: Bool)] = []

        init(text: [Character]) { self.text = text }

        private var next: Character? { at < text.count ? text[at] : nil }
        private func isAt(_ other: String) -> Bool { text[at...].starts(with: other) }
        private mutating func skipBlanks() { while next == " " || next == "\t" { at += 1 } }

        mutating func read() -> Bool {
            while let character = next {
                switch character {
                case " ", "\t": at += 1
                case "\\" where isAt("\\\n"):
                    // Right after an operator it may be in the middle of one: `&\` and `&` on the next line.
                    guard at > 0, text[at - 1] == " " || text[at - 1] == "\t" else { return false }
                    at += 2
                case "\n":
                    at += 1
                    end(.always)
                    guard skipHereDocuments() else { return false }
                case "#": while let character = next, character != "\n" { at += 1 }
                case ";":
                    at += 1
                    end(.always)
                case "&" where isAt("&&"):
                    at += 2
                    end(.and)
                case "&" where isAt("&>"): at += 1
                case "&":
                    at += 1
                    endInBackground()
                case "|" where isAt("||"):
                    at += 2
                    end(.or)
                case "|":
                    at += isAt("|&") ? 2 : 1
                    current.isApart = true
                    end(.pipe)
                case "(": guard open() else { return false }
                case ")":
                    at += 1
                    end(.always)
                    guard close(")") else { return false }
                    current.blocks = blocks
                case "<", ">": guard redirect() else { return false }
                default:
                    guard let word = word() else { return false }
                    if next == "<" || next == ">", case .text(let last, quoted: false)? = word.pieces.last {
                        // `{F}>file` sets F; the 2 of `2>/dev/null` is no word of the command.
                        if last.hasSuffix("}") { return false }
                        if word.pieces.count == 1, last.count == 1, last.first?.isNumber == true { continue }
                    }
                    guard add(word) else { return false }
                }
            }
            end(.always)
            return blocks.isEmpty && hereDocuments.isEmpty
        }

        private mutating func end(_ joint: Joint) {
            if current.words.isEmpty {
                // After `&&` a line may end: what joined the statement still does.
                if joint != .always || current.joint == .always { current = Statement(joint: joint, blocks: blocks) }
                return
            }
            if current.joint == .pipe { current.isApart = true }
            statements.append(current)
            current = Statement(joint: joint, blocks: blocks)
        }

        /// `a && b &` puts both in the background.
        private mutating func endInBackground() {
            end(.always)
            for index in statements.indices.reversed() {
                statements[index].isApart = true
                if statements[index].joint == .always, statements[index].blocks == blocks { return }
            }
        }

        private mutating func enter(until end: String, isRepeated: Bool) {
            blockCount += 1
            blocks.append(Block(id: blockCount, end: end, isRepeated: isRepeated))
            current.blocks = blocks
        }

        private mutating func close(_ end: String) -> Bool { blocks.popLast()?.end == end }

        /// A subshell, or the parentheses of `name()`.
        private mutating func open() -> Bool {
            at += 1
            if current.words.isEmpty {
                guard next != "(" else { return false }
                enter(until: ")", isRepeated: startsBody)
                startsBody = false
                return true
            }
            guard current.words.count == 1, next == ")", hereDocuments.isEmpty else { return false }
            at += 1
            current.definesFunction = true
            end(.always)
            while next == " " || next == "\t" || next == "\n" { at += 1 }
            startsBody = next == "("
            return startsBody || next == "{"
        }

        private mutating func add(_ word: ShellWord) -> Bool {
            // zsh's `{ … } always { … }`.
            if let first = current.words.first?.literal, ["fi", "done", "}"].contains(first) { return false }
            guard current.words.isEmpty, word.pieces.count == 1, case .text(let text, quoted: false)? = word.pieces.first else {
                current.words.append(word)
                return true
            }
            switch text {
            case "then", "do", "else", "elif", "!", "time": return true
            case "if": enter(until: "fi", isRepeated: false)
            case "{": enter(until: "}", isRepeated: true)
            case "while", "until": enter(until: "done", isRepeated: true)
            case "for":
                enter(until: "done", isRepeated: true)
                current.words.append(word)
            case "fi", "done", "}":
                current.words.append(word)
                return close(text)
            default: current.words.append(word)
            }
            return true
        }

        private mutating func redirect() -> Bool {
            if isAt("<<"), !isAt("<<<") {
                at += 2
                let stripsTabs = next == "-"
                if stripsTabs { at += 1 }
                skipBlanks()
                guard let word = word(), let end = word.literal, !end.isEmpty else { return false }
                let expands = word.pieces.allSatisfy { if case .text(_, quoted: false) = $0 { true } else { false } }
                hereDocuments.append((end, stripsTabs, expands))
                return true
            }
            // To zsh `x<1-9>` is a pattern of numbers.
            if next == "<", text[(at + 1)...].drop(while: { $0.isNumber || $0 == "-" }).first == ">", !isAt("<>") { return false }
            at += isAt("<<<") ? 3 : 1
            if next == "(" {
                current.words.append(ShellWord(pieces: [.unknown]))
                return hereDocuments.isEmpty && skipParentheses()
            }
            if let character = next, ">&|".contains(character) { at += 1 }
            skipBlanks()
            return word()?.pieces.isEmpty == false
        }

        private mutating func skipHereDocuments() -> Bool {
            for document in hereDocuments {
                var found = false
                while !found, at < text.count {
                    let end = text[at...].firstIndex(of: "\n") ?? text.count
                    let line = String(text[at..<end])
                    at = min(end + 1, text.count)
                    found = (document.stripsTabs ? String(line.drop { $0 == "\t" }) : line) == document.end
                    // The line goes on into the next, or sets a variable as it is read.
                    if !found, document.expands, line.hasSuffix("\\") || line.contains(":=") { return false }
                }
                guard found else { return false }
            }
            hereDocuments = []
            return true
        }

        /// From an opening parenthesis to past the one that closes it. false for what may hold a quote or a
        /// parenthesis that counts for nothing: a here-document, a comment, a `case`.
        private mutating func skipParentheses() -> Bool {
            var open = 0
            while let character = next {
                if isAt("<<") || isAt("case") { return false }
                at += 1
                switch character {
                case "(": open += 1
                case ")":
                    open -= 1
                    if open == 0 { return true }
                case "\\": at += 1
                case "`": return false
                case "#" where " \t\n;&|(".contains(text[at - 2]): return false
                case "$" where next == "'" || next == "{": guard skipBraces() else { return false }
                case "'":
                    guard let close = text[at...].firstIndex(of: "'") else { return false }
                    at = close + 1
                case "\"": guard skipDoubleQuotes() else { return false }
                default: break
                }
            }
            return false
        }

        /// From inside an opening quote to past the closing one.
        private mutating func skipDoubleQuotes() -> Bool {
            while let character = next {
                at += 1
                switch character {
                case "\"": return true
                case "\\": at += 1
                case "`": return false
                case "$" where next == "(": guard skipParentheses() else { return false }
                case "$" where next == "{": guard skipBraces() else { return false }
                default: break
                }
            }
            return false
        }

        /// The braces of `${…}`, when what is in them is plain.
        private mutating func skipBraces() -> Bool {
            guard next == "{", let close = text[at...].firstIndex(of: "}"),
                  !text[(at + 1)..<close].contains(where: { "{\"'\\`()=".contains($0) }) else { return false }
            at = close + 1
            return true
        }

        private mutating func word() -> ShellWord? {
            let start = at
            var pieces: [ShellWord.Piece] = []
            func put(_ part: String, quoted: Bool) {
                if case .text(let before, quoted)? = pieces.last {
                    pieces[pieces.count - 1] = .text(before + part, quoted: quoted)
                } else {
                    pieces.append(.text(part, quoted: quoted))
                }
            }
            while let character = next, !" \t\n;&|()<>".contains(character) {
                switch character {
                case "'":
                    guard let close = text[(at + 1)...].firstIndex(of: "'") else { return nil }
                    put(String(text[(at + 1)..<close]), quoted: true)
                    at = close + 1
                case "\"":
                    at += 1
                    put("", quoted: true)
                    while let inner = next, inner != "\"" {
                        if inner == "$" || inner == "`" {
                            guard let piece = expansion(quoted: true) else { return nil }
                            pieces.append(piece)
                            continue
                        }
                        // The line goes on: neither the backslash nor the newline is there.
                        if isAt("\\\n") {
                            at += 2
                            continue
                        }
                        // In double quotes a backslash is itself before anything but these.
                        if inner == "\\", at + 1 < text.count, "$`\"\\".contains(text[at + 1]) { at += 1 }
                        put(String(text[at]), quoted: true)
                        at += 1
                    }
                    guard next == "\"" else { return nil }
                    at += 1
                case "\\":
                    // A word that goes on in the next line is left alone.
                    guard at + 1 < text.count, text[at + 1] != "\n" else { return nil }
                    put(String(text[at + 1]), quoted: true)
                    at += 2
                case "$", "`":
                    guard let piece = expansion(quoted: false) else { return nil }
                    pieces.append(piece)
                default:
                    put(String(character), quoted: false)
                    at += 1
                }
            }
            // A here-document starts at the first line's end, which this word has taken for its own.
            guard hereDocuments.isEmpty || !text[start..<at].contains("\n") else { return nil }
            return ShellWord(pieces: pieces, range: start..<at)
        }

        /// From a `$` or a backtick. nil for `$'…'`, whose escapes are not followed, for one that never ends, and for
        /// one that may set a variable.
        private mutating func expansion(quoted: Bool) -> ShellWord.Piece? {
            let isBacktick = next == "`"
            at += 1
            if isBacktick {
                guard let close = text[at...].firstIndex(of: "`"), !text[at..<close].contains("\\") else { return nil }
                at = close + 1
                return .unknown
            }
            guard let first = next else { return .text("$", quoted: true) }
            switch first {
            case "(":
                let start = at
                guard skipParentheses() else { return nil }
                // `$((N++))` changes N.
                let isSum = text[start...].starts(with: "((")
                return isSum && String(text[start..<at]).contains(/=|\+\+|--/) ? nil : .unknown
            case "{":
                let start = at + 1
                guard skipBraces() else { return nil }
                let name = String(text[start..<(at - 1)])
                return ShellScript.isName(name) ? .variable(name) : .unknown
            case "'" where !quoted, "\"" where !quoted: return nil
            case "\"", " ": return .text("$", quoted: true)
            case _ where first.isLetter || first == "_":
                let start = at
                while let character = next, character.isLetter || character.isNumber || character == "_" { at += 1 }
                if isAt("\\\n") { return nil }
                let name = String(text[start..<at])
                // To zsh `$x[1]` and `$x:h` are more than `$x`; to bash `$x{1,2}` is `$x1` and `$x2`.
                let goesOn = next.map { "[:".contains($0) || $0 == "{" && !quoted } ?? false
                return ShellScript.isName(name) && !goesOn ? .variable(name) : .unknown
            case "\\": return nil
            // `$1`, `$?`, and what zsh has: `$=x`, `$~x`, `$+x`.
            default:
                if first.isNumber || "@*#?$!-".contains(first) { at += 1 }
                return .unknown
            }
        }
    }
}
