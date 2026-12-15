import Darwin
import Foundation

/// `agent-browser mcp` as a process, its stdout read line by line and the tail of its stderr kept.
final class LiveAgentBrowserChild: AgentBrowserChild, @unchecked Sendable {
    private let process: Process
    private let input: FileHandle
    private let log: (String) -> Void

    init(process: Process, input: FileHandle, log: @escaping (String) -> Void) {
        self.process = process
        self.input = input
        self.log = log
    }

    func send(_ line: Data) {
        do {
            try input.write(contentsOf: line + Data([0x0A]))
        } catch {
            log("could not write to agent-browser — \(error.localizedDescription)")
        }
    }

    func stop() {
        do {
            try input.close()
        } catch {
            log("could not close agent-browser's input — \(error.localizedDescription)")
        }
        if process.isRunning { process.terminate() }
    }
}

/// Starts `agent-browser mcp --tools core` with the browser's port and the session pinned to its own tab.
public struct LiveAgentBrowserSpawner: AgentBrowserSpawning {
    /// agent-browser, or why it was not found.
    let executable: Result<String, LinkCError>
    let environment: [String: String]
    /// Where callbacks run: the proxy's queue.
    let queue: DispatchQueue
    let log: (String) -> Void

    public static func command(executable: String, port: Int, sessionName: String)
        -> (executable: String, arguments: [String], environment: [String: String]) {
        (executable, ["mcp", "--tools", "core"],
         ["AGENT_BROWSER_CDP": String(port), "AGENT_BROWSER_PIN_TAB": "1", "AGENT_BROWSER_SESSION": sessionName])
    }

    public func spawn(port: Int, sessionName: String, onLine: @escaping @Sendable (Data) -> Void,
                      onExit: @escaping @Sendable (Int32, String) -> Void) throws -> any AgentBrowserChild {
        let path = try executable.get()
        let command = Self.command(executable: path, port: port, sessionName: sessionName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = environment.merging(command.environment) { _, browser in browser }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let tail = StderrTail()
        let finished = DispatchGroup()
        finished.enter()
        finished.enter()
        process.terminationHandler = { _ in finished.leave() }
        try process.run()
        let queue = self.queue
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = stdout.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if !line.isEmpty { queue.async { onLine(Data(line)) } }
                }
            }
            finished.leave()
        }
        Thread.detachNewThread {
            while true {
                let chunk = stderr.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                tail.append(chunk)
            }
        }
        finished.notify(queue: queue) { onExit(process.terminationStatus, tail.lastLines(5)) }
        return LiveAgentBrowserChild(process: process, input: stdin.fileHandleForWriting, log: log)
    }

    /// The end of what agent-browser wrote to stderr.
    private final class StderrTail: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.withLock {
                data.append(chunk)
                if data.count > 8192 { data = data.suffix(4096) }
            }
        }

        func lastLines(_ count: Int) -> String {
            let text = lock.withLock { String(decoding: data, as: UTF8.self) }
            return text.split(whereSeparator: \.isNewline).suffix(count).joined(separator: "\n")
        }
    }
}

/// `linkc-mcp --browser`: the stdio loop around `BrowserMCPProxy`.
public enum BrowserMCPServer {
    /// Folders agent-browser is looked for in after `PATH`: Codex hands its servers no `PATH` of the user's.
    public static let agentBrowserFolders = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    static let pollInterval: TimeInterval = 1

    /// Serves stdin and stdout until stdin ends, then closes the server's own tab. Returns the exit status.
    public static func run(cwd: String, environment: [String: String], files: BrowserFiles = .applicationSupport) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let log: (String) -> Void = { FileHandle.standardError.write(Data("linkc-browser: \($0)\n".utf8)) }
        let root: String
        do {
            root = try wait { try await SharedBrowser.repositoryRoot(of: cwd, runner: LiveProcessRunner(), git: GitClient.resolveGit()) }
        } catch {
            log("could not find the repository of \(cwd) — \(error.localizedDescription)")
            return 1
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = agentBrowserFolders.map { $0.replacingOccurrences(of: "~", with: home.path) }
        let searched = ([environment["PATH"] ?? ""] + folders).filter { !$0.isEmpty }.joined(separator: ":")
        let executable: Result<String, LinkCError> = AgentBrowserInstall.locate(inPath: searched).map { .success($0) }
            ?? .failure(LinkCError.process("agent-browser was not found in \(searched). Install it, then try again."))
        let queue = DispatchQueue(label: "com.linkc.browser-mcp")
        let out = FileHandle.standardOutput
        let childEnvironment = environment.merging(["PATH": searched]) { _, path in path }
        let spawner = LiveAgentBrowserSpawner(executable: executable, environment: childEnvironment, queue: queue, log: log)
        let proxy = BrowserMCPProxy(
            sessionName: BrowserMCPProxy.sessionName(environment: environment, pid: getpid()),
            spawner: spawner, closer: liveCloser(executable: executable, home: home, environment: childEnvironment), log: log,
            after: { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) },
            send: { line in
                do {
                    try out.write(contentsOf: line + Data([0x0A]))
                } catch {
                    log("could not write to the agent — \(error.localizedDescription)")
                }
            })
        queue.sync { proxy.browserFile(Result { try files.read(root: root) }) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { proxy.browserFile(Result { try files.read(root: root) }) }
        timer.resume()

        var buffer = Data()
        while true {
            let chunk = FileHandle.standardInput.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard !line.isEmpty else { continue }
                queue.async { proxy.receive(line) }
            }
        }
        timer.cancel()
        let problems = queue.sync { proxy.end() }
        for problem in problems { log(problem) }
        return problems.isEmpty ? 0 : 1
    }

    static func liveCloser(executable: Result<String, LinkCError>, home: URL, environment: [String: String]) -> BrowserTabCloser {
        let agentBrowserHome = home.appendingPathComponent(".agent-browser", isDirectory: true)
        return BrowserTabCloser(
            pinnedTarget: { name in
                let file = agentBrowserHome.appendingPathComponent("\(name).target")
                guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["targetId"] as? String
            },
            closeSession: { name in
                let result = try wait {
                    try await LiveProcessRunner().runCapturing(
                        try executable.get(), args: ["--session", name, "close", "--json"], cwd: nil, env: environment, timeout: 15)
                }
                guard result.status == 0 else {
                    let said = [result.stdout, result.stderr].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }.joined(separator: " ")
                    throw LinkCError.process("status \(result.status): \(said.isEmpty ? "it said nothing" : String(said.prefix(600)))")
                }
                // agent-browser keeps the session's pinned tab in this file after `close`.
                let pin = agentBrowserHome.appendingPathComponent("\(name).target")
                if FileManager.default.fileExists(atPath: pin.path) { try FileManager.default.removeItem(at: pin) }
            },
            closeTarget: { id, port in try wait { try await LiveSharedBrowserDevTools().closeTarget(id, port: port) } })
    }

    /// Runs `work` to its end from synchronous code.
    private static func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, any Error>?
    }
}
