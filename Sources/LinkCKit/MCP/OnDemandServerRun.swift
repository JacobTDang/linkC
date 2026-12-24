import Darwin
import Foundation

/// A tool server as a process. Its stderr is the proxy's own, so the agent logs it as it would without linkC.
private final class LiveOnDemandChild: OnDemandChild, @unchecked Sendable {
    /// How long a server has to end once its input is closed.
    static let grace: TimeInterval = 1.5

    private let process = Process()
    private let input = Pipe()

    init(server: OnDemandConfig.Server, environment: [String: String], queue: DispatchQueue,
         onLine: @escaping @Sendable (Data) -> Void, onExit: @escaping @Sendable (Int32) -> Void) throws {
        // env finds the command on PATH and becomes it, under the same process id.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [server.command] + server.args
        process.environment = environment.merging(server.env) { _, own in own }
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let ended = DispatchGroup()
        ended.enter()
        ended.enter()
        process.terminationHandler = { _ in ended.leave() }
        try process.run()
        Thread.detachNewThread {
            readLines(from: output.fileHandleForReading) { line in queue.async { onLine(line) } }
            ended.leave()
        }
        ended.notify(queue: queue) { [process] in onExit(process.terminationStatus) }
    }

    func send(_ line: Data) throws {
        try input.fileHandleForWriting.write(contentsOf: line + Data([0x0A]))
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.grace) { [self] in
            if process.isRunning { process.terminate() }
        }
    }

    /// Returns once the server has ended, or been told to.
    func waitForEnd() {
        let deadline = Date().addingTimeInterval(Self.grace)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }
}

private func readLines(from handle: FileHandle, _ line: (Data) -> Void) {
    var buffer = Data()
    while true {
        let chunk = handle.availableData
        if chunk.isEmpty { return }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let next = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            if !next.isEmpty { line(next) }
        }
    }
}

/// `linkc-mcp --on-demand <name> --config <file>`: the stdio loop around `OnDemandServer`.
public enum OnDemandServerRun {
    /// Tells a stand-in to stop its server and stay.
    static let closeSignal = SIGUSR1

    /// Only touched on the proxy's queue.
    private final class Current: @unchecked Sendable {
        var child: LiveOnDemandChild?
    }

    /// The server's name and the user's file, when `arguments` ask for one.
    public static func request(in arguments: [String]) -> (name: String, configFile: URL)? {
        func value(after flag: String) -> String? {
            guard let at = arguments.firstIndex(of: flag), at + 1 < arguments.count else { return nil }
            return arguments[at + 1]
        }
        guard let name = value(after: OnDemandConfig.flag), let file = value(after: OnDemandConfig.configFlag) else { return nil }
        return (name, URL(fileURLWithPath: file))
    }

    /// Serves stdin and stdout until stdin ends or the server fails. Returns the exit status.
    public static func run(name: String, configFile: URL, cwd: String, environment: [String: String]) -> Int32 {
        run(name: name, configFile: configFile, cwd: cwd, environment: environment, cards: .applicationSupport)
    }

    static func run(name: String, configFile: URL, cwd: String, environment: [String: String], cards: ServerCards) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let log: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("linkc-mcp \(name): \($0)\n".utf8)) }
        let server: OnDemandConfig.Server
        do {
            server = try OnDemandConfig.server(named: name, configFile: configFile)
        } catch {
            log(error.localizedDescription)
            return 1
        }
        var card: ServerCard?
        do {
            card = try cards.read(server: server, cwd: cwd, now: Date())
        } catch {
            // The server is asked again, and its answers replace the file.
            log("the saved card cannot be used — \(error.localizedDescription)")
        }
        let queue = DispatchQueue(label: "com.linkc.on-demand")
        let current = Current()
        let proxy = OnDemandServer(
            card: card,
            start: { onLine, onExit in
                let child = try LiveOnDemandChild(server: server, environment: environment, queue: queue,
                                                  onLine: onLine, onExit: onExit)
                current.child = child
                return child
            },
            save: { card in
                do {
                    if let card {
                        try cards.write(card, server: server, cwd: cwd, now: Date())
                    } else {
                        try cards.remove(server: server, cwd: cwd)
                    }
                } catch {
                    log("could not save its card — \(error.localizedDescription)")
                }
            },
            finish: { exit($0) },
            send: { line in
                do {
                    try FileHandle.standardOutput.write(contentsOf: line + Data([0x0A]))
                } catch {
                    log("could not write to the agent — \(error.localizedDescription)")
                }
            },
            log: log,
            after: { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) })

        // The agent stops a server with a signal, which must reach the real one.
        let signals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                current.child?.terminate()
                exit(128 + number)
            }
            source.resume()
            return source
        }
        signal(closeSignal, SIG_IGN)
        let closes = DispatchSource.makeSignalSource(signal: closeSignal, queue: queue)
        closes.setEventHandler { proxy.close() }
        closes.resume()
        defer { (signals + [closes]).forEach { $0.cancel() } }

        readLines(from: .standardInput) { line in queue.async { proxy.receive(line) } }
        queue.sync {
            proxy.end()
            current.child?.waitForEnd()
        }
        return 0
    }
}
