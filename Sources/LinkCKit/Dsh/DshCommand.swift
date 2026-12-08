import Foundation

/// `linkc dsh [--resume <session id>] [--model <id>] [--prompt <text>]`: the REPL a linkC dsh terminal runs
/// (`DshREPL`). The word `dsh` is the REPL here, not a request to open an agent as `linkc <agent>` is.
public enum DshCommand {
    /// The environment variable a linkC terminal sets to the file the REPL writes its dsh session id to.
    public static let sessionFileVariable = "LINKC_DSH_SESSION_FILE"

    public static let usage = """
        Usage: linkc dsh [--resume <session id>] [--model <id>] [--prompt <text>]

        Chat with DeepSeek Harness (dsh) on OpenRouter's free models. Each message runs
        `dsh --profile headless` once; the session carries on between messages. dsh keeps the
        OpenRouter key itself (OPENROUTER_API_KEY in ~/.dsh/.env); linkC never edits ~/.dsh.
          --resume <session id>  continue a dsh session (its id is printed as "dsh session <id>")
          --model <id>           an OpenRouter free model, as vendor/model:free
                                 (default: \(DshFreeModels.defaultModel))
          --prompt <text>        run a first task right away
          -h, --help             show this help
        At the prompt: Ctrl-D exits. While a run is live: Ctrl-C stops that run, not the REPL.
        """

    public struct Options: Equatable, Sendable {
        public var resume: String?
        public var model: String?
        public var prompt: String?

        public init(resume: String?, model: String?, prompt: String?) {
            self.resume = resume
            self.model = model
            self.prompt = prompt
        }
    }

    public enum Parsed: Equatable, Sendable {
        case help
        case run(Options)
    }

    public struct UsageError: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// `arguments` are the ones after `dsh`.
    public static func parse(_ arguments: [String]) throws -> Parsed {
        var options = Options(resume: nil, model: nil, prompt: nil)
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            switch argument {
            case "--help", "-h":
                return .help
            case "--resume", "--model", "--prompt":
                guard index < arguments.count,
                      case let value = arguments[index].trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty else { throw UsageError(description: "\(argument) needs a value") }
                index += 1
                switch argument {
                case "--resume": options.resume = value
                case "--model": options.model = value
                default: options.prompt = value
                }
            default:
                if argument.hasPrefix("-") { throw UsageError(description: "unknown option \(argument)") }
                throw UsageError(description: "unexpected argument \"\(argument)\": pass the first task with --prompt")
            }
        }
        return .run(options)
    }
}
