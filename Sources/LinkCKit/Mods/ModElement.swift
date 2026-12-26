import Foundation

/// Something a mod gave an element to run when it is clicked (`onClick`). The runtime keeps the function;
/// the element only carries this number.
public struct ModActionID: Hashable, Sendable {
    public let raw: Int

    public init(raw: Int) {
        self.raw = raw
    }
}

/// Where an `Image` element's picture comes from, once the host has looked at the file.
public enum ModImageSource: Equatable, Sendable {
    /// Not looked at yet: what the decoder makes.
    case unloaded
    /// The file's bytes, read through the same checks as `$.fs.read`.
    case bytes(Data)
    /// Why there is no picture; shown in its place.
    case problem(String)
}

/// One row of a `List` element. `tone` is its own or the one it took from a row or column around the list;
/// `color` wins over it.
public struct ModListItem: Equatable, Sendable {
    public let glyph: String?
    /// The moving green mark in the glyph's place: something works on it now.
    public let running: Bool
    public let title: String
    public let detail: String?
    public let action: ModActionID?
    public let tone: ModTone?
    public let color: ModColor?

    public init(
        glyph: String? = nil, title: String, running: Bool = false, detail: String? = nil, action: ModActionID? = nil, tone: ModTone? = nil, color: ModColor? = nil
    ) {
        self.glyph = glyph
        self.running = running
        self.title = title
        self.detail = detail
        self.action = action
        self.tone = tone
        self.color = color
    }
}

/// What a mod draws: the spec's elements, as a tree. A mod builds them with `$.ui.*`; linkC draws them in
/// its own monospace style, so there is no field for a font, a frame or a pixel size.
///
/// An element's `tone` is its own, or else the nearest one set on a `Row` or `Column` around it: the decoder
/// passes it down, so a row or column keeps none of its own. A `color` (`#RRGGBB`) is never passed down, and
/// wins over the tone where both are set.
public indirect enum ModElement: Equatable, Sendable {
    case text(String, tone: ModTone, bold: Bool, color: ModColor? = nil)
    /// `value` is 0...1. With no tone, the label is secondary and the bar the UI accent.
    case meter(label: String, value: Double, detail: String?, tone: ModTone? = nil, color: ModColor? = nil)
    /// How a figure went, oldest first, each point 0...1: a line over its area, under the label and the detail.
    case graph(label: String, detail: String?, points: [Double], tone: ModTone? = nil, color: ModColor? = nil)
    case list([ModListItem])
    /// `path` is where the file is: the host has already checked it is inside what the mod may show.
    case image(path: String, maxHeight: Int?, source: ModImageSource)
    /// `path` is where the file is, checked like an image's. It plays muted and looping.
    case video(path: String, maxHeight: Int?, source: ModMediaSource)
    /// `path` is where the file is, checked like an image's. A one-line player: it plays only when clicked.
    case audio(path: String, title: String?, source: ModMediaSource)
    case markdown(String)
    case row([ModElement])
    case column([ModElement])
    case button(title: String, action: ModActionID, tone: ModTone? = nil, color: ModColor? = nil)
    case badge(ModBadge)
    case divider

    /// The names the spec gives the elements: the `type` of the plain object, and the name of `$.ui.<name>`.
    public enum Kind: String, CaseIterable, Sendable {
        case text = "Text", meter = "Meter", graph = "Graph", list = "List", image = "Image", video = "Video", audio = "Audio", markdown = "Markdown"
        case row = "Row", column = "Column", button = "Button", badge = "Badge", divider = "Divider"

        /// The fields the element may have: any other is refused, so a misspelled `tone` is an error and
        /// not a mod that quietly looks wrong.
        var fields: [String] {
            switch self {
            case .text: return ["text", "tone", "bold", "color"]
            case .meter: return ["label", "value", "detail", "tone", "color"]
            case .graph: return ["label", "detail", "points", "tone", "color"]
            case .list: return ["items"]
            case .image, .video: return ["path", "maxHeight"]
            case .audio: return ["path", "title"]
            case .markdown: return ["text"]
            case .row, .column: return ["children", "tone"]
            case .button: return ["title", "onClick", "tone", "color"]
            case .badge: return ["text", "tone", "color"]
            case .divider: return []
            }
        }
    }

    // MARK: - Limits

    /// The most elements (list rows included) one render may return.
    public static let nodeLimit = 1000
    /// The deepest an element may sit in its tree.
    public static let depthLimit = 12
    public static let textLimit = 4000
    public static let markdownLimit = 20_000
    public static let lineLimit = 200
    public static let glyphLimit = 4
    public static let maxImageRows = 100
    /// The most points in one graph: more than one a point of the widest column says nothing.
    public static let graphPointLimit = 240

    /// Whether the element fits on one line: what the bottom bar takes.
    public var isInline: Bool {
        switch self {
        case .text, .meter, .button, .badge: return true
        case .row(let children): return children.allSatisfy(\.isInline)
        case .graph, .list, .image, .video, .audio, .markdown, .column, .divider: return false
        }
    }

    // MARK: - Decoding

    /// What a `ModElementError` points at: `[0].children[2]`.
    typealias Path = String

    /// A render's result: an array of elements, as the JSON of what the mod returned, with each function in
    /// it replaced by `{"$fn": <index>}`. Action `n` becomes `ModActionID(raw: firstAction + n)`. `inline`
    /// refuses anything that is not one line (the bottom bar).
    public static func decodeRender(_ json: JSONValue, functionCount: Int, firstAction: Int, inline: Bool = false) throws -> [ModElement] {
        guard case .array(let items) = json else {
            throw ModElementError(path: "", message: "a render must return an array of elements, not \(describe(json))")
        }
        var decoder = Decoder(functionCount: functionCount, firstAction: firstAction)
        let elements = try items.enumerated().map { try decoder.element($0.element, at: "[\($0.offset)]", depth: 1, inherited: nil) }
        if inline, let index = elements.firstIndex(where: { !$0.isInline }) {
            throw ModElementError(path: "[\(index)]", message: "a bar widget is one line: only Text, Meter, Button, Badge and Row of those")
        }
        return elements
    }

    /// One element, for the `$.ui.*` builders to check what they made. Actions are not kept.
    public static func decodeOne(_ json: JSONValue, functionCount: Int) throws -> ModElement {
        var decoder = Decoder(functionCount: functionCount, firstAction: 0)
        return try decoder.element(json, at: "", depth: 1, inherited: nil)
    }

    fileprivate static func describe(_ json: JSONValue) -> String {
        switch json {
        case .null: return "nothing"
        case .bool: return "a boolean"
        case .int, .double: return "a number"
        case .string: return "a string"
        case .array: return "an array"
        case .object: return "an object"
        }
    }

    private struct Decoder {
        let functionCount: Int
        let firstAction: Int
        var nodes = 0

        private func join(_ path: Path, _ part: String) -> Path { path.isEmpty ? part : "\(path).\(part)" }

        /// `inherited` is the tone of the nearest row or column around the element that set one.
        mutating func element(_ json: JSONValue, at path: Path, depth: Int, inherited: ModTone?) throws -> ModElement {
            func fail(_ message: String) -> ModElementError { ModElementError(path: path, message: message) }
            guard case .object(let object) = json else {
                throw fail("an element is an object made with $.ui.*, not \(ModElement.describe(json))")
            }
            guard case .string(let name)? = object["type"], let kind = Kind(rawValue: name) else {
                let known = Kind.allCases.map(\.rawValue).joined(separator: ", ")
                if case .string(let name)? = object["type"] { throw fail(#"unknown element type "\#(name)" (it is one of \#(known))"#) }
                throw fail("an element needs a type (one of \(known)): make it with $.ui.*")
            }
            guard depth <= ModElement.depthLimit else { throw fail("elements are nested more than \(ModElement.depthLimit) deep") }
            nodes += 1
            guard nodes <= ModElement.nodeLimit else { throw fail("a render may have at most \(ModElement.nodeLimit) elements") }
            let fields = Fields(object: object, kind: kind, path: path, decoder: self)
            try fields.refuseUnknown()
            let tone = try fields.tone() ?? inherited
            switch kind {
            case .text:
                return .text(
                    ModText.block(try fields.string("text", limit: ModElement.textLimit), limit: ModElement.textLimit),
                    tone: tone ?? .primary, bold: try fields.bool("bold") ?? false, color: try fields.color())
            case .meter:
                return .meter(
                    label: try fields.line("label"), value: try fields.fraction("value"), detail: try fields.optionalLine("detail"),
                    tone: tone, color: try fields.color())
            case .graph:
                return .graph(
                    label: try fields.line("label"), detail: try fields.optionalLine("detail"), points: try fields.points("points"),
                    tone: tone, color: try fields.color())
            case .list:
                guard case .array(let items)? = object["items"] else { throw fail("List needs items, an array") }
                var rows: [ModListItem] = []
                for (index, item) in items.enumerated() {
                    nodes += 1
                    guard nodes <= ModElement.nodeLimit else { throw fail("a render may have at most \(ModElement.nodeLimit) elements") }
                    rows.append(try listItem(item, at: join(path, "items[\(index)]"), inherited: tone))
                }
                return .list(rows)
            case .image:
                let maxHeight = try fields.rows("maxHeight")
                return .image(path: try fields.string("path", limit: 1024), maxHeight: maxHeight, source: .unloaded)
            case .video:
                let maxHeight = try fields.rows("maxHeight")
                return .video(path: try fields.string("path", limit: 1024), maxHeight: maxHeight, source: .unloaded)
            case .audio:
                return .audio(path: try fields.string("path", limit: 1024), title: try fields.optionalLine("title"), source: .unloaded)
            case .markdown:
                return .markdown(ModText.block(try fields.string("text", limit: ModElement.markdownLimit), limit: ModElement.markdownLimit))
            case .row, .column:
                guard case .array(let children)? = object["children"] else { throw fail("\(kind.rawValue) needs children, an array of elements") }
                var decoded: [ModElement] = []
                for (index, child) in children.enumerated() {
                    decoded.append(try element(child, at: join(path, "children[\(index)]"), depth: depth + 1, inherited: tone))
                }
                return kind == .row ? .row(decoded) : .column(decoded)
            case .button:
                guard let action = try fields.action("onClick") else { throw fail("Button needs an onClick function") }
                return .button(title: try fields.line("title"), action: action, tone: tone, color: try fields.color())
            case .badge:
                return .badge(ModBadge(text: try fields.badgeText(), tone: tone, color: try fields.color()))
            case .divider:
                return .divider
            }
        }

        private static let listItemFields = ["glyph", "running", "title", "detail", "tone", "color", "onClick"]

        private func listItem(_ json: JSONValue, at path: Path, inherited: ModTone?) throws -> ModListItem {
            guard case .object(let object) = json else {
                throw ModElementError(
                    path: path, message: "a list item is an object { glyph?, running?, title, detail?, tone?, color?, onClick? }, not \(ModElement.describe(json))")
            }
            if let extra = object.keys.sorted().first(where: { !Self.listItemFields.contains($0) }) {
                let has = Self.listItemFields.joined(separator: ", ")
                throw ModElementError(path: path, message: #"a list item has no field "\#(extra)" (it has \#(has))"#)
            }
            let fields = Fields(object: object, kind: .list, path: path, decoder: self)
            return ModListItem(
                glyph: try fields.optionalLine("glyph", limit: ModElement.glyphLimit), title: try fields.line("title"),
                running: try fields.bool("running") ?? false, detail: try fields.optionalLine("detail"), action: try fields.action("onClick"),
                tone: try fields.tone() ?? inherited, color: try fields.color())
        }
    }

    /// The fields of one element's object, read with the errors a mod author needs.
    private struct Fields {
        let object: [String: JSONValue]
        let kind: Kind
        let path: Path
        let decoder: Decoder

        private func fail(_ message: String) -> ModElementError { ModElementError(path: path, message: message) }

        func refuseUnknown() throws {
            if let extra = object.keys.filter({ $0 != "type" }).sorted().first(where: { !kind.fields.contains($0) }) {
                let has = kind.fields.isEmpty ? "no fields" : "the fields " + kind.fields.joined(separator: ", ")
                throw fail(#"\#(kind.rawValue) has no field "\#(extra)" (it has \#(has))"#)
            }
        }

        func string(_ key: String, limit: Int) throws -> String {
            guard case .string(let value)? = object[key] else { throw fail("\(kind.rawValue) needs \(key), a string") }
            return value
        }

        func line(_ key: String) throws -> String {
            ModText.line(try string(key, limit: ModElement.lineLimit), limit: ModElement.lineLimit)
        }

        func optionalLine(_ key: String, limit: Int = ModElement.lineLimit) throws -> String? {
            guard let value = object[key] else { return nil }
            guard case .string(let text) = value else { throw fail("\(kind.rawValue) \(key) must be a string") }
            return ModText.line(text, limit: limit)
        }

        func bool(_ key: String) throws -> Bool? {
            guard let value = object[key] else { return nil }
            guard case .bool(let flag) = value else { throw fail("\(kind.rawValue) \(key) must be true or false") }
            return flag
        }

        /// The element's own tone; nil when it sets none.
        func tone() throws -> ModTone? {
            do { return try ModStyleField.tone(object["tone"], owner: kind.rawValue) } catch let error as ModStyleError { throw fail(error.message) }
        }

        /// The element's own `#RRGGBB` colour; nil when it sets none.
        func color() throws -> ModColor? {
            do { return try ModStyleField.color(object["color"], owner: kind.rawValue) } catch let error as ModStyleError { throw fail(error.message) }
        }

        /// A badge's text: one line, 1 to `ModBadge.textLimit` characters, never cut.
        func badgeText() throws -> String {
            let raw = try string("text", limit: ModBadge.textLimit)
            do { return try ModBadge.text(raw, owner: kind.rawValue) } catch let error as ModStyleError { throw fail(error.message) }
        }

        func fraction(_ key: String) throws -> Double {
            try fraction(object[key], named: key)
        }

        func points(_ key: String) throws -> [Double] {
            guard case .array(let values)? = object[key] else { throw fail("\(kind.rawValue) needs \(key), an array of numbers from 0 to 1") }
            guard values.count <= ModElement.graphPointLimit else {
                throw fail("\(kind.rawValue) may have at most \(ModElement.graphPointLimit) \(key), not \(values.count)")
            }
            return try values.enumerated().map { try fraction($0.element, named: "\(key)[\($0.offset)]") }
        }

        private func fraction(_ json: JSONValue?, named key: String) throws -> Double {
            let number: Double
            switch json {
            case .int(let value)?: number = Double(value)
            case .double(let value)?: number = value
            default: throw fail("\(kind.rawValue) needs \(key), a number from 0 to 1")
            }
            guard (0...1).contains(number) else { throw fail("\(kind.rawValue) \(key) is \(number), but it must be from 0 to 1") }
            return number
        }

        func rows(_ key: String) throws -> Int? {
            guard let value = object[key] else { return nil }
            guard case .int(let rows) = value, (1...ModElement.maxImageRows).contains(rows) else {
                throw fail("\(kind.rawValue) \(key) must be a whole number of rows from 1 to \(ModElement.maxImageRows)")
            }
            return rows
        }

        /// The action `key` holds: nil when the field is absent; an error when it is not a function.
        func action(_ key: String) throws -> ModActionID? {
            guard let value = object[key] else { return nil }
            guard case .object(let marker) = value, marker.count == 1, case .int(let index)? = marker["$fn"],
                  (0..<decoder.functionCount).contains(index) else {
                throw fail("\(kind.rawValue) \(key) must be a function")
            }
            return ModActionID(raw: decoder.firstAction + index)
        }
    }
}

/// Where a graph's line goes in the room it has.
public enum ModGraphLine {
    /// The points evenly from edge to edge, 1 at the top. One reading is a level line; none is nothing.
    public static func points(_ values: [Double], in size: CGSize) -> [CGPoint] {
        guard let first = values.first else { return [] }
        let values = values.count == 1 ? [first, first] : values
        let step = size.width / CGFloat(values.count - 1)
        return values.enumerated().map { CGPoint(x: CGFloat($0.offset) * step, y: size.height * (1 - $0.element)) }
    }
}

/// Why a render's result is not a tree of elements: what is wrong, and where in the tree.
public struct ModElementError: Error, Equatable, Sendable, CustomStringConvertible {
    public let path: String
    public let message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }

    public var description: String { path.isEmpty ? message : "\(path): \(message)" }
}
