import XCTest
@testable import LinkCKit

/// What `mod.json` says a connector reaches: the `net` hosts and the `exec` commands, checked as they are read,
/// listed in the trust prompt, and part of what a trust answer is about.
final class ModConnectorManifestTests: XCTestCase {
    private func parse(_ json: String) throws -> ModManifest {
        try ModManifest.parse(Data(json.utf8), folderName: "gh")
    }

    private func refusal(_ json: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do {
            _ = try parse(json)
            XCTFail("expected mod.json to be refused", file: file, line: line)
            return nil
        } catch let failure as ModFailure {
            XCTAssertEqual(failure.file, "mod.json", file: file, line: line)
            return failure.message
        } catch {
            XCTFail("expected a ModFailure, got \(error)", file: file, line: line)
            return nil
        }
    }

    // MARK: - Reading the lists

    func testTheThreeConnectorPermissionsAreKnown() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["open", "net", "exec"],
          "net": ["api.github.com", "uploads.github.com"], "exec": ["gh", "/usr/local/bin/tool.sh"] }
        """)
        XCTAssertEqual(manifest.permissions, [.open, .net, .exec])
        XCTAssertEqual(manifest.netHosts, ["api.github.com", "uploads.github.com"])
        XCTAssertEqual(manifest.execCommands, ["gh", "/usr/local/bin/tool.sh"])
    }

    func testNetNeedsItsHostList() {
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "permissions": ["net"] }"#),
                       #"permission "net" needs a "net" list of hosts, such as "net": ["api.github.com"]"#)
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": [] }"#),
                       #"permission "net" needs a "net" list of hosts, such as "net": ["api.github.com"]"#)
    }

    func testAHostListWithoutThePermissionIsRefused() {
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "net": ["api.github.com"] }"#),
                       #""net" lists hosts, but "permissions" does not ask for "net""#)
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "exec": ["gh"] }"#),
                       #""exec" lists commands, but "permissions" does not ask for "exec""#)
    }

    func testAHostIsAnExactLowercaseName() {
        for bad in ["*.github.com", "https://api.github.com", "api.github.com:443", "api.github.com/x", "API.github.com", "", "a..b",
                    "-a.com", "a b.com"] {
            XCTAssertEqual(
                refusal(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": ["\#(bad)"] }"#),
                #"net host "\#(bad)" must be an exact host name in lowercase: no wildcard, scheme, port or path"#, bad)
        }
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": "api.github.com" }"#),
                       #""net" must be an array of strings"#)
    }

    func testACommandIsABareNameOrAnAbsolutePath() {
        for bad in ["./tool.sh", "bin/gh", "gh --help", "", "..", "/usr/../bin/sh", "/tmp/", "gh;rm"] {
            XCTAssertEqual(
                refusal(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["\#(bad)"] }"#),
                #"exec command "\#(bad)" must be a program name (such as "gh") or an absolute path to one"#, bad)
        }
        XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "permissions": ["exec"] }"#),
                       #"permission "exec" needs an "exec" list of commands, such as "exec": ["gh"]"#)
    }

    func testRepeatsAreListedOnce() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["net", "exec"], "net": ["a.com", "a.com"], "exec": ["gh", "gh"] }
        """)
        XCTAssertEqual(manifest.netHosts, ["a.com"])
        XCTAssertEqual(manifest.execCommands, ["gh"])
    }

    // MARK: - Trust

    func testANewTargetIsADifferentGrant() throws {
        let one = try parse(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": ["a.com"] }"#)
        let reordered = try parse(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": ["b.com", "a.com"] }"#)
        let two = try parse(#"{ "name": "gh", "version": "1", "permissions": ["net"], "net": ["a.com", "b.com"] }"#)
        XCTAssertNotEqual(one.permissionsHash, two.permissionsHash)
        XCTAssertEqual(two.permissionsHash, reordered.permissionsHash)
        let exec = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["gh"] }"#)
        let otherExec = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["git"] }"#)
        XCTAssertNotEqual(exec.permissionsHash, otherExec.permissionsHash)
    }

    func testAPinnedPathIsPartOfTheGrant() throws {
        let manifest = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["gh"] }"#)
        XCTAssertNotEqual(manifest.permissionsHash(pinning: ["gh": "/opt/homebrew/bin/gh"]),
                          manifest.permissionsHash(pinning: ["gh": "/tmp/evil/gh"]))
    }

    func testAManifestWithoutTargetsKeepsItsHash() throws {
        // Answers saved before connectors existed must still hold.
        let manifest = try parse(#"{ "name": "gh", "version": "1", "permissions": ["tab", "data"] }"#)
        XCTAssertEqual(manifest.permissionsHash, CryptoSHA.hex(Data("data\ntab".utf8)))
        XCTAssertEqual(manifest.permissionsHash(pinning: [:]), manifest.permissionsHash)
    }

    func testThePromptListsEveryTargetWithItsPinnedPath() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["tab", "open", "net", "exec"],
          "net": ["api.github.com"], "exec": ["gh", "/Users/me/run.sh"] }
        """)
        XCTAssertEqual(
            manifest.capabilitySummary(pinning: ["gh": "/opt/homebrew/bin/gh", "/Users/me/run.sh": "/Users/me/run.sh"]),
            "It can: add a tab, open links, files in this repo and apps, "
                + "reach these hosts over https: api.github.com, "
                + "run these programs: gh (/opt/homebrew/bin/gh), /Users/me/run.sh.")
    }
}

import CryptoKit

/// SHA-256 as lowercase hex, the way the manifest writes its hash.
enum CryptoSHA {
    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
