import XCTest

/// `linkc`, `linkc-mcp` and `linkc dsh` reach the linkC already running and never start one. They are built
/// from Sources/linkc-cli, Sources/linkc-mcp and LinkCKit: none of those may hold a way to open an app or
/// a URL (a `linkc://` link opens linkC). The app's own target, Sources/linkc, may.
final class NoAppLaunchSourceTests: XCTestCase {
    private let forbidden = ["/usr/bin/open", "NSWorkspace", "openApplication", "launchApplication", "LSOpen"]

    func testNothingTheCLIOrToolServerIsBuiltFromCanOpenAnApp() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        var checked = 0
        var found: [String] = []
        for target in ["linkc-cli", "linkc-mcp", "LinkCKit"] {
            let root = sources.appendingPathComponent(target, isDirectory: true)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), target)
            for case let file as URL in files where file.pathExtension == "swift" {
                checked += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                for word in forbidden where text.contains(word) {
                    found.append("\(target)/\(file.lastPathComponent): \(word)")
                }
            }
        }
        XCTAssertGreaterThan(checked, 100, "the sources were found")
        XCTAssertEqual(found, [])
    }
}
