import Foundation

/// The fixed lines linkC's screen reader (`DshScreen`) looks for in a dsh terminal. A dsh session runs
/// linkC's own REPL (`DshCommand`), so these are the REPL's, not dsh's: the idle prompt, a working line
/// while a run is live, and an error line. Documented in README.md; changing one changes what the reader
/// recognises.
public enum DshMarkers {
    /// The idle prompt, which waits for a line (the user's, or one linkC pastes).
    public static let prompt = "dsh> "
    /// What a row begins with while a run is live. The prompt after the run ends is what ends it.
    public static let workingPrefix = "dsh working…"
    /// Printed when a run starts.
    public static let working = workingPrefix + " (Ctrl-C stops the run)"
    /// Printed when Ctrl-C stopped a run.
    public static let stopped = "dsh stopped"
    /// What an error row begins with: `dsh error <CODE>: <message>`.
    public static let errorPrefix = "dsh error "
    /// What the session row begins with: `dsh session <id>`.
    public static let sessionPrefix = "dsh session "

    /// The line announcing the dsh session's id, printed once, when it is first known.
    public static func session(_ id: String) -> String {
        sessionPrefix + id
    }

    /// The codes that mean OpenRouter's key is missing or refused. dsh holds the key itself, in its
    /// credentials service or `~/.dsh/.env`, so the line says where to look.
    static let keyCodes: Set<String> = ["AUTH", "MISSING_CREDENTIAL"]

    /// The error line: one line whatever the message holds. A key problem says where the key lives.
    public static func error(code: String, message: String) -> String {
        let hint = keyCodes.contains(code) ? " — check OPENROUTER_API_KEY in ~/.dsh/.env" : ""
        return "\(errorPrefix)\(code): \(oneLine(message))\(hint)"
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
