import XCTest
@testable import LinkCKit

/// When linkC's web pages get a new graphics process because macOS reported that WebKit froze the graphics chip.
final class GraphicsFreezesTests: XCTestCase {
    private let old = "gpuEvent-com.apple.WebKit-2026-12-28-101010.ips"
    private let new = "gpuEvent-com.apple.WebKit-2026-12-29-005310.ips"

    func testReportsFromBeforeLinkCStartedAreNoFreeze() {
        var freezes = GraphicsFreezes(existing: [old])
        XCTAssertNil(freezes.restartDelay(listing: [old], at: 0))
    }

    func testANewWebKitReportRestartsOnce() {
        var freezes = GraphicsFreezes(existing: [old])
        XCTAssertEqual(freezes.restartDelay(listing: [old, new], at: 100), GraphicsFreezes.settle)
        XCTAssertNil(freezes.restartDelay(listing: [old, new], at: 101), "the same report is no second freeze")
    }

    /// macOS writes one freeze as two files a moment apart.
    func testReportsThatComeWhileARestartWaitsBelongToIt() {
        var freezes = GraphicsFreezes(existing: [])
        XCTAssertNotNil(freezes.restartDelay(listing: [new], at: 100))
        let second = "gpuEvent-com.apple.WebKit-2026-12-29-005310.000.ips"
        XCTAssertNil(freezes.restartDelay(listing: [new, second], at: 100.5))
    }

    func testOtherProgramsReportsAreLeftAlone() {
        var freezes = GraphicsFreezes(existing: [])
        XCTAssertNil(freezes.restartDelay(listing: [
            "gpuEvent-Blender-2026-12-29-005310.ips", "syspolicyd-2026-12-28-185023.ips",
            "com.apple.WebKit.GPU-2026-12-29-005310.ips",
        ], at: 100))
    }

    /// A page that freezes the chip each time is not restarted without a pause, and its last freeze is not forgotten.
    func testAFreezeSoonAfterARestartWaitsItsTurn() {
        var freezes = GraphicsFreezes(existing: [])
        XCTAssertEqual(freezes.restartDelay(listing: [old], at: 100), GraphicsFreezes.settle)
        freezes.restarted(at: 101)
        XCTAssertEqual(freezes.restartDelay(listing: [old, new], at: 111), GraphicsFreezes.interval - 10)
        freezes.restarted(at: 101 + GraphicsFreezes.interval)
        let later = "gpuEvent-com.apple.WebKit-2026-12-29-020000.ips"
        XCTAssertEqual(freezes.restartDelay(listing: [old, new, later], at: 9_000), GraphicsFreezes.settle)
    }
}
