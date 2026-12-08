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
/// once, the answer, a short line for every step after the first, a usage line at the end of a turn, and
/// `DshMarkers.error` for an error. Pure: it is fed one line of dsh's output at a time and returns the
/// lines to print. Anything it cannot read is shown as such, never dropped. The event shapes are in
/// docs/superpowers/specs/2026-12-07-dsh-agent-design.md §1 (dsh 0.2.2-rc.5).
public struct DshRenderer: Sendable {
    /// The session's id, once known: from the `session` event, or the one the run was given.
    public private(set) var sessionId: String?
    /// The error the run ended in, if it did.
    public private(set) var failure: DshFailure?
    /// Whether the run's `final` event arrived.
    public private(set) var finished = false

    private var textPrinted = false
    private var inputTokens = 0
    private var outputTokens = 0
    private var sawUsage = false

    /// `knownSessionId` is the id the run continues, which is not announced again.
    public init(knownSessionId: String?) {
        self.sessionId = knownSessionId
    }

    public mutating func render(line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
              let type = object["type"] as? String else {
            return ["dsh output was not an event: \(trimmed.prefix(300))"]
        }
        switch type {
        case "session":
            guard let id = object["sessionId"] as? String, !id.isEmpty, id != sessionId else { return [] }
            sessionId = id
            return [DshMarkers.session(id)]
        case "status":
            return renderStatus(object)
        case "text":
            guard let text = object["text"] as? String else { return [] }
            return printText(text)
        case "final":
            finished = true
            var lines = reportError(in: object["reason"])
            if !textPrinted, let text = object["text"] as? String { lines += printText(text) }
            return lines
        default:
            return [#"· dsh event "\#(type)""#]
        }
    }

    private mutating func renderStatus(_ object: [String: Any]) -> [String] {
        let phase = object["phase"] as? String ?? ""
        switch phase {
        case "turn_start":
            inputTokens = 0
            outputTokens = 0
            sawUsage = false
            return []
        case "step_start":
            guard let step = object["step"] as? Int, step > 1 else { return [] }
            return ["· step \(step)"]
        case "step_end":
            if let usage = object["usage"] as? [String: Any] {
                sawUsage = true
                inputTokens += usage["inputTokens"] as? Int ?? 0
                outputTokens += usage["outputTokens"] as? Int ?? 0
            }
            return []
        case "turn_end":
            let reason = object["reason"] as? [String: Any]
            switch reason?["kind"] as? String {
            case "completed":
                return sawUsage ? ["· tokens \(inputTokens) in, \(outputTokens) out"] : []
            case "error":
                return reportError(in: reason)
            case let kind?:
                return ["· turn ended: \(kind)"]
            case nil:
                return ["· turn ended with no reason"]
            }
        default:
            return [#"· dsh event "status:\#(phase)""#]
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

    private mutating func printText(_ text: String) -> [String] {
        var body = Substring(text)
        while body.last?.isNewline == true { body = body.dropLast() }
        guard !body.isEmpty else { return [] }
        textPrinted = true
        return body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// The error on dsh's standard error, `dsh: <CODE>: <message>`; nil when it holds none. A run that
    /// died before it wrote any event leaves only this.
    public static func failure(fromStderr stderr: String) -> DshFailure? {
        for line in stderr.split(whereSeparator: \.isNewline) {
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
}
