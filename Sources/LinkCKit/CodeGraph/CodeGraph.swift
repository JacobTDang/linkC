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
    /// Held, briefly, while a call decides whether to build and swaps a finished build in: never while a build
    /// runs or a question is asked.
    public var lock: URL { directory.appendingPathComponent("build.lock") }
    /// The graph in use, the folder `graph` is in.
    public var output: URL { directory.appendingPathComponent("graphify-out", isDirectory: true) }
    /// Who is building the graph, and from what; there only while a build is under way or unreported.
    public var buildRecord: URL { directory.appendingPathComponent("build.json") }

    /// Where the build `id` writes, until its graph is swapped into place.
    public func staging(id: String) -> URL { directory.appendingPathComponent("build-\(id)", isDirectory: true) }
}

/// What a graph was built from, kept beside it: the root, the commit and working tree it covers, when, and
/// by which Graphify.
public struct CodeGraphSidecar: Codable, Equatable, Sendable {
    public let root: String
    public let head: String
    /// A hash of the changes in the working tree that Graphify reads; empty when there were none.
    public let fingerprint: String
    public let builtAt: Date
    public let graphifyVersion: String

    public init(root: String, head: String, fingerprint: String, builtAt: Date, graphifyVersion: String) {
        self.root = root
        self.head = head
        self.fingerprint = fingerprint
        self.builtAt = builtAt
        self.graphifyVersion = graphifyVersion
    }

    public enum Standing: Equatable, Sendable {
        /// Built from the commit and working tree as they are.
        case fresh
        /// Built from an earlier commit or working tree: it can answer, with its age said.
        case stale
        /// Nothing vouches for it, or another Graphify built it: it is built again, not answered from.
        case unusable
    }

    public static func standing(of sidecar: CodeGraphSidecar?, graphExists: Bool, head: String, fingerprint: String, graphifyVersion: String) -> Standing {
        guard let sidecar, graphExists, sidecar.graphifyVersion == graphifyVersion else { return .unusable }
        return sidecar.head == head && sidecar.fingerprint == fingerprint ? .fresh : .stale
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

/// The code graph behind `linkc_code_graph`: a Graphify graph of one project root, kept in linkC's caches.
/// A graph that is missing or behind the commit or working tree is built by a detached process, so a call
/// never holds the MCP server's single message loop for a whole build. Synchronous, like the MCP server that
/// asks it.
public struct CodeGraph: Sendable {
    /// Runs a command to completion, `LiveProcessRunner.runCapturingSync`'s shape: faked in tests.
    public typealias Runner = @Sendable (
        _ executable: String, _ arguments: [String], _ cwd: URL?, _ environment: [String: String], _ timeout: TimeInterval
    ) throws -> ProcessResult

    /// Runs with /dev/null for stdin: linkc-mcp's own stdin is its protocol pipe, which Graphify must not read.
    public static let liveRunner: Runner = { executable, arguments, cwd, environment, timeout in
        try LiveProcessRunner.runCapturingSync(
            executable: executable, args: arguments, cwd: cwd, env: environment, timeout: timeout, inheritsStdin: false)
    }

    /// `<Caches>/linkC/graphs`.
    public static var defaultGraphsDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC/graphs", isDirectory: true)
    }

    public static var live: CodeGraph {
        CodeGraph(
            graphsDirectory: defaultGraphsDirectory, git: GitClient(), run: liveRunner, processes: .live,
            resolveGraphify: { Graphify.resolve() })
    }

    /// The most an answer's text may run to, the header and the last line apart, so one call cannot fill an agent's context.
    public static let outputLimit = 12_000

    public let graphsDirectory: URL
    public let git: any GitInspecting
    public let run: Runner
    public let processes: CodeGraphProcesses
    /// Where Graphify is, read on every call: the user may install it while linkc-mcp runs.
    public let resolveGraphify: @Sendable () -> String?
    public let now: @Sendable () -> Date
    /// Longest a build may run before a call stops it and reports it failed.
    public let buildTimeout: TimeInterval
    public let queryTimeout: TimeInterval
    /// How long a call waits for a build when there is no graph to answer from. The `linkc` command waits as
    /// long for linkC's answer.
    public let buildWait: TimeInterval
    public let pollInterval: TimeInterval
    public let sleep: @Sendable (TimeInterval) -> Void

    /// The decide-and-swap steps hold the lock only briefly, so a call that waits longer than this has a problem.
    private static let lockTimeout: TimeInterval = 30
    private static let versionTimeout: TimeInterval = 10

    public init(
        graphsDirectory: URL,
        git: any GitInspecting,
        run: @escaping Runner,
        processes: CodeGraphProcesses,
        resolveGraphify: @escaping @Sendable () -> String?,
        now: @escaping @Sendable () -> Date = Date.init,
        buildTimeout: TimeInterval = 300,
        queryTimeout: TimeInterval = 60,
        buildWait: TimeInterval = LinkCCommand.answerTimeout,
        pollInterval: TimeInterval = 0.25,
        sleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.graphsDirectory = graphsDirectory
        self.git = git
        self.run = run
        self.processes = processes
        self.resolveGraphify = resolveGraphify
        self.now = now
        self.buildTimeout = buildTimeout
        self.queryTimeout = queryTimeout
        self.buildWait = buildWait
        self.pollInterval = pollInterval
        self.sleep = sleep
    }

    // MARK: - Pure pieces

    /// The first line of every answer: what the graph was built from, and that later edits are not in it.
    /// `uncommitted` is whether the working tree had changes Graphify reads when it was built.
    public static func header(project: String, head: String, uncommitted: Bool, builtAt: Date, now: Date) -> String {
        let changes = uncommitted ? " plus uncommitted changes" : ""
        return "Graph of \(project) at \(head.prefix(7))\(changes), built \(AgeFormat.compact(from: builtAt, to: now)) ago; edits since then are not in it."
    }

    private static let rebuildingNote = " It is being rebuilt; ask again shortly."

    /// The answer to a question: `header`, then Graphify's output, cut to `outputLimit`. Exit 3 (a name matching
    /// several nodes, listed) and 4 (no match) are answers too. Any other exit throws, naming `command` and its output.
    public static func text(header: String, result: ProcessResult, command: String) throws -> String {
        guard [0, 3, 4].contains(result.status) else { throw LinkCError.process(failure(of: command, result)) }
        var output = result.stdout
        while output.hasSuffix("\n") { output.removeLast() }
        return "\(header)\n\(limited(output))"
    }

    /// `output` whole when it fits `outputLimit`; else its first whole lines that fit, then a line saying how many
    /// were left out. A first line that is itself too long is cut.
    private static func limited(_ output: String) -> String {
        guard output.count > outputLimit else { return output }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [String] = []
        var length = 0
        for line in lines {
            let total = length + line.count + (kept.isEmpty ? 0 : 1)
            guard total <= outputLimit else { break }
            kept.append(String(line))
            length = total
        }
        if kept.isEmpty { kept = [String(lines[0].prefix(outputLimit))] }
        let left = lines.count - kept.count
        let leftOut = left == 0 ? "… truncated." : "… truncated: \(left) more \(left == 1 ? "line" : "lines")."
        return (kept + ["\(leftOut) Narrow it (a more specific name or path::symbol, or a lower budget)."]).joined(separator: "\n")
    }

    /// A hash of the stamps of the files in the working tree that Graphify reads and git lists as changed; empty
    /// when there are none. A file's stamp changes when it is edited again, which its status line does not.
    public static func fingerprint(stamps: [String]) -> String {
        guard !stamps.isEmpty else { return "" }
        return SHA256.hash(data: Data(stamps.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Why `command` failed: its exit status and the tail of its stderr, or of its stdout when stderr says nothing.
    private static func failure(of command: String, _ result: ProcessResult) -> String {
        let stderr = LiveProcessRunner.meaningfulStderr(Data(result.stderr.utf8))
        let reason = stderr.isEmpty ? LiveProcessRunner.meaningfulStderr(Data(result.stdout.utf8)) : stderr
        return reason.isEmpty ? "`\(command)` exited \(result.status)" : "`\(command)` exited \(result.status): \(reason)"
    }

    private static func display(_ executable: String, _ arguments: [String]) -> String {
        ([executable] + arguments).joined(separator: " ")
    }

    // MARK: - Answering

    /// What a call found: a graph to answer from, or none yet.
    private enum Standing {
        /// `rebuilding`: the graph is behind and a build of its replacement is under way.
        case answerable(CodeGraphSidecar, rebuilding: Bool)
        case building(since: Date)
    }

    /// What a call is about: the root, the Graphify, and the commit and working tree the graph should match.
    private struct Subject {
        let root: String
        let graphify: String
        let version: String
        let head: String
        let fingerprint: String
        let location: CodeGraphLocation
        var project: String { URL(fileURLWithPath: root).lastPathComponent }
    }

    /// Answers `request` from the graph of `root`.
    ///
    /// A graph that matches the commit and working tree answers at once. One that is behind answers at once too,
    /// its first line saying so, while a detached build replaces it. With no graph to answer from, the call starts
    /// a build and waits for it up to `buildWait`; if the build is still running then, the text says so. A root has
    /// one build at a time, across processes. Throws when `root` is not in a git repository, a build failed, a
    /// question fails, or git does not answer.
    public func answer(_ request: CodeGraphRequest, root: String, graphify: String) throws -> String {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let repositoryTop = GitClient.repositoryTop(of: rootURL) else {
            throw LinkCError.server("linkc_code_graph needs a git repository, and \(root) is not in one")
        }
        let location = CodeGraphLocation(root: root, graphsDirectory: graphsDirectory)
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)

        let head = try git.headSha(in: rootURL)
        let changed = GitClient.modifiedFiles(inPorcelain: try git.statusPorcelainListingUntrackedFiles(in: rootURL))
        let fingerprint = Self.fingerprint(stamps: try CodeGraphWorkingTree.stamps(ofModified: changed, in: repositoryTop))
        let subject = Subject(
            root: root, graphify: graphify, version: try version(of: graphify), head: head, fingerprint: fingerprint, location: location)

        var standing = try settle(subject)
        let deadline = now().addingTimeInterval(buildWait)
        while case .building = standing, now() < deadline {
            sleep(pollInterval)
            standing = try settle(subject)
        }
        switch standing {
        case .building(let since):
            return "The code graph for \(subject.project) is being built (started \(AgeFormat.compact(from: since, to: now())) ago). "
                + "Use search for now and call again shortly."
        case .answerable(let sidecar, let rebuilding):
            return try ask(request, of: sidecar, rebuilding: rebuilding, subject)
        }
    }

    /// Asks `sidecar`'s graph. A graph Graphify cannot load loses its record, so the next call builds it again.
    private func ask(_ request: CodeGraphRequest, of sidecar: CodeGraphSidecar, rebuilding: Bool, _ subject: Subject) throws -> String {
        let arguments = request.graphifyArguments(graph: subject.location.graph.path)
        let command = Self.display(subject.graphify, arguments)
        let result: ProcessResult
        do {
            result = try run(subject.graphify, arguments, subject.location.directory, [:], queryTimeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            throw LinkCError.process("`\(command)` did not answer within \(seconds) seconds")
        }
        if result.status == 1, result.stderr.contains("could not load graph") {
            do {
                try FileManager.default.removeItem(at: subject.location.sidecar)
            } catch {
                NSLog("[linkC code graph] could not remove %@ after its graph failed to load: %@", subject.location.sidecar.path, String(describing: error))
            }
        }
        let header = Self.header(
            project: subject.project, head: sidecar.head, uncommitted: !sidecar.fingerprint.isEmpty, builtAt: sidecar.builtAt, now: now())
        return try Self.text(header: header + (rebuilding ? Self.rebuildingNote : ""), result: result, command: command)
    }

    /// The version `graphify --version` prints, such as `graphify 0.9.125`.
    private func version(of graphify: String) throws -> String {
        let command = Self.display(graphify, ["--version"])
        let result: ProcessResult
        do {
            result = try run(graphify, ["--version"], nil, [:], Self.versionTimeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            throw LinkCError.process("could not read the Graphify version: `\(command)` did not answer within \(seconds) seconds")
        }
        let version = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !version.isEmpty else {
            throw LinkCError.process("could not read the Graphify version: \(Self.failure(of: command, result))")
        }
        return version
    }

    // MARK: - Builds

    /// Under the lock, which is held only for this: settles the build on record (swaps in a finished one, reports
    /// a failed one), compares the graph in use with the commit and working tree, and starts a build when the
    /// graph is not fresh and none is running.
    private func settle(_ subject: Subject) throws -> Standing {
        try Self.withLock(at: subject.location.lock, timeout: Self.lockTimeout, project: subject.project) {
            let running = try settleRecordedBuild(in: subject.location)
            let sidecar = try Self.recorded(at: subject.location)
            let standing = CodeGraphSidecar.standing(
                of: sidecar, graphExists: FileManager.default.fileExists(atPath: subject.location.graph.path),
                head: subject.head, fingerprint: subject.fingerprint, graphifyVersion: subject.version)
            if standing == .fresh, let sidecar { return .answerable(sidecar, rebuilding: false) }
            let build = try running ?? startBuild(subject, from: standing == .stale ? subject.location.output : nil)
            if standing == .stale, let sidecar { return .answerable(sidecar, rebuilding: true) }
            return .building(since: build.startedAt)
        }
    }

    private func startBuild(_ subject: Subject, from seed: URL?) throws -> CodeGraphBuildRecord {
        pruneGraphsOfRemovedRoots(besides: subject.location)
        removeAbandonedBuilds(in: subject.location)
        let id = UUID().uuidString
        let build = CodeGraphBuild(graphify: subject.graphify, root: subject.root, staging: subject.location.staging(id: id), seed: seed)
        try FileManager.default.createDirectory(at: build.staging, withIntermediateDirectories: true)
        let pid: pid_t
        do {
            pid = try processes.start(build)
        } catch {
            discard(build.staging)
            throw error
        }
        let record = CodeGraphBuildRecord(
            id: id, graphify: subject.graphify, root: subject.root, pid: pid, pgid: pid, startedAt: now(),
            head: subject.head, fingerprint: subject.fingerprint, graphifyVersion: subject.version)
        do {
            try record.write(to: subject.location.buildRecord)
        } catch {
            processes.terminate(pid)
            throw error
        }
        return record
    }

    /// The build on record, if it is still running. A finished one is swapped into place, and one that failed,
    /// stopped without finishing or ran too long is cleaned up and thrown as an error: the failure reaches the
    /// first call that looks.
    private func settleRecordedBuild(in location: CodeGraphLocation) throws -> CodeGraphBuildRecord? {
        let record: CodeGraphBuildRecord
        do {
            guard let recorded = try CodeGraphBuildRecord.read(at: location.buildRecord) else { return nil }
            record = recorded
        } catch is DecodingError {
            NSLog("[linkC code graph] %@ cannot be decoded, so the build it named is dropped", location.buildRecord.path)
            discard(location.buildRecord)
            return nil
        }
        let build = record.build(in: location)
        var status = try Self.exitStatus(of: build)
        if status == nil {
            if processes.isRunning(record.pgid) {
                guard now().timeIntervalSince(record.startedAt) > buildTimeout else { return record }
                processes.terminate(record.pgid)
                try finishReporting(record, in: location, "`\(build.command)` did not finish within \(Int(buildTimeout)) seconds")
            }
            status = try Self.exitStatus(of: build)   // it may have ended between the two looks
        }
        guard let status else {
            let output = try Self.outputTail(of: build)
            try finishReporting(record, in: location, "`\(build.command)` stopped before it finished" + (output.isEmpty ? "" : ": \(output)"))
        }
        guard status == 0 else {
            let result = ProcessResult(status: status, stdout: try Self.tail(of: build.stdoutFile), stderr: try Self.tail(of: build.stderrFile))
            try finishReporting(record, in: location, Self.failure(of: build.command, result))
        }
        guard FileManager.default.fileExists(atPath: build.graph.path) else {
            try finishReporting(record, in: location, "`\(build.command)` exited 0 but wrote no graph at \(build.graph.path)")
        }
        try swapIn(build, of: record, in: location)
        return nil
    }

    /// Cleans up after a build that did not produce a graph, then throws `reason` as the call's error.
    private func finishReporting(_ record: CodeGraphBuildRecord, in location: CodeGraphLocation, _ reason: String) throws -> Never {
        discard(location.buildRecord)
        discard(location.staging(id: record.id))
        throw LinkCError.process("could not build the code graph: \(reason)")
    }

    /// Puts the finished build's graph in use and records what it was built from. The graph goes first and in one
    /// step, so a question never finds half of either.
    private func swapIn(_ build: CodeGraphBuild, of record: CodeGraphBuildRecord, in location: CodeGraphLocation) throws {
        if FileManager.default.fileExists(atPath: location.output.path) {
            _ = try FileManager.default.replaceItemAt(location.output, withItemAt: build.output)
        } else {
            try FileManager.default.moveItem(at: build.output, to: location.output)
        }
        try CodeGraphSidecar(
            root: record.root, head: record.head, fingerprint: record.fingerprint, builtAt: record.startedAt,
            graphifyVersion: record.graphifyVersion).write(to: location.sidecar)
        discard(location.buildRecord)
        discard(build.staging)
    }

    /// The exit status the build left, nil while it has left none.
    private static func exitStatus(of build: CodeGraphBuild) throws -> Int32? {
        guard FileManager.default.fileExists(atPath: build.exitFile.path) else { return nil }
        let text = try String(contentsOf: build.exitFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let status = Int32(text) else {
            throw LinkCError.process("could not build the code graph: \(build.exitFile.path) holds \"\(text)\", not an exit status")
        }
        return status
    }

    /// The last of a build's log, as much as an error message needs; empty when the build wrote none.
    private static func tail(of log: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: log.path) else { return "" }
        return String(decoding: try Data(contentsOf: log).suffix(8192), as: UTF8.self)
    }

    private static func outputTail(of build: CodeGraphBuild) throws -> String {
        let stderr = LiveProcessRunner.meaningfulStderr(Data(try tail(of: build.stderrFile).utf8))
        return stderr.isEmpty ? LiveProcessRunner.meaningfulStderr(Data(try tail(of: build.stdoutFile).utf8)) : stderr
    }

    /// Removes `url`, logging a failure: a leftover is reported again by the next call, not hidden.
    private func discard(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            NSLog("[linkC code graph] could not remove %@: %@", url.path, String(describing: error))
        }
    }

    /// The build folders in `location` that no record names: what a build leaves when its caller died before
    /// writing the record. Called only when no build is on record.
    private func removeAbandonedBuilds(in location: CodeGraphLocation) {
        do {
            for entry in try FileManager.default.contentsOfDirectory(atPath: location.directory.path) where entry.hasPrefix("build-") {
                discard(location.directory.appendingPathComponent(entry))
            }
        } catch {
            NSLog("[linkC code graph] could not list %@: %@", location.directory.path, String(describing: error))
        }
    }

    /// Deletes the graph folders, besides `location`'s, whose project folder is gone. A folder with no readable
    /// record is left: it may be one a build is making.
    private func pruneGraphsOfRemovedRoots(besides location: CodeGraphLocation) {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: graphsDirectory, includingPropertiesForKeys: nil)
        } catch {
            NSLog("[linkC code graph] could not list %@: %@", graphsDirectory.path, String(describing: error))
            return
        }
        for folder in entries where folder.lastPathComponent != location.directory.lastPathComponent {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let sidecar: CodeGraphSidecar?
            do {
                sidecar = try CodeGraphSidecar.read(at: folder.appendingPathComponent("sidecar.json"))
            } catch {
                NSLog("[linkC code graph] cannot read the record in %@, so it is not pruned: %@", folder.path, String(describing: error))
                continue
            }
            if let sidecar, !FileManager.default.fileExists(atPath: sidecar.root) { discard(folder) }
        }
    }

    /// The record beside a graph. One that cannot be decoded is a cache to build again, not a failure: the
    /// next build writes a new one. Any other read failure throws.
    private static func recorded(at location: CodeGraphLocation) throws -> CodeGraphSidecar? {
        do {
            return try CodeGraphSidecar.read(at: location.sidecar)
        } catch is DecodingError {
            NSLog("[linkC code graph] %@ cannot be decoded, so its graph is built again", location.sidecar.path)
            return nil
        }
    }

    /// Runs `body` holding an exclusive `flock` on `url`, polling for up to `timeout` seconds: the lock goes
    /// with the process, so one that died never leaves it held.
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
