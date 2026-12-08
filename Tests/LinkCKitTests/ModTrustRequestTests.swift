import XCTest
@testable import LinkCKit

/// What the trust prompt says, as words: kept out of the dialog so it is tested.
final class ModTrustRequestTests: XCTestCase {
    private let id = ModID(scope: .repo(project: "/work/roblox-automation"), name: "progress")
    private let manifest = ModManifest(name: "progress", version: "1.2.0", permissions: [.tab, .data])

    func testAFirstAskKeepsTheCurrentWording() {
        let request = ModTrustRequest(mod: id, manifest: manifest)
        XCTAssertEqual(request.title, #"Trust mod "progress" from roblox-automation?"#)
        XCTAssertNil(request.why)
        XCTAssertEqual(request.message, """
        Version 1.2.0. It can: add a tab, receive agent data.

        A repo mod is code the repo ships. linkC runs it only if you trust it, and asks again when its code changes.
        """)
    }

    func testAnAskAboutChangedCodeSaysSoFirst() {
        let trusted = ModTrustRequest(mod: id, manifest: manifest, reason: .codeChanged(previously: .trusted))
        XCTAssertEqual(trusted.title, #"Trust mod "progress" from roblox-automation?"#)
        XCTAssertEqual(trusted.why, "Its code changed since you trusted it.")
        XCTAssertTrue(trusted.message.hasPrefix("Its code changed since you trusted it.\n\nVersion 1.2.0. It can: add a tab, receive agent data."),
                      trusted.message)

        let declined = ModTrustRequest(mod: id, manifest: manifest, reason: .codeChanged(previously: .declined))
        XCTAssertEqual(declined.why, "Its code changed since you declined it.")
    }
}
