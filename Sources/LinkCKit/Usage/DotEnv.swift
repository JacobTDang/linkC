import Foundation

/// The one value a dotenv file gives a name: lines of `NAME=value`, with an optional `export `, a value that
/// may be wrapped in single or double quotes, and `#` comments. Nothing else a shell would do with the file
/// (expansion, escapes, continued lines) is done.
public enum DotEnv {
    /// The value `name` is last assigned in `text`, nil when it is not assigned or is assigned nothing.
    /// Throws when its value opens a quote it never closes: the message names the variable, never the value.
    public static func value(for name: String, in text: String) throws -> String? {
        var found: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export"), line.dropFirst("export".count).first?.isWhitespace == true {
                line = line.dropFirst("export".count).trimmingCharacters(in: .whitespaces)
            }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == name else { continue }

            let rest = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let value: String
            if let quote = rest.first, quote == "\"" || quote == "'" {
                let body = rest.dropFirst()
                guard let close = body.firstIndex(of: quote) else {
                    throw LinkCError.parse("\(name) has a quote that is never closed")
                }
                value = String(body[..<close])
            } else {
                value = uncommented(rest)
            }
            found = value.isEmpty ? nil : value
        }
        return found
    }

    /// An unquoted value up to the first `#` that has a space or tab before it.
    private static func uncommented(_ text: String) -> String {
        var previous: Character?
        for index in text.indices {
            if text[index] == "#", let previous, previous == " " || previous == "\t" {
                return text[..<index].trimmingCharacters(in: .whitespaces)
            }
            previous = text[index]
        }
        return text
    }
}
