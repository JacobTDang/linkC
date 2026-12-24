import Foundation
import JavaScriptCore

/// `$.tab.add(id, title, render)`, `$.inspector.section(id, title, render)`, `$.sidebar.section(id, title, render)`,
/// `$.canvas.section(id, title, render)`, `$.bar.widget(id, render)` and `$.bar.top(id, render)`: each needs the permission of its surface.
/// `$.canvas.web(title)` puts the mod's web page in the canvas, and needs `web` too.
struct SurfacesCapability: ModCapability {
    func install(into api: ModAPI) {
        let calls: [(kind: ModSurface.Kind, namespace: String, method: String, titled: Bool)] = [
            (.tab, "tab", "add", true), (.inspector, "inspector", "section", true),
            (.sidebar, "sidebar", "section", true), (.bar, "bar", "widget", false),
            (.topBar, "bar", "top", false), (.canvas, "canvas", "section", true),
        ]
        for (kind, namespace, method, titled) in calls {
            api.define(method, on: api.namespace(namespace), needs: kind.permission) { arguments in
                let call = "$.\(namespace).\(method)"
                let id = try arguments.string(0, call: call, wants: "an id")
                guard !id.isEmpty else { throw ModAPIError(message: "\(call) needs an id") }
                let title = titled ? ModText.line(try arguments.string(1, call: call, wants: "a title"), limit: ModRuntime.titleLimit) : ""
                let render = try arguments.function(titled ? 2 : 1, call: call, wants: "a render function")
                try arguments.runtime.add(surface: .init(kind: kind, id: id, title: title, render: render))
                return nil
            }
        }
        api.define("web", on: api.namespace("canvas"), needs: .canvas) { arguments in
            try arguments.runtime.require(.web)
            try arguments.runtime.requireNotRendering(call: "$.canvas.web")
            let title = try arguments.string(0, call: "$.canvas.web", wants: "a title")
            try arguments.runtime.showPageInCanvas(title: ModText.line(title, limit: ModRuntime.titleLimit))
            return nil
        }
    }
}

/// `$.ui.refresh()` and the element builders, `$.ui.Text(fields)` and the rest. They need no permission:
/// they only make plain objects, and check them at the line that made them.
struct UICapability: ModCapability {
    func install(into api: ModAPI) {
        let ui = api.namespace("ui")
        api.define("refresh", on: ui) { arguments in
            try arguments.runtime.requestRefresh(call: "$.ui.refresh")
            return nil
        }
        for kind in ModElement.Kind.allCases {
            api.define(kind.rawValue, on: ui) { arguments in
                let call = "$.ui.\(kind.rawValue)"
                let fields = arguments[0] ?? JSValue(newObjectIn: arguments.runtime.context)
                guard let fields, fields.isObject, !fields.isArray, !arguments.runtime.isFunction(fields) else {
                    throw ModAPIError(message: "\(call) needs an object of fields")
                }
                guard let element = arguments.runtime.makeElement(kind.rawValue, from: fields) else {
                    throw ModAPIError(message: "\(call) could not make the element")
                }
                try arguments.runtime.validate(element: element)
                return element
            }
        }
    }
}

/// `$.fs.read(path)`, `$.fs.list(path)` and `$.fs.watch(path, fn)`; need `fs:read`. A repo mod sees its own
/// project, a user mod its own folder.
struct FSCapability: ModCapability {
    func install(into api: ModAPI) {
        let fs = api.namespace("fs")
        api.define("read", on: fs, needs: .fsRead) { arguments in
            try arguments.runtime.readFile(try arguments.string(0, call: "$.fs.read", wants: "a path"))
        }
        api.define("list", on: fs, needs: .fsRead) { arguments in
            try arguments.runtime.listFolder(try arguments.string(0, call: "$.fs.list", wants: "a path"))
        }
        api.define("watch", on: fs, needs: .fsRead) { arguments in
            let path = try arguments.string(0, call: "$.fs.watch", wants: "a path")
            let handler = try arguments.function(1, call: "$.fs.watch", wants: "a function")
            try arguments.runtime.watchFolder(path, handler: handler)
            return nil
        }
    }
}
