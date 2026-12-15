import Foundation
import JavaScriptCore

/// `$.open(target)`; needs `open`.
struct OpenCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("open", on: api.root, needs: .open) { arguments in
            let call = "$.open"
            try arguments.runtime.requireNotRendering(call: call)
            try arguments.runtime.open(try arguments.string(0, call: call, wants: "a link, a path or app:<bundle id>"))
            return nil
        }
    }
}

/// `$.http.fetch(url, { method?, headers?, body? })`; needs `net`, and the host in `mod.json`'s `"net"` list.
struct HTTPCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("fetch", on: api.namespace("http"), needs: .net) { arguments in
            let call = "$.http.fetch"
            try arguments.runtime.requireNotRendering(call: call)
            let url = try arguments.string(0, call: call, wants: "a URL string")
            var method = "GET"
            var headers: [String: String] = [:]
            var body: String?
            if let options = arguments[1], !options.isNull {
                guard options.isObject, !options.isArray, !arguments.runtime.isFunction(options),
                      case .object(let fields) = try arguments.runtime.json(from: options, call: call) else {
                    throw ModAPIError(message: "\(call) needs its options as an object: { method?, headers?, body? }")
                }
                for key in fields.keys.sorted() where !["method", "headers", "body"].contains(key) {
                    throw ModAPIError(message: #"\#(call): unknown option "\#(key)" (it takes method, headers and body)"#)
                }
                if let value = fields["method"] {
                    guard case .string(let name) = value else { throw ModAPIError(message: "\(call): method must be a string") }
                    method = name.uppercased()
                }
                if let value = fields["headers"] {
                    guard case .object(let entries) = value else {
                        throw ModAPIError(message: "\(call): headers must be an object of strings")
                    }
                    for (name, entry) in entries {
                        guard case .string(let text) = entry else {
                            throw ModAPIError(message: #"\#(call): the "\#(name)" header must be a string"#)
                        }
                        headers[name] = text
                    }
                }
                if let value = fields["body"] {
                    guard case .string(let text) = value else {
                        throw ModAPIError(message: "\(call): body must be a string (JSON.stringify an object first)")
                    }
                    body = text
                }
            }
            return try arguments.runtime.fetch(url, method: method, headers: headers, body: body)
        }
    }
}

/// `$.exec(command, args?)`; needs `exec`, and the command in `mod.json`'s `"exec"` list.
struct ExecCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("exec", on: api.root, needs: .exec) { arguments in
            let call = "$.exec"
            try arguments.runtime.requireNotRendering(call: call)
            let command = try arguments.string(0, call: call, wants: #"a command from mod.json's "exec" list"#)
            var list: [String] = []
            if let value = arguments[1], !value.isNull {
                guard value.isArray, case .array(let items) = try arguments.runtime.json(from: value, call: call) else {
                    throw ModAPIError(message: "\(call) needs its arguments as an array of strings")
                }
                for item in items {
                    guard case .string(let text) = item else { throw ModAPIError(message: "\(call) needs its arguments as an array of strings") }
                    list.append(text)
                }
            }
            return try arguments.runtime.exec(command, arguments: list)
        }
    }
}
