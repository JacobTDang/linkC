import XCTest
@testable import LinkCKit

/// `$.data`: what agents post to a mod reaches `$.data.on`, and `$.data.latest()` hands a reloaded mod the
/// newest post.
@MainActor
final class ModDataTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private let feed = ModID(scope: .user, name: "feed")
    private let sender = ModPost.Sender(agent: "claude", sessionId: "S-1")

    private func post(_ n: Int, to mod: ModID? = nil, image: URL? = nil) throws {
        _ = try harness.postWriter.post(to: mod ?? feed, data: .object(["n": .int(n)]), image: image, from: sender)
    }

    /// A user mod `feed` that lists what its handlers got, in a tab: `body` runs in `register`, and `got` and
    /// `show` are there for it.
    @discardableResult
    private func feedMod(_ body: String, permissions: [String] = ["tab", "data"], name: String = "feed",
                         in directory: URL? = nil) throws -> URL {
        try harness.writeMod(name, in: directory, permissions: permissions, index: """
        const got: string[] = []
        export function register($: LinkC): void {
          const show = () => $.ui.refresh()
          $.tab.add("x", "Feed", () => [$.ui.Text({ text: got.length ? got.join(",") : "none" })])
        \(body)
        }
        """)
    }

    private func tabText(_ host: ModHost, _ mod: ModID? = nil) -> String? {
        let surface = host.surfaces(.tab, project: harness.projectA).first { mod == nil || $0.mod == mod }
        guard case .text(let text, _, _, _)? = surface?.elements.first else { return nil }
        return text
    }

    private func status(_ host: ModHost, _ name: String = "feed") -> ModStatus? { host.mods.first { $0.name == name } }

    private func png() -> Data { Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]) }

    // MARK: - Permission

    func testEveryCallNeedsTheDataPermission() async throws {
        let calls = [#"$.data.on(() => {})"#, #"$.data.latest()"#]
        for (index, call) in calls.enumerated() { try feedMod("  \(call)", permissions: ["tab"], name: "none-\(index)") }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for index in calls.indices {
            XCTAssertEqual(status(host, "none-\(index)")?.state, .error)
            XCTAssertTrue(status(host, "none-\(index)")?.lastError?.hasPrefix(#"mod none-\#(index): permission "data" not declared in mod.json"#) == true,
                          status(host, "none-\(index)")?.lastError ?? "")
        }
    }

    func testOnNeedsAFunction() async throws {
        try feedMod(#"  $.data.on("not a function")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host)?.lastError, "mod feed: $.data.on needs a function (index.ts:5)")
    }

    // MARK: - Delivery

    func testEachNewPostReachesEveryHandlerOnceInOrder() async throws {
        try feedMod("""
          $.data.on((p: any) => { got.push("a" + p.data.n); show() })
          $.data.on((p: any) => { got.push("b" + p.data.n); show() })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(tabText(host), "none")

        try post(1)
        try post(2)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "a1,b1,a2,b2" }

        harness.firePosts(feed)
        await harness.letTasksRun(host)
        XCTAssertEqual(tabText(host), "a1,b1,a2,b2", "a post is delivered once")

        try post(3)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "a1,b1,a2,b2,a3,b3" }
    }

    func testAHandlerGetsTheWholePost() async throws {
        let image = harness.root.appendingPathComponent("sheet.png")
        try png().write(to: image)
        try feedMod(#"  $.data.on((p: any) => { got.push(JSON.stringify(p)); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])

        let receipt = try harness.postWriter.post(
            to: feed, data: .object(["step": .string("retest"), "pct": .double(0.4)]), image: image, from: sender)
        harness.firePosts(feed)
        let copy = try XCTUnwrap(receipt.image).path
        let expected = #"{"at":"2027-01-15T08:00:00Z","data":{"pct":0.4,"step":"retest"},"from":{"agent":"claude","sessionId":"S-1"},"image":"\#(copy)"}"#
        await harness.settle { self.tabText(host) == expected }
    }

    func testAPostWithoutAnImageOrASessionLeavesThemOut() async throws {
        try feedMod(#"  $.data.on((p: any) => { got.push(Object.keys(p).join("+") + "/" + Object.keys(p.from).join("+")); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        _ = try harness.postWriter.post(to: feed, data: .null, image: nil, from: ModPost.Sender(agent: "codex", sessionId: nil))
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "at+data+from/agent" }
    }

    func testPostsAlreadyThereWhenTheModStartsAreNotReplayed() async throws {
        try post(1)
        try post(2)
        try feedMod(#"  $.data.on((p: any) => { got.push(String(p.data.n)); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        harness.firePosts(feed)
        await harness.letTasksRun(host)
        XCTAssertEqual(tabText(host), "none")

        try post(3)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "3" }
    }

    func testLatestIsTheNewestPostOrNull() async throws {
        try feedMod("""
          const last = $.data.latest()
          got.push(last === null ? "null" : "n" + last.data.n)
          $.data.on(() => { got.push("now" + $.data.latest().data.n); show() })
        """)
        var host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(tabText(host), "null", "no post yet")

        try post(1)
        try post(2)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "null,now1,now2" }

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(tabText(host), "n2", "a mod that starts again draws the newest post at once")
        harness.firePosts(feed)
        await harness.letTasksRun(host)
        XCTAssertEqual(tabText(host), "n2", "and the old posts are not replayed")
    }

    func testAReloadedModSeesTheNewestPostAtOnce() async throws {
        let folder = try feedMod(#"  got.push("v1")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try post(7)
        try Data("""
        const got: string[] = []
        export function register($: LinkC): void {
          const last = $.data.latest()
          $.tab.add("x", "Feed", () => [$.ui.Text({ text: last ? "latest " + last.data.n : "none" })])
        }
        """.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(tabText(host), "latest 7")
    }

    func testPostsOfAnotherModAreNotDelivered() async throws {
        let handler = #"  $.data.on((p: any) => { got.push(String(p.data.n)); show() })"#
        try feedMod(handler)
        try feedMod(handler, name: "progress", in: harness.repoMods(harness.projectA))
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host, "progress")?.state, .on)
        let repo = ModID(scope: .repo(project: harness.projectA), name: "progress")

        try post(1, to: repo)
        harness.firePosts(repo)
        await harness.settle { self.tabText(host, repo) == "1" }
        XCTAssertEqual(tabText(host, feed), "none", "the user mod of the same name is another mod")
    }

    // MARK: - What goes wrong

    func testAPostThatCannotBeReadIsReportedAndSkippedAndTheModGoesOn() async throws {
        try feedMod(#"  $.data.on((p: any) => { got.push(String(p.data.n)); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let folder = harness.postFolder(feed)
        try Data("this is not json".utf8).write(to: folder.appendingPathComponent("001800000000000-aaaa.json"))
        try post(1)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "1" }

        XCTAssertEqual(status(host)?.state, .on, "a bad post does not stop the mod")
        let errors = harness.toasts.filter { $0.tone == .error }
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(errors.first?.mod, "feed")
        XCTAssertTrue(errors.first?.text.hasPrefix("mod feed: the post 001800000000000-aaaa.json is not a post") == true, errors.first?.text ?? "")

        harness.firePosts(feed)
        await harness.letTasksRun(host)
        XCTAssertEqual(harness.toasts.filter { $0.tone == .error }.count, 1, "reported once, not on every look at the folder")
    }

    func testAPostWithAnImageOutsideItsFolderIsSkippedLikeABadOne() async throws {
        try feedMod(#"  $.data.on((p: any) => { got.push(String(p.data.n)); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let folder = harness.postFolder(feed)
        let sneaky = ModPost(data: .object(["n": .int(99)]), image: "/etc/hosts", from: sender, at: "2027-01-15T08:00:00Z")
        try JSONEncoder().encode(sneaky).write(to: folder.appendingPathComponent("001800000000000-aaaa.json"))
        try post(1)
        harness.firePosts(feed)
        await harness.settle { self.tabText(host) == "1" }
        XCTAssertTrue(harness.toasts.last { $0.tone == .error }?.text.contains("names an image outside its own images folder") == true)
    }

    func testABadPostBeforeTheModStartedIsReportedToo() async throws {
        let folder = harness.postFolder(feed)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: folder.appendingPathComponent("001800000000000-aaaa.json"))
        try post(5)
        try feedMod("  const last = $.data.latest(); got.push(last === null ? \"null\" : String(last.data.n))")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(tabText(host), "5", "the newest post that can be read")
        XCTAssertEqual(harness.toasts.filter { $0.tone == .error }.count, 0, "it is older than a good one: latest() never looks at it")

        // With the bad post the newest, latest() steps over it, loudly.
        host.stop()
        try Data("garbage".utf8).write(to: folder.appendingPathComponent("009999999999999-bbbb.json"))
        let again = try harness.makeHost()
        await again.start(projects: [])
        XCTAssertEqual(tabText(again), "5")
        XCTAssertEqual(harness.toasts.filter { $0.tone == .error }.count, 1)
        XCTAssertEqual(status(again)?.state, .on)
    }

    func testAHandlerThatThrowsTurnsTheModOff() async throws {
        try feedMod(#"  $.data.on(() => { throw new Error("boom") })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try post(1)
        harness.firePosts(feed)
        await harness.settle { self.status(host)?.state == .error }
        XCTAssertEqual(status(host)?.lastError, "mod feed: boom (index.ts:5)")
        XCTAssertTrue(harness.toasts.contains { $0.tone == .error && $0.text == "mod feed: boom (index.ts:5)" })
    }

    func testAHandlerThatRunsTooLongTurnsTheModOff() async throws {
        try feedMod(#"  $.data.on(() => { while (true) {} })"#)
        let host = try harness.makeHost(timeLimit: 0.05)
        await host.start(projects: [])
        try post(1)
        harness.firePosts(feed)
        await harness.settle { self.status(host)?.state == .error }
        XCTAssertTrue(status(host)?.lastError?.contains("ran longer than 50 ms and was stopped") == true, status(host)?.lastError ?? "")
    }

    func testASlowHandlerIsNotedInTheLog() async throws {
        try feedMod(#"  $.data.on(() => { const end = Date.now() + 70; while (Date.now() < end) {} })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try post(1)
        harness.firePosts(feed)
        await harness.settle { !self.harness.logged.isEmpty }
        XCTAssertTrue(harness.logged.first?.hasPrefix("mod feed: a $.data handler took ") == true, harness.logged.first ?? "")
    }

    // MARK: - Watching

    func testThePostFolderIsCreatedAndWatchedWhileTheModRuns() async throws {
        try feedMod("  $.data.on(() => {})")
        let host = try harness.makeHost()
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.postFolder(feed).path))
        await host.start(projects: [])
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.postFolder(feed).path, isDirectory: &isFolder) && isFolder.boolValue)
        XCTAssertTrue(harness.watchers.active.contains(harness.postFolder(feed).path))
    }

    func testAModWithoutDataWatchesNothingOfTheKind() async throws {
        try feedMod("", permissions: ["tab"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertFalse(harness.watchers.started.contains { $0.root.path.hasPrefix(harness.posts.root.path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.postFolder(feed).path))
    }

    func testTurningTheModOffEndsTheWatchAndOnStartsItAgain() async throws {
        try feedMod(#"  $.data.on((p: any) => { got.push(String(p.data.n)); show() })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let path = harness.postFolder(feed).path
        XCTAssertEqual(harness.watchers.started.filter { $0.root.path == path }.count, 1)

        await host.setEnabled(feed, false)
        XCTAssertEqual(harness.watchers.stopped.filter { $0 == path }.count, 1, "the watch ended")
        try post(1)
        harness.firePosts(feed)
        await harness.letTasksRun(host)
        XCTAssertEqual(status(host)?.state, .off)

        await host.setEnabled(feed, true)
        XCTAssertEqual(harness.watchers.started.filter { $0.root.path == path }.count, 2)
        XCTAssertEqual(tabText(host), "none", "a post that came while it was off is not replayed")
    }

    func testAHotReloadEndsTheOldWatchAndStartsOne() async throws {
        let folder = try feedMod("  $.data.on(() => {})")
        let host = try harness.makeHost()
        await host.start(projects: [])
        let path = harness.postFolder(feed).path
        let source = try Data(contentsOf: folder.appendingPathComponent("index.ts"))
        try (source + Data("\n// changed\n".utf8)).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.watchers.started.filter { $0.root.path == path }.count, 2)
        XCTAssertEqual(harness.watchers.stopped.filter { $0 == path }.count, 1)
    }

    func testAModThatFailsEndsItsWatch() async throws {
        try feedMod(#"  $.data.on(() => { throw new Error("boom") })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try post(1)
        harness.firePosts(feed)
        await harness.settle { self.status(host)?.state == .error }
        XCTAssertEqual(harness.watchers.stopped.filter { $0 == harness.postFolder(feed).path }.count, 1)
    }

    func testStoppingTheHostEndsTheWatch() async throws {
        try feedMod("  $.data.on(() => {})")
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.stop()
        XCTAssertEqual(harness.watchers.stopped.filter { $0 == harness.postFolder(feed).path }.count, 1)
    }

    func testAWatchThatCannotStartTurnsTheModOffLoudly() async throws {
        try feedMod("  $.data.on(() => {})")
        harness.watchers.failing = [harness.postFolder(feed).path]
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host)?.state, .error)
        XCTAssertTrue(status(host)?.lastError?.hasPrefix("mod feed: posts cannot be watched: no watching ") == true, status(host)?.lastError ?? "")
        XCTAssertTrue(harness.toasts.contains { $0.tone == .error })
    }

    // MARK: - Images

    private func imageMod(_ handler: String) throws {
        try harness.writeMod("shots", permissions: ["tab", "data"], index: """
        let path = ""
        export function register($: LinkC): void {
          $.tab.add("x", "Shots", () => path ? [$.ui.Image({ path })] : [$.ui.Text({ text: "none" })])
        \(handler)
        }
        """)
    }

    func testAnImageElementShowsAPostedImage() async throws {
        let source = harness.root.appendingPathComponent("sheet.png")
        try png().write(to: source)
        try imageMod(#"  $.data.on((p: any) => { path = p.image; $.ui.refresh() })"#)
        let shots = ModID(scope: .user, name: "shots")
        let host = try harness.makeHost()
        await host.start(projects: [])
        let receipt = try harness.postWriter.post(to: shots, data: .null, image: source, from: sender)
        harness.firePosts(shots)
        let copy = try XCTUnwrap(receipt.image)

        await harness.settle {
            if case .image(_, _, let source)? = host.surfaces(.tab, project: nil).first?.elements.first, case .bytes = source { return true }
            return false
        }
        guard case .image(let path, _, let loaded)? = host.surfaces(.tab, project: nil).first?.elements.first else { return XCTFail("no image") }
        XCTAssertEqual(path, copy.resolvingSymlinksInPath().path)
        XCTAssertEqual(loaded, .bytes(png()))
        XCTAssertEqual(host.mods.first { $0.name == "shots" }?.state, .on)
    }

    func testAnImageOfARepoModsPostIsShownThoughItIsOutsideTheProject() async throws {
        let source = harness.root.appendingPathComponent("sheet.png")
        try png().write(to: source)
        try harness.writeMod("shots", in: harness.repoMods(harness.projectA), permissions: ["tab", "data"], index: """
        let path = ""
        export function register($: LinkC): void {
          $.tab.add("x", "Shots", () => path ? [$.ui.Image({ path })] : [$.ui.Text({ text: "none" })])
          $.data.on((p: any) => { path = p.image; $.ui.refresh() })
        }
        """)
        let shots = ModID(scope: .repo(project: harness.projectA), name: "shots")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        _ = try harness.postWriter.post(to: shots, data: .null, image: source, from: sender)
        harness.firePosts(shots)
        await harness.settle {
            if case .image(_, _, .bytes)? = host.surfaces(.tab, project: self.harness.projectA).first?.elements.first { return true }
            return false
        }
    }

    func testNothingElseOutsideTheTwoScopesIsWidened() async throws {
        let outside = harness.root.appendingPathComponent("outside.png")
        try png().write(to: outside)
        // A user mod sees its own folder and its post folder: not the rest of the disk, not another mod's posts.
        for (index, path) in [outside.path, harness.postFolder(ModID(scope: .user, name: "other")).path + "/images/x.png", "/etc/hosts"].enumerated() {
            try harness.writeMod("probe-\(index)", permissions: ["tab", "data"], index: """
            export function register($: LinkC): void {
              $.tab.add("x", "Probe", () => [$.ui.Image({ path: "\(path)" })])
            }
            """)
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for index in 0..<3 {
            XCTAssertEqual(status(host, "probe-\(index)")?.state, .error, "\(index)")
            XCTAssertTrue(status(host, "probe-\(index)")?.lastError?.contains("is outside the mod folder: a user mod sees only its own folder") == true,
                          status(host, "probe-\(index)")?.lastError ?? "")
        }
    }

    func testAModWithoutDataCannotShowItsPostFolder() async throws {
        let folder = harness.postFolder(ModID(scope: .user, name: "nodata"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("images"), withIntermediateDirectories: true)
        try png().write(to: folder.appendingPathComponent("images/x.png"))
        try harness.writeMod("nodata", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "Probe", () => [$.ui.Image({ path: "\(folder.path)/images/x.png" })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "nodata")?.state, .error)
    }

    // MARK: - The list of mods agents are told about

    func testTheHostPublishesWhichModsRunAndWhetherTheyTakeData() async throws {
        try feedMod("", permissions: ["tab", "data"])
        try feedMod("", permissions: ["tab"], name: "plain")
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), permissions: ["data"], index: "export function register($) {}")
        harness.trustAnswer = false
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])

        let published = try ModPublication.read(from: harness.posts)
        XCTAssertEqual(published, [
            PublishedMod(name: "feed", scope: "user", project: nil, state: "on", data: true),
            PublishedMod(name: "plain", scope: "user", project: nil, state: "on", data: false),
            PublishedMod(name: "progress", scope: "repo", project: harness.projectA, state: "declined", data: true),
        ])

        await host.trust(ModID(scope: .repo(project: harness.projectA), name: "progress"))
        XCTAssertEqual(try ModPublication.read(from: harness.posts).last?.state, "on")
        await host.setEnabled(feed, false)
        XCTAssertEqual(try ModPublication.read(from: harness.posts).first?.state, "off")
    }

    func testAModThatFailsIsPublishedAsFailed() async throws {
        try feedMod(#"  throw new Error("nope")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(try ModPublication.read(from: harness.posts).first?.state, "error")
        XCTAssertEqual(host.mods.first?.state, .error)
    }

    func testStoppingTheHostPublishesNoMods() async throws {
        try feedMod("")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(try ModPublication.read(from: harness.posts).count, 1)
        host.stop()
        XCTAssertEqual(try ModPublication.read(from: harness.posts), [])
    }

    func testAListThatCannotBeWrittenIsSaidOnceInTheStrip() async throws {
        try feedMod("", permissions: ["tab"])
        try Data("a file where the folder should be".utf8).write(to: harness.posts.root)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.rescan()
        let errors = harness.toasts.filter { $0.tone == .error }
        XCTAssertEqual(errors.count, 1, "said once, not on every change")
        XCTAssertTrue(errors.first?.text.hasPrefix("mods: agents cannot be told which mods run") == true, errors.first?.text ?? "")
        XCTAssertEqual(host.mods.first?.state, .on, "the mod itself runs")
    }
}
