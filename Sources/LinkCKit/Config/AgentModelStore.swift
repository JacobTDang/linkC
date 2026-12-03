import Foundation

/// `<Application Support>/linkC/models.json`: which model each tier launches, per agent, and
/// which reasoning effort each tier uses for agents whose CLI takes one.
/// ```json
/// {"models":{"codex":{"light":"gpt-6-luna","standard":"gpt-6-sol","deep":"gpt-6-astra"}},
///  "defaultTiers":{"codex":"standard"},
///  "efforts":{"codex":{"light":"low","standard":"medium","deep":"high"}}}
/// ```
/// Two processes read this: the app, to launch a session with `--model` (and effort), and
/// `linkc-mcp`, to refuse a delegation whose tier has no model. A missing file means "nothing
/// configured yet" and `load` quietly returns the seeded mapping. An agent the file never names
/// — one added after the file was saved — takes its seeded tiers and efforts too.
///
/// The schema decodes leniently, so a file a newer build wrote never looks broken to an older
/// one: a top-level key this build doesn't know about is kept verbatim and carried forward by
/// `save`, and `"models"`, `"defaultTiers"` or `"efforts"` missing entirely takes an empty
/// default instead of failing the whole file. Only JSON that genuinely can't be read — a
/// permissions/I/O error, or syntax `JSONSerialization` itself rejects — falls back to the
/// seeded mapping on `load`, and on `save` is refused outright rather than overwritten, since
/// it may be data this build simply can't parse yet.
public struct AgentModelStore: Sendable {
    private let fileURL: URL
    private static let modelsKey = "models"
    private static let defaultTiersKey = "defaultTiers"
    private static let effortsKey = "efforts"
    private static let disabledAgentsKey = "disabledAgents"
    private static let codeGraphKey = "codeGraph"

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("models.json", isDirectory: false)
    }

    /// The same directory the rest of linkC's own files live in.
    public static var applicationSupport: AgentModelStore {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AgentModelStore(directory: dir)
    }

    public var path: String { fileURL.path }

    public func load() -> AgentModelSettings { loaded().settings }

    /// `load`, and what is wrong with the `"codeGraph"` value in the file, if anything, worded for the Code graph
    /// row. The problem is that setting's alone: the model tiers in the same file are kept and Code graph is off.
    public func loaded() -> (settings: AgentModelSettings, codeGraphProblem: String?) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return (.seeded, nil) }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // Loud: a permissions or I/O error hides a real file from us; the caller still
            // needs a usable mapping, but this must not look like "nothing configured yet".
            NSLog("linkC: could not read models.json at %@ — %@, using the seeded mapping",
                  fileURL.path, String(describing: error))
            return (.seeded, nil)
        }
        do {
            let parsed = try parseLenient(data)
            let problem = parsed.codeGraphProblem.map {
                "models.json: \($0), so Code graph is off. Turning it on or off, or changing a model, writes the setting over it."
            }
            if let problem {
                // Loud, and that setting's alone: the model tiers in the same file are still good.
                NSLog("linkC: %@ (%@)", problem, fileURL.path)
            }
            // A file saved before an agent existed still gives that agent its seeded tiers.
            return (parsed.settings.fillingInAgents(from: .seeded), problem)
        } catch {
            NSLog("linkC: models.json at %@ is corrupt, using the seeded mapping — %@",
                  fileURL.path, String(describing: error))
            return (.seeded, nil)
        }
    }

    /// Writes `settings`, refusing rather than clobbering an existing file it cannot read and
    /// decode. The result names why, so a refused edit stays visible to whoever asked for it
    /// instead of only reaching a log nobody sees. A `"codeGraph"` that is not true or false is the
    /// one thing it does overwrite, with the value in `settings`, and the log says so.
    @discardableResult
    public func save(_ settings: AgentModelSettings) -> Result<Void, AgentModelStoreRefusal> {
        var extras: [String: JSONValue] = [:]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            switch readExistingExtras() {
            case .success(let existing):
                extras = existing.extras
                if let problem = existing.codeGraphProblem {
                    NSLog("linkC: models.json at %@ — %@; saving writes Code graph %@ over it",
                          fileURL.path, problem, settings.codeGraphEnabled ? "on" : "off")
                }
            case .failure(let refusal):
                // Loud: we cannot prove what is on disk right now, so we must not clobber it —
                // it may be a mapping a newer build or a hand-edit wrote that we just can't
                // parse yet.
                NSLog("linkC: %@", refusal.description)
                return .failure(refusal)
            }
        }
        let data: Data
        do {
            data = try encoded(settings, extras: extras)
        } catch {
            let refusal = AgentModelStoreRefusal.writeFailed(String(describing: error))
            NSLog("linkC: %@", refusal.description)
            return .failure(refusal)
        }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Loud: a silently dropped edit looks exactly like a setting that did not take.
            let refusal = AgentModelStoreRefusal.writeFailed(String(describing: error))
            NSLog("linkC: %@", refusal.description)
            return .failure(refusal)
        }
        return .success(())
    }

    /// Whether the file currently at `fileURL` can be read and decoded, and if so, every
    /// top-level key besides the ones this build models — carried forward so a newer build's
    /// fields survive a save — and what is wrong with its `"codeGraph"` value, if anything.
    private func readExistingExtras() -> Result<(extras: [String: JSONValue], codeGraphProblem: String?), AgentModelStoreRefusal> {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            return .failure(.unreadable(String(describing: error)))
        }
        do {
            let parsed = try parseLenient(data)
            return .success((parsed.extras, parsed.codeGraphProblem))
        } catch let refusal as AgentModelStoreRefusal {
            return .failure(refusal)
        } catch {
            return .failure(.unreadable(String(describing: error)))
        }
    }

    /// Parses `data` as the lenient `models.json` schema. `"models"`/`"defaultTiers"`/`"efforts"`
    /// missing entirely takes an empty default rather than failing the whole file; either present
    /// with the wrong shape, or `data` not being valid JSON at all, throws `AgentModelStoreRefusal`. A `"codeGraph"`
    /// that is not true or false does not: it is that one setting's problem, returned as `codeGraphProblem` with the
    /// setting off, so the model tiers around it are kept.
    private func parseLenient(_ data: Data) throws
        -> (settings: AgentModelSettings, extras: [String: JSONValue], codeGraphProblem: String?) {
        var top: [String: JSONValue]
        do {
            top = try JSONDecoder().decode([String: JSONValue].self, from: data)
        } catch {
            throw AgentModelStoreRefusal.unreadable(String(describing: error))
        }
        let models: [String: [String: String]]
        if let value = top.removeValue(forKey: Self.modelsKey) {
            guard let decoded = value.stringTableOfTables else {
                throw AgentModelStoreRefusal.unreadable("\"models\" is not an object of string tables")
            }
            models = decoded
        } else {
            models = [:]
        }
        let defaultTiers: [String: String]
        if let value = top.removeValue(forKey: Self.defaultTiersKey) {
            guard let decoded = value.stringTable else {
                throw AgentModelStoreRefusal.unreadable("\"defaultTiers\" is not an object of strings")
            }
            defaultTiers = decoded
        } else {
            defaultTiers = [:]
        }
        let efforts: [String: [String: ReasoningEffort]]
        if let value = top.removeValue(forKey: Self.effortsKey) {
            guard let decoded = value.stringTableOfTables else {
                throw AgentModelStoreRefusal.unreadable("\"efforts\" is not an object of string tables")
            }
            efforts = try Self.typedEfforts(decoded)
        } else {
            efforts = [:]
        }
        var disabledAgents: Set<String> = []
        if let value = top.removeValue(forKey: Self.disabledAgentsKey) {
            guard let decoded = value.stringList else {
                throw AgentModelStoreRefusal.unreadable("\"disabledAgents\" is not a list of strings")
            }
            disabledAgents = Set(decoded)
        }
        var codeGraphEnabled = false
        var codeGraphProblem: String?
        if let value = top.removeValue(forKey: Self.codeGraphKey) {
            if case .bool(let decoded) = value {
                codeGraphEnabled = decoded
            } else {
                codeGraphProblem = "\"codeGraph\" is \(Self.shown(value)), not true or false"
            }
        }
        let settings = AgentModelSettings(
            models: models, defaultTiers: defaultTiers, efforts: efforts, disabledAgents: disabledAgents,
            codeGraphEnabled: codeGraphEnabled)
        return (settings, top, codeGraphProblem)
    }

    /// `value` as JSON, cut to 40 characters, to name it in a message.
    private static func shown(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "a value that cannot be shown"
        return json.count > 40 ? json.prefix(40) + "…" : json
    }

    /// Each stored effort as a `ReasoningEffort`. One this build does not know, a typo or the wrong
    /// case, refuses the whole file like a malformed `models` entry: read as the tier's default, it
    /// would quietly run every task on that tier at an effort nobody chose.
    private static func typedEfforts(_ table: [String: [String: String]]) throws -> [String: [String: ReasoningEffort]] {
        var result: [String: [String: ReasoningEffort]] = [:]
        for agent in table.keys.sorted() {
            for (tier, raw) in table[agent, default: [:]].sorted(by: { $0.key < $1.key }) {
                guard let effort = ReasoningEffort(rawValue: raw) else {
                    let known = ReasoningEffort.allCases.map(\.rawValue).joined(separator: ", ")
                    throw AgentModelStoreRefusal.unreadable("efforts.\(agent).\(tier) is \"\(raw)\", not one of \(known)")
                }
                result[agent, default: [:]][tier] = effort
            }
        }
        return result
    }

    /// Re-assembles `settings` and `extras` into the same top-level shape `parseLenient` reads,
    /// so a key this build doesn't model round-trips through a load and a save unchanged.
    private func encoded(_ settings: AgentModelSettings, extras: [String: JSONValue]) throws -> Data {
        var top = extras
        top[Self.modelsKey] = .object(settings.models.mapValues { tiers in
            JSONValue.object(tiers.mapValues(JSONValue.string))
        })
        top[Self.defaultTiersKey] = .object(settings.defaultTiers.mapValues(JSONValue.string))
        top[Self.effortsKey] = .object(settings.efforts.mapValues { tiers in
            JSONValue.object(tiers.mapValues { JSONValue.string($0.rawValue) })
        })
        if !settings.disabledAgents.isEmpty {
            top[Self.disabledAgentsKey] = .array(settings.disabledAgents.sorted().map(JSONValue.string))
        }
        if settings.codeGraphEnabled {
            top[Self.codeGraphKey] = .bool(true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(top)
    }
}

/// Why `save` did not write `models.json`.
public enum AgentModelStoreRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    /// The existing file can't be read and decoded, so overwriting it risks losing data a newer
    /// build (or a hand edit) wrote that this build just can't parse yet.
    case unreadable(String)
    /// The encode-and-write itself failed (disk full, permissions, …).
    case writeFailed(String)

    public var description: String {
        switch self {
        case .unreadable(let reason):
            return "models.json can't be read: \(reason). Fix or move the file."
        case .writeFailed(let reason):
            return "models.json could not be written: \(reason)."
        }
    }
}

private extension JSONValue {
    /// This value as `[String]`, or nil if it isn't a JSON array of strings.
    var stringList: [String]? {
        guard case .array(let values) = self else { return nil }
        var result: [String] = []
        for value in values {
            guard case .string(let text) = value else { return nil }
            result.append(text)
        }
        return result
    }

    /// This value as `[String: String]`, or nil if it isn't a JSON object of strings.
    var stringTable: [String: String]? {
        guard case .object(let dict) = self else { return nil }
        var result: [String: String] = [:]
        for (key, value) in dict {
            guard case .string(let s) = value else { return nil }
            result[key] = s
        }
        return result
    }

    /// This value as `[String: [String: String]]`, or nil if it isn't a JSON object of objects
    /// of strings.
    var stringTableOfTables: [String: [String: String]]? {
        guard case .object(let dict) = self else { return nil }
        var result: [String: [String: String]] = [:]
        for (key, value) in dict {
            guard let inner = value.stringTable else { return nil }
            result[key] = inner
        }
        return result
    }
}
