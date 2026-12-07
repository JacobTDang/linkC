import Foundation
import JavaScriptCore

/// `$.tab.add(id, title, render)`, `$.inspector.section(id, title, render)`, `$.sidebar.section(id, title, render)`
/// and `$.bar.widget(id, render)`: each needs the permission of its surface.
struct SurfacesCapability: ModCapability {
    func install(into api: ModAPI) {
        let calls: [(kind: ModSurface.Kind, namespace: String, method: String, titled: Bool)] = [
            (.tab, "tab", "add", true), (.inspector, "inspector", "section", true),
            (.sidebar, "sidebar", "section", true), (.bar, "bar", "widget", false),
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
