import Darwin
import XCTest
@testable import LinkCKit

/// The `Video` element: what a mod may name, what linkC checks before it hands the file to AVFoundation, and
/// what makes a video the same one across redraws.
@MainActor
final class ModVideoTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    /// The first bytes of an MP4: a `ftyp` box with the brand `isom`. linkC reads no further.
    static let mp4Header = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data([0, 0, 2, 0]) + Data("isomiso2".utf8)
    static let movHeader = Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8) + Data([0, 0, 2, 0]) + Data("qt  ".utf8)

    private func write(_ data: Data, _ name: String) throws {
        try data.write(to: URL(fileURLWithPath: harness.projectA + "/" + name))
    }

    private func videoMod(_ fields: String, permissions: [String] = ["tab"]) throws -> ModHost {
        try harness.writeMod("clips", in: harness.repoMods(harness.projectA), permissions: permissions, index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => [$.ui.Video(\(fields))]) }
        """)
        return try harness.makeHost()
    }

    private func element(_ host: ModHost) -> ModElement? {
        host.surfaces(.tab, project: harness.projectA).first?.elements.first
    }

    private func source(_ host: ModHost) -> ModMediaSource? {
        guard case .video(_, _, let source)? = element(host) else { return nil }
        return source
    }

    private func status(_ host: ModHost) -> ModStatus? { host.mods.first { $0.name == "clips" } }

    // MARK: - The element

    func testAVideoInTheProjectIsDrawnAsItsFileWithItsSizeAndTime() async throws {
        try write(Self.mp4Header + Data(count: 100), "clip.mp4")
        let host = try videoMod(#"{ path: "clip.mp4", maxHeight: 10 }"#)
        await host.start(projects: [harness.projectA])
        guard case .video(let path, let maxHeight, .file(let file))? = element(host) else {
            return XCTFail("no video: \(String(describing: element(host))) \(status(host)?.lastError ?? "")")
        }
        let real = URL(fileURLWithPath: harness.projectA + "/clip.mp4").resolvingSymlinksInPath().path
        XCTAssertEqual(path, real)
        XCTAssertEqual(maxHeight, 10)
        XCTAssertEqual(file.path, real)
        XCTAssertEqual(file.size, Self.mp4Header.count + 100)
    }

    func testAMovAndAnM4vAreVideosToo() async throws {
        try write(Self.movHeader, "take.mov")
        try write(Data([0, 0, 0, 0x14]) + Data("ftypM4V ".utf8) + Data([0, 0, 0, 1]) + Data("M4V ".utf8), "take.m4v")
        for name in ["take.mov", "take.m4v"] {
            let host = try videoMod(#"{ path: "\#(name)" }"#)
            await host.start(projects: [harness.projectA])
            guard case .file? = source(host) else { return XCTFail("\(name): \(String(describing: source(host)))") }
            host.stop()
            harness.cleanSurfaces()
        }
    }

    func testAVideoThatIsNotThereSaysSoInPlace() async throws {
        let host = try videoMod(#"{ path: "nothing.mp4" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(source(host), .problem("no video at nothing.mp4"))
        XCTAssertEqual(status(host)?.state, .on)
    }

    func testAFileThatIsNotAVideoByItsFirstBytesSaysSoInPlace() async throws {
        try write(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]), "fake.mp4")
        try write(Data([0, 0, 0, 0x18]) + Data("ftypheic".utf8) + Data(count: 12), "photo.mp4")
        for name in ["fake.mp4", "photo.mp4"] {
            let host = try videoMod(#"{ path: "\#(name)" }"#)
            await host.start(projects: [harness.projectA])
            XCTAssertEqual(source(host), .problem("\(name) is not an MP4, MOV or M4V video"), name)
            host.stop()
            harness.cleanSurfaces()
        }
    }

    func testAFolderOrAPipeIsNotAVideo() async throws {
        XCTAssertEqual(mkfifo(harness.projectA + "/pipe.mp4", 0o600), 0)
        let host = try videoMod(#"{ path: "pipe.mp4" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(source(host), .problem("pipe.mp4 is not a regular file"))
    }

    func testAVideoOverTheSizeLimitIsNotShown() async throws {
        let path = harness.projectA + "/huge.mp4"
        try write(Self.mp4Header, "huge.mp4")
        // Sparse: the size is what is checked, and nothing is read past the header.
        XCTAssertEqual(truncate(path, off_t(ModRuntime.videoLimit + 1)), 0)
        let host = try videoMod(#"{ path: "huge.mp4" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(source(host), .problem("huge.mp4 is \(ModRuntime.videoLimit / 1_048_576 + 1) MB, over the \(ModRuntime.videoLimit / 1_048_576) MB limit"))
    }

    func testAVideoOutsideTheProjectFailsTheRender() async throws {
        try Self.mp4Header.write(to: harness.root.appendingPathComponent("outside.mp4"))
        let host = try videoMod(#"{ path: "../outside.mp4" }"#)
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host)?.state, .error)
        XCTAssertTrue(status(host)?.lastError?.contains(#"Video "../outside.mp4" is outside this repo"#) == true, status(host)?.lastError ?? "")
    }

    func testAnUnknownFieldOrABadHeightIsRefusedWhereTheElementIsMade() async throws {
        let unknown = try videoMod(#"{ path: "a.mp4", loop: true }"#)
        await unknown.start(projects: [harness.projectA])
        XCTAssertTrue(status(unknown)?.lastError?.contains(#"Video has no field "loop" (it has the fields path, maxHeight)"#) == true,
                      status(unknown)?.lastError ?? "")
        unknown.stop()
        harness.cleanSurfaces()
        let tall = try videoMod(#"{ path: "a.mp4", maxHeight: 0 }"#)
        await tall.start(projects: [harness.projectA])
        XCTAssertTrue(status(tall)?.lastError?.contains("Video maxHeight must be a whole number of rows from 1 to 100") == true,
                      status(tall)?.lastError ?? "")
    }

    func testAVideoIsNotOneLineSoTheBottomBarRefusesIt() throws {
        let json: JSONValue = .array([.object(["type": .string("Video"), "path": .string("a.mp4")])])
        XCTAssertThrowsError(try ModElement.decodeRender(json, functionCount: 0, firstAction: 0, inline: true)) {
            XCTAssertEqual(($0 as? ModElementError)?.message, "a bottom-bar widget is one line: only Text, Meter, Button, Badge and Row of those")
        }
    }

    // MARK: - The same video across redraws

    func testARedrawOfTheSameFileIsTheSameVideoAndARewriteIsANewOne() async throws {
        try write(Self.mp4Header + Data(count: 10), "clip.mp4")
        let host = try videoMod(#"{ path: "clip.mp4" }"#)
        await host.start(projects: [harness.projectA])
        guard case .file(let first)? = source(host) else { return XCTFail("no video") }

        XCTAssertEqual(ModMediaFile.stamp(of: first.path), first, "nothing changed: the same video")

        try write(Self.mp4Header + Data(count: 20), "clip.mp4")
        let second = try XCTUnwrap(ModMediaFile.stamp(of: first.path))
        XCTAssertNotEqual(second, first, "the file was rewritten: a new video")
        XCTAssertEqual(second.path, first.path)
    }

    // MARK: - The formats linkC plays

    func testTheFormatIsReadFromTheFtypBoxNotTheName() {
        XCTAssertEqual(ModVideoFormat.fileExtension(forHeader: Self.mp4Header), "mp4")
        XCTAssertEqual(ModVideoFormat.fileExtension(forHeader: Self.movHeader), "mov")
        XCTAssertEqual(ModVideoFormat.fileExtension(forHeader: Data([0, 0, 0, 0x14]) + Data("ftypM4V ".utf8) + Data(count: 8)), "m4v")
        XCTAssertNil(ModVideoFormat.fileExtension(forHeader: Data([0, 0, 0, 0x14]) + Data("ftypM4A ".utf8) + Data(count: 8)), "audio")
        XCTAssertNil(ModVideoFormat.fileExtension(forHeader: Data([0, 0, 0, 0x14]) + Data("ftypavif".utf8) + Data(count: 8)), "a picture")
        XCTAssertNil(ModVideoFormat.fileExtension(forHeader: Data("ftyp".utf8)), "too short")
        XCTAssertNil(ModVideoFormat.fileExtension(forHeader: Data()), "empty")
    }
}

/// A `Video`'s sound: off until the user turns it on, and then one sound at a time across linkC, with `Audio`.
final class ModVideoSoundTests: XCTestCase {
    func testAVideoIsSilentUntilItsSoundIsTurnedOn() {
        var solo = ModSoundSolo<String>()
        XCTAssertFalse(solo.soundOn(video: "clip"))
        XCTAssertEqual(solo.start(.video("clip")), [])
        XCTAssertTrue(solo.soundOn(video: "clip"))
        solo.stopped(.video("clip"))
        XCTAssertFalse(solo.soundOn(video: "clip"), "a second click mutes it again")
    }

    func testTurningOnAVideosSoundPausesThePlayingAudio() {
        var solo = ModSoundSolo<String>()
        _ = solo.start(.audio("song"))
        XCTAssertEqual(solo.start(.video("clip")), [.audio("song")])
        XCTAssertTrue(solo.soundOn(video: "clip"))
    }

    func testTurningOnAVideosSoundMutesTheOtherVideo() {
        var solo = ModSoundSolo<String>()
        _ = solo.start(.video("one"))
        XCTAssertEqual(solo.start(.video("two")), [.video("one")])
        XCTAssertFalse(solo.soundOn(video: "one"))
        XCTAssertTrue(solo.soundOn(video: "two"))
    }

    func testStartingAnAudioMutesTheVideo() {
        var solo = ModSoundSolo<String>()
        _ = solo.start(.video("clip"))
        XCTAssertEqual(solo.start(.audio("song")), [.video("clip")])
        XCTAssertFalse(solo.soundOn(video: "clip"))
    }

    func testAVideoKeepsItsSoundWhileItIsTheSameFileAndARewrittenOneStartsSilent() {
        var solo = ModSoundSolo<ModMediaFile>()
        let file = ModMediaFile(path: "/p/clip.mp4", size: 10, inode: 7, modified: 100)
        _ = solo.start(.video(file))
        let redrawn = ModMediaFile(path: "/p/clip.mp4", size: 10, inode: 7, modified: 100)
        XCTAssertTrue(solo.soundOn(video: redrawn), "the same path, size, inode and time is the same video")
        for rewritten in [
            ModMediaFile(path: "/p/clip.mp4", size: 10, inode: 7, modified: 101),
            ModMediaFile(path: "/p/clip.mp4", size: 11, inode: 7, modified: 100),
            ModMediaFile(path: "/p/clip.mp4", size: 10, inode: 8, modified: 100),
        ] {
            XCTAssertFalse(solo.soundOn(video: rewritten))
        }
    }
}
