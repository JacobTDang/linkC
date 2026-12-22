import XCTest
@testable import LinkCKit

/// `$.sound(name)`: one of the macOS system sounds, played through the host's `playSound`, held to the same
/// rate as a mod's messages, and needing no permission.
@MainActor
final class ModSoundTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? {
        host.mods.first { $0.id == ModID(scope: .user, name: name) }
    }

    private func event(_ name: ModEventName) -> ModEvent {
        ModEvent(name: name, project: nil, payload: .object([:]))
    }

    private static let names = [
        "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink",
    ]

    func testASoundPlaysThroughTheHostWithNoPermission() async throws {
        try harness.writeMod("chime", index: #"export function register($: LinkC): void { $.sound("Glass") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "chime")?.state, .on)
        XCTAssertEqual(harness.played, ["Glass"])
    }

    func testTheHostSaysWhichModAskedForTheSound() async throws {
        try harness.writeMod("one", index: #"export function register($: LinkC): void { $.sound("Glass") }"#)
        try harness.writeMod("two", index: #"export function register($: LinkC): void { $.sound("Basso") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.plays.map(\.sound).sorted(), ["Basso", "Glass"])
        XCTAssertEqual(harness.plays.first { $0.sound == "Glass" }?.mod, ModID(scope: .user, name: "one"))
        XCTAssertEqual(harness.plays.first { $0.sound == "Basso" }?.mod, ModID(scope: .user, name: "two"))
    }

    func testEveryMacOSSystemSoundIsAccepted() async throws {
        XCTAssertEqual(ModSounds.names, Self.names)
        // One mod for each: a mod plays three in ten seconds.
        for (index, name) in Self.names.enumerated() {
            try harness.writeMod("one-\(index)", index: #"export function register($: LinkC): void { $.sound("\#(name)") }"#)
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for index in Self.names.indices { XCTAssertEqual(status(host, "one-\(index)")?.state, .on, "one-\(index)") }
        XCTAssertEqual(harness.played.sorted(), Self.names.sorted())
    }

    func testAnUnknownSoundIsAnErrorThatNamesTheChoices() async throws {
        try harness.writeMod("typo", index: """
        export function register($: LinkC): void {
          $.sound("glass")
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let list = Self.names.joined(separator: ", ")
        XCTAssertEqual(status(host, "typo")?.lastError, #"mod typo: $.sound: unknown sound "glass" (use one of: \#(list)) (index.ts:2)"#)
        XCTAssertEqual(status(host, "typo")?.state, .error)
        XCTAssertEqual(harness.played, [])
    }

    func testASoundNeedsAName() async throws {
        let calls = [("none", "$.sound()"), ("number", "$.sound(5)"), ("object", #"$.sound({ name: "Glass" })"#)]
        for (name, call) in calls {
            try harness.writeMod(name, index: "export function register($: LinkC): void {\n  \(call)\n}")
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _) in calls {
            XCTAssertEqual(status(host, name)?.lastError, "mod \(name): $.sound needs a sound name (index.ts:2)", name)
        }
        XCTAssertEqual(harness.played, [])
    }

    func testAModThatPlaysInALoopIsHeldToThreeInTenSeconds() async throws {
        try harness.writeMod("noisy", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => { for (let i = 1; i <= 5; i++) $.sound("Ping") })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.played, ["Ping", "Ping", "Ping"], "the other two were logged, not played")
        XCTAssertEqual(status(host, "noisy")?.state, .on, "being quiet is not an error")

        harness.advanceUptime(by: 9)
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.played.count, 3, "still inside the window")

        harness.advanceUptime(by: 2)
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.played.count, 6)
    }

    func testASoundHeldBackIsLoggedWithTheLimitsNumbers() async throws {
        try harness.writeMod("noisy", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => { for (let i = 1; i <= 4; i++) $.sound("Ping") })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted))
        let limit = ModToastLimiter()
        XCTAssertEqual(harness.logged, [
            "mod noisy: sound held back (more than \(limit.count) in \(Int(limit.window)) seconds): Ping",
        ])
    }

    func testSoundsAndMessagesHaveAllowancesOfTheirOwn() async throws {
        try harness.writeMod("both", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => {
            for (let i = 1; i <= 3; i++) $.toast("n" + i)
            for (let i = 1; i <= 3; i++) $.sound("Pop")
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.said, ["n1", "n2", "n3"])
        XCTAssertEqual(harness.played, ["Pop", "Pop", "Pop"])
    }

    func testTheAllowanceIsPerMod() async throws {
        for name in ["a", "b"] {
            try harness.writeMod(name, permissions: ["events"], index: """
            export function register($: LinkC): void {
              $.events.on("session.started", () => { for (let i = 1; i <= 3; i++) $.sound("Tink") })
            }
            """)
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.played.count, 6)
    }
}
