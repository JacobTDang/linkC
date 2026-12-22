import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LinkCKit

/// What a mod's draw calls, files and images may cost linkC: the time limit cannot be swallowed, a render's
/// size and time are bounded before they are paid, and a file is checked once it is open.
@MainActor
final class ModUIHardeningTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    private func tabMod(_ name: String, render: String, permissions: [String] = ["tab"]) throws {
        try harness.writeMod(name, permissions: permissions, index: """
        export function register($: LinkC): void { $.tab.add("x", "T", \(render)) }
        """)
    }

    // MARK: - The time limit cannot be swallowed

    func testAModCannotSwallowTheTimeLimitWithTryCatch() async throws {
        try harness.writeMod("swallower", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run() {
            const end = Date.now() + 2000
            while (Date.now() < end) { try { $.ui.Text({ text: 5 as any }) } catch (e) {} }
          } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(status(host, "swallower")?.state, .error)
        XCTAssertTrue(status(host, "swallower")?.lastError?.contains("ran longer than 250 ms") == true, status(host, "swallower")?.lastError ?? "")
    }

    func testAnOverrunThatTheModCaughtStillTurnsItOff() async throws {
        // The cut-off is the machine's word, whatever the mod does with the exception it raises.
        try harness.writeMod("catcher", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run() {
            try { while (true) {} } catch (e) {}
          } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(status(host, "catcher")?.state, .error)
    }

    // MARK: - A render's size is bounded before it is built

    func testAHugeTreeIsRefusedByTheWalkerNotTheDecoder() async throws {
        try tabMod("many", render: #"() => Array.from({ length: 300000 }, () => ({ type: "Divider" }))"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "many")?.lastError, #"mod many: tab "x": the tree is too large: more than 20000 values"#)
    }

    func testAHugeStringIsRefused() async throws {
        try tabMod("long", render: #"() => [{ type: "Text", text: "x".repeat(300000) }]"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "long")?.lastError, #"mod long: tab "x": the tree is too large: a string of more than 100000 characters"#)
    }

    func testManyMediumStringsAreRefusedInTotal() async throws {
        try tabMod("sum", render: #"() => Array.from({ length: 200 }, () => ({ type: "Text", text: "y".repeat(10000) }))"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "sum")?.lastError, #"mod sum: tab "x": the tree is too large: more than 1000000 characters of text"#)
    }

    func testABuilderIsHeldToTheSameBound() async throws {
        try harness.writeMod("builder", index: """
        export function register($: LinkC): void {
          $.ui.Text({ text: "x".repeat(300000) })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "builder")?.lastError, "mod builder: the tree is too large: a string of more than 100000 characters (index.ts:2)")
    }

    // MARK: - A file is checked once it is open

    func testAFifoIsNotReadAndDoesNotHangTheMainThread() async throws {
        let fifo = harness.projectA + "/pipe"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        // If the read opened the pipe, a writer would let it succeed instead of hanging the test run.
        let written = DispatchSemaphore(value: 0)
        let writer = Thread {
            let fd = open(fifo, O_WRONLY)
            if fd >= 0 {
                // The host's own read opens the pipe (without blocking) and closes it again once it sees a pipe,
                // which lets this open through; a write after that close must fail with EPIPE, not raise
                // SIGPIPE and end the whole test process.
                _ = fcntl(fd, F_SETNOSIGPIPE, 1)
                _ = write(fd, "leak", 4)
                close(fd)
            }
            written.signal()
        }
        writer.start()
        // A writer still waiting is let go by opening the pipe for reading.
        defer {
            let fd = open(fifo, O_RDONLY | O_NONBLOCK)
            XCTAssertEqual(written.wait(timeout: .now() + 5), .success, "the writer never finished")
            if fd >= 0 { close(fd) }
        }
        try harness.writeMod("piper", in: harness.repoMods(harness.projectA), permissions: ["fs:read"], index: """
        export function register($: LinkC): void {
          $.toast($.fs.read("pipe"))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.first?.lastError, #"mod piper: $.fs.read: "pipe" is not a regular file (index.ts:2)"#)
        XCTAssertEqual(harness.said, [])
    }

    func testOpeningThenCheckingRefusesALinkThatLeadsOut() throws {
        let outside = harness.root.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)
        let link = URL(fileURLWithPath: harness.projectA + "/swapped.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        // As if the path had been checked before the link was put there.
        XCTAssertThrowsError(try ModFiles.readRegularFile(link, in: URL(fileURLWithPath: harness.projectA), limit: 1024)) {
            XCTAssertEqual($0 as? ModFiles.ReadError, .notRegular)
        }
        let inside = URL(fileURLWithPath: harness.projectA + "/real.txt")
        try Data("fine".utf8).write(to: inside)
        XCTAssertEqual(try ModFiles.readRegularFile(inside, in: URL(fileURLWithPath: harness.projectA), limit: 1024), Data("fine".utf8))
    }

    func testAFileFoundThroughAFolderLinkThatLeadsOutIsRefusedAfterOpening() throws {
        let folder = harness.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(atPath: harness.projectA + "/dir", withDestinationPath: folder.path)
        XCTAssertThrowsError(try ModFiles.readRegularFile(URL(fileURLWithPath: harness.projectA + "/dir/a.txt"), in: URL(fileURLWithPath: harness.projectA), limit: 1024)) {
            XCTAssertEqual($0 as? ModFiles.ReadError, .outside)
        }
    }

    func testAReadStopsAtTheLimitWhateverTheFileSays() throws {
        let file = URL(fileURLWithPath: harness.projectA + "/big.txt")
        try Data(repeating: 0x61, count: 5000).write(to: file)
        XCTAssertThrowsError(try ModFiles.readRegularFile(file, in: URL(fileURLWithPath: harness.projectA), limit: 4096)) {
            XCTAssertEqual($0 as? ModFiles.ReadError, .tooLarge(5000))
        }
    }

    // MARK: - Images

    private func imageMod(_ path: String) throws -> ModHost {
        try harness.writeMod("pictures", in: harness.repoMods(harness.projectA), permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => [$.ui.Image({ path: "\(path)" })]) }
        """)
        return try harness.makeHost()
    }

    private func imageSource(_ host: ModHost) -> ModImageSource? {
        guard case .image(_, _, let source)? = host.surfaces(.tab, project: harness.projectA).first?.elements.first else { return nil }
        return source
    }

    func testAnImageIsReadWhenItIsDrawnAndItsBytesTravelWithTheElement() async throws {
        try Data("png-bytes".utf8).write(to: URL(fileURLWithPath: harness.projectA + "/sheet.png"))
        let host = try imageMod("sheet.png")
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(imageSource(host), .bytes(Data("png-bytes".utf8)))
    }

    func testAnImageThatIsNotThereOrNotAFileSaysSoInPlace() async throws {
        XCTAssertEqual(mkfifo(harness.projectA + "/pipe.png", 0o600), 0)
        let missing = try imageMod("nothing.png")
        await missing.start(projects: [harness.projectA])
        XCTAssertEqual(imageSource(missing), .problem("no image at nothing.png"))
        missing.stop()
        harness.cleanSurfaces()
        let pipe = try imageMod("pipe.png")
        await pipe.start(projects: [harness.projectA])
        XCTAssertEqual(imageSource(pipe), .problem("pipe.png is not a regular file"))
    }

    func testADanglingLinkOutOfTheProjectIsNeverFollowed() async throws {
        let target = harness.root.appendingPathComponent("not-yet.png").path
        try FileManager.default.createSymbolicLink(atPath: harness.projectA + "/dangling.png", withDestinationPath: target)
        let host = try imageMod("dangling.png")
        await host.start(projects: [harness.projectA])
        // Whether linkC says it is outside or says it is not a file, it never offers the bytes of what the link leads to.
        try Data("late".utf8).write(to: URL(fileURLWithPath: target))
        host.stop()
        harness.cleanSurfaces()
        let again = try imageMod("dangling.png")
        await again.start(projects: [harness.projectA])
        XCTAssertNotEqual(imageSource(again), .bytes(Data("late".utf8)))
    }

    func testAnImageOverTheSizeLimitIsNotLoaded() async throws {
        try Data(repeating: 0x61, count: ModRuntime.imageLimit + 1).write(to: URL(fileURLWithPath: harness.projectA + "/huge.png"))
        let host = try imageMod("huge.png")
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(imageSource(host), .problem("huge.png is \(ModRuntime.imageLimit / 1024 / 1024 + 1) MB, over the \(ModRuntime.imageLimit / 1024 / 1024) MB limit"))
    }

    func testAnImageIsDecodedAtAtMostItsPixelLimitAndNoBiggerThanTheThumbnail() throws {
        let data = try pngData(width: 40, height: 20)
        let thumbnail = try ModImageDecoder.thumbnail(from: data, maxPixelSize: 16, pixelLimit: 10_000)
        XCTAssertEqual(max(thumbnail.width, thumbnail.height), 16)
        XCTAssertThrowsError(try ModImageDecoder.thumbnail(from: data, maxPixelSize: 16, pixelLimit: 100)) {
            XCTAssertEqual($0 as? ModImageDecoder.Failure, .tooManyPixels(width: 40, height: 20))
        }
        XCTAssertThrowsError(try ModImageDecoder.thumbnail(from: Data("not an image".utf8))) {
            XCTAssertEqual($0 as? ModImageDecoder.Failure, .unreadable)
        }
    }

    private func pngData(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    // MARK: - A listing stops at its limit

    func testAListingStopsEnumeratingAtTheLimit() throws {
        let folder = URL(fileURLWithPath: harness.projectA + "/many")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<10 { try Data().write(to: folder.appendingPathComponent("f\(index)")) }
        let listing = try ModFiles.entries(of: folder, limit: 3)
        XCTAssertTrue(listing.over)
        XCTAssertEqual(listing.urls.count, 4, "one past the limit is enough to know")
        let whole = try ModFiles.entries(of: folder, limit: 10)
        XCTAssertFalse(whole.over)
        XCTAssertEqual(whole.urls.count, 10)
    }

    // MARK: - One budget for a pass

    private func spin(_ milliseconds: Int) -> String {
        "() => { const end = Date.now() + \(milliseconds); while (Date.now() < end) {} return [] }"
    }

    /// The budget is of processor time and a mod can only watch the clock, so there are many renders: on a busy
    /// machine each gets only a part of its 200 ms.
    func testRendersTogetherHaveOneBudgetForThePass() async throws {
        try harness.writeMod("greedy", permissions: ["tab", "inspector"], index: """
        const spin = \(spin(200))
        export function register($: LinkC): void {
          for (let n = 0; n < 16; n++) {
            $.tab.add("t" + n, "A", spin)
            $.inspector.section("i" + n, "A", spin)
          }
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "greedy")?.state, .error)
        let error = status(host, "greedy")?.lastError ?? ""
        XCTAssertTrue(error.hasPrefix("mod greedy: its renders took ") && error.contains("ms together, over the 250 ms for one pass"), error)
        XCTAssertEqual(host.surfaces, [])
    }

    func testFastRendersFitInThePass() async throws {
        try harness.writeMod("modest", permissions: ["tab", "bar"], index: """
        const spin = \(spin(5))
        export function register($: LinkC): void {
          $.tab.add("a", "A", spin)
          $.bar.widget("a", () => [$.ui.Text({ text: "ok" })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "modest")?.state, .on, status(host, "modest")?.lastError ?? "")
    }
}
