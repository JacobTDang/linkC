import Foundation

/// What a `linkc_code_graph` call asks Graphify, checked: every value is present and trimmed, and
/// none can be read as an option.
public enum CodeGraphRequest: Equatable, Sendable {
    case query(question: String, budget: Int?)
    case path(from: String, to: String)
    case explain(node: String)
    case affected(node: String)

    /// The request `arguments` ask for. Throws a `LinkCError.server` saying what to fix. An argument
    /// the mode does not use is ignored, `budget` included: only `query` takes one.
    public static func parse(_ arguments: [String: Any]) throws -> CodeGraphRequest {
        let modes = "query, path, explain or affected"
        let mode: String
        switch arguments["mode"] {
        case nil: mode = "query"
        case let named as String where ["query", "path", "explain", "affected"].contains(named): mode = named
        case let named as String: throw LinkCError.server("mode must be \(modes), not \"\(named)\"")
        default: throw LinkCError.server("mode must be \(modes)")
        }
        switch mode {
        case "query":
            return .query(question: try value("question", in: arguments, for: mode), budget: try budget(in: arguments))
        case "path":
            guard text("from", in: arguments) != nil, text("to", in: arguments) != nil else {
                throw LinkCError.server("from and to are required for mode path")
            }
            return .path(from: try value("from", in: arguments, for: mode), to: try value("to", in: arguments, for: mode))
        case "explain":
            return .explain(node: try value("node", in: arguments, for: mode))
        default:
            return .affected(node: try value("node", in: arguments, for: mode))
        }
    }

    /// Graphify's arguments for this request on `graph`. Only `query` takes `--budget`.
    public func graphifyArguments(graph: String) -> [String] {
        switch self {
        case .query(let question, let budget):
            return ["query", question, "--graph", graph] + (budget.map { ["--budget", String($0)] } ?? [])
        case .path(let from, let to):
            return ["path", from, to, "--graph", graph]
        case .explain(let node):
            return ["explain", node, "--graph", graph]
        case .affected(let node):
            return ["affected", node, "--graph", graph]
        }
    }

    private static func text(_ key: String, in arguments: [String: Any]) -> String? {
        guard let raw = arguments[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The trimmed value of `key`. Graphify reads an argument that starts with a dash as an option,
    /// and `--graph` would point it at another file.
    private static func value(_ key: String, in arguments: [String: Any], for mode: String) throws -> String {
        guard let value = text(key, in: arguments) else {
            throw LinkCError.server("\(key) is required for mode \(mode)")
        }
        guard !value.hasPrefix("-") else { throw LinkCError.server("\(key) must not start with \"-\"") }
        return value
    }

    /// The most tokens a `query` answer may ask for. Graphify honours any number, and a large one returns an answer
    /// far larger than a session wants to read.
    public static let budgetRange = 1...8000

    private static func budget(in arguments: [String: Any]) throws -> Int? {
        guard let raw = arguments["budget"] else { return nil }
        guard let budget = raw as? Int, budgetRange.contains(budget) else {
            throw LinkCError.server("budget must be a whole number of tokens from \(budgetRange.lowerBound) to \(budgetRange.upperBound)")
        }
        return budget
    }
}
