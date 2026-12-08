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

/// `$.session.list()` (needs `sessions`) and `$.session.send(id, text)` (needs `sessions:send`). A repo mod
/// sees and reaches only its own project's sessions; the host holds it to that.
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
    }
}
