import Foundation
import JavaScriptCore

/// `$.data.on(fn)` and `$.data.latest()`; need `data`. What agents post to the mod (`linkc_mod_post`) reaches
/// each handler once, as `{ data, image?, from: { agent, sessionId? }, at }`; `latest()` is the newest post,
/// or `null`, so a mod that starts again draws at once.
struct DataCapability: ModCapability {
    func install(into api: ModAPI) {
        let data = api.namespace("data")
        api.define("on", on: data, needs: .data) { arguments in
            let handler = try arguments.function(0, call: "$.data.on", wants: "a function")
            arguments.runtime.add(dataHandler: handler)
            return nil
        }
        api.define("latest", on: data, needs: .data) { arguments in
            try arguments.runtime.latestPostValue()
        }
    }
}

/// `$.session.list()` (needs `sessions`), `$.session.send(id, text)` (needs `sessions:send`), and
/// `$.session.label(id, { text, tone?, color? })` and `$.session.unlabel(id)` (need `sessions:label`). A repo
/// mod sees and reaches only its own project's sessions; the host holds it to that.
struct SessionCapability: ModCapability {
    func install(into api: ModAPI) {
        let session = api.namespace("session")
        api.define("list", on: session, needs: .sessions) { arguments in
            try arguments.runtime.sessionList()
        }
        api.define("send", on: session, needs: .sessionsSend) { arguments in
            guard let rawID = arguments[0], rawID.isString, let id = rawID.toString(), !id.isEmpty else {
                throw ModAPIError(message: "$.session.send needs a session id")
            }
            guard let rawText = arguments[1], rawText.isString, let text = rawText.toString(),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ModAPIError(message: "$.session.send needs a text")
            }
            guard text.count <= ModSessionDelivery.textLimit else {
                throw ModAPIError(
                    message: "$.session.send: the text is \(text.count) characters, over the \(ModSessionDelivery.textLimit) limit: point to a file instead")
            }
            try arguments.runtime.send(text, toSession: id)
            return nil
        }
        api.define("label", on: session, needs: .sessionsLabel) { arguments in
            let call = "$.session.label"
            try arguments.runtime.requireNotRendering(call: call)
            let id = try Self.sessionID(arguments, call: call)
            guard let options = arguments[1], options.isObject, !options.isArray, !arguments.runtime.isFunction(options),
                  case .object(let fields) = try arguments.runtime.json(from: options, call: call) else {
                throw ModAPIError(message: "\(call) needs an object { text, tone?, color? }")
            }
            try arguments.runtime.label(session: id, with: try Self.badge(fields, call: call), call: call)
            return nil
        }
        api.define("unlabel", on: session, needs: .sessionsLabel) { arguments in
            let call = "$.session.unlabel"
            try arguments.runtime.requireNotRendering(call: call)
            try arguments.runtime.label(session: try Self.sessionID(arguments, call: call), with: nil, call: call)
            return nil
        }
    }

    private static let labelFields = ["text", "tone", "color"]

    @MainActor
    private static func sessionID(_ arguments: ModArguments, call: String) throws -> String {
        guard let raw = arguments[0], raw.isString, let id = raw.toString(), !id.isEmpty else {
            throw ModAPIError(message: "\(call) needs a session id")
        }
        return id
    }

    /// A label's fields, checked as a `Badge` element's are: a bad one is an error, never dropped.
    private static func badge(_ fields: [String: JSONValue], call: String) throws -> ModBadge {
        if let extra = fields.keys.sorted().first(where: { !labelFields.contains($0) }) {
            throw ModAPIError(message: #"\#(call) has no field "\#(extra)" (it has \#(labelFields.joined(separator: ", ")))"#)
        }
        guard case .string(let raw)? = fields["text"] else { throw ModAPIError(message: "\(call) needs text, a string") }
        do {
            return ModBadge(
                text: try ModBadge.text(raw, owner: call), tone: try ModStyleField.tone(fields["tone"], owner: call),
                color: try ModStyleField.color(fields["color"], owner: call))
        } catch let error as ModStyleError {
            throw ModAPIError(message: error.message)
        }
    }
}
