import Foundation
import JavaScriptCore

/// A piece of `$`: the calls of one capability (events, commands, the store, toasts). `$` is built by
/// installing the capabilities one after another, so a later phase adds a surface by adding a capability,
/// and the permission checks all go through `ModAPI.define`.
@MainActor
protocol ModCapability {
    func install(into api: ModAPI)
}

/// The `$` of one mod while it is being built.
@MainActor
final class ModAPI {
    private unowned let runtime: ModRuntime
    let root: JSValue

    init(runtime: ModRuntime, root: JSValue) {
        self.runtime = runtime
        self.root = root
    }

    /// `$.<name>`, made on first use.
    func namespace(_ name: String) -> JSValue {
        if let existing = root.forProperty(name), existing.isObject { return existing }
        let created = JSValue(newObjectIn: root.context)!
        root.setValue(created, forProperty: name)
        return created
    }

    /// Adds the function `name` to `target`. A call without the permission, or with arguments `body`
    /// refuses, throws into the mod's JavaScript, at the line that made the call.
    func define(
        _ name: String, on target: JSValue, needs permission: ModPermission? = nil,
        _ body: @escaping @MainActor (ModArguments) throws -> Any?
    ) {
        let block: @convention(block) @MainActor () -> Any? = { [weak runtime] in
            guard let runtime, let context = runtime.context else { return nil }
            let arguments = ModArguments(values: JSContext.currentArguments() as? [JSValue] ?? [], runtime: runtime)
            do {
                if let permission { try runtime.require(permission) }
                return try body(arguments)
            } catch let error as ModAPIError {
                runtime.raise(ModFailure(message: error.message), in: context)
            } catch let failure as ModFailure {
                runtime.raise(failure, in: context)
            } catch {
                runtime.raise(ModFailure(message: "\(error)"), in: context)
            }
            return nil
        }
        target.setValue(unsafeBitCast(block, to: AnyObject.self), forProperty: name)
    }
}

/// The arguments of one `$` call.
@MainActor
struct ModArguments {
    let values: [JSValue]
    let runtime: ModRuntime

    subscript(index: Int) -> JSValue? {
        guard index < values.count, !values[index].isUndefined else { return nil }
        return values[index]
    }

    func string(_ index: Int, call: String, wants description: String) throws -> String {
        guard let value = self[index], value.isString, let string = value.toString() else {
            throw ModAPIError(message: "\(call) needs \(description)")
        }
        return string
    }

    func function(_ index: Int, call: String, wants description: String) throws -> JSValue {
        guard let value = self[index], runtime.isFunction(value) else {
            throw ModAPIError(message: "\(call) needs \(description)")
        }
        return value
    }
}

// MARK: - Capabilities

struct WebDataCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("media", on: api.namespace("web"), needs: .web) { arguments in
            try arguments.runtime.require(.fsRead)
            try arguments.runtime.requireNotRendering(call: "$.web.media")
            let path = try arguments.string(0, call: "$.web.media", wants: "a relative media path")
            return try arguments.runtime.registerWebMedia(path)
        }
        api.define("publish", on: api.namespace("web"), needs: .web) { arguments in
            try arguments.runtime.requireNotRendering(call: "$.web.publish")
            guard let value = arguments[0] else { throw ModAPIError(message: "$.web.publish needs a JSON value") }
            try arguments.runtime.publishWebData(arguments.runtime.jsonText(from: value, call: "$.web.publish"))
            return nil
        }
    }
}

/// `$.toast(text, tone?)`.
struct ToastCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("toast", on: api.root) { arguments in
            try arguments.runtime.requireNotRendering(call: "$.toast")
            let text = try arguments.string(0, call: "$.toast", wants: "a text string")
            var tone = ModTone.primary
            if let value = arguments[1], !value.isNull {
                let raw = try arguments.string(1, call: "$.toast", wants: "a tone name")
                guard let named = ModTone(rawValue: raw) else { throw ModAPIError(message: #"unknown tone "\#(raw)""#) }
                tone = named
            }
            // Whatever the mod wrote, the strip says whose it is, on one line, and not too long.
            let name = arguments.runtime.name
            let said = ModText.line(text, limit: ModRuntime.toastLimit)
            arguments.runtime.toast(ModToast(mod: name, text: "mod \(name): \(said)", tone: tone))
            return nil
        }
    }
}

/// `$.store.get(key)` and `$.store.set(key, value)`: JSON values, saved per mod.
struct StoreCapability: ModCapability {
    func install(into api: ModAPI) {
        let store = api.namespace("store")
        api.define("get", on: store) { arguments in
            let key = try arguments.string(0, call: "$.store.get", wants: "a string key")
            return try arguments.runtime.storeValue(key)
        }
        api.define("set", on: store) { arguments in
            let key = try arguments.string(0, call: "$.store.set", wants: "a string key")
            guard let value = arguments[1] else { throw ModAPIError(message: "$.store.set: the value is not JSON") }
            try arguments.runtime.setStoreValue(key, try arguments.runtime.json(from: value, call: "$.store.set"))
            return nil
        }
    }
}

/// `$.events.on(name, fn)`; needs `events`.
struct EventsCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("on", on: api.namespace("events"), needs: .events) { arguments in
            let raw = try arguments.string(0, call: "$.events.on", wants: "an event name")
            guard let name = ModEventName(rawValue: raw) else { throw ModAPIError(message: #"unknown event "\#(raw)""#) }
            let handler = try arguments.function(1, call: "$.events.on", wants: "a function")
            arguments.runtime.add(listener: .init(event: name, handler: handler))
            return nil
        }
    }
}

/// `$.command.add({ id, title, shortcut?, run })`; needs `commands`.
struct CommandCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("add", on: api.namespace("command"), needs: .commands) { arguments in
            guard let spec = arguments[0], spec.isObject, !spec.isArray else {
                throw ModAPIError(message: "$.command.add needs an object")
            }
            func text(_ property: String, wants: String) throws -> String {
                guard let value = spec.forProperty(property), value.isString, let string = value.toString(), !string.isEmpty else {
                    throw ModAPIError(message: "$.command.add needs \(wants)")
                }
                return string
            }
            let id = try text("id", wants: "an id")
            let title = ModText.line(try text("title", wants: "a title"), limit: ModRuntime.titleLimit)
            guard let run = spec.forProperty("run"), arguments.runtime.isFunction(run) else {
                throw ModAPIError(message: "$.command.add needs a run function")
            }
            let runtime = arguments.runtime
            guard !runtime.commandInfos.contains(where: { $0.id == id }) else {
                throw ModAPIError(message: #"command "\#(id)" is already added"#)
            }
            var shortcut: ModShortcut?
            if let value = spec.forProperty("shortcut"), !value.isUndefined, !value.isNull {
                guard value.isString, let raw = value.toString() else { throw ModAPIError(message: "$.command.add needs a shortcut string") }
                let parsed = try ModShortcut.parse(raw)
                if let owner = runtime.shortcutOwner(parsed) {
                    throw ModAPIError(message: #"shortcut "\#(raw)" is already used by \#(owner)"#)
                }
                shortcut = parsed
            }
            runtime.add(command: .init(info: ModCommandInfo(mod: runtime.id, id: id, title: title, shortcut: shortcut), run: run))
            return nil
        }
    }
}

/// `$.theme.define({ name, palette, glyphs? })`; needs `theme`. A mod may define several themes, each name once.
struct ThemeCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("define", on: api.namespace("theme"), needs: .theme) { arguments in
            let call = "$.theme.define"
            try arguments.runtime.requireNotRendering(call: call)
            guard let spec = arguments[0], spec.isObject, !spec.isArray, !arguments.runtime.isFunction(spec) else {
                throw ModAPIError(message: "\(call) needs an object")
            }
            let theme = try ModTheme.parse(try arguments.runtime.json(from: spec, call: call), mod: arguments.runtime.id)
            try arguments.runtime.add(theme: theme)
            return nil
        }
    }
}
