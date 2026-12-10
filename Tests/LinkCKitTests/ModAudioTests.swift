import Darwin
import XCTest
@testable import LinkCKit

/// The `Audio` element: what a mod may name, what linkC checks before AVFoundation plays it, and what makes it
/// the same sound across redraws.
@MainActor
final class ModAudioTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    static let mp3WithTag = Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 0, 0, 0])
    static let mp3Frame = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(count: 8)
    static let aac = Data([0xFF, 0xF1, 0x50, 0x80]) + Data(count: 8)
    static let wav = Data("RIFF".utf8) + Data([0x24, 0, 0, 0]) + Data("WAVE".utf8)
    static let m4a = Data([0, 0, 0, 0x20]) + Data("ftypM4A ".utf8)
    static let flac = Data("fLaC".utf8) + Data(count: 8)

    private func write(_ data: Data, _ name: String) throws {
        try data.write(to: URL(fileURLWithPath: harness.projectA + "/" + name))
    }

    private func audioMod(_ fields: String) throws -> ModHost {
        try harness.writeMod("sounds", in: harness.repoMods(harness.projectA), permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => [$.ui.Audio(\(fields))]) }
        """)
        return try harness.makeHost()
    }

    private func element(_ host: ModHost) -> ModElement? {
        host.surfaces(.tab, project: harness.projectA).first?.elements.first
    }

    private func source(_ host: ModHost) -> ModMediaSource? {
        guard case .audio(_, _, let source)? = element(host) else { return nil }
        return source
    }

    private func status(_ host: ModHost) -> ModStatus? { host.mods.first { $0.name == "sounds" } }

    // MARK: - The formats

    func testTheFormatIsReadFromTheFirstBytesNotTheName() {
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.mp3WithTag), "mp3")
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.mp3Frame), "mp3")
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.aac), "aac")
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.wav), "wav")
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.m4a), "m4a")
        XCTAssertEqual(ModAudioFormat.fileExtension(forHeader: Self.flac), "flac")
        XCTAssertNil(ModAudioFormat.fileExtension(forHeader: Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8)), "a video")
        XCTAssertNil(ModAudioFormat.fileExtension(forHeader: Data("RIFF".utf8) + Data(count: 4) + Data("AVI ".utf8)), "a RIFF that is not WAVE")
        XCTAssertNil(ModAudioFormat.fileExtension(forHeader: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])), "a picture")
        XCTAssertNil(ModAudioFormat.fileExtension(forHeader: Data("ID".utf8)), "too short")
    }

    // MARK: - The element

    func testAnAudioFileInTheProjectIsDrawnAsItsFileWithItsTitle() async throws {
        try write(Self.mp3WithTag + Data(count: 100), "line-01.mp3")
        let host = try audioMod(#"{ path: "line-01.mp3", title: "narration, line 1" }"#)
        await host.start(projects: [harness.projectA])
        guard case .audio(let path, let title, .file(let file))? = element(host) else {
            return XCTFail("no audio: \(String(describing: element(host))) \(status(host)?.lastError ?? "")")
        }
        let real = URL(fileURLWithPath: harness.projectA + "/line-01.mp3").resolvingSymlinksInPath().path
        XCTAssertEqual(path, real)
        XCTAssertEqual(title, "narration, line 1")
        XCTAssertEqual(file.path, real)
        XCTAssertEqual(file.size, Self.mp3WithTag.count + 100)
        XCTAssertEqual(ModMediaFile.stamp(of: real), file, "a redraw of the same file is the same sound")
    }

    func testEveryFormatIsAccepted() async throws {
        let files = ["a.mp3": Self.mp3Frame, "b.wav": Self.wav, "c.m4a": Self.m4a, "d.flac": Self.flac, "e.aac": Self.aac]
        for (name, bytes) in files {
            try write(bytes, name)
            let host = try audioMod(#"{ path: "\#(name)" }"#)
            await host.start(projects: [harness.projectA])
            guard case .file? = source(host) else { return XCTFail("\(name): \(String(describing: source(host)))") }
            host.stop()
            harness.cleanSurfaces()
        }
    }

    func testAMissingFileOrOneThatIsNotAudioSaysSoInPlace() async throws {
        let missing = try audioMod(#"{ path: "gone.mp3" }"#)
        await missing.start(projects: [harness.projectA])
        XCTAssertEqual(source(missing), .problem("no audio at gone.mp3"))
        missing.stop()
        harness.cleanSurfaces()
        try write(Data("just some text, named like a sound".utf8), "notes.mp3")
        let fake = try audioMod(#"{ path: "notes.mp3" }"#)
        await fake.start(projects: [harness.projectA])
        XCTAssertEqual(source(fake), .problem("notes.mp3 is not an MP3, WAV, M4A, AAC or FLAC file"))
        XCTAssertEqual(status(fake)?.state, .on)
    }

    func testAnAudioFileOverTheSizeLimitIsNotPlayed() async throws {
        try write(Self.wav, "long.wav")
        XCTAssertEqual(truncate(harness.projectA + "/long.wav", off_t(ModRuntime.audioLimit + 1)), 0)
        let host = try audioMod(#"{ path: "long.wav" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(source(host), .problem("long.wav is \(ModRuntime.audioLimit / 1_048_576 + 1) MB, over the \(ModRuntime.audioLimit / 1_048_576) MB limit"))
    }

    func testAnAudioFileOutsideTheProjectFailsTheRender() async throws {
        try Self.mp3Frame.write(to: harness.root.appendingPathComponent("outside.mp3"))
        let host = try audioMod(#"{ path: "../outside.mp3" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host)?.state, .error)
        XCTAssertTrue(status(host)?.lastError?.contains(#"Audio "../outside.mp3" is outside this repo"#) == true, status(host)?.lastError ?? "")
    }

    func testAnUnknownFieldOrALongTitleIsHandledLikeAnyElement() async throws {
        let bad = try audioMod(#"{ path: "a.mp3", autoplay: true }"#)
        await bad.start(projects: [harness.projectA])
        XCTAssertTrue(status(bad)?.lastError?.contains(#"Audio has no field "autoplay" (it has the fields path, title)"#) == true,
                      status(bad)?.lastError ?? "")
        bad.stop()
        harness.cleanSurfaces()
        let long = try audioMod(#"{ path: "a.mp3", title: "\#(String(repeating: "x", count: 300))" }"#)
        await long.start(projects: [harness.projectA])
        guard case .audio(_, let title?, _)? = element(long) else { return XCTFail("no audio") }
        XCTAssertEqual(title.count, ModElement.lineLimit, "a title is one line, cut with …")
    }

    func testAnAudioPlayerIsNotABottomBarLine() {
        let json: JSONValue = .array([.object(["type": .string("Audio"), "path": .string("a.mp3")])])
        XCTAssertThrowsError(try ModElement.decodeRender(json, functionCount: 0, firstAction: 0, inline: true))
    }
}

/// The player line's arithmetic: the clock it shows, where a click on its bar seeks to, and which other
/// players stop when one starts.
final class ModAudioPlayerLineTests: XCTestCase {
    func testTheClockShowsElapsedOverLengthInMinutesAndSeconds() {
        XCTAssertEqual(ModAudioClock.text(elapsed: 12.4, length: 100), "0:12/1:40")
        XCTAssertEqual(ModAudioClock.text(elapsed: 0, length: nil), "0:00/-:--", "the length is not read yet")
        XCTAssertEqual(ModAudioClock.text(elapsed: 3725, length: 3725), "1:02:05/1:02:05")
        XCTAssertEqual(ModAudioClock.text(elapsed: .nan, length: .infinity), "0:00/-:--")
    }

    func testTheBarShowsTheShareHeardAndAClickSeeksToItsPlace() {
        XCTAssertEqual(ModAudioClock.percent(elapsed: 25, length: 100), 25)
        XCTAssertEqual(ModAudioClock.percent(elapsed: 5, length: nil), 0)
        XCTAssertEqual(ModAudioClock.percent(elapsed: 120, length: 100), 100)
        XCTAssertEqual(ModAudioClock.seek(x: 30, width: 120, length: 80), 20)
        XCTAssertEqual(ModAudioClock.seek(x: -4, width: 120, length: 80), 0)
        XCTAssertEqual(ModAudioClock.seek(x: 500, width: 120, length: 80), 80)
        XCTAssertNil(ModAudioClock.seek(x: 30, width: 120, length: nil), "nothing to seek in before the length is known")
        XCTAssertNil(ModAudioClock.seek(x: 30, width: 0, length: 80))
    }

    func testStartingOnePlayerStopsEveryOther() {
        var solo = ModSoundSolo<String>()
        XCTAssertEqual(solo.start(.audio("a")), [])
        XCTAssertEqual(solo.start(.audio("b")), [.audio("a")])
        XCTAssertEqual(solo.start(.audio("b")), [], "starting the one already playing stops nothing")
        solo.stopped(.audio("b"))
        XCTAssertEqual(solo.start(.audio("c")), [], "a paused player is not stopped again")
        solo.stopped(.audio("x"))
        XCTAssertEqual(solo.playing, .audio("c"), "a player that was not playing stopping changes nothing")
    }
}
