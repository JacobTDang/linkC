import XCTest
@testable import LinkCKit

extension AgentProbe {
    /// For a test that builds a probe and does not look at who holds the terminal: it fails the test if the code
    /// under test asks, rather than answering from the live system.
    static let notInjected: @Sendable (pid_t, AgentKind) -> Bool = { _, _ in
        XCTFail("the test never injected agentHoldsTerminal")
        return false
    }
}
