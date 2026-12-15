import XCTest
@testable import LinkCKit

/// The per-run overlay linkC hands `dsh --patch` (spec §1, §2): the model on OpenRouter and, inside
/// linkC, linkC's tool server. Pure text: the REPL writes it to a temporary file.
final class DshOverlayTests: XCTestCase {
    private let model = "nvidia/nemotron-3.5-super-vl:free"

    func testTheModelOverlayIsTheSpecsYAML() throws {
        XCTAssertEqual(try DshOverlay.yaml(model: model), """
            - id: llm-pi-ai
              config:
                providers:
                  openrouter:
                    api: openai-completions
                    baseURL: https://openrouter.ai/api/v1
                    apiKeyEnv: OPENROUTER_API_KEY
                    models:
                      - id: "nvidia/nemotron-3.5-super-vl:free"
                        input: [text, image]
            - id: agent-default-model
              config:
                provider: openrouter
                model: "nvidia/nemotron-3.5-super-vl:free"

            """)
    }

    func testLinkCsToolServerIsInsertedWithTheSessionsEnvironment() throws {
        let mcp = DshOverlay.MCPServer(
            command: "/Users/someone/.local/bin/linkc-mcp",
            environment: ["LINKC_SESSION": "S-1", "LINKC_AGENT": "dsh"])
        XCTAssertEqual(try DshOverlay.yaml(model: model, mcp: mcp), try DshOverlay.yaml(model: model) + """
            - insert:
                - id: mcp-linkc-multiplier
                  name: '@deepseek-ai/dsh-mcp-client'
                  config:
                    serverName: linkc-multiplier
                    transport: stdio
                    command: "/Users/someone/.local/bin/linkc-mcp"
                    args: []
                    env:
                      LINKC_AGENT: "dsh"
                      LINKC_SESSION: "S-1"
                - id: mcp-linkc-browser
                  name: '@deepseek-ai/dsh-mcp-client'
                  config:
                    serverName: linkc-browser
                    transport: stdio
                    command: "/Users/someone/.local/bin/linkc-mcp"
                    args: ["--browser"]
                    env:
                      LINKC_AGENT: "dsh"
                      LINKC_SESSION: "S-1"

            """)
    }

    func testAPaidModelIsRefusedAndNothingIsWritten() {
        XCTAssertThrowsError(try DshOverlay.yaml(model: "deepseek/deepseek-v4")) { error in
            XCTAssertTrue(String(describing: error).contains("deepseek/deepseek-v4 is not a free DeepSeek model"), "\(error)")
        }
    }

    /// Every dynamic value is a quoted YAML string, so a path with a space, a quote or a backslash cannot change the document.
    func testValuesAreQuotedSoTheyCannotBreakOutOfTheirString() throws {
        let mcp = DshOverlay.MCPServer(
            command: "/Users/some one/\"bin\"\\linkc-mcp", environment: ["LINKC_SESSION": "a\nb: c"])
        let yaml = try DshOverlay.yaml(model: model, mcp: mcp)
        XCTAssertTrue(yaml.contains(#"command: "/Users/some one/\"bin\"\\linkc-mcp""#), yaml)
        XCTAssertTrue(yaml.contains(#"LINKC_SESSION: "a\nb: c""#), yaml)
    }

    func testAnEnvironmentVariableNameThatIsNotAnIdentifierIsRefused() {
        let mcp = DshOverlay.MCPServer(command: "/x/linkc-mcp", environment: ["A: B": "1"])
        XCTAssertThrowsError(try DshOverlay.yaml(model: model, mcp: mcp))
    }

    func testAnEmptyCommandIsRefused() {
        XCTAssertThrowsError(try DshOverlay.yaml(model: model, mcp: DshOverlay.MCPServer(command: " ", environment: [:])))
    }
}
