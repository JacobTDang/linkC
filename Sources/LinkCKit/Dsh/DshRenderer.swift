import Foundation

/// A dsh run that ended in an error: dsh's own code (`NO_ADAPTER`, `MISSING_CREDENTIAL`, …) and message.
public struct DshFailure: Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// Turns the events of one `dsh --json` run into the plain lines the REPL prints: the session's id
/// once, the answer, a line for every tool call and its result, a short line for every step after the
/// first, a usage line at the end of a turn, and `DshMarkers.error` for an error. The answer, the tool
/// lines and the step lines are indented (`DshMarkers.indent`), so none of them can be taken for a marker
/// line, which begins at column 0. Pure: it is fed one
/// line of dsh's output at a time and returns the lines to print. A line that is not an event at all is
/// shown as such; an event of a type this build does not know renders as nothing, so a newer dsh never
/// breaks the run. The event shapes are in docs/superpowers/specs/2026-12-07-dsh-agent-design.md §1 and
/// the captures in Tests/LinkCKitTests/Fixtures/dsh (dsh 0.2.2-rc.5).
public struct DshRenderer: Sendable {
    /// The session's id, once known: from the `session` event, or the one the run was given.
    public private(set) var sessionId: String?
    /// The error the run ended in, if it did.
    public private(set) var failure: DshFailure?
    /// Whether the run's `final` event arrived.
    public private(set) var finished = false
    /// Whether a `session` event arrived: dsh opened or adopted a session for this run.
    public private(set) var sawSession = false

    private var textPrinted = false
    private var inputTokens = 0
    private var outputTokens = 0
    private var cachedTokens = 0
    private var sawUsage = false
    /// The tool each call id named, so its result's line can say which tool answered.
    private var toolsByCall: [String: String] = [:]

    /// `knownSessionId` is the id the run continues, which is not announced again.
    public init(knownSessionId: String?) {
        self.sessionId = knownSessionId
    }

    public mutating func render(line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
              let type = object["type"] as? String else {
            return ["dsh output was not an event: \(DshMarkers.oneLine(String(trimmed.prefix(300))))"]
        }
        switch type {
        case "session":
            guard let id = object["sessionId"] as? String, !id.isEmpty else { return [] }
            sawSession = true
            guard id != sessionId else { return [] }
            sessionId = id
            return [DshMarkers.session(id)]
        case "status":
            return renderStatus(object)
        case "error":
            // dsh's launcher, not a turn, failed: a bad command line, a session it cannot open.
            guard failure == nil else { return [] }
            let message = object["message"] as? String ?? "dsh gave no message"
            failure = DshFailure(code: "ERROR", message: DshMarkers.oneLine(message))
            return [DshMarkers.error(code: "ERROR", message: message)]
        case "text":
            guard let text = object["text"] as? String else { return [] }
            return printText(text)
        case "final":
            finished = true
            var lines = reportError(in: object["reason"])
            if !textPrinted, let text = object["text"] as? String { lines += printText(text) }
            return lines
        case "tool_call":
            guard let tool = object["tool"] as? String else { return [] }
            if let callId = object["callId"] as? String { toolsByCall[callId] = tool }
            let summary = Self.summary(ofInput: object["input"])
            return [DshMarkers.indent + "· tool \(DshMarkers.oneLine(tool))" + (summary.isEmpty ? "" : " " + summary)]
        case "tool_result":
            guard let rawStatus = object["status"] as? String else { return [] }
            let tool = (object["callId"] as? String).flatMap { toolsByCall[$0] }
            let name = DshMarkers.oneLine(tool ?? "tool result")
            let status = DshMarkers.oneLine(rawStatus)
            guard status != "completed", let body = object["result"] as? String,
                  let first = body.split(whereSeparator: \.isNewline).first else { return [DshMarkers.indent + "· \(name) \(status)"] }
            return [DshMarkers.indent + "· \(name) \(status): \(Self.shorten(DshMarkers.oneLine(String(first)), to: 80))"]
        default:
            return []
        }
    }

    /// `key=value` for each key of a tool's input, in key order, each value on one line and cut short.
    static func summary(ofInput input: Any?) -> String {
        guard let input = input as? [String: Any] else { return "" }
        let parts = input.sorted { $0.key < $1.key }.map { key, value -> String in
            let text: String
            switch value {
            case let string as String: text = DshMarkers.oneLine(string)
            case is [Any], is [String: Any]: text = "…"
            default: text = String(describing: value)
            }
            return "\(DshMarkers.oneLine(key))=\(shorten(text, to: 40))"
        }
        return shorten(parts.joined(separator: " "), to: 100)
    }

    private static func shorten(_ text: String, to limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private mutating func renderStatus(_ object: [String: Any]) -> [String] {
        let phase = object["phase"] as? String ?? ""
        switch phase {
        case "turn_start":
            inputTokens = 0
            outputTokens = 0
            cachedTokens = 0
            sawUsage = false
            return []
        case "step_start":
            guard let step = object["step"] as? Int, step > 1 else { return [] }
            return [DshMarkers.indent + "· step \(step)"]
        case "step_end":
            if let usage = object["usage"] as? [String: Any] {
                sawUsage = true
                inputTokens += usage["inputTokens"] as? Int ?? 0
                outputTokens += usage["outputTokens"] as? Int ?? 0
                cachedTokens += usage["cacheReadTokens"] as? Int ?? 0
            }
            return []
        case "turn_end":
            let reason = object["reason"] as? [String: Any]
            switch reason?["kind"] as? String {
            case "completed":
                guard sawUsage else { return [] }
                return ["· tokens \(inputTokens) in, \(outputTokens) out" + (cachedTokens > 0 ? ", \(cachedTokens) cached" : "")]
            case "error":
                return reportError(in: reason)
            case let kind?:
                return ["· turn ended: \(kind)"]
            case nil:
                return ["· turn ended with no reason"]
            }
        default:
            return []
        }
    }

    /// The error line for `reason` when it is an error not yet reported: the turn's end and the `final`
    /// event both carry it.
    private mutating func reportError(in reason: Any?) -> [String] {
        guard let reason = reason as? [String: Any], reason["kind"] as? String == "error", failure == nil else { return [] }
        let error = reason["error"] as? [String: Any]
        let code = (error?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "UNKNOWN"
        let message = error?["message"] as? String ?? "dsh gave no message"
        failure = DshFailure(code: code, message: DshMarkers.oneLine(message))
        return [DshMarkers.error(code: code, message: message)]
    }

    /// The text as lines, each indented. Every break a terminal honours (CRLF, a lone CR, NEL, form feed, ...)
    /// starts a new line, and what is left of the control characters is removed, so a line that begins
    /// `dsh>` or `dsh error` is two spaces in and stays so.
    private mutating func printText(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { DshMarkers.withoutControls(String($0)) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return [] }
        textPrinted = true
        return lines.map { DshMarkers.indent + $0 }
    }

    /// The error on dsh's standard error, `dsh: <CODE>: <message>`; the last such line, nil when there is
    /// none. A run that died before it wrote any event leaves only this.
    public static func failure(fromStderr stderr: String) -> DshFailure? {
        for line in stderr.split(whereSeparator: \.isNewline).reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("dsh: ") else { continue }
            let rest = text.dropFirst("dsh: ".count)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let code = String(rest[..<colon])
            guard !code.isEmpty, code.allSatisfy({ $0.isUppercase || $0 == "_" || $0.isNumber }) else { continue }
            return DshFailure(code: code, message: DshMarkers.oneLine(String(rest[rest.index(after: colon)...])))
        }
        return nil
    }

    /// The last line of standard error that holds anything, on one line and cut short; nil when there is
    /// none. The rest of standard error is MCP server chatter (`[jobs-mcp] ready`) and is not shown.
    public static func lastLine(ofStderr stderr: String) -> String? {
        guard let line = stderr.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        return shorten(DshMarkers.oneLine(String(line)), to: 300)
    }
}
