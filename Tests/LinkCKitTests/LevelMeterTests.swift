import XCTest
@testable import LinkCKit

/// The dictation waveform: a microphone level as one of eight block characters, and the last twenty of them
/// scrolling left with the newest on the right.
final class LevelMeterTests: XCTestCase {
    private let silent: Character = "▁"
    private let loudest: Character = "█"

    // MARK: - Level to glyph

    func testSilenceDrawsTheLowestBar() {
        XCTAssertEqual(LevelMeter.glyph(forRMS: 0), silent)
        XCTAssertEqual(LevelMeter.glyph(forRMS: -0.5), silent)
        XCTAssertEqual(LevelMeter.glyph(forRMS: .nan), silent)
    }

    func testRoomNoiseStaysTheLowestBar() {
        XCTAssertEqual(LevelMeter.glyph(forRMS: 0.001), silent, "-60 dBFS")
    }

    func testFullScaleDrawsTheHighestBar() {
        XCTAssertEqual(LevelMeter.glyph(forRMS: 1), loudest)
        XCTAssertEqual(LevelMeter.glyph(forRMS: 4), loudest, "past full scale is clamped")
        XCTAssertEqual(LevelMeter.glyph(forRMS: .infinity), loudest)
    }

    func testTheBarsRiseWithTheLevelAndAllEightAreReachable() {
        var seen: [Character] = []
        var previous = 0
        for step in -70...0 {
            let rms = Float(pow(10, Double(step) / 20))
            let glyph = LevelMeter.glyph(forRMS: rms)
            let index = LevelMeter.glyphs.firstIndex(of: glyph)!
            XCTAssertGreaterThanOrEqual(index, previous, "\(step) dBFS must not draw lower than the quieter level before it")
            previous = index
            if !seen.contains(glyph) { seen.append(glyph) }
        }
        XCTAssertEqual(seen, LevelMeter.glyphs)
    }

    func testTheEightGlyphsAreTheBlockCharactersLowestFirst() {
        XCTAssertEqual(String(LevelMeter.glyphs), "▁▂▃▄▅▆▇█")
    }

    // MARK: - The ring

    func testANewMeterIsTwentyColumnsOfSilence() {
        let meter = LevelMeter()
        XCTAssertEqual(meter.text, String(repeating: silent, count: 20))
        XCTAssertEqual(LevelMeter.width, 20)
    }

    func testANewColumnComesInOnTheRightAndTheOthersScrollLeft() {
        var meter = LevelMeter()
        XCTAssertTrue(meter.feed(rms: 1, at: 0))
        XCTAssertEqual(meter.text, String(repeating: silent, count: 19) + String(loudest))
        XCTAssertTrue(meter.feed(rms: 0, at: LevelMeter.interval))
        XCTAssertEqual(meter.text, String(repeating: silent, count: 18) + String(loudest) + String(silent))
    }

    func testTheRingNeverGrowsAndTheOldestColumnFallsOffTheLeft() {
        var meter = LevelMeter()
        _ = meter.feed(rms: 1, at: 0)
        for tick in 1...20 { _ = meter.feed(rms: 0, at: Double(tick) * LevelMeter.interval) }
        XCTAssertEqual(meter.text.count, 20)
        XCTAssertEqual(meter.text, String(repeating: silent, count: 20), "the loud column scrolled off after twenty more")
    }

    // MARK: - Rate

    func testBuffersInsideOneIntervalMakeOneColumnOfTheirLoudest() {
        var meter = LevelMeter()
        XCTAssertTrue(meter.feed(rms: 0, at: 0))
        XCTAssertFalse(meter.feed(rms: 0.001, at: 0.01))
        XCTAssertFalse(meter.feed(rms: 1, at: 0.02), "a loud buffer in the window is held, not drawn yet")
        XCTAssertFalse(meter.feed(rms: 0, at: 0.03))
        XCTAssertTrue(meter.feed(rms: 0, at: LevelMeter.interval))
        XCTAssertEqual(meter.text.last, loudest, "the column drawn at the window's end shows the loudest buffer of the window")
    }

    func testAboutSixteenColumnsAreDrawnEachSecondWhateverTheBufferSize() {
        var meter = LevelMeter()
        var drawn = 0
        // 43 buffers a second (1024 frames at 44.1 kHz).
        for buffer in 0..<86 where meter.feed(rms: 0.1, at: Double(buffer) / 43) { drawn += 1 }
        XCTAssertTrue((30...34).contains(drawn), "two seconds drew \(drawn) columns")
    }

    func testResetBlanksTheBarAndDrawsTheNextBufferAtOnce() {
        var meter = LevelMeter()
        _ = meter.feed(rms: 1, at: 100)
        meter.reset()
        XCTAssertEqual(meter.text, String(repeating: silent, count: 20))
        XCTAssertTrue(meter.feed(rms: 1, at: 0), "the clock may restart after a reset")
    }
}

/// The pause after speech, where the recognizer's audio is cut so the words so far settle.
final class PauseDetectorTests: XCTestCase {
    func testSilenceBeforeAnyoneSpeaksIsNotAPause() {
        var detector = PauseDetector()
        for tick in 0..<100 { XCTAssertFalse(detector.feed(rms: 0, at: Double(tick) * 0.1)) }
    }

    func testAPauseIsSilenceForTheFullPauseAfterSpeech() {
        var detector = PauseDetector()
        XCTAssertFalse(detector.feed(rms: 0.2, at: 0))
        XCTAssertFalse(detector.feed(rms: 0, at: PauseDetector.pause - 0.01))
        XCTAssertTrue(detector.feed(rms: 0, at: PauseDetector.pause))
    }

    func testSpeechInsideThePauseStartsItOver() {
        var detector = PauseDetector()
        XCTAssertFalse(detector.feed(rms: 0.2, at: 0))
        XCTAssertFalse(detector.feed(rms: 0.2, at: 0.5))
        XCTAssertFalse(detector.feed(rms: 0, at: PauseDetector.pause), "only half a pause since the last word")
        XCTAssertTrue(detector.feed(rms: 0, at: 0.5 + PauseDetector.pause))
    }

    func testOnePauseIsReportedOnceUntilSomeoneSpeaksAgain() {
        var detector = PauseDetector()
        _ = detector.feed(rms: 0.2, at: 0)
        XCTAssertTrue(detector.feed(rms: 0, at: PauseDetector.pause))
        XCTAssertFalse(detector.feed(rms: 0, at: PauseDetector.pause + 1))
        _ = detector.feed(rms: 0.2, at: 10)
        XCTAssertTrue(detector.feed(rms: 0, at: 10 + PauseDetector.pause))
    }

    func testNoiseBelowSpeechIsNotSpeech() {
        var detector = PauseDetector()
        XCTAssertFalse(detector.feed(rms: 0.002, at: 0))
        XCTAssertFalse(detector.feed(rms: 0.002, at: 5))
    }

    func testResetForgetsWhoWasSpeaking() {
        var detector = PauseDetector()
        _ = detector.feed(rms: 0.2, at: 0)
        detector.reset()
        XCTAssertFalse(detector.feed(rms: 0, at: 5))
    }
}
