import Foundation
@testable import LinkCKit

/// A stand-in `linkC.app` on disk: an Info.plist with linkC's bundle id, and an executable `linkC` that only
/// touches `ran` beside it when started. Tests use it to prove the real app could never be started.
struct FakeLinkCApp {
    let executable: URL
    /// A file the executable writes when anything runs it.
    var ran: URL { executable.deletingLastPathComponent().appendingPathComponent("ran") }

    init(in folder: URL, bundleIdentifier: String = AppInstanceGuard.bundleIdentifier) throws {
        let contents = folder.appendingPathComponent("linkC.app/Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: String] = ["CFBundleIdentifier": bundleIdentifier, "CFBundleExecutable": "linkC"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        executable = macOS.appendingPathComponent("linkC")
        // A fixed path: started through a link, `$0` is the link.
        try "#!/bin/sh\ntouch '\(macOS.appendingPathComponent("ran").path)'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    /// A link at `<folder>/bin/<name>` to `.../MacOS/linkc`, which a disk that ignores case opens as `linkC`.
    func caseFoldingLink(in folder: URL, named name: String) throws -> String {
        let bin = folder.appendingPathComponent("bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: executable.deletingLastPathComponent().appendingPathComponent("linkc").path)
        return link.path
    }

    var wasStarted: Bool { FileManager.default.fileExists(atPath: ran.path) }
}
