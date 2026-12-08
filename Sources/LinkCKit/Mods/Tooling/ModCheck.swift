import Foundation

/// `linkc mod check`: loads one mod folder the way linkC does, in a host of its own, and says what is
/// wrong with it. The host is the app's `ModHost`: the same loader, permissions, transform, runtime and
/// failure messages, so a mod that passes here loads there.
///
/// What it does that the app does not: every permission the mod declares is granted and a repo mod is not
/// asked about, nothing the mod stores or is posted goes anywhere near the user's data (a folder of its
/// own, removed afterwards), and no file is watched.
public enum ModCheck {
    /// What a check found. `errors` are what the app would have shown: `mod <name>: <message> (<file>:<line>)`.
    public struct Report: Equatable, Sendable {
        public let name: String?
        public let version: String?
        public let surfaces: Int
        public let commands: Int
        public let errors: [String]

        public var isOK: Bool { errors.isEmpty }

        /// `ok progress 1.0.0: 1 surface(s), 0 command(s)`; nil when there are errors.
        public var summary: String? {
            guard isOK, let name, let version else { return nil }
            return "ok \(name) \(version): \(surfaces) surface(s), \(commands) command(s)"
        }

        static func failed(_ errors: [String], name: String? = nil, version: String? = nil) -> Report {
            Report(name: name, version: version, surfaces: 0, commands: 0, errors: errors)
        }
    }

    /// A folder at `<project>/.linkc/mods/<name>` is a repo mod of `<project>`; any other is a user mod.
    static func scope(of folder: URL) -> ModScope {
        let mods = folder.deletingLastPathComponent()
        let linkc = mods.deletingLastPathComponent()
        guard mods.lastPathComponent == "mods", linkc.lastPathComponent == ".linkc" else { return .user }
        return .repo(project: ProjectPath.canonical(linkc.deletingLastPathComponent().path))
    }

    @MainActor
    public static func run(folder: URL) async -> Report {
        await run(folder: folder, scratchRoot: nil, trustDefaults: ScratchDefaults())
    }

    /// `scratchRoot` is the folder the check keeps its user mods, store and posts in: a folder of its own,
    /// removed afterwards, when nil; one the caller made, and removes, when given. `trustDefaults` is where
    /// the host records its trust answers.
    @MainActor
    static func run(folder given: URL, scratchRoot: URL?, trustDefaults: UserDefaults) async -> Report {
        let folder = given.standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) else {
            return .failed(["no folder at \(folder.path)"])
        }
        guard isFolder.boolValue else { return .failed(["\(folder.path) is a file, not a mod folder"]) }

        let scope = scope(of: folder)
        let candidate = ModLoader.candidate(of: folder, scope: scope)
        let scratch = scratchRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-check-\(UUID().uuidString)", isDirectory: true)
        defer {
            if scratchRoot == nil {
                do { try FileManager.default.removeItem(at: scratch) } catch CocoaError.fileNoSuchFile {
                } catch {
                    NSLog("[linkC] mod check: could not remove %@: %@", scratch.path, error.localizedDescription)
                }
            }
        }

        /// What the host says about linkC itself, not about the mod: a mod's own messages carry its name.
        var hostErrors: [String] = []
        var configuration: ModHost.Configuration
        do {
            configuration = ModHost.Configuration(
                userModsDirectory: scratch.appendingPathComponent("user-mods", isDirectory: true),
                storeDirectory: scratch.appendingPathComponent("mod-store", isDirectory: true),
                posts: ModPostLocation(root: scratch.appendingPathComponent("mod-posts", isDirectory: true)),
                trust: ModTrustStore(defaults: trustDefaults),
                transformer: try .bundled(),
                watch: { _, _, _ in NoWatch() },
                askTrust: { _ in true },
                toast: { toast in if toast.mod == nil, toast.tone == .error { hostErrors.append(toast.text) } },
                playSound: { _, _ in })
        } catch {
            return .failed([(error as? ModFailure)?.message ?? "\(error)"])
        }
        configuration.discover = { _, _ in [candidate] }
        configuration.logFailure = { _ in }
        let host: ModHost
        do { host = try ModHost(configuration: configuration) } catch {
            return .failed([(error as? ModFailure)?.message ?? "\(error)"])
        }

        await host.start(projects: scope.project.map { [$0] } ?? [])
        guard let started = host.mods.first(where: { $0.id == candidate.id }) else {
            return .failed(hostErrors + ["the host did not list the mod"])
        }
        var surfaces = 0
        var commands = 0
        if started.state == .on {
            surfaces = host.surfaces.count
            commands = host.commands(for: scope.project).count
            // What a reload does first: the mod's `unregister` runs, and fails here as it would there.
            await host.setEnabled(candidate.id, false)
        }
        let ended = host.mods.first(where: { $0.id == candidate.id })
        host.stop()

        var errors = hostErrors
        if let message = ended?.lastError { errors.append(message) }
        if errors.isEmpty, started.state != .on {
            errors.append("mod \(candidate.id.name) did not start: it is \(started.stateLabel)")
        }
        return Report(name: started.id.name, version: started.version, surfaces: surfaces, commands: commands, errors: errors)
    }
}

/// Where a check's trust answers go: nowhere that outlives it. (A real suite would leave a file in
/// `~/Library/Preferences` whatever is done about it afterwards.)
private final class ScratchDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: "linkc-mod-check-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}

/// A watch that watches nothing: a check runs once.
private final class NoWatch: ModFolderWatching {
    func stop() {}
}
