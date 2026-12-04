import Foundation

/// One run of `graphify extract`, as the detached process that does it is told: where it writes, what
/// it starts from, and the files it leaves behind. It writes into its own `staging` folder, never into
/// the graph in use.
public struct CodeGraphBuild: Equatable, Sendable {
    /// Set for a build, so Graphify reads the code with tree-sitter alone: nothing leaves the machine.
    public static let environment = ["GRAPHIFY_BACKEND": "none"]

    public let graphify: String
    public let root: String
    public let staging: URL
    /// The `graphify-out` of the graph in use, so a rebuild starts from it and Graphify reads only what
    /// changed. nil for a first build, or when nothing vouches for the graph in use.
    public let seed: URL?

    public init(graphify: String, root: String, staging: URL, seed: URL?) {
        self.graphify = graphify
        self.root = root
        self.staging = staging
        self.seed = seed
    }

    public var arguments: [String] { ["extract", root, "--code-only", "--out", staging.path] }
    /// The command as a person would type it, for an error message.
    public var command: String {
        (Self.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + [graphify] + arguments).joined(separator: " ")
    }

    /// What `graphify extract --out <staging>` writes.
    public var output: URL { staging.appendingPathComponent("graphify-out", isDirectory: true) }
    public var graph: URL { output.appendingPathComponent("graph.json") }
    public var stdoutFile: URL { staging.appendingPathComponent("stdout.log") }
    public var stderrFile: URL { staging.appendingPathComponent("stderr.log") }
    /// Written, whole, when the command ends: its exit status. A build that never wrote it did not finish.
    public var exitFile: URL { staging.appendingPathComponent("exit") }
}

/// What `build.json` says about the build a root has under way: who runs it and what it builds from.
public struct CodeGraphBuildRecord: Codable, Equatable, Sendable {
    public let id: String
    public let graphify: String
    public let root: String
    public let pid: Int32
    public let pgid: Int32
    public let startedAt: Date
    public let head: String
    public let fingerprint: String
    public let graphifyVersion: String

    public init(id: String, graphify: String, root: String, pid: Int32, pgid: Int32, startedAt: Date,
                head: String, fingerprint: String, graphifyVersion: String) {
        self.id = id
        self.graphify = graphify
        self.root = root
        self.pid = pid
        self.pgid = pgid
        self.startedAt = startedAt
        self.head = head
        self.fingerprint = fingerprint
        self.graphifyVersion = graphifyVersion
    }

    /// The build's folder, a name inside the root's graph folder.
    public var staging: String { "build-\(id)" }

    public func build(in location: CodeGraphLocation) -> CodeGraphBuild {
        CodeGraphBuild(graphify: graphify, root: root, staging: location.staging(id: id), seed: nil)
    }

    /// The record at `url`, nil when there is none. Throws when the file is there and cannot be decoded.
    public static func read(at url: URL) throws -> CodeGraphBuildRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CodeGraphBuildRecord.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// What `failure.json` says about the last build of a root that made no graph: what it was building from, why it
/// failed and when it was found failed. While the backoff lasts, a call for the same state is told of it instead
/// of starting another build.
public struct CodeGraphFailure: Codable, Equatable, Sendable {
    public let head: String
    public let fingerprint: String
    public let graphifyVersion: String
    public let reason: String
    public let failedAt: Date

    public init(head: String, fingerprint: String, graphifyVersion: String, reason: String, failedAt: Date) {
        self.head = head
        self.fingerprint = fingerprint
        self.graphifyVersion = graphifyVersion
        self.reason = reason
        self.failedAt = failedAt
    }

    /// The failure at `url`, nil when there is none. Throws when the file is there and cannot be decoded.
    public static func read(at url: URL) throws -> CodeGraphFailure? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CodeGraphFailure.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Starting a build as a detached process, and asking after it or stopping it: faked in tests.
public struct CodeGraphProcesses: Sendable {
    /// Starts `build` and returns the pid of its leader, which is its process group.
    public var start: @Sendable (CodeGraphBuild) throws -> pid_t
    /// Whether any process of the group `pid` leads is still running.
    public var isRunning: @Sendable (pid_t) -> Bool
    /// Stops the group `pid` leads and everything it started.
    public var terminate: @Sendable (pid_t) -> Void

    public init(start: @escaping @Sendable (CodeGraphBuild) throws -> pid_t,
                isRunning: @escaping @Sendable (pid_t) -> Bool,
                terminate: @escaping @Sendable (pid_t) -> Void) {
        self.start = start
        self.isRunning = isRunning
        self.terminate = terminate
    }

    /// Runs the build under `/bin/sh`, detached: the shell leads its own process group, reads no stdin, and
    /// runs Graphify at a lowered priority, so a build never competes with the agent's own work. It leaves
    /// the exit status in the exit file, written whole, for whichever call looks next.
    public static let live = CodeGraphProcesses(
        start: { build in
            let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
            guard null >= 0 else { throw LinkCError.process("could not open /dev/null: \(String(cString: strerror(errno)))") }
            defer { close(null) }
            let pid = try LiveProcessRunner.spawnGroupLeader(
                executable: "/bin/sh",
                args: ["-c", script, shellName, build.exitFile.path, build.stdoutFile.path, build.stderrFile.path,
                       build.seed?.path ?? "", build.output.path, build.graphify] + build.arguments,
                cwd: build.staging, environment: CodeGraphBuild.environment, stdout: null, stderr: null, inheritsStdin: false)
            // Nobody waits on a detached build, so reap it: a zombie would keep its group looking alive.
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            }
            return pid
        },
        isRunning: { pid in leadsABuild(pid) },
        terminate: { pid in
            if leadsABuild(pid) { LiveProcessRunner.terminateGroup(pid, running: "graphify", in: nil) }
        })

    /// The name the build's shell runs under (`$0`), which tells it from whatever else may hold its pid later.
    private static let shellName = "linkc-code-graph"

    /// Whether `pid` is the shell of a build that is still running. A record outlives its build, and the system
    /// may give the pid to another process: that one is neither running nor ours to signal.
    private static func leadsABuild(_ pid: pid_t) -> Bool {
        ProcessSnooper.arguments(of: pid)?.contains(shellName) == true
    }

    /// Arguments: the exit file, the stdout and stderr logs, the seed (or empty) and where to copy it to, then
    /// the command. A copy that fails is logged in stderr.log and left out: Graphify then reads everything.
    /// When the command ends, whatever it left running in the group is stopped, the shell itself excepted.
    private static let script = """
    exit_file=$1; out=$2; err=$3; seed=$4; target=$5
    shift 5
    if [ -n "$seed" ]; then cp -cR "$seed" "$target" 2>>"$err" || rm -rf "$target"; fi
    /usr/bin/nice -n 10 "$@" </dev/null >"$out" 2>>"$err"
    status=$?
    trap '' TERM
    kill -TERM 0 2>/dev/null
    echo "$status" >"$exit_file.tmp" && mv "$exit_file.tmp" "$exit_file"
    """
}
