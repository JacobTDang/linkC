import XCTest
@testable import LinkCKit

/// `linkc_mod_post`: an agent sends data (and a picture) to a mod. The tool runs in `linkc-mcp`, which cannot
/// see linkC's mods, so it reads the list linkC publishes and writes the post where linkC watches.
final class MCPServerModPostTests: XCTestCase {
    private var tempDir: URL!
    private var project: URL!
    private var other: URL!
    private var location: ModPostLocation!
    private var ticks: Ticks!

    private final class Ticks: @unchecked Sendable {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        var count = 0
    }

    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-modpost-\(UUID().uuidString)")
        project = tempDir.appendingPathComponent("roblox-automation")
        other = tempDir.appendingPathComponent("other-repo")
        for folder in [project!, other!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        location = ModPostLocation(root: tempDir.appendingPathComponent("support/mod-posts"))
        ticks = Ticks()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private var projectPath: String { ProjectPath.canonical(project.path) }

    private func makeServer(agent: String? = "claude", session: String? = "S-7") -> MCPServer {
        var env: [String: String] = [:]
        if let agent { env["LINKC_AGENT"] = agent }
        if let session { env["LINKC_SESSION"] = session }
        let writer = ModPostWriter(
            location: location,
            now: { [ticks] in
                ticks!.time = ticks!.time.addingTimeInterval(0.001)
                return ticks!.time
            },
            suffix: { [ticks] in
                ticks!.count += 1
                return String(format: "%04x", ticks!.count)
            })
        return MCPServer(
            workspaceRoot: project.path, environment: env, ancestorResolver: { _ in nil }, modelSettings: { .seeded },
            sessionResolver: { nil }, usageReaders: [:], modelLists: TestModelLists.none, modPosts: writer)
    }

    private func publish(_ entries: [PublishedMod]) throws {
        try ModPublication.write(entries, to: location)
    }

    private func repoMod(_ name: String = "progress", in path: String? = nil, state: String = "on", data: Bool = true) -> PublishedMod {
        PublishedMod(name: name, scope: "repo", project: path ?? projectPath, state: state, data: data)
    }

    private func userMod(_ name: String = "progress", state: String = "on", data: Bool = true) -> PublishedMod {
        PublishedMod(name: name, scope: "user", project: nil, state: state, data: data)
    }

    private func post(_ server: MCPServer, _ args: [String: Any]) throws -> (text: String, isError: Bool) {
        try mcpCall(server, "linkc_mod_post", args)
    }

    private func posts(of mod: ModID) throws -> [ModPost] {
        let folder = location.folder(for: mod)
        return try ModPosts.names(in: folder).map { try ModPosts.read($0, in: folder) }
    }

    private var repoID: ModID { ModID(scope: .repo(project: projectPath), name: "progress") }
    private let userID = ModID(scope: .user, name: "progress")

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = project.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: - The tool

    func testTheToolIsListedWithItsLimits() throws {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]]
        let responseData = try XCTUnwrap(makeServer().handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: responseData) as? [String: Any])?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let tool = try XCTUnwrap(tools.first { ($0["name"] as? String) == "linkc_mod_post" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(schema["properties"] as? [String: Any]).keys), ["mod", "data", "image", "video", "audio"])
        XCTAssertEqual(schema["required"] as? [String], ["mod", "data"])
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("64 KB"), description)
        XCTAssertTrue(description.contains("8 MB"), description)
        XCTAssertTrue(description.contains("PNG or JPEG"), description)
        XCTAssertTrue(description.contains("MP4, MOV or M4V"), description)
        XCTAssertTrue(description.contains("MP3, WAV, M4A, AAC or FLAC"), description)
        XCTAssertTrue(description.contains("64 MB"), description)
    }

    func testTheToolNeedsAnIdentifiedCaller() throws {
        XCTAssertFalse(MCPServer.readOnlyTools.contains("linkc_mod_post"))
        try publish([repoMod()])
        let result = try post(makeServer(agent: nil), ["mod": "progress", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, MCPServer.unidentifiedCallerMessage)
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    // MARK: - A post is delivered

    func testAPostToARepoModOfTheCallersProjectIsWrittenWhereTheAppWatches() throws {
        try publish([repoMod()])
        let result = try post(makeServer(), ["mod": "progress", "data": ["step": "retest boo-louder", "pct": 0.4]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix(#"Posted to the repo mod "progress""#), result.text)

        let names = try ModPosts.names(in: location.folder(for: repoID))
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names[0].range(of: #"^\d{15}-[0-9a-f]{4}\.json$"#, options: .regularExpression) != nil, names[0])
        let post = try XCTUnwrap(try posts(of: repoID).first)
        XCTAssertEqual(post.data, .object(["step": .string("retest boo-louder"), "pct": .double(0.4)]))
        XCTAssertEqual(post.from, ModPost.Sender(agent: "claude", sessionId: "S-7"))
        XCTAssertNil(post.image)
        XCTAssertEqual(post.at, "2027-01-15T08:00:00Z")
    }

    func testAnyJSONValueIsData() throws {
        try publish([userMod()])
        let server = makeServer(session: nil)
        for value: Any in [1, "text", true, NSNull(), [1, "two", NSNull()], ["a": ["b": [1, 2]]]] {
            let result = try post(server, ["mod": "progress", "data": value])
            XCTAssertFalse(result.isError, "\(value): \(result.text)")
        }
        let all = try posts(of: userID)
        XCTAssertEqual(all.map(\.data), [
            .int(1), .string("text"), .bool(true), .null, .array([.int(1), .string("two"), .null]),
            .object(["a": .object(["b": .array([.int(1), .int(2)])])]),
        ])
        XCTAssertNil(all[0].from.sessionId, "a caller with no session leaves it out")
    }

    func testAUserModIsFoundWhenTheProjectHasNone() throws {
        try publish([userMod()])
        let result = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix(#"Posted to the user mod "progress""#), result.text)
        XCTAssertEqual(try posts(of: userID).count, 1)
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    func testTheCallersRepoModComesBeforeAUserModOfTheSameName() throws {
        try publish([userMod(), repoMod()])
        _ = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertEqual(try posts(of: repoID).count, 1)
        XCTAssertEqual(try posts(of: userID).count, 0)
    }

    func testAnotherProjectsRepoModIsNotTheCallers() throws {
        let theirs = ProjectPath.canonical(other.path)
        try publish([repoMod(in: theirs)])
        let result = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.hasPrefix(#"Error: no mod named "progress""#), result.text)
        XCTAssertEqual(try posts(of: ModID(scope: .repo(project: theirs), name: "progress")).count, 0)
    }

    func testTheListIsReadOnEveryCall() throws {
        let server = makeServer()
        try publish([repoMod(state: "declined")])
        XCTAssertTrue(try post(server, ["mod": "progress", "data": 1]).isError)
        try publish([repoMod(state: "on")])
        XCTAssertFalse(try post(server, ["mod": "progress", "data": 1]).isError, "the owner trusted it meanwhile")
    }

    // MARK: - What is refused

    func testAnUnknownModIsNamedWithTheOnesThatAreThere() throws {
        try publish([repoMod("progress"), userMod("sounds"), repoMod("elsewhere", in: ProjectPath.canonical(other.path))])
        let result = try post(makeServer(), ["mod": "nothing", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, #"Error: no mod named "nothing" runs for this project or among linkC's user mods. Mods linkC lists for this project: progress (repo), sounds (user)."#)
    }

    func testAnUnknownModWithNoModsAtAllSaysSo() throws {
        try publish([])
        let result = try post(makeServer(), ["mod": "nothing", "data": 1])
        XCTAssertEqual(result.text, #"Error: no mod named "nothing" runs for this project or among linkC's user mods. linkC lists no mods for this project."#)
    }

    func testWithNoListFromLinkCTheToolSaysLinkCHasNotPublishedOne() throws {
        let result = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Error: linkC has not published its list of mods: linkC may be not running, or older than this tool")
    }

    func testAnUnreadableListIsReported() throws {
        try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
        try Data("nope".utf8).write(to: location.modsFile)
        let result = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.hasPrefix("Error: linkC's list of mods cannot be read"), result.text)
    }

    func testAModThatIsNotTrustedOrNotOnIsRefusedInWords() throws {
        let cases: [(state: String, words: String)] = [
            ("declined", #"Error: mod "progress" is not trusted yet. The owner can trust it in Settings > Mods; until then linkC does not run it."#),
            ("off", #"Error: mod "progress" is off. The owner can turn it on in Settings > Mods."#),
            ("error", #"Error: mod "progress" has failed and is off. Its last error is in Settings > Mods."#),
        ]
        for (state, words) in cases {
            try publish([repoMod(state: state)])
            let result = try post(makeServer(), ["mod": "progress", "data": 1])
            XCTAssertTrue(result.isError, state)
            XCTAssertEqual(result.text, words, state)
        }
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    func testAModWithoutTheDataPermissionIsRefused() throws {
        try publish([repoMod(data: false)])
        let result = try post(makeServer(), ["mod": "progress", "data": 1])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, #"Error: mod "progress" does not declare the "data" permission in its mod.json, so it cannot receive posts."#)
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    func testDataOverSixtyFourKilobytesIsRefused() throws {
        try publish([repoMod()])
        let result = try post(makeServer(), ["mod": "progress", "data": String(repeating: "x", count: 65_535)])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Error: data is 65 KB as JSON, over the 64 KB limit")
        XCTAssertEqual(try posts(of: repoID).count, 0)
        XCTAssertFalse(try post(makeServer(), ["mod": "progress", "data": String(repeating: "x", count: 65_534)]).isError, "64 KB exactly is fine")
    }

    func testMissingOrMalformedArgumentsAreNamed() throws {
        try publish([repoMod()])
        let server = makeServer()
        XCTAssertEqual(try post(server, ["data": 1]).text, "Error: Missing required argument 'mod'.")
        XCTAssertEqual(try post(server, ["mod": "", "data": 1]).text, "Error: Missing required argument 'mod'.")
        XCTAssertEqual(try post(server, ["mod": "progress"]).text, "Error: Missing required argument 'data'.")
        XCTAssertEqual(try post(server, ["mod": 3, "data": 1]).text, "Error: mod must be a mod's name.")
        XCTAssertEqual(try post(server, ["mod": "progress", "data": 1, "image": 4]).text, "Error: image must be a path to a PNG or JPEG file.")
        XCTAssertEqual(try post(server, ["mod": "progress", "data": 1, "image": ""]).text, "Error: image must be a path to a PNG or JPEG file.")
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    // MARK: - Videos

    private let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data([0, 0, 2, 0]) + Data("isomiso2".utf8)

    func testAVideoGivenRelativeToTheProjectIsCopiedIntoThePostFolder() throws {
        try publish([repoMod()])
        _ = try file("captures/take-01.mp4", mp4)
        let result = try post(makeServer(), ["mod": "progress", "data": ["step": "x"], "video": "captures/take-01.mp4"])
        XCTAssertFalse(result.isError, result.text)
        let posted = try XCTUnwrap(try posts(of: repoID).first)
        let video = try XCTUnwrap(posted.video)
        XCTAssertEqual(URL(fileURLWithPath: video).deletingLastPathComponent().path, location.folder(for: repoID).path + "/videos")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: video)), mp4)
    }

    func testAVideoThatIsNotOneOrIsNotAPathIsRefusedAndNothingIsPosted() throws {
        try publish([repoMod()])
        _ = try file("notes.mp4", Data("a text file named like a video".utf8))
        let fake = try post(makeServer(), ["mod": "progress", "data": 1, "video": "notes.mp4"])
        XCTAssertTrue(fake.isError)
        XCTAssertTrue(fake.text.contains("is not an MP4, MOV or M4V"), fake.text)
        let number = try post(makeServer(), ["mod": "progress", "data": 1, "video": 5])
        XCTAssertEqual(number.text, "Error: video must be a path to an MP4, MOV or M4V file.")
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    // MARK: - Audio

    func testAnAudioFileGivenRelativeToTheProjectIsCopiedIntoThePostFolder() throws {
        try publish([repoMod()])
        let mp3 = Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 0, 0, 0])
        _ = try file("stories/x/narration.mp3", mp3)
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "audio": "stories/x/narration.mp3"])
        XCTAssertFalse(result.isError, result.text)
        let audio = try XCTUnwrap(try posts(of: repoID).first?.audio)
        XCTAssertEqual(URL(fileURLWithPath: audio).deletingLastPathComponent().path, location.folder(for: repoID).path + "/audio")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: audio)), mp3)
    }

    func testAudioThatIsNotAudioOrNotAPathIsRefused() throws {
        try publish([repoMod()])
        _ = try file("notes.mp3", Data("text named like a sound".utf8))
        XCTAssertTrue(try post(makeServer(), ["mod": "progress", "data": 1, "audio": "notes.mp3"]).text.contains("is not an MP3, WAV, M4A, AAC or FLAC"))
        XCTAssertEqual(try post(makeServer(), ["mod": "progress", "data": 1, "audio": true]).text,
                       "Error: audio must be a path to an MP3, WAV, M4A, AAC or FLAC file.")
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    // MARK: - Images

    func testAnImageGivenRelativeToTheProjectIsCopiedIntoThePostFolder() throws {
        try publish([repoMod()])
        _ = try file("progress/critic/frames/sheet-01.png", png)
        let result = try post(makeServer(), ["mod": "progress", "data": ["step": "x"], "image": "progress/critic/frames/sheet-01.png"])
        XCTAssertFalse(result.isError, result.text)
        let posted = try XCTUnwrap(try posts(of: repoID).first)
        let image = try XCTUnwrap(posted.image)
        XCTAssertEqual(URL(fileURLWithPath: image).deletingLastPathComponent().path, location.folder(for: repoID).path + "/images")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: image)), png)
    }

    func testAnAbsoluteImagePathWorksToo() throws {
        try publish([userMod()])
        let elsewhere = tempDir.appendingPathComponent("elsewhere/shot.png")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: elsewhere)
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "image": elsewhere.path])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertNotNil(try posts(of: userID).first?.image)
    }

    func testAMissingImageIsRefusedAndNothingIsPosted() throws {
        try publish([repoMod()])
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "image": "frames/gone.png"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Error: the image \"\(project.path)/frames/gone.png\" does not exist")
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    func testAFolderIsNotAnImage() throws {
        try publish([repoMod()])
        try FileManager.default.createDirectory(at: project.appendingPathComponent("frames"), withIntermediateDirectories: true)
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "image": "frames"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.hasSuffix("is not a regular file"), result.text)
    }

    func testAFileThatIsNotAPngOrJpegIsRefused() throws {
        try publish([repoMod()])
        _ = try file("notes.png", Data("a text file named like a picture".utf8))
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "image": "notes.png"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("is not a PNG or JPEG"), result.text)
    }

    func testAnImageOverEightMegabytesIsRefused() throws {
        try publish([repoMod()])
        let limit = 8 * 1024 * 1024
        _ = try file("big.png", png + Data(count: limit - png.count + 1))
        let result = try post(makeServer(), ["mod": "progress", "data": 1, "image": "big.png"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("is 9 MB, over the 8 MB limit"), result.text)
        XCTAssertEqual(try posts(of: repoID).count, 0)
    }

    // MARK: - Keeping the newest fifty

    func testOnlyTheNewestFiftyPostsOfAModAreKept() throws {
        try publish([repoMod()])
        _ = try file("sheet.png", png)
        let server = makeServer()
        for number in 0..<53 {
            let result = try post(server, ["mod": "progress", "data": number, "image": "sheet.png"])
            XCTAssertFalse(result.isError, result.text)
        }
        let kept = try posts(of: repoID)
        XCTAssertEqual(kept.map(\.data), (3..<53).map { JSONValue.int($0) })
        let images = try FileManager.default.contentsOfDirectory(atPath: location.folder(for: repoID).path + "/images")
        XCTAssertEqual(images.count, 50, "the images of the three that went went with them")
    }
}
