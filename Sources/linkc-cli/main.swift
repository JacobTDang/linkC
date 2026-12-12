import AppKit
import Foundation
import LinkCKit

// `linkc dsh` is the DeepSeek chat a linkC terminal runs, not a request to open an agent.
if CommandLine.arguments.dropFirst().first == "dsh" {
    exit(DshCommand.main(arguments: Array(CommandLine.arguments.dropFirst(2))))
}

// `linkc mod new` and `linkc mod check` are the tools for writing a linkC mod. They run on the main actor,
// which `dispatchMain()` serves; everything else here stays synchronous.
if CommandLine.arguments.dropFirst().first == "mod" {
    let arguments = Array(CommandLine.arguments.dropFirst(2))
    Task { @MainActor in
        exit(await ModCommand.main(arguments: arguments))
    }
    dispatchMain()
}

let parsed: LinkCCommand.Parsed
do {
    parsed = try LinkCCommand.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("linkc: \(error)\n\n\(LinkCCommand.usage)\n".utf8))
    exit(2)
}
guard case .open(let invocation) = parsed else {
    print(LinkCCommand.usage)
    exit(0)
}

let bundleIdentifier = AppInstanceGuard.bundleIdentifier
let environment = LinkCCommand.Environment(
    store: .applicationSupport,
    folder: FileManager.default.currentDirectoryPath,
    caller: {
        // The agent this command runs under: its parent, or an ancestor above the shell an agent's tool starts.
        LinkCCommand.caller(detected: ProcessSnooper.detectAgent(inAncestorsOf: getpid())?.agent,
                            environment: ProcessInfo.processInfo.environment,
                            ancestorSession: { ProcessSnooper.sessionId(inAncestorsOf: getpid()) })
    },
    isLinkCRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty },
    launchLinkC: {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", "-b", bundleIdentifier]
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw LinkCCommand.LaunchError(status: open.terminationStatus) }
    },
    now: Date.init,
    sleep: { Thread.sleep(forTimeInterval: $0) }
)
let outcome = LinkCCommand.run(invocation, in: environment)
let output = outcome.status == 0 ? FileHandle.standardOutput : FileHandle.standardError
output.write(Data((outcome.output + "\n").utf8))
exit(outcome.status)
