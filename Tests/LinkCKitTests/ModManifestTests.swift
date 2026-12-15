import XCTest
@testable import LinkCKit

/// `mod.json`: the name pattern, the required fields, and the permissions a mod may ask for.
final class ModManifestTests: XCTestCase {
    private func parse(_ json: String, folder: String = "progress") throws -> ModManifest {
        try ModManifest.parse(Data(json.utf8), folderName: folder)
    }

    private func failure(_ json: String, folder: String = "progress", file: StaticString = #filePath, line: UInt = #line) -> ModFailure? {
        do {
            _ = try parse(json, folder: folder)
            XCTFail("expected mod.json to be refused", file: file, line: line)
            return nil
        } catch let failure as ModFailure {
            return failure
        } catch {
            XCTFail("expected a ModFailure, got \(error)", file: file, line: line)
            return nil
        }
    }

    func testAFullManifestParses() throws {
        let manifest = try parse("""
        { "name": "progress", "version": "1.0.0", "description": "A progress tab",
          "permissions": ["tab", "fs:read", "data"] }
        """)
        XCTAssertEqual(manifest.name, "progress")
        XCTAssertEqual(manifest.version, "1.0.0")
        XCTAssertEqual(manifest.description, "A progress tab")
        XCTAssertEqual(manifest.permissions, [.tab, .fsRead, .data])
    }

    func testPermissionsAndDescriptionAreOptional() throws {
        let manifest = try parse(#"{ "name": "progress", "version": "0.1" }"#)
        XCTAssertNil(manifest.description)
        XCTAssertEqual(manifest.permissions, [])
    }

    func testEveryPermissionInTheSpecIsKnown() throws {
        let all = ["tab", "inspector", "sidebar", "bar", "events", "commands", "theme", "sessions", "sessions:send", "fs:read", "data", "canvas"]
        let manifest = try parse(#"{ "name": "progress", "version": "1", "permissions": [\#(all.map { "\"\($0)\"" }.joined(separator: ","))] }"#)
        XCTAssertEqual(manifest.permissions.map(\.rawValue), all)
    }

    func testTheNameIsLowercaseLettersDigitsAndDashes() throws {
        for good in ["a", "progress", "session-sounds", "x2", "2x"] {
            XCTAssertEqual(try parse(#"{ "name": "\#(good)", "version": "1" }"#, folder: good).name, good)
        }
        for bad in ["Progress", "has space", "under_score", "-lead", "", "dot.name", "../x"] {
            let failure = failure(#"{ "name": "\#(bad)", "version": "1" }"#, folder: "progress")
            XCTAssertEqual(failure?.file, "mod.json", "name \(bad.debugDescription)")
            XCTAssertTrue(failure?.message.contains("name") == true, "name \(bad.debugDescription): \(failure?.message ?? "")")
        }
    }

    func testTheNameMustMatchTheFolder() {
        let failure = failure(#"{ "name": "progress", "version": "1" }"#, folder: "other")
        XCTAssertEqual(failure?.message, #"name "progress" must match its folder name "other""#)
    }

    func testAMissingFieldIsNamed() {
        XCTAssertEqual(failure(#"{ "version": "1" }"#)?.message, #"missing "name""#)
        XCTAssertEqual(failure(#"{ "name": "progress" }"#)?.message, #"missing "version""#)
        XCTAssertEqual(failure(#"{ "name": "progress", "version": "" }"#)?.message, #""version" must not be empty"#)
    }

    func testAnUnknownPermissionIsRefusedByName() {
        let failure = failure(#"{ "name": "progress", "version": "1", "permissions": ["tab", "network"] }"#)
        XCTAssertEqual(failure?.message, #"unknown permission "network""#)
        XCTAssertEqual(failure?.file, "mod.json")
    }

    func testWrongTypesAreRefused() {
        XCTAssertEqual(failure(#"{ "name": 3, "version": "1" }"#)?.message, #""name" must be a string"#)
        XCTAssertEqual(failure(#"{ "name": "progress", "version": "1", "permissions": "tab" }"#)?.message,
                       #""permissions" must be an array of strings"#)
        XCTAssertEqual(failure(#"{ "name": "progress", "version": "1", "permissions": [1] }"#)?.message,
                       #""permissions" must be an array of strings"#)
        XCTAssertEqual(failure("[]")?.message, "mod.json must be a JSON object")
    }

    func testBrokenJSONIsRefused() {
        let failure = failure("{ nope")
        XCTAssertEqual(failure?.file, "mod.json")
        XCTAssertTrue(failure?.message.hasPrefix("not valid JSON") == true, failure?.message ?? "")
    }

    func testThePermissionsHashIgnoresOrderAndRepeats() throws {
        let a = try parse(#"{ "name": "progress", "version": "1", "permissions": ["tab", "data"] }"#)
        let b = try parse(#"{ "name": "progress", "version": "2", "permissions": ["data", "tab", "tab"] }"#)
        let c = try parse(#"{ "name": "progress", "version": "1", "permissions": ["tab"] }"#)
        XCTAssertEqual(a.permissionsHash, b.permissionsHash)
        XCTAssertNotEqual(a.permissionsHash, c.permissionsHash)
    }

    func testTheTrustPromptNamesWhatTheModCanDo() throws {
        let manifest = try parse(#"{ "name": "progress", "version": "1", "permissions": ["tab", "fs:read", "data"] }"#)
        XCTAssertEqual(manifest.capabilitySummary, "It can: add a tab, read files in this repo, receive agent data.")
        XCTAssertEqual(try parse(#"{ "name": "progress", "version": "1" }"#).capabilitySummary, "It asks for no permissions.")
        XCTAssertEqual(try parse(#"{ "name": "progress", "version": "1", "permissions": ["canvas"] }"#).capabilitySummary,
                       "It can: add a mod canvas section.")
    }

    func testTheFailureReadsTheWayTheToastDoes() {
        XCTAssertEqual(ModFailure(message: "boom", file: "index.ts", line: 12).described(mod: "progress"),
                       "mod progress: boom (index.ts:12)")
        XCTAssertEqual(ModFailure(message: "boom", file: "index.ts", line: nil).described(mod: "progress"),
                       "mod progress: boom (index.ts)")
        XCTAssertEqual(ModFailure(message: "boom", file: nil, line: nil).described(mod: "progress"), "mod progress: boom")
    }

    // MARK: - Version and description

    func testVersionsThatLookLikeVersionsAreAccepted() throws {
        for version in ["1", "1.2", "1.2.3", "10.20.30", "1.2.3-beta.1", "1.0.0+build5", "2.0.0-rc.1+exp.sha-5114f85"] {
            XCTAssertEqual(try parse(#"{ "name": "progress", "version": "\#(version)" }"#).version, version)
        }
    }

    func testVersionsThatAreNotAreRefused() {
        let tooLong = "1." + String(repeating: "9", count: 40)
        for version in ["latest", "v1", "1.2.3.4", "1..2", "1.2.", " 1.0", "1.0\\n", "1.0 beta", "1.0-<b>", tooLong, "1.0-é"] {
            let found = failure(#"{ "name": "progress", "version": "\#(version)" }"#)
            XCTAssertEqual(
                found?.message, #""version" must look like 1.2.3 (numbers and dots, then an optional -suffix), at most 32 characters"#,
                "version \(version)")
            XCTAssertEqual(found?.file, "mod.json")
        }
    }

    func testALongDescriptionIsCutToOneLine() throws {
        let long = String(repeating: "word ", count: 200)
        let manifest = try parse(#"{ "name": "progress", "version": "1", "description": "first\nsecond \#(long)" }"#)
        XCTAssertEqual(manifest.description?.count, 280)
        XCTAssertTrue(manifest.description?.hasPrefix("first second word") == true)
        XCTAssertTrue(manifest.description?.hasSuffix("…") == true)
    }
}
