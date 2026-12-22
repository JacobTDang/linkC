import Foundation

/// Decodes a hook request (our `X-LinkC-*` headers + Claude's JSON body) into a HookEvent.
///
/// The event `kind` is authoritative from our own `X-LinkC-Event` header — never inferred
/// from Claude's body — so decoding never depends on the shape of Claude's payload beyond
/// the fields we actually use. Real payloads carry many other fields (`permission_mode`,
/// `prompt_id`, `transcript_path`, ...); `HookBody` only declares what we read, and
/// `JSONDecoder` simply ignores the rest.
public enum HookEventDecoder {
    /// Returns nil if the event kind is unknown (or the header is missing). Header lookup
    /// is case-insensitive. A malformed/unexpected body never fails decoding outright —
    /// only the event kind (from our header) is required; `claudeSessionId`/`cwd` are
    /// simply nil when the body can't be parsed. For the events linkC can answer, `unreadable`
    /// then says what was wrong.
    public static func decode(headers: [String: String], body: Data) -> HookEvent? {
        guard
            let rawKind = header(named: "X-LinkC-Event", in: headers),
            let kind = HookEventKind(rawValue: rawKind)
        else {
            return nil
        }

        // An empty value, or `$LINKC_SESSION` left unexpanded, names no session: such an event
        // still reaches its session through the conversation id.
        let linkcSessionId = expanded(header(named: "X-LinkC-Session", in: headers))
        let parsedBody = try? JSONDecoder().decode(HookBody.self, from: body)

        let reply = replyParts(kind: kind, body: parsedBody)
        let permission = kind == .permissionRequest ? parsedBody?.permission : nil

        return HookEvent(
            kind: kind,
            linkcSessionId: linkcSessionId,
            claudeSessionId: parsedBody?.sessionId,
            cwd: parsedBody?.cwd,
            transcriptPath: parsedBody?.transcriptPath,
            agentId: parsedBody?.agentId,
            permission: permission,
            contextEvent: reply.contextEvent,
            fileTouch: reply.fileTouch,
            unreadable: kind == .permissionRequest && permission == nil
                ? "the body is not the permission request linkC expects" : reply.unreadable,
            launchId: expanded(header(named: SessionLaunches.header, in: headers))
        )
    }

    /// What a file notice needs from an event linkC can answer, or why the body does not give it. The body's
    /// own event name matters here alone: `tool_finished` covers a call that worked and one that failed, and
    /// the answer must repeat the name.
    private static func replyParts(
        kind: HookEventKind, body: HookBody?
    ) -> (contextEvent: HookContextEvent?, fileTouch: FileTouch?, unreadable: String?) {
        guard kind == .toolFinished || kind == .userPromptSubmit else { return (nil, nil, nil) }
        guard let body else { return (nil, nil, "the body is not the JSON object linkC expects") }
        guard let event = body.hookEventName.flatMap(HookContextEvent.init(rawValue:)) else {
            return (nil, nil, "hook_event_name is not one linkC can answer")
        }
        guard event == .postToolUse else { return (event, nil, nil) }
        guard let toolName = body.toolName else { return (event, nil, "the tool call has no tool_name") }
        guard let tool = FileTouch.tools[toolName] else { return (event, nil, nil) }
        guard let named = body.toolPath else { return (event, nil, "\(toolName) names no \(tool.pathKey)") }
        guard let path = FileTouch.path(named, from: body.cwd) else {
            return (event, nil, "\(toolName) has a relative \(tool.pathKey) and no cwd")
        }
        return (event, FileTouch(kind: tool.kind, path: path), nil)
    }

    /// A header filled from the session's environment; nil when it came empty or with its variable unexpanded.
    private static func expanded(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty || $0.hasPrefix("$") ? nil : $0 }
    }

    /// Case-insensitive header lookup — HTTP header names aren't case-stable, and
    /// `NWConnection`-parsed requests preserve whatever casing the client sent.
    private static func header(named name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// The subset of Claude's hook JSON body we care about. Every other real key
/// (`prompt_id`, `tool_response`, ...) is ignored by the decoder.
private struct HookBody: Decodable {
    let sessionId: String?
    let cwd: String?
    let transcriptPath: String?
    let agentId: String?
    let hookEventName: String?
    let toolName: String?
    /// The file a file tool's input names. Read for the tools in `FileTouch.tools` alone, and nil when it is
    /// not there as a string: another tool's input is its own business, and none may cost the event its ids.
    let toolPath: String?
    private let permissionMode: String?
    /// `PermissionPrompt.command`, read for a permission request alone.
    private let command: String?

    /// What a permission request asks; nil for the body of any other event.
    var permission: PermissionPrompt? {
        guard hookEventName == "PermissionRequest", let toolName else { return nil }
        return PermissionPrompt(toolName: toolName, command: command, mode: permissionMode)
    }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case cwd
        case transcriptPath = "transcript_path"
        case agentId = "agent_id"
        case hookEventName = "hook_event_name"
        case toolName = "tool_name"
        case toolInput = "tool_input"
        case permissionMode = "permission_mode"
    }

    private struct InputKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let body = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try body.decodeIfPresent(String.self, forKey: .sessionId)
        cwd = try body.decodeIfPresent(String.self, forKey: .cwd)
        transcriptPath = try body.decodeIfPresent(String.self, forKey: .transcriptPath)
        agentId = try body.decodeIfPresent(String.self, forKey: .agentId)
        hookEventName = try body.decodeIfPresent(String.self, forKey: .hookEventName)
        toolName = try body.decodeIfPresent(String.self, forKey: .toolName)
        permissionMode = try body.decodeIfPresent(String.self, forKey: .permissionMode)
        func input(_ key: String) -> String? {
            let input = try? body.nestedContainer(keyedBy: InputKey.self, forKey: .toolInput)
            return try? input?.decode(String.self, forKey: InputKey(stringValue: key))
        }
        toolPath = toolName.flatMap { FileTouch.tools[$0] }.flatMap { input($0.pathKey) }
        if hookEventName == "PermissionRequest", let toolName, PermissionPrompt.isFromMCPServer(toolName) {
            command = try body.decodeIfPresent(JSONValue.self, forKey: .toolInput)?.texts.joined(separator: "\n")
        } else if hookEventName == "PermissionRequest", let toolName, PermissionPrompt.shellTools.contains(toolName) {
            command = input("command")
        } else {
            command = nil
        }
    }
}

private extension JSONValue {
    /// Every string in it, however deep.
    var texts: [String] {
        switch self {
        case .string(let text): [text]
        case .array(let values): values.flatMap(\.texts)
        case .object(let fields): fields.values.flatMap(\.texts)
        case .null, .bool, .int, .double: []
        }
    }
}
