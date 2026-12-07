@preconcurrency import AVFoundation
import XCTest
@testable import LinkCKit

/// The microphone tap's block runs on an audio thread. Formed inside a main-actor method it inherits that actor,
/// and Swift 6 traps on its first buffer (`_dispatch_assert_queue_fail`) — in the app, the moment dictation
/// starts. This drives a real `AVAudioEngine` in offline rendering mode, which needs no microphone, through the
/// code `SpeechDictationEngine` installs its tap with, from the main actor as the app does.
@MainActor
final class AudioTapTests: XCTestCase {
    func testABufferFromTheAudioThreadReachesTheMainActorWithoutTrapping() throws {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        let delivered = expectation(description: "a buffer reaches the main actor")
        delivered.assertForOverFulfill = false
        AudioTap.install(on: engine.mainMixerNode, format: nil) { buffer in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertGreaterThan(buffer.frameLength, 0)
            delivered.fulfill()
        }
        try engine.start()
        player.play()

        nonisolated(unsafe) let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
        nonisolated(unsafe) let rendering = engine
        DispatchQueue.global().async {
            for _ in 0..<5 { _ = try? rendering.renderOffline(1024, to: output) }
        }
        wait(for: [delivered], timeout: 10)
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.stop()
    }
}
