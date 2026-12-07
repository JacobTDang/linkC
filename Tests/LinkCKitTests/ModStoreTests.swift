import XCTest
@testable import LinkCKit

/// `$.store`: JSON values a mod keeps, one file per mod.
@MainActor
final class ModStoreTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-store-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(_ mod: ModID = ModID(scope: .user, name: "progress")) -> ModStore {
        ModStore(file: ModStore.file(in: root, for: mod))
    }

    func testAMissingValueIsNil() throws {
        XCTAssertNil(try store().get("nothing"))
    }

    func testValuesRoundTripAcrossInstances() throws {
        let value = JSONValue.object(["step": .string("retest"), "pct": .double(0.4), "done": .array([.int(1), .null, .bool(true)])])
        try store().set("progress", value)
        XCTAssertEqual(try store().get("progress"), value)
    }

    func testAScalarIsAValidValue() throws {
        try store().set("count", .int(3))
        XCTAssertEqual(try store().get("count"), .int(3))
    }

    func testEachModHasItsOwnFile() throws {
        let a = ModID(scope: .user, name: "a")
        let b = ModID(scope: .user, name: "b")
        let repoA = ModID(scope: .repo(project: "/work/repo"), name: "a")
        try store(a).set("k", .string("a"))
        try store(b).set("k", .string("b"))
        try store(repoA).set("k", .string("repo a"))
        XCTAssertEqual(try store(a).get("k"), .string("a"))
        XCTAssertEqual(try store(b).get("k"), .string("b"))
        XCTAssertEqual(try store(repoA).get("k"), .string("repo a"))
        XCTAssertEqual(Set([a, b, repoA].map { ModStore.file(in: root, for: $0) }).count, 3)
    }

    func testAnotherValueUnderTheSameKeyReplacesIt() throws {
        let store = store()
        try store.set("k", .int(1))
        try store.set("k", .int(2))
        XCTAssertEqual(try self.store().get("k"), .int(2))
    }

    func testAnUnreadableFileIsAnErrorNotAnEmptyStore() throws {
        let file = ModStore.file(in: root, for: ModID(scope: .user, name: "progress"))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        XCTAssertThrowsError(try store().get("k")) { error in
            XCTAssertTrue((error as? ModFailure)?.message.hasPrefix("$.store: the saved values are unreadable") == true, "\(error)")
        }
        XCTAssertThrowsError(try store().set("k", .int(1)), "a write must not overwrite what it could not read")
    }

    // MARK: - Size limits

    func testAValueOverTheLimitForOneKeyIsRefusedAndNothingIsKept() throws {
        let store = store()
        try store.set("small", .string("kept"))
        let big = JSONValue.string(String(repeating: "x", count: 300 * 1024))
        XCTAssertThrowsError(try store.set("big", big)) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"$.store.set: the value for "big" is 301 KB, over the 256 KB limit for one key"#)
        }
        XCTAssertNil(try store.get("big"))
        XCTAssertEqual(try self.store().get("small"), .string("kept"), "what was saved is untouched")
        XCTAssertNil(try self.store().get("big"))
    }

    func testAValueJustUnderTheLimitIsKept() throws {
        let store = store()
        try store.set("edge", .string(String(repeating: "x", count: 255 * 1024)))
        XCTAssertNotNil(try store.get("edge"))
    }

    func testTheWholeFileIsLimitedToo() throws {
        let store = store()
        let chunk = JSONValue.string(String(repeating: "y", count: 240 * 1024))
        for index in 0..<4 { try store.set("k\(index)", chunk) }
        XCTAssertThrowsError(try store.set("k4", chunk)) { error in
            let message = (error as? ModFailure)?.message ?? ""
            XCTAssertTrue(message.hasPrefix("$.store.set: this mod's saved values would be "), message)
            XCTAssertTrue(message.hasSuffix(" KB, over the 1024 KB limit"), message)
        }
        XCTAssertNil(try store.get("k4"))
        XCTAssertNotNil(try store.get("k3"))
        try store.set("k0", .string("replaced, so there is room"))
        try store.set("k4", chunk)
    }
}
