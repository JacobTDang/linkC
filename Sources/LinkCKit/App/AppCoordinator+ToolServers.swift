import Foundation

/// The user's own tool servers: which a launch leaves out, and the readings behind Settings > Servers.
extension AppCoordinator {
    /// How long a closed server has to end. A stand-in gives its server 1.5 seconds before it signals it.
    private nonisolated static let toolServerStopTimeout: TimeInterval = 5

    private var claudeConfig: URL? { claudeJsonURL ?? userHome?.appendingPathComponent(".claude.json") }
    private var codexConfig: URL? { userHome?.appendingPathComponent(".codex/config.toml") }

    /// The launch's stand-ins for the user's tool servers, while Settings has them start on first use. Without
    /// them Claude starts every server itself, so a config linkC cannot read costs memory and not the session.
    func onDemandToolServers(cwd: String) -> String? {
        guard startsToolServersOnFirstUse(), let claudeConfig else { return nil }
        do {
            return try OnDemandConfig.launchConfig(configFile: claudeConfig, cwd: cwd, binary: MCPRegistrar.defaultBinaryPath(),
                                                   without: switchedOffToolServers())
        } catch {
            NSLog("[linkC] launch: the tool servers start with the session in %@ — %@", cwd, String(describing: error))
            return nil
        }
    }

    /// The servers a Claude session in `cwd` starts without. Claude denies a server by its name alone, so one the
    /// project defines itself under the same name is left to the project.
    func deniedToolServers(cwd: String) -> [String] {
        let off = switchedOffToolServers().subtracting(UserToolServers.own)
        guard !off.isEmpty, let claudeConfig else { return off.sorted() }
        do {
            return try off.subtracting(OnDemandConfig.projectNames(configFile: claudeConfig, cwd: cwd)).sorted()
        } catch {
            NSLog("[linkC] launch: a server the project in %@ defines may be off too — %@", cwd, String(describing: error))
            return off.sorted()
        }
    }

    /// What has a Codex session start without the servers that are off.
    func codexToolServerArguments() throws -> [String] {
        guard let codexConfig else { return [] }
        return try UserToolServers.codexArguments(off: switchedOffToolServers(), config: codexConfig)
    }

    /// The readings behind Settings > Servers.
    public func makeToolServerMonitor() -> ToolServerMonitor {
        let home = userHome ?? FileManager.default.homeDirectoryForCurrentUser
        let claude = claudeConfig ?? home.appendingPathComponent(".claude.json")
        let codex = codexConfig ?? home.appendingPathComponent(".codex/config.toml")
        return ToolServerMonitor(source: ToolServerMonitor.Source(
            servers: { try await Task.detached { try UserToolServers.list(claude: claude, codex: codex) }.value },
            copies: { [weak self] in
                let sessions = await self?.toolServerSessions() ?? []
                return try await Task.detached {
                    guard FileManager.default.fileExists(atPath: claude.path) else { return ([], sessions.count) }
                    let servers = try OnDemandConfig.servers(configFile: claude).compactMapValues { $0 }
                        .filter { !UserToolServers.own.contains($0.key) }
                    return (ToolServerCopies.read(sessions: sessions, servers: servers),
                            sessions.count { !ToolServerCopies.agents(of: $0).isEmpty })
                }.value
            },
            openCalls: { [weak self] copies in
                let transcripts = await self?.transcriptPaths ?? [:]
                return try await Task.detached {
                    var calls = 0
                    for copy in copies {
                        guard let transcript = transcripts[copy.sessionId] else { return nil }
                        // Claude makes the file with the conversation's first message.
                        guard FileManager.default.fileExists(atPath: transcript) else { continue }
                        calls += try OpenToolCalls.count(of: copy.name, transcript: transcript, since: Date(timeIntervalSince1970: TimeInterval(copy.process.started.seconds)))
                    }
                    return calls
                }.value
            },
            stop: { copies in
                await Task.detached { ToolServerCopies.stop(copies, timeout: Self.toolServerStopTimeout) }.value
            }))
    }

    /// Every terminal linkC has open, a shell the user may have started Claude in included.
    private func toolServerSessions() -> [ToolServerCopies.Session] {
        terminals.sessions.filter { $0.processId > 0 }.map { terminal in
            let session = store.session(id: terminal.id)
            return ToolServerCopies.Session(id: terminal.id, pid: terminal.processId,
                                            isAgent: session?.agentKind == .claude && session?.adoptedTerminal == false)
        }
    }
}
