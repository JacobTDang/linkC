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

    // MARK: - Argument rules

    func testAnExecEntryMayLimitItsArguments() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["exec"], "exec": [
          "git", { "command": "gh", "args": ["pr", "list", "*"] }, { "command": "gh", "args": ["pr", "view", "**"] },
          { "command": "gh", "args": ["pr", "list", "*"] } ] }
        """)
        XCTAssertEqual(manifest.execCommands, ["git", "gh"])
        XCTAssertEqual(manifest.execRules, [
            ModExecRule(command: "git", args: nil), ModExecRule(command: "gh", args: ["pr", "list", "*"]),
            ModExecRule(command: "gh", args: ["pr", "view", "**"]),
        ])
    }

    func testAnArgumentRuleMatchesOneArgumentForAStarAndTheRestForTwo() {
        let list = ModExecRule(command: "gh", args: ["pr", "list", "*"])
        XCTAssertTrue(list.allows(["pr", "list", "--json=number"]))
        XCTAssertFalse(list.allows(["pr", "list"]))
        XCTAssertFalse(list.allows(["pr", "list", "a", "b"]))
        XCTAssertFalse(list.allows(["auth", "token"]))
        XCTAssertFalse(list.allows(["pr", "List", "a"]), "anything else matches exactly")
        let view = ModExecRule(command: "gh", args: ["pr", "view", "**"])
        XCTAssertTrue(view.allows(["pr", "view"]))
        XCTAssertTrue(view.allows(["pr", "view", "12", "--web"]))
        XCTAssertFalse(view.allows(["pr"]))
        XCTAssertTrue(ModExecRule(command: "gh", args: nil).allows(["auth", "token"]), "a bare command takes any arguments")
        XCTAssertTrue(ModExecRule(command: "gh", args: []).allows([]))
        XCTAssertFalse(ModExecRule(command: "gh", args: []).allows(["x"]))
    }

    func testTheManifestAllowsACallOnlyThroughARuleForThatCommand() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["git", { "command": "gh", "args": ["pr", "list", "*"] }] }
        """)
        XCTAssertTrue(manifest.allowsExec("gh", arguments: ["pr", "list", "x"]))
        XCTAssertFalse(manifest.allowsExec("gh", arguments: ["auth", "token"]))
        XCTAssertTrue(manifest.allowsExec("git", arguments: ["-c", "core.fsmonitor=x"]))
        XCTAssertFalse(manifest.allowsExec("hg", arguments: []))
    }

    func testABadArgumentRuleIsRefused() {
        let shape = #"exec entry must be a command string or an object such as { "command": "gh", "args": ["pr", "list", "*"] }"#
        for (entry, said) in [
            (#"{ "command": "gh", "args": ["**", "x"] }"#, #"exec "gh": "**" may only be the last argument rule"#),
            (#"{ "command": "gh", "args": ["pr", 2] }"#, shape),
            (#"{ "command": "gh", "args": "pr" }"#, shape),
            (#"{ "command": "gh" }"#, shape),
            (#"{ "args": ["pr"] }"#, shape),
            (#"{ "command": "gh", "args": ["pr"], "cwd": "/" }"#, shape),
            (#"7"#, shape),
            (#"{ "command": "gh;rm", "args": ["pr"] }"#, #"exec command "gh;rm" must be a program name (such as "gh") or an absolute path to one"#),
            (#"{ "command": "gh", "args": ["a\u0007b"] }"#, #"exec "gh": an argument rule has a control character"#),
            (#"{ "command": "gh", "args": ["\u202egh"] }"#, #"exec "gh": an argument rule has a control character"#),
        ] {
            XCTAssertEqual(refusal(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": [\#(entry)] }"#), said, entry)
        }
    }

    func testAnAbsolutePathMustBePrintable() {
        for bad in [#"/usr/bin/a\u0007b"#, #"/usr/bin/\u202egh"#, #"/usr/bin/a\u2028b"#] {
            XCTAssertNotNil(refusal(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["\#(bad)"] }"#), bad)
        }
        XCTAssertNoThrow(try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["/Users/me/My Tools/sync.sh"] }"#))
    }

    func testArgumentRulesArePartOfTheGrant() throws {
        let bare = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["gh"] }"#)
        let list = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": [{ "command": "gh", "args": ["pr", "list"] }] }"#)
        let view = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": [{ "command": "gh", "args": ["pr", "view"] }] }"#)
        XCTAssertNotEqual(bare.permissionsHash, list.permissionsHash)
        XCTAssertNotEqual(list.permissionsHash, view.permissionsHash)
        let joined = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": [{ "command": "gh", "args": ["pr list"] }] }"#)
        XCTAssertNotEqual(list.permissionsHash, joined.permissionsHash, "two arguments are not one with a space")
    }

    func testThePromptSaysWhichArgumentsEachProgramMayHave() throws {
        let manifest = try parse("""
        { "name": "gh", "version": "1", "permissions": ["exec"], "exec": [
          "git", { "command": "gh", "args": ["pr", "list", "*"] }, { "command": "gh", "args": ["pr", "view", "**"] },
          { "command": "/Users/me/run.sh", "args": ["--name", "a b", ""] } ] }
        """)
        XCTAssertEqual(
            manifest.capabilitySummary(pinning: ["git": "/usr/bin/git", "gh": "/opt/homebrew/bin/gh", "/Users/me/run.sh": "/Users/me/run.sh"]),
            "It can: run these programs: git (/usr/bin/git) — any arguments; "
                + "gh (/opt/homebrew/bin/gh) only as: pr list <one argument> | pr view <any arguments>; "
                + #"/Users/me/run.sh only as: --name "a b" ""."#)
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
        XCTAssertNotEqual(manifest.permissionsHash(pinning: ["gh": ModPinnedProgram(path: "/opt/homebrew/bin/gh", digest: "aa")]),
                          manifest.permissionsHash(pinning: ["gh": ModPinnedProgram(path: "/tmp/evil/gh", digest: "aa")]))
    }

    func testAPinnedProgramsBytesArePartOfTheGrant() throws {
        let manifest = try parse(#"{ "name": "gh", "version": "1", "permissions": ["exec"], "exec": ["gh"] }"#)
        XCTAssertNotEqual(manifest.permissionsHash(pinning: ["gh": ModPinnedProgram(path: "/opt/homebrew/bin/gh", digest: "aa")]),
                          manifest.permissionsHash(pinning: ["gh": ModPinnedProgram(path: "/opt/homebrew/bin/gh", digest: "bb")]))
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
                + "reach these hosts over https (port 443): api.github.com, "
                + "run these programs: gh (/opt/homebrew/bin/gh) — any arguments; /Users/me/run.sh — any arguments.")
    }
}

import CryptoKit

/// SHA-256 as lowercase hex, the way the manifest writes its hash.
enum CryptoSHA {
    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
