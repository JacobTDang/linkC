import Foundation

extension MCPServer {
    static let codeGraphToolName = "linkc_code_graph"

    /// `linkc_code_graph`'s definition, or nothing while the Code graph setting is off or Graphify is not
    /// found. Both are read on every list: the setting comes from `models.json`, which the app rewrites.
    func codeGraphToolDefinitions() -> [[String: Any]] {
        guard modelSettings().codeGraphEnabled, codeGraph.resolveGraphify() != nil else { return [] }
        let budgets = CodeGraphRequest.budgetRange
        return [[
            "name": Self.codeGraphToolName,
            "description": "Use this BEFORE grepping or reading files to find where something is defined, what calls it, how two parts connect, or what a change affects; then read only the files it names. It can miss some callers, so confirm with a search before changing a signature.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mode": [
                        "type": "string",
                        "enum": ["query", "path", "explain", "affected"],
                        "description": "query (default): ask in words. path: the shortest route between two things. explain: one thing and what touches it. affected: what depends on one thing."
                    ],
                    "question": ["type": "string", "description": "For query: what you want to know."],
                    "node": ["type": "string", "description": "For explain and affected: a function, type or file name."],
                    "from": ["type": "string", "description": "For path: where the route starts."],
                    "to": ["type": "string", "description": "For path: where the route ends."],
                    "budget": ["type": "integer", "description": "For query: the most tokens the answer may use, \(budgets.lowerBound) to \(budgets.upperBound) (default 2000)."]
                ]
            ]
        ]]
    }

    /// The answer to a `linkc_code_graph` call, from the graph of this session's project root. Throws, with
    /// the reason, when the setting is off (a session started before it was turned off still lists the
    /// tool), when Graphify is not found, when `args` are wrong, or when the graph cannot answer.
    func codeGraphAnswer(_ args: [String: Any]) throws -> String {
        guard modelSettings().codeGraphEnabled else {
            throw LinkCError.server("\(Self.codeGraphToolName) is off. Turn on Code graph in linkC's Settings.")
        }
        guard let graphify = codeGraph.resolveGraphify() else {
            throw LinkCError.server("\(Self.codeGraphToolName) needs Graphify, which was not found. Install it with: \(Graphify.installCommand)")
        }
        let request = try CodeGraphRequest.parse(args)
        return try codeGraph.answer(request, root: ProjectPath.canonical(workspaceRoot), graphify: graphify)
    }
}
