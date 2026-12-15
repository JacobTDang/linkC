import Foundation

/// The overlay linkC hands `dsh --patch <file>` on every run (docs/superpowers/specs/2026-12-07-dsh-agent-design.md §1).
/// dsh has no model flag: its model comes from the profile tree, and `--patch` layers a file over it
/// after the user's own. The overlay replaces the provider list with OpenRouter's, names the model, and
/// inside linkC inserts linkC's tool server. Nothing here is written to `~/.dsh`; the REPL writes the
/// text to a temporary file per session and removes it on exit. The text is fixed and small, so it is
/// written by hand rather than through a YAML library.
public enum DshOverlay {
    /// linkC's tool server as dsh's MCP client starts it: dsh gives a stdio server only the `env` it
    /// names (merged over a scrubbed environment), so the session's variables are listed in it.
    public struct MCPServer: Equatable, Sendable {
        public let command: String
        public let environment: [String: String]

        public init(command: String, environment: [String: String]) {
            self.command = command
            self.environment = environment
        }
    }

    /// The overlay for `model`, with linkC's tool server and its browser server when `mcp` is given. Throws, and writes nothing,
    /// for a model that is not a free OpenRouter one, an empty command, or a variable name that is not
    /// an identifier.
    public static func yaml(model: String, mcp: MCPServer? = nil) throws -> String {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DshFreeModels.isFree(id) else {
            throw LinkCError.process("\(model) is not a free DeepSeek model")
        }
        var lines = [
            "- id: llm-pi-ai",
            "  config:",
            "    providers:",
            "      openrouter:",
            "        api: openai-completions",
            "        baseURL: https://openrouter.ai/api/v1",
            "        apiKeyEnv: OPENROUTER_API_KEY",
            "        models:",
            "          - id: \(quoted(id))",
            "            input: [text, image]",
            "- id: agent-default-model",
            "  config:",
            "    provider: openrouter",
            "    model: \(quoted(id))",
        ]
        if let mcp {
            guard !mcp.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LinkCError.process("the tool server's command for dsh is empty")
            }
            lines.append("- insert:")
            for (name, args) in [(MCPRegistrar.serverName, "[]"), (MCPRegistrar.browserServerName, "[\"--browser\"]")] {
                lines += [
                    "    - id: mcp-\(name)",
                    "      name: '@deepseek-ai/dsh-mcp-client'",
                    "      config:",
                    "        serverName: \(name)",
                    "        transport: stdio",
                    "        command: \(quoted(mcp.command))",
                    "        args: \(args)",
                    "        env:" + (mcp.environment.isEmpty ? " {}" : ""),
                ]
                for (variable, value) in mcp.environment.sorted(by: { $0.key < $1.key }) {
                    guard isIdentifier(variable) else {
                        throw LinkCError.process("\"\(variable)\" is not an environment variable name dsh's tool server can be given")
                    }
                    lines.append("          \(variable): \(quoted(value))")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && first.properties.isAlphabetic) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
    }

    /// `value` as a YAML double-quoted string: backslash, quote and every control character escaped, so
    /// no value can end its string or start a new line of the document.
    static func quoted(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x85
                || scalar.value == 0x2028 || scalar.value == 0x2029:
                out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
