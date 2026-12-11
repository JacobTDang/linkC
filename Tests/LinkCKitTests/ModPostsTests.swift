import CryptoKit
import XCTest
@testable import LinkCKit

/// The post store both processes use: where posts live, what one is, how one is written and pruned, and the
/// list of mods linkC publishes for the MCP side.
final class ModPostsTests: XCTestCase {
    private var root: URL!
    private var location: ModPostLocation!
    private var ticks: Ticks!

    /// The writer's clock and suffixes, which it may call from any thread.
    private final class Ticks: @unchecked Sendable {
        var time = Date(timeIntervalSince1970: 1_800_000_000.123)
        var count = 0
    }

    private let project = "/work/roblox-automation"
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-posts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        location = ModPostLocation(root: root.appendingPathComponent("mod-posts"))
        ticks = Ticks()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A writer whose clock moves a millisecond with each post and whose suffixes count up.
    private func makeWriter() -> ModPostWriter {
        ModPostWriter(
            location: location,
            now: { [ticks] in
                ticks!.time = ticks!.time.addingTimeInterval(0.001)
                return ticks!.time
            },
            suffix: { [ticks] in
                ticks!.count += 1
                return String(format: "%04x", ticks!.count)
            })
    }

    private let sender = ModPost.Sender(agent: "claude", sessionId: "S-1")
    private var repoMod: ModID { ModID(scope: .repo(project: project), name: "progress") }
    private let userMod = ModID(scope: .user, name: "sounds")

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: - Where posts live

    func testARepoModsPostsLiveUnderTheFirstSixteenHexOfTheProjectsHash() {
        let digest = SHA256.hash(data: Data(project.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(ModPostLocation.projectKey(project), String(digest.prefix(16)))
        XCTAssertEqual(ModPostLocation.projectKey(project).count, 16)
        XCTAssertEqual(location.folder(for: repoMod).path, location.root.path + "/" + ModPostLocation.projectKey(project) + "/progress")
    }

    func testAUserModsPostsLiveUnderUser() {
        XCTAssertEqual(location.folder(for: userMod).path, location.root.path + "/user/sounds")
    }

    func testTheProjectKeyIsOfTheCanonicalPath() throws {
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        XCTAssertEqual(ModPostLocation.projectKey(root.appendingPathComponent("link").path), ModPostLocation.projectKey(real.path))
    }

    func testTheMainFileListsTheMods() {
        XCTAssertEqual(location.modsFile.path, location.root.path + "/mods.json")
    }

    // MARK: - Writing a post

    func testAPostIsOneFileNamedByTimeAndAShortRandomSuffix() throws {
        let receipt = try makeWriter().post(to: repoMod, data: .object(["step": .string("retest"), "pct": .double(0.4)]), image: nil, from: sender)
        XCTAssertEqual(receipt.file.deletingLastPathComponent().path, location.folder(for: repoMod).path)
        XCTAssertEqual(receipt.file.lastPathComponent, "001800000000124-0001.json")
        XCTAssertNil(receipt.image)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt.file)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["data", "from", "at"], "no image key without an image")
        XCTAssertEqual((object["data"] as? [String: Any])?["step"] as? String, "retest")
        XCTAssertEqual(object["from"] as? [String: String], ["agent": "claude", "sessionId": "S-1"])
        XCTAssertEqual(object["at"] as? String, "2027-01-15T08:00:00Z")
    }

    func testAPostFromACallerWithNoSessionLeavesTheSessionOut() throws {
        let receipt = try makeWriter().post(to: userMod, data: .null, image: nil, from: ModPost.Sender(agent: "codex", sessionId: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt.file)) as? [String: Any])
        XCTAssertEqual(object["from"] as? [String: String], ["agent": "codex"])
        XCTAssertTrue(object["data"] is NSNull, "any JSON value is data, null included")
    }

    func testNothingIsLeftBesideThePostButThePost() throws {
        _ = try makeWriter().post(to: repoMod, data: .int(1), image: nil, from: sender)
        let names = try FileManager.default.contentsOfDirectory(atPath: location.folder(for: repoMod).path)
        XCTAssertEqual(names.count, 1, "\(names)")
        XCTAssertTrue(names[0].hasSuffix(".json"))
    }

    func testAnImageIsCopiedIntoTheImagesFolderAndNamedByAbsolutePath() throws {
        let source = try file("project/frames/sheet-01.png", png)
        let receipt = try makeWriter().post(to: repoMod, data: .string("hi"), image: source, from: sender)
        let copy = try XCTUnwrap(receipt.image)
        XCTAssertEqual(copy.deletingLastPathComponent().path, location.folder(for: repoMod).path + "/images")
        XCTAssertEqual(try Data(contentsOf: copy), png)
        XCTAssertEqual(try Data(contentsOf: source), png, "the original stays where it was")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt.file)) as? [String: Any])
        XCTAssertEqual(object["image"] as? String, copy.path)
        XCTAssertTrue(copy.path.hasPrefix("/"), "absolute")
    }

    func testAJpegIsAcceptedToo() throws {
        let source = try file("shot.bin", jpeg)
        let receipt = try makeWriter().post(to: userMod, data: .int(2), image: source, from: sender)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(receipt.image)), jpeg)
    }

    // MARK: - Videos

    private let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data([0, 0, 2, 0]) + Data("isomiso2".utf8)
    private let mov = Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8) + Data([0, 0, 2, 0]) + Data("qt  ".utf8)

    func testAVideoIsCopiedIntoTheVideosFolderAndNamedByAbsolutePath() throws {
        let source = try file("project/renders/take-01.mp4", mp4 + Data(count: 1000))
        let receipt = try makeWriter().post(to: repoMod, data: .string("hi"), image: nil, video: source, from: sender)
        let copy = try XCTUnwrap(receipt.video)
        XCTAssertEqual(copy.deletingLastPathComponent().path, location.folder(for: repoMod).path + "/videos")
        XCTAssertEqual(copy.pathExtension, "mp4")
        XCTAssertEqual(try Data(contentsOf: copy), mp4 + Data(count: 1000))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt.file)) as? [String: Any])
        XCTAssertEqual(object["video"] as? String, copy.path)
        XCTAssertNil(object["image"], "no image key without an image")
        let read = try ModPosts.read(receipt.file.lastPathComponent, in: location.folder(for: repoMod))
        XCTAssertEqual(read.video, copy.path)
        guard case .object(let delivered) = read.json else { return XCTFail("a post is an object") }
        XCTAssertEqual(delivered["video"], .string(copy.path), "the mod gets post.video")
    }

    func testAMovKeepsItsKindAndAPictureAndAVideoGoTogether() throws {
        let video = try file("take.bin", mov)
        let picture = try file("sheet.png", png)
        let receipt = try makeWriter().post(to: userMod, data: .null, image: picture, video: video, from: sender)
        XCTAssertEqual(try XCTUnwrap(receipt.video).pathExtension, "mov")
        XCTAssertNotNil(receipt.image)
    }

    func testAVideoThatIsNotOneByItsFirstBytesIsRefused() throws {
        let writer = makeWriter()
        let named = try file("lies.mp4", png)
        assertRefused(.videoNotAVideo(named.path), { _ = try writer.post(to: repoMod, data: .null, image: nil, video: named, from: sender) })
        XCTAssertEqual(ModPostError.videoNotAVideo("/x.mp4").errorDescription,
                       #"the video "/x.mp4" is not an MP4, MOV or M4V (its first bytes say what a file is, not its name)"#)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.folder(for: repoMod).path), "a refused video leaves nothing behind")
    }

    func testAMissingVideoOrOneThatIsNotAFileIsRefused() throws {
        let writer = makeWriter()
        let missing = root.appendingPathComponent("nowhere.mp4")
        assertRefused(.videoMissing(missing.path), { _ = try writer.post(to: repoMod, data: .null, image: nil, video: missing, from: sender) })
        let fifo = root.appendingPathComponent("pipe.mp4")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        assertRefused(.videoNotAFile(fifo.path), { _ = try writer.post(to: repoMod, data: .null, image: nil, video: fifo, from: sender) })
    }

    func testAVideoOverSixtyFourMegabytesIsRefused() throws {
        let writer = makeWriter()
        let over = try file("over.mp4", mp4)
        XCTAssertEqual(truncate(over.path, off_t(ModPosts.maxVideo + 1)), 0)
        assertRefused(.videoTooLarge(over.path, bytes: ModPosts.maxVideo + 1),
                      { _ = try writer.post(to: repoMod, data: .null, image: nil, video: over, from: sender) })
        XCTAssertEqual(ModPosts.maxVideo, 64 * 1024 * 1024)
    }

    func testAVideoGoesWithTheLastPostThatNamesIt() throws {
        let writer = makeWriter()
        let source = try file("take.mp4", mp4)
        var copies: [URL] = []
        for _ in 0..<52 { copies.append(try XCTUnwrap(writer.post(to: repoMod, data: .null, image: nil, video: source, from: sender).video)) }
        let videos = location.folder(for: repoMod).appendingPathComponent("videos")
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: videos.path))
        XCTAssertEqual(left, Set(copies.suffix(50).map(\.lastPathComponent)), "the two oldest posts' videos went with them")
    }

    func testAPostWhoseVideoIsOutsideItsVideosFolderIsRefused() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let post = ModPost(data: .null, image: nil, video: "/etc/passwd", from: sender, at: "2027-01-15T08:00:00Z")
        try JSONEncoder().encode(post).write(to: folder.appendingPathComponent("001800000000000-aaaa.json"))
        XCTAssertThrowsError(try ModPosts.read("001800000000000-aaaa.json", in: folder)) {
            XCTAssertEqual(($0 as? ModPostError)?.errorDescription, "the post 001800000000000-aaaa.json names a video outside its own videos folder")
        }
    }

    // MARK: - Audio

    private let mp3 = Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 0, 0, 0])

    func testAnAudioFileIsCopiedIntoTheAudioFolder() throws {
        let source = try file("project/narration/line-01.mp3", mp3 + Data(count: 500))
        let receipt = try makeWriter().post(to: repoMod, data: .null, image: nil, audio: source, from: sender)
        let copy = try XCTUnwrap(receipt.audio)
        XCTAssertEqual(copy.deletingLastPathComponent().path, location.folder(for: repoMod).path + "/audio")
        XCTAssertEqual(copy.pathExtension, "mp3")
        XCTAssertEqual(try Data(contentsOf: copy), mp3 + Data(count: 500))
        let read = try ModPosts.read(receipt.file.lastPathComponent, in: location.folder(for: repoMod))
        XCTAssertEqual(read.audio, copy.path)
        guard case .object(let delivered) = read.json else { return XCTFail("a post is an object") }
        XCTAssertEqual(delivered["audio"], .string(copy.path), "the mod gets post.audio")
    }

    func testAWavKeepsItsKind() throws {
        let source = try file("take.bin", Data("RIFF".utf8) + Data([0x24, 0, 0, 0]) + Data("WAVE".utf8))
        XCTAssertEqual(try XCTUnwrap(makeWriter().post(to: userMod, data: .null, image: nil, audio: source, from: sender).audio).pathExtension, "wav")
    }

    func testAudioThatIsNotAudioMissingOrTooBigIsRefused() throws {
        let writer = makeWriter()
        let named = try file("lies.mp3", png)
        assertRefused(.audioNotAudio(named.path), { _ = try writer.post(to: repoMod, data: .null, image: nil, audio: named, from: sender) })
        XCTAssertEqual(ModPostError.audioNotAudio("/x.mp3").errorDescription,
                       #"the audio "/x.mp3" is not an MP3, WAV, M4A, AAC or FLAC file (its first bytes say what a file is, not its name)"#)
        let missing = root.appendingPathComponent("nowhere.mp3")
        assertRefused(.audioMissing(missing.path), { _ = try writer.post(to: repoMod, data: .null, image: nil, audio: missing, from: sender) })
        let over = try file("over.mp3", mp3)
        XCTAssertEqual(truncate(over.path, off_t(ModPosts.maxAudio + 1)), 0)
        assertRefused(.audioTooLarge(over.path, bytes: ModPosts.maxAudio + 1),
                      { _ = try writer.post(to: repoMod, data: .null, image: nil, audio: over, from: sender) })
        XCTAssertEqual(ModPosts.maxAudio, 64 * 1024 * 1024)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.folder(for: repoMod).path), "nothing was left behind")
    }

    func testAudioGoesWithTheLastPostThatNamesIt() throws {
        let writer = makeWriter()
        let source = try file("line.mp3", mp3)
        var copies: [URL] = []
        for _ in 0..<52 { copies.append(try XCTUnwrap(writer.post(to: repoMod, data: .null, image: nil, audio: source, from: sender).audio)) }
        let folder = location.folder(for: repoMod).appendingPathComponent("audio")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(copies.suffix(50).map(\.lastPathComponent)))
    }

    func testAPostWhoseAudioIsOutsideItsAudioFolderIsRefused() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let post = ModPost(data: .null, image: nil, audio: "/etc/passwd", from: sender, at: "2027-01-15T08:00:00Z")
        try JSONEncoder().encode(post).write(to: folder.appendingPathComponent("001800000000000-aaaa.json"))
        XCTAssertThrowsError(try ModPosts.read("001800000000000-aaaa.json", in: folder)) {
            XCTAssertEqual(($0 as? ModPostError)?.errorDescription, "the post 001800000000000-aaaa.json names audio outside its own audio folder")
        }
    }

    // MARK: - What is refused

    private func assertRefused(_ expected: ModPostError, _ body: () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? ModPostError, expected, line: line) }
    }

    func testDataOverSixtyFourKilobytesAsJSONIsRefused() throws {
        let writer = makeWriter()
        // `"` + 65534 characters + `"` is 65536 bytes: the limit exactly.
        let atLimit = JSONValue.string(String(repeating: "x", count: 65_534))
        XCTAssertNoThrow(try writer.post(to: repoMod, data: atLimit, image: nil, from: sender))
        let over = JSONValue.string(String(repeating: "x", count: 65_535))
        assertRefused(.dataTooLarge(bytes: 65_537), { _ = try writer.post(to: repoMod, data: over, image: nil, from: sender) })
        XCTAssertEqual(try ModPosts.names(in: location.folder(for: repoMod)).count, 1, "the refused post wrote nothing")
    }

    func testAMissingImageIsRefused() throws {
        let writer = makeWriter()
        let missing = root.appendingPathComponent("nowhere.png")
        assertRefused(.imageMissing(missing.path), { _ = try writer.post(to: repoMod, data: .null, image: missing, from: sender) })
    }

    func testAFolderOrAFifoIsNotAnImage() throws {
        let writer = makeWriter()
        let folder = root.appendingPathComponent("a-folder.png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        assertRefused(.imageNotAFile(folder.path), { _ = try writer.post(to: repoMod, data: .null, image: folder, from: sender) })
        let fifo = root.appendingPathComponent("pipe.png")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        assertRefused(.imageNotAFile(fifo.path), { _ = try writer.post(to: repoMod, data: .null, image: fifo, from: sender) })
    }

    func testAFileThatIsNotAPngOrJpegByItsFirstBytesIsRefused() throws {
        let writer = makeWriter()
        let named = try file("lies.png", Data("GIF89a....".utf8))
        assertRefused(.imageNotAPicture(named.path), { _ = try writer.post(to: repoMod, data: .null, image: named, from: sender) })
        let empty = try file("empty.jpg", Data())
        assertRefused(.imageNotAPicture(empty.path), { _ = try writer.post(to: repoMod, data: .null, image: empty, from: sender) })
    }

    func testAnImageOverEightMegabytesIsRefused() throws {
        let writer = makeWriter()
        let limit = 8 * 1024 * 1024
        let atLimit = try file("at-limit.png", png + Data(count: limit - png.count))
        XCTAssertNoThrow(try writer.post(to: repoMod, data: .null, image: atLimit, from: sender))
        let over = try file("over.png", png + Data(count: limit - png.count + 1))
        assertRefused(.imageTooLarge(over.path, bytes: limit + 1), { _ = try writer.post(to: repoMod, data: .null, image: over, from: sender) })
    }

    func testARefusedImageLeavesNothingBehind() throws {
        let writer = makeWriter()
        let named = try file("lies.png", Data("not a picture".utf8))
        _ = try? writer.post(to: repoMod, data: .null, image: named, from: sender)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.folder(for: repoMod).path), "not even the folder")
    }

    // MARK: - Keeping the newest fifty

    func testOnlyTheNewestFiftyPostsAreKept() throws {
        let writer = makeWriter()
        var files: [URL] = []
        for number in 0..<55 { files.append(try writer.post(to: repoMod, data: .int(number), image: nil, from: sender).file) }
        let kept = try ModPosts.names(in: location.folder(for: repoMod))
        XCTAssertEqual(kept, files.suffix(50).map(\.lastPathComponent))
        XCTAssertEqual(kept.count, 50)
    }

    func testPostsOfOneModDoNotCostAnotherItsPosts() throws {
        let writer = makeWriter()
        for number in 0..<3 { _ = try writer.post(to: userMod, data: .int(number), image: nil, from: sender) }
        for number in 0..<52 { _ = try writer.post(to: repoMod, data: .int(number), image: nil, from: sender) }
        XCTAssertEqual(try ModPosts.names(in: location.folder(for: userMod)).count, 3)
        XCTAssertEqual(try ModPosts.names(in: location.folder(for: repoMod)).count, 50)
    }

    func testAnImageGoesWithTheLastPostThatNamesIt() throws {
        let writer = makeWriter()
        let source = try file("sheet.png", png)
        var copies: [URL] = []
        for _ in 0..<52 { copies.append(try XCTUnwrap(writer.post(to: repoMod, data: .null, image: source, from: sender).image)) }
        let images = location.folder(for: repoMod).appendingPathComponent("images")
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: images.path))
        XCTAssertEqual(left, Set(copies.suffix(50).map(\.lastPathComponent)), "the two oldest posts' images went with them")
    }

    func testAnImageAStillKeptPostNamesStays() throws {
        let writer = makeWriter()
        let folder = location.folder(for: repoMod)
        let first = try writer.post(to: repoMod, data: .int(0), image: try file("sheet.png", png), from: sender)
        let shared = try XCTUnwrap(first.image)
        // A later post (written by another build, say) points at the same copy.
        let shareName = "001800000100000-beef.json"
        let post = ModPost(data: .int(1), image: shared.path, from: sender, at: "2027-01-15T08:01:40Z")
        try JSONEncoder().encode(post).write(to: folder.appendingPathComponent(shareName))
        for number in 2..<51 { _ = try writer.post(to: repoMod, data: .int(number), image: nil, from: sender) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.file.path), "the oldest post was pruned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.path), "a kept post still shows it")
    }

    func testAPostThatCannotBeReadIsPrunedLikeAnyOtherAndSaidSo() throws {
        let writer = makeWriter()
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: folder.appendingPathComponent("000000000000001-0000.json"))
        var receipts: [ModPostWriter.Receipt] = []
        for number in 0..<50 { receipts.append(try writer.post(to: repoMod, data: .int(number), image: nil, from: sender)) }
        XCTAssertEqual(try ModPosts.names(in: folder).count, 50)
        XCTAssertFalse(try ModPosts.names(in: folder).contains("000000000000001-0000.json"))
        XCTAssertEqual(receipts.dropLast().compactMap(\.pruneProblem), [], "nothing was pruned before the fiftieth post")
        XCTAssertTrue(receipts.last?.pruneProblem?.contains("000000000000001-0000.json") == true, receipts.last?.pruneProblem ?? "no problem said")
    }

    // MARK: - Pruning reads posts as any other file is read

    /// 51 posts, the oldest of which is `oldest`: one more than is kept.
    private func folderOfPosts(oldest: (URL) throws -> Void) throws -> URL {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try oldest(folder.appendingPathComponent("000000000000001-aaaa.json"))
        for number in 2...51 {
            try Data("{}".utf8).write(to: folder.appendingPathComponent(String(format: "%015d-bbbb.json", number)))
        }
        return folder
    }

    private func pruneProblem(in folder: URL, line: UInt = #line) -> String? {
        do {
            try ModPosts.prune(in: folder)
            XCTFail("the unreadable post was skipped without a word", line: line)
            return nil
        } catch let error as ModPostError {
            return error.errorDescription
        } catch {
            XCTFail("\(error)", line: line)
            return nil
        }
    }

    func testAnOldPostThatIsALinkIsNotFollowedAndIsReported() throws {
        let target = try file("elsewhere/post.json", Data(#"{ "image": "\#(location.folder(for: repoMod).path)/images/kept.png" }"#.utf8))
        let folder = try folderOfPosts { link in
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        }
        let images = folder.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let image = try { let url = images.appendingPathComponent("kept.png"); try png.write(to: url); return url }()

        let problem = try XCTUnwrap(pruneProblem(in: folder))
        XCTAssertTrue(problem.contains("000000000000001-aaaa.json"), problem)
        XCTAssertTrue(problem.contains("not a regular file"), problem)
        XCTAssertEqual(try ModPosts.names(in: folder).count, 50, "the post went all the same: it was the oldest")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "what the link led to stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path), "the link was not followed, so its image was not taken for the post's")
    }

    func testAnOldPostOverTheBiggestAPostCanBeIsReported() throws {
        let folder = try folderOfPosts { try Data(count: ModPosts.maxFile + 1).write(to: $0) }
        let problem = try XCTUnwrap(pruneProblem(in: folder))
        XCTAssertTrue(problem.contains("000000000000001-aaaa.json"), problem)
        XCTAssertTrue(problem.contains("KB"), problem)
        XCTAssertEqual(try ModPosts.names(in: folder).count, 50)
    }

    func testAnOldPostThatIsNotJSONIsReported() throws {
        let folder = try folderOfPosts { try Data("garbage".utf8).write(to: $0) }
        let problem = try XCTUnwrap(pruneProblem(in: folder))
        XCTAssertTrue(problem.contains("000000000000001-aaaa.json"), problem)
        XCTAssertEqual(try ModPosts.names(in: folder).count, 50)
    }

    func testAKeptPostThatCannotBeReadIsReportedToo() throws {
        let folder = try folderOfPosts { try Data("{}".utf8).write(to: $0) }
        let kept = folder.appendingPathComponent("000000000000051-bbbb.json")
        try FileManager.default.removeItem(at: kept)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let problem = try XCTUnwrap(pruneProblem(in: folder))
        XCTAssertTrue(problem.contains("000000000000051-bbbb.json"), problem)
        XCTAssertTrue(problem.contains("not a regular file"), problem)
    }

    func testThePostsThePruneReadsAreNeverCutShortByItsLimit() throws {
        let source = try file("sheet.png", png)
        let biggest = JSONValue.string(String(repeating: "x", count: ModPosts.maxData - 2))
        let longest = ModPost.Sender(agent: String(repeating: "a", count: 200), sessionId: String(repeating: "s", count: 200))
        let writer = makeWriter()
        let first = try writer.post(to: repoMod, data: biggest, image: source, from: longest)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: first.file.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, ModPosts.maxFile, "the limit is for the biggest post the writer makes")
        _ = try writer.post(to: repoMod, data: .int(2), image: nil, from: sender)
        XCTAssertNoThrow(try ModPosts.prune(in: location.folder(for: repoMod), keep: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(first.image).path), "its image went with it: the post was read")
    }

    // MARK: - A name that is taken stays taken

    /// A writer whose clock stands still and whose suffixes run `aaaa`, `bbbb`, ...: so a test knows which names
    /// it will try, in order.
    private static func steadyWriter(_ location: ModPostLocation) -> ModPostWriter {
        let ticks = Ticks()
        return ModPostWriter(
            location: location,
            now: { Date(timeIntervalSince1970: 1_800_000_000.123) },
            suffix: {
                ticks.count += 1
                return String(repeating: Character(UnicodeScalar(UInt8(96 + ticks.count))), count: 4)
            })
    }

    func testAPostNeverReplacesAFileThatHasItsName() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let taken = folder.appendingPathComponent("001800000000123-aaaa.json")
        try Data("somebody else's post".utf8).write(to: taken)
        let receipt = try Self.steadyWriter(location).post(to: repoMod, data: .int(1), image: nil, from: sender)
        XCTAssertEqual(receipt.file.lastPathComponent, "001800000000123-bbbb.json")
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "somebody else's post")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["001800000000123-aaaa.json", "001800000000123-bbbb.json"],
                       "no temporary file is left")
    }

    func testACopiedImageNeverReplacesAFileThatHasItsName() throws {
        let images = location.folder(for: repoMod).appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let taken = images.appendingPathComponent("001800000000123-aaaa.png")
        try Data("somebody else's picture".utf8).write(to: taken)
        let receipt = try Self.steadyWriter(location).post(to: repoMod, data: .int(1), image: try file("sheet.png", png), from: sender)
        XCTAssertEqual(receipt.file.lastPathComponent, "001800000000123-bbbb.json")
        XCTAssertEqual(receipt.image?.lastPathComponent, "001800000000123-bbbb.png")
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "somebody else's picture")
        XCTAssertEqual(try ModPosts.read(receipt.file.lastPathComponent, in: location.folder(for: repoMod)).image, receipt.image?.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: images.path).sorted(),
                       ["001800000000123-aaaa.png", "001800000000123-bbbb.png"], "no temporary file is left")
    }

    func testAPostNameThatIsTakenLeavesNoCopyOfTheImageUnderTheNameItTried() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("001800000000123-aaaa.json"))
        let receipt = try Self.steadyWriter(location).post(to: repoMod, data: .int(1), image: try file("sheet.png", png), from: sender)
        XCTAssertEqual(receipt.image?.lastPathComponent, "001800000000123-bbbb.png")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("images").path), ["001800000000123-bbbb.png"],
                       "the copy made under the first name went when that name turned out to be taken")
    }

    func testWritersThatChooseTheSameNamesEachKeepTheirOwnPost() throws {
        let location = self.location!
        let image = try file("sheet.png", png)
        let count = 8
        let lock = NSLock()
        nonisolated(unsafe) var failures: [String] = []
        DispatchQueue.concurrentPerform(iterations: count) { number in
            do {
                _ = try Self.steadyWriter(location).post(
                    to: ModID(scope: .user, name: "sounds"), data: .int(number), image: number.isMultiple(of: 2) ? image : nil,
                    from: ModPost.Sender(agent: "codex", sessionId: nil))
            } catch {
                lock.lock()
                failures.append("\(error)")
                lock.unlock()
            }
        }
        XCTAssertEqual(failures, [])
        let folder = location.folder(for: userMod)
        let posts = try ModPosts.names(in: folder).map { try ModPosts.read($0, in: folder) }
        let numbers = posts.compactMap { post -> Int? in
            if case .int(let number) = post.data { return number }
            return nil
        }
        XCTAssertEqual(numbers.sorted(), Array(0..<count), "every post is there, none replaced")
        XCTAssertEqual(posts.count, count)
        let pictures = Set(posts.compactMap(\.image))
        XCTAssertEqual(pictures.count, count / 2, "each picture has a name of its own")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("images").path)).count, count / 2,
                       "and nothing else is in the images folder")
    }

    func testAWriterThatCannotFindAFreeNameSaysSo() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = ModPostWriter(location: location, now: { Date(timeIntervalSince1970: 1_800_000_000.123) }, suffix: { "aaaa" })
        let taken = folder.appendingPathComponent("001800000000123-aaaa.json")
        try Data("mine".utf8).write(to: taken)
        XCTAssertThrowsError(try writer.post(to: repoMod, data: .int(1), image: nil, from: sender)) {
            XCTAssertTrue(($0 as? ModPostError)?.errorDescription?.contains("name") == true, "\($0)")
        }
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "mine", "the post that is there stays")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["001800000000123-aaaa.json"], "and nothing is left beside it")
    }

    // MARK: - Reading posts

    func testNamesAreThePostFilesInOrderAndNothingElse() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("images"), withIntermediateDirectories: true)
        for name in ["000000000000002-bbbb.json", "000000000000001-aaaa.json", ".000000000000003-cccc.json.tmp", "notes.txt", ".hidden.json"] {
            try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
        }
        XCTAssertEqual(try ModPosts.names(in: folder), ["000000000000001-aaaa.json", "000000000000002-bbbb.json"])
        XCTAssertEqual(try ModPosts.names(in: root.appendingPathComponent("nothing-here")), [])
    }

    func testAPostIsReadBackAsItWasWritten() throws {
        let source = try file("sheet.png", png)
        let receipt = try makeWriter().post(to: repoMod, data: .object(["a": .array([.int(1), .null])]), image: source, from: sender)
        let post = try ModPosts.read(receipt.file.lastPathComponent, in: location.folder(for: repoMod))
        XCTAssertEqual(post, ModPost(data: .object(["a": .array([.int(1), .null])]), image: receipt.image?.path, from: sender, at: "2027-01-15T08:00:00Z"))
    }

    func testAPostThatIsNotAPostIsRefusedWithWhy() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: folder.appendingPathComponent("a.json"))
        try Data(#"{ "data": 1 }"#.utf8).write(to: folder.appendingPathComponent("b.json"))
        for name in ["a.json", "b.json", "missing.json"] {
            XCTAssertThrowsError(try ModPosts.read(name, in: folder), name) {
                XCTAssertTrue(($0 as? ModPostError)?.errorDescription?.hasPrefix("the post \(name) ") == true, "\($0)")
            }
        }
    }

    func testAPostWhoseImageIsOutsideItsFolderIsRefused() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, image) in ["/etc/hosts", folder.path + "/../../elsewhere.png", folder.path + "/images/../x.png", "images/sheet.png"].enumerated() {
            let post = ModPost(data: .null, image: image, from: sender, at: "2027-01-15T08:00:00Z")
            let name = "00000000000000\(index)-aaaa.json"
            try JSONEncoder().encode(post).write(to: folder.appendingPathComponent(name))
            XCTAssertThrowsError(try ModPosts.read(name, in: folder), image) {
                XCTAssertTrue(($0 as? ModPostError)?.errorDescription?.contains("image") == true, "\($0)")
            }
        }
    }

    func testAHandWrittenPostOverTheSizeLimitIsRefused() throws {
        let folder = location.folder(for: repoMod)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let big = ModPost(data: .string(String(repeating: "x", count: 70_000)), image: nil, from: sender, at: "2027-01-15T08:00:00Z")
        try JSONEncoder().encode(big).write(to: folder.appendingPathComponent("big.json"))
        XCTAssertThrowsError(try ModPosts.read("big.json", in: folder))
    }

    // MARK: - The list of mods

    private func status(_ name: String, scope: ModScope = .user, state: ModState = .on, permissions: [ModPermission] = [.data]) -> ModStatus {
        ModStatus(id: ModID(scope: scope, name: name), state: state, lastError: nil, version: "1.0.0", description: nil,
                  permissions: permissions, folder: URL(fileURLWithPath: "/tmp/\(name)"))
    }

    func testEachModIsOneEntry() {
        let entries = ModPublication.entries(for: [
            status("sounds"),
            status("progress", scope: .repo(project: project), state: .declined, permissions: [.tab]),
            status("broken", state: .error, permissions: []),
            status("quiet", state: .off),
        ])
        XCTAssertEqual(entries, [
            PublishedMod(name: "sounds", scope: "user", project: nil, state: "on", data: true),
            PublishedMod(name: "progress", scope: "repo", project: project, state: "declined", data: false),
            PublishedMod(name: "broken", scope: "user", project: nil, state: "error", data: false),
            PublishedMod(name: "quiet", scope: "user", project: nil, state: "off", data: true),
        ])
    }

    func testTheListIsWrittenAndReadBack() throws {
        let entries = ModPublication.entries(for: [status("sounds"), status("progress", scope: .repo(project: project))])
        try ModPublication.write(entries, to: location)
        XCTAssertEqual(try ModPublication.read(from: location), entries)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: location.root.path)
        XCTAssertEqual(siblings, ["mods.json"], "written atomically: no temporary file is left")
        try ModPublication.write([], to: location)
        XCTAssertEqual(try ModPublication.read(from: location), [])
    }

    func testAListThatWasNeverWrittenSaysSo() {
        XCTAssertThrowsError(try ModPublication.read(from: location)) {
            XCTAssertEqual($0 as? ModPostError, .modsNotPublished)
        }
    }

    func testAListThatCannotBeReadSaysSo() throws {
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try Data("nope".utf8).write(to: location.modsFile)
        XCTAssertThrowsError(try ModPublication.read(from: location)) {
            XCTAssertTrue(($0 as? ModPostError)?.errorDescription?.hasPrefix("linkC's list of mods cannot be read") == true, "\($0)")
        }
    }

    func testARepoModOfTheCallersProjectComesBeforeAUserModOfTheSameName() {
        let entries = [
            PublishedMod(name: "progress", scope: "user", project: nil, state: "on", data: true),
            PublishedMod(name: "progress", scope: "repo", project: "/work/other", state: "on", data: true),
            PublishedMod(name: "progress", scope: "repo", project: project, state: "on", data: true),
        ]
        XCTAssertEqual(ModPublication.resolve("progress", project: project, in: entries)?.scope, "repo")
        XCTAssertEqual(ModPublication.resolve("progress", project: project, in: entries)?.project, project)
        XCTAssertEqual(ModPublication.resolve("progress", project: "/work/third", in: entries)?.scope, "user",
                       "another project's mod is not the caller's")
        XCTAssertNil(ModPublication.resolve("missing", project: project, in: entries))
    }

    func testAPublishedModKnowsItsID() {
        XCTAssertEqual(PublishedMod(name: "p", scope: "repo", project: project, state: "on", data: true).id, ModID(scope: .repo(project: project), name: "p"))
        XCTAssertEqual(PublishedMod(name: "s", scope: "user", project: nil, state: "on", data: true).id, ModID(scope: .user, name: "s"))
    }
}
