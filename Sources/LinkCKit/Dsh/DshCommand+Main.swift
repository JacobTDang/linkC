import Foundation
import Darwin

extension DshCommand {
    /// `linkc dsh ...` as the process runs it: parse, find dsh, take over the terminal, and chat until
    /// Ctrl-D. `arguments` are the ones after `dsh`. Returns the exit status.
    public static func main(arguments: [String]) -> Int32 {
        let parsed: Parsed
        do {
            parsed = try parse(arguments)
        } catch {
            FileHandle.standardError.write(Data("linkc dsh: \(error)\n\n\(usage)\n".utf8))
            return 2
        }
        guard case .run(let options) = parsed else {
            print(usage)
            return 0
        }

        let environment = ProcessInfo.processInfo.environment
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        guard let dsh = DshInstall.resolve(environment: environment) else {
            write(DshMarkers.error(code: "NOT_INSTALLED", message: "dsh was not found; install it with \(DshInstall.installCommand)") + "\n")
            return 1
        }
        var warning: String?
        var mcpCommand: String?
        if environment["LINKC_SESSION"]?.isEmpty == false {
            let path = MCPRegistrar.defaultBinaryPath()
            // Only linkC's own tool server: a link that leads elsewhere could start the app.
            do {
                mcpCommand = try LinkCCLI.validate(path, named: "linkc-mcp", ownExecutable: Bundle.main.executablePath)
            } catch {
                warning = "dsh: linkC's tools are off in this session: \(error)"
            }
        }
        let input = DshTerminalInput(write: write)
        let settings = DshREPL.Settings(
            dshPath: dsh, directory: FileManager.default.currentDirectoryPath, environment: environment,
            mcpCommand: mcpCommand,
            overlayDirectory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-dsh", isDirectory: true),
            sessionFile: environment[sessionFileVariable].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) })
        let repl = DshREPL(options: options, settings: settings, input: input, output: write)

        do {
            try input.enter()
        } catch {
            write(DshMarkers.error(code: "TERMINAL", message: "\(error)") + "\n")
            return 1
        }
        if let warning { write(warning + "\n") }

        // A terminal in raw mode sends Ctrl-C as a byte (DshTerminalInput); a SIGINT that still arrives (input
        // that is not a terminal) stops the run the same way. A closed terminal or a SIGTERM closes the chat:
        // dsh gets SIGTERM (SIGKILL after two seconds), the overlay is removed, the terminal is restored, and
        // the process exits 128 + the signal.
        var sources: [DispatchSourceSignal] = []
        for (number, action) in [
            (SIGINT, { repl.interrupt() }),
            (SIGHUP, { repl.cleanup(); input.restore(); exit(129) }),
            (SIGTERM, { repl.cleanup(); input.restore(); exit(143) }),
        ] as [(Int32, () -> Void)] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler(handler: action)
            source.resume()
            sources.append(source)
        }
        let status = repl.run()
        input.restore()
        // A SIGHUP or SIGTERM is closing the chat on another thread; it exits with its own status once dsh is gone.
        while repl.isClosing { Thread.sleep(forTimeInterval: 0.1) }
        withExtendedLifetime(sources) {}
        return status
    }
}
