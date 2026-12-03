import CryptoKit
import Foundation

/// Where one project root's graph lives: a folder in linkC's caches, named by a hash of the root, so
/// nothing is written into the project and two worktrees of one repository keep two graphs.
public struct CodeGraphLocation: Equatable, Sendable {
    public let directory: URL

    public init(root: String, graphsDirectory: URL) {
        let hash = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        self.directory = graphsDirectory.appendingPathComponent(hash, isDirectory: true)
    }

    /// Where `graphify extract --out <directory>` writes the graph.
    public var graph: URL { directory.appendingPathComponent("graphify-out/graph.json") }
    public var sidecar: URL { directory.appendingPathComponent("sidecar.json") }
    /// Held while one process builds and asks the graph.
    public var lock: URL { directory.appendingPathComponent("build.lock") }
}

/// What a graph was built from, kept beside it: the root, the commit and working tree it covers, and when.
public struct CodeGraphSidecar: Codable, Equatable, Sendable {
    public let root: String
    public let head: String
    public let fingerprint: String
    public let builtAt: Date

    public init(root: String, head: String, fingerprint: String, builtAt: Date) {
        self.root = root
        self.head = head
        self.fingerprint = fingerprint
        self.builtAt = builtAt
    }

    /// Whether the graph must be built before it can answer: no record of it, no graph file, or a
    /// record of another commit or working tree.
    public static func needsBuild(sidecar: CodeGraphSidecar?, graphExists: Bool, head: String, fingerprint: String) -> Bool {
        guard let sidecar, graphExists else { return true }
        return sidecar.head != head || sidecar.fingerprint != fingerprint
    }

    /// The sidecar at `url`, nil when there is none. Throws when the file is there and cannot be read or decoded.
    public static func read(at url: URL) throws -> CodeGraphSidecar? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CodeGraphSidecar.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// The code graph behind `linkc_code_graph`: a Graphify graph of one project root, kept in linkC's caches
/// and built when a call finds it missing or behind the commit or working tree. Synchronous, like the
/// MCP server that asks it.
public struct CodeGraph: Sendable {
    /// Runs a command to completion, `LiveProcessRunner.runCapturingSync`'s shape: faked in tests.
    public typealias Runner = @Sendable (
        _ executable: String, _ arguments: [String], _ cwd: URL?, _ environment: [String: String], _ timeout: TimeInterval
    ) throws -> ProcessResult

    public static let liveRunner: Runner = { executable, arguments, cwd, environment, timeout in
        try LiveProcessRunner.runCapturingSync(executable: executable, args: arguments, cwd: cwd, env: environment, timeout: timeout)
    }

    /// Set for a build, so Graphify reads the code with tree-sitter alone: nothing leaves the machine.
    public static let buildEnvironment = ["GRAPHIFY_BACKEND": "none"]

    /// `<Caches>/linkC/graphs`.
    public static var defaultGraphsDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC/graphs", isDirectory: true)
    }

    public static var live: CodeGraph {
        CodeGraph(graphsDirectory: defaultGraphsDirectory, git: GitClient(), run: liveRunner, resolveGraphify: { Graphify.resolve() })
    }

    public let graphsDirectory: URL
    public let git: any GitInspecting
    public let run: Runner
    /// Where Graphify is, read on every call: the user may install it while linkc-mcp runs.
    public let resolveGraphify: @Sendable () -> String?
    public let now: @Sendable () -> Date
    /// Longest a build may run, and so the longest a second caller waits for it.
    public let buildTimeout: TimeInterval
    public let queryTimeout: TimeInterval

    public init(
        graphsDirectory: URL,
        git: any GitInspecting,
        run: @escaping Runner,
        resolveGraphify: @escaping @Sendable () -> String?,
        now: @escaping @Sendable () -> Date = Date.init,
        buildTimeout: TimeInterval = 300,
        queryTimeout: TimeInterval = 60
    ) {
        self.graphsDirectory = graphsDirectory
        self.git = git
        self.run = run
        self.resolveGraphify = resolveGraphify
        self.now = now
        self.buildTimeout = buildTimeout
        self.queryTimeout = queryTimeout
    }

    // MARK: - Pure pieces

    /// The first line of every answer: what the graph was built from, and that later edits are not in it.
    public static func header(project: String, head: String, builtAt: Date, now: Date) -> String {
        "Graph of \(project) at \(head.prefix(7)), built \(AgeFormat.compact(from: builtAt, to: now)) ago; edits after that are not in it."
    }

    /// The answer to a question: `header`, then Graphify's output. Exit 3 (a name matching several nodes,
    /// listed) and 4 (no match) are answers too. Any other exit throws, naming `command` and its stderr.
    public static func text(header: String, result: ProcessResult, command: String) throws -> String {
        guard [0, 3, 4].contains(result.status) else { throw LinkCError.process(failure(of: command, result)) }
        var output = result.stdout
        while output.hasSuffix("\n") { output.removeLast() }
        return "\(header)\n\(output)"
    }

    /// A hash of the working tree's changes: the `git status --porcelain` text, and a stamp of each
    /// file it names, since editing a file that is already modified does not change its status line.
    public static func fingerprint(porcelain: String, stamps: [String]) -> String {
        SHA256.hash(data: Data(([porcelain] + stamps).joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func failure(of command: String, _ result: ProcessResult) -> String {
        let reason = LiveProcessRunner.meaningfulStderr(Data(result.stderr.utf8))
        return reason.isEmpty ? "`\(command)` exited \(result.status)" : "`\(command)` exited \(result.status): \(reason)"
    }

    private static func display(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) -> String {
        (environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + [executable] + arguments).joined(separator: " ")
    }

    // MARK: - Answering

    /// Answers `request` from the graph of `root`, building the graph first when it is missing or behind.
    /// One build per root at a time, across processes: a second caller waits for it, then asks the graph
    /// the first built. Throws when `root` is not in a git repository, a build or a question fails, or
    /// git does not answer; never an answer from a graph that did not rebuild.
    public func answer(_ request: CodeGraphRequest, root: String, graphify: String) throws -> String {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let repositoryTop = GitClient.repositoryTop(of: rootURL) else {
            throw LinkCError.server("linkc_code_graph needs a git repository, and \(root) is not in one")
        }
        let location = CodeGraphLocation(root: root, graphsDirectory: graphsDirectory)
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        return try Self.withLock(at: location.lock, timeout: buildTimeout + queryTimeout, project: rootURL.lastPathComponent) {
            let head = try git.headSha(in: rootURL)
            let porcelain = try git.statusPorcelain(in: rootURL)
            let stamps = try GitClient.modifiedFiles(inPorcelain: porcelain).flatMap { try Self.stamps(of: $0, in: repositoryTop) }
            let fingerprint = Self.fingerprint(porcelain: porcelain, stamps: stamps)

            let sidecar: CodeGraphSidecar
            if let recorded = try Self.recorded(at: location),
               !CodeGraphSidecar.needsBuild(
                   sidecar: recorded, graphExists: FileManager.default.fileExists(atPath: location.graph.path),
                   head: head, fingerprint: fingerprint) {
                sidecar = recorded
            } else {
                sidecar = try build(graphify: graphify, root: root, location: location, head: head, fingerprint: fingerprint)
            }

            let arguments = request.graphifyArguments(graph: location.graph.path)
            let command = Self.display(graphify, arguments)
            let result: ProcessResult
            do {
                result = try run(graphify, arguments, location.directory, [:], queryTimeout)
            } catch ProcessRunnerError.timedOut(let seconds) {
                throw LinkCError.process("`\(command)` did not answer within \(seconds) seconds")
            }
            let header = Self.header(project: rootURL.lastPathComponent, head: sidecar.head, builtAt: sidecar.builtAt, now: now())
            return try Self.text(header: header, result: result, command: command)
        }
    }

    /// Builds the graph of `root` into `location`, and records what it was built from. The old record goes
    /// first, so a build that fails leaves nothing that vouches for the graph it did not replace.
    private func build(graphify: String, root: String, location: CodeGraphLocation, head: String, fingerprint: String) throws -> CodeGraphSidecar {
        if FileManager.default.fileExists(atPath: location.sidecar.path) {
            try FileManager.default.removeItem(at: location.sidecar)
        }
        let arguments = ["extract", root, "--code-only", "--out", location.directory.path]
        let command = Self.display(graphify, arguments, environment: Self.buildEnvironment)
        let result: ProcessResult
        do {
            result = try run(graphify, arguments, location.directory, Self.buildEnvironment, buildTimeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            throw LinkCError.process("could not build the code graph: `\(command)` did not finish within \(seconds) seconds")
        }
        guard result.status == 0 else {
            throw LinkCError.process("could not build the code graph: \(Self.failure(of: command, result))")
        }
        guard FileManager.default.fileExists(atPath: location.graph.path) else {
            throw LinkCError.process("could not build the code graph: `\(command)` exited 0 but wrote no graph at \(location.graph.path)")
        }
        let sidecar = CodeGraphSidecar(root: root, head: head, fingerprint: fingerprint, builtAt: now())
        try sidecar.write(to: location.sidecar)
        return sidecar
    }

    /// The record beside a graph. One that cannot be decoded is a cache to rebuild, not a failure: the
    /// build writes a new one. Any other read failure throws.
    private static func recorded(at location: CodeGraphLocation) throws -> CodeGraphSidecar? {
        do {
            return try CodeGraphSidecar.read(at: location.sidecar)
        } catch is DecodingError {
            NSLog("[linkC code graph] %@ cannot be decoded, so its graph is built again", location.sidecar.path)
            return nil
        }
    }

    /// The stamps of `path`, relative to the repository's top as `git status --porcelain` prints it. A new
    /// folder shows there as one `folder/` line, so the stamps of everything inside it come too.
    private static func stamps(of path: String, in repositoryTop: URL) throws -> [String] {
        var isDirectory: ObjCBool = false
        let absolute = repositoryTop.appendingPathComponent(path).path
        guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory), isDirectory.boolValue else {
            return [try stamp(of: path, in: repositoryTop)]
        }
        let inside = try FileManager.default.subpathsOfDirectory(atPath: absolute).sorted()
            .map { (path as NSString).appendingPathComponent($0) }
        return try ([path] + inside).map { try stamp(of: $0, in: repositoryTop) }
    }

    /// `path` with its size and modification time, or "missing" when it was deleted.
    private static func stamp(of path: String, in repositoryTop: URL) throws -> String {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: repositoryTop.appendingPathComponent(path).path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(path) \(size) \(String(format: "%.6f", modified))"
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return "\(path) missing"
        }
    }

    /// Runs `body` holding an exclusive `flock` on `url`, polling for up to `timeout` seconds: the lock goes
    /// with the process, so one that died mid-build never leaves it held.
    private static func withLock<T>(at url: URL, timeout: TimeInterval, project: String, _ body: () throws -> T) throws -> T {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw LinkCError.server("could not open the code graph lock \(url.path): \(String(cString: strerror(errno)))")
        }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            guard error == EWOULDBLOCK || error == EAGAIN else {
                throw LinkCError.server("could not lock the code graph \(url.path): \(String(cString: strerror(error)))")
            }
            guard Date() < deadline else {
                throw LinkCError.lockTimeout("the code graph of \(project) is still busy after \(Int(timeout)) seconds; try again")
            }
            usleep(20_000)
        }
        return try body()
    }
}
