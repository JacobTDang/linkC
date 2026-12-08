import XCTest
@testable import LinkCKit

/// `linkc.d.ts`, the typed `$`, against what linkC does: a call that exists is typed, a typed call exists,
/// and the names, fields and payloads in the types are the ones the runtime has.
@MainActor
final class ModTypesTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    /// Calls the types describe that this build of linkC does not have yet. Phase 4 adds `$.theme.define`;
    /// delete this entry when it lands, and the test then holds the runtime to the types.
    private static let typedBeforeBuilt: Set<String> = ["theme.define"]

    private func types() throws -> String { try ModResources.linkcTypes() }

    // MARK: - Reading the types

    /// The quoted names of `type <name> = ...`, up to the blank line that ends it.
    private func union(_ name: String) throws -> [String] {
        let source = try types()
        let start = try XCTUnwrap(source.range(of: "type \(name) ="), "no type \(name)")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "\n\n")?.lowerBound ?? rest.endIndex
        return quoted(String(rest[..<end]))
    }

    private func quoted(_ text: String) -> [String] {
        text.matches(of: /"([^"]+)"/).map { String($0.output.1) }
    }

    /// The lines of `interface <name> { ... }`.
    private func body(of name: String) throws -> [String] {
        let source = try types()
        let header = try XCTUnwrap(source.range(of: "interface \(name) "), "no interface \(name)")
        let open = try XCTUnwrap(source[header.upperBound...].range(of: "{\n"), "interface \(name) has no body")
        let rest = source[open.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n}"), "interface \(name) is not closed")
        return rest[..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// The names of the fields of `interface <name>`: its lines that start `name:` or `name?:`.
    private func fields(of name: String) throws -> Set<String> {
        Set(try body(of: name).compactMap { $0.firstMatch(of: /^\s+(?:readonly )?(\w+)\??:/).map { String($0.output.1) } })
    }

    /// The calls `interface LinkC` declares, as `toast`, `store.get`, `ui.Text`: a member at two spaces is a
    /// call when it has parentheses (or type parameters) and a namespace when it opens a `{`; a member at four
    /// spaces is a call in the namespace above it.
    private func typedCalls() throws -> Set<String> {
        var calls: Set<String> = []
        var namespace: String?
        for line in try body(of: "LinkC") {
            if let match = line.firstMatch(of: /^  (\w+)[(<]/) {
                calls.insert(String(match.output.1))
            } else if let match = line.firstMatch(of: /^  (\w+): \{$/) {
                namespace = String(match.output.1)
            } else if let match = line.firstMatch(of: /^    (\w+)[(<]/), let namespace {
                calls.insert("\(namespace).\(match.output.1)")
            }
        }
        return calls
    }

    // MARK: - The calls

    /// What a mod finds on `$`: a mod declaring every permission walks it and keeps the name of each function.
    private func installedCalls() async throws -> Set<String> {
        let permissions = ModPermission.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        try harness.writeMod("walker", manifest: """
        { "name": "walker", "version": "1.0.0", "permissions": [\(permissions)] }
        """, index: """
        export function register($: any): void {
          const names: string[] = []
          const walk = (value: any, prefix: string): void => {
            for (const key of Object.keys(value)) {
              const member = value[key]
              if (typeof member === "function") names.push(prefix + key)
              else if (member && typeof member === "object") walk(member, prefix + key + ".")
            }
          }
          walk($, "")
          $.store.set("names", names)
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.mods.first?.state, .on, host.mods.first?.lastError ?? "")
        let file = ModStore.file(in: harness.storeDirectory, for: ModID(scope: .user, name: "walker"))
        let saved = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: file))
        return Set(try XCTUnwrap(saved["names"]))
    }

    func testEveryCallOnDollarIsTyped() async throws {
        let installed = try await installedCalls()
        XCTAssertGreaterThan(installed.count, 25, "the walk found too little: \(installed.sorted())")
        let typed = try typedCalls()
        XCTAssertEqual(installed.subtracting(typed), [], "calls on $ that linkc.d.ts does not type")
    }

    func testEveryTypedCallExists() async throws {
        let installed = try await installedCalls()
        let typed = try typedCalls()
        XCTAssertEqual(typed.subtracting(installed).subtracting(Self.typedBeforeBuilt), [], "typed calls that linkC does not have")
    }

    func testTheCallsNotBuiltYetAreTyped() throws {
        XCTAssertEqual(Self.typedBeforeBuilt.subtracting(try typedCalls()), [], "the types must have what phase 4 adds")
    }

    func testTheWalkSeesTheCallsThatAreThere() async throws {
        let installed = try await installedCalls()
        for call in ["toast", "sound", "store.get", "events.on", "command.add", "tab.add", "ui.Text", "ui.refresh", "fs.watch",
                     "data.latest", "session.send"] {
            XCTAssertTrue(installed.contains(call), "\(call) is not on $: \(installed.sorted())")
        }
    }

    // MARK: - The guide

    func testTheGuideNamesEveryCallPermissionEventToneAndSound() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let guide = try String(contentsOf: root.appendingPathComponent("docs/mods.md"), encoding: .utf8)
        for call in try await installedCalls().union(Self.typedBeforeBuilt) {
            let written = call.hasPrefix("ui.") && call != "ui.refresh" ? "`\(call.dropFirst(3))`" : "$.\(call)"
            XCTAssertTrue(guide.contains(written), "docs/mods.md does not name \(written)")
        }
        let names = ModPermission.allCases.map(\.rawValue) + ModEventName.allCases.map(\.rawValue) + ModTone.allCases.map(\.rawValue)
            + ModSounds.names
        for name in names { XCTAssertTrue(guide.contains("`\(name)`") || guide.contains(name), "docs/mods.md does not name \(name)") }
    }

    // MARK: - The names

    func testPermissionsAreTheOnesModJsonTakes() throws {
        XCTAssertEqual(try union("LinkCPermission").sorted(), ModPermission.allCases.map(\.rawValue).sorted())
    }

    func testEventNamesAreTheOnesOnTakes() throws {
        let events = try body(of: "LinkCEvents").compactMap { $0.firstMatch(of: /^\s+"([^"]+)":/).map { String($0.output.1) } }
        XCTAssertEqual(events.sorted(), ModEventName.allCases.map(\.rawValue).sorted())
    }

    func testTonesAreTheOnesAnElementTakes() throws {
        XCTAssertEqual(try union("LinkCTone"), ModTone.allCases.map(\.rawValue))
    }

    func testSoundsAreTheOnesSoundTakes() throws {
        XCTAssertEqual(try union("LinkCSound"), ModSounds.names)
    }

    // MARK: - Elements

    func testEachElementHasItsFieldsAndItsType() throws {
        for kind in ModElement.Kind.allCases {
            let source = try types()
            XCTAssertTrue(source.contains(#"readonly type: "\#(kind.rawValue)""#), "no element of type \(kind.rawValue)")
            if kind == .divider { continue }
            XCTAssertEqual(try fields(of: "LinkC\(kind.rawValue)Fields"), Set(kind.fields), "\(kind.rawValue) fields")
        }
        XCTAssertEqual(try fields(of: "LinkCListItem"), ["glyph", "title", "detail", "onClick"])
    }

    func testEveryElementBuilderIsTypedWithItsKindsName() throws {
        let calls = try typedCalls()
        for kind in ModElement.Kind.allCases { XCTAssertTrue(calls.contains("ui.\(kind.rawValue)"), "ui.\(kind.rawValue)") }
    }

    // MARK: - What a mod receives

    func testEventPayloadsHaveTheFieldsLinkCSends() throws {
        let started = Session(id: "S1", cwd: "/work/repo", title: "t", state: .working, stateChangedAt: Date(), agentKind: .claude)
        let working = try XCTUnwrap(ModEvents.session(started, change: .state(from: .starting)))
        let created = try XCTUnwrap(ModEvents.session(started, change: .created))
        let limit = ModEvents.limit(.limitHit, agent: .claude, pool: nil, project: "/work/repo", resetsAt: Date())

        XCTAssertEqual(keys(created.payload), try fields(of: "LinkCSessionInfo"))
        XCTAssertEqual(keys(working.payload), try fields(of: "LinkCSessionInfo").union(try fields(of: "LinkCSessionStateInfo")))
        XCTAssertEqual(keys(limit.payload), try fields(of: "LinkCLimitInfo"))
        XCTAssertEqual(keys(ModEvents.projectSelected("/work/repo").payload), ["path"])
        XCTAssertTrue(try types().contains(#""project.selected": { path: string }"#))
    }

    func testSessionsAndPostsHaveTheFieldsLinkCSends() throws {
        let snapshot = ModSessionSnapshot(id: "S1", agent: "claude", title: "t", project: "/p", state: .idle, since: "x")
        XCTAssertEqual(keys(snapshot.json), try fields(of: "LinkCSession"))
        XCTAssertEqual(try union("LinkCSessionState"), ["working", "waiting", "idle", "ended"])

        let post = ModPost(data: .null, image: "/i.png", from: .init(agent: "a", sessionId: "s"), at: "t")
        XCTAssertEqual(keys(post.json), try fields(of: "LinkCPost"))
        guard case .object(let object) = post.json, case .object(let from)? = object["from"] else { return XCTFail("no from") }
        XCTAssertEqual(Set(from.keys), try fields(of: "LinkCPostSender"))
    }

    private func keys(_ value: JSONValue) -> Set<String> {
        guard case .object(let object) = value else { return [] }
        return Set(object.keys)
    }
}
