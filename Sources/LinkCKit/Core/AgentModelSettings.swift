import Foundation

/// What a delegated task asks for. Delegation speaks only in tiers: providers rename models
/// constantly, and a rate-limit reroute moves a task to another agent kind, where a literal
/// model id would mean nothing.
public enum ModelTier: String, Codable, Sendable, CaseIterable, Equatable {
    case light, standard, deep

    /// Light first: `tier(forModel:agent:)` resolves an id shared by two tiers to the cheaper one.
    public static let resolutionOrder: [ModelTier] = [.light, .standard, .deep]

    public var label: String {
        switch self {
        case .light: return "Light"
        case .standard: return "Standard"
        case .deep: return "Deep"
        }
    }
}

/// The tier → model id mapping, keyed by `AgentKind.rawValue` so the JSON on disk reads plainly
/// and an unknown agent in an edited file is ignored rather than fatal. `efforts` is the same
/// shape for reasoning effort per tier; agents whose CLI has no effort knob are absent. An effort
/// is typed, so a value this build does not know can never be held: `AgentModelStore` refuses it.
public struct AgentModelSettings: Codable, Sendable, Equatable {
    public private(set) var models: [String: [String: String]]
    public private(set) var defaultTiers: [String: String]
    /// Tier → effort, per agent. Absent for agents that cannot take an effort from linkC.
    public private(set) var efforts: [String: [String: ReasoningEffort]]

    /// The agents turned off in Settings > Providers, by `AgentKind.rawValue`; one this build does not
    /// know is kept. Off rather than on, so an agent a later build adds starts out on.
    public private(set) var disabledAgents: Set<String>

    /// Whether linkC offers agents `linkc_code_graph`, the local code graph (Settings > General, Code graph). Off
    /// until turned on: it runs Graphify over the project and keeps a copy of its graph in the caches.
    public private(set) var codeGraphEnabled: Bool

    public init(
        models: [String: [String: String]],
        defaultTiers: [String: String],
        efforts: [String: [String: ReasoningEffort]] = [:],
        disabledAgents: Set<String> = [],
        codeGraphEnabled: Bool = false
    ) {
        self.disabledAgents = disabledAgents
        self.codeGraphEnabled = codeGraphEnabled
        self.models = models
        self.defaultTiers = defaultTiers
        self.efforts = efforts
    }

    /// Today's models — only ids verified against the real CLIs. `gpt-6-astra` is confirmed
    /// from `~/.codex/config.toml` and a live run; `gpt-6-sol` and `gpt-6-luna` both came back
    /// HTTP 400 ("not supported when using Codex with a ChatGPT account") when tried for real,
    /// and Codex validates nothing locally — a wrong id starts a session that then fails every
    /// request rather than refusing up front, so every codex id below was confirmed by running
    /// `codex exec --model <id>` and watching it answer. `gpt-6-sol` and `gpt-6-luna` were tried
    /// first and rejected with HTTP 400; the working spellings are `gpt-5.6-sol` and
    /// `gpt-5.6-luna`. `agy models` lists the agy ids verbatim. The grok ids are read verbatim from
    /// `cursor-agent models` (2026-10-17); Grok runs on the Cursor plan. An empty entry means that tier
    /// is unconfigured and delegation refuses loudly. All are editable in settings. The opencode ids are
    /// OpenCode's free models as `opencode models --standalone` listed them (2026-11-10).
    /// Free models come and go, so every path that starts a tiered OpenCode worker checks the listing.
    /// Effort defaults: light=low, standard=medium, deep=high, for every agent whose CLI takes one.
    public static let seeded = AgentModelSettings(
        models: [
            AgentKind.claude.rawValue: ["light": "haiku", "standard": "sonnet", "deep": "opus"],
            AgentKind.codex.rawValue: ["light": "gpt-5.6-luna", "standard": "gpt-5.6-sol", "deep": "gpt-6-astra"],
            AgentKind.agy.rawValue: [
                "light": "gemini-4-hydrogen-low", "standard": "gemini-4-hydrogen-medium", "deep": "gemini-4-hydrogen-high"
            ],
            AgentKind.grok.rawValue: ["light": "grok-4.7-low", "standard": "grok-4.7-medium", "deep": "grok-4.7-xhigh"],
            AgentKind.opencode.rawValue: [
                "light": "opencode/deepseek-v4.1-flash-free", "standard": "opencode/big-pickle", "deep": "opencode/nemotron-3.5-super-vl-free"
            ],
            AgentKind.kilo.rawValue: [
                "light": "kilo/nvidia/nemotron-3.5-lightning:free",
                "standard": "kilo/kilo-auto/free",
                "deep": "kilo/nvidia/nemotron-3-ultra-550b-a55b:free"
            ],
            // Crush's free OpenRouter models, as `crush models` listed them (2026-11-12). Crush pins
            // the model through a per-session config (CrushSessionConfig) and refuses a non-free one.
            AgentKind.crush.rawValue: [
                "light": "openrouter/nvidia/nemotron-3.5-lightning:free",
                "standard": "openrouter/nvidia/nemotron-3.5-super-vl:free",
                "deep": "openrouter/nvidia/nemotron-3-ultra-550b-a55b:free"
            ],
            // dsh's free OpenRouter model, named as dsh's overlay names it (no `openrouter/` prefix).
            // Deep is unconfigured, so delegation refuses it loudly.
            AgentKind.dsh.rawValue: [
                "light": DshFreeModels.defaultModel, "standard": DshFreeModels.defaultModel, "deep": ""
            ]
        ],
        defaultTiers: [
            AgentKind.claude.rawValue: ModelTier.standard.rawValue,
            AgentKind.codex.rawValue: ModelTier.standard.rawValue,
            AgentKind.agy.rawValue: ModelTier.standard.rawValue,
            AgentKind.grok.rawValue: ModelTier.standard.rawValue,
            // OpenCode opens on Light: DeepSeek V4.1 Flash.
            AgentKind.opencode.rawValue: ModelTier.light.rawValue,
            AgentKind.kilo.rawValue: ModelTier.standard.rawValue,
            AgentKind.crush.rawValue: ModelTier.standard.rawValue,
            AgentKind.dsh.rawValue: ModelTier.standard.rawValue
        ],
        efforts: {
            let defaults: [String: ReasoningEffort] = [
                ModelTier.light.rawValue: .low,
                ModelTier.standard.rawValue: .medium,
                ModelTier.deep.rawValue: .high
            ]
            return [
                AgentKind.claude.rawValue: defaults,
                AgentKind.codex.rawValue: defaults,
                AgentKind.agy.rawValue: defaults,
                AgentKind.crush.rawValue: defaults
            ]
        }()
    )

    /// Whether linkC may use `agent` at all. The shell is not a provider, so it is always on.
    public func isEnabled(_ agent: AgentKind) -> Bool {
        agent == .shell || !disabledAgents.contains(agent.rawValue)
    }

    /// The agents that are on, in `AgentKind.peers` order.
    public var enabledPeers: [AgentKind] { AgentKind.peers.filter(isEnabled) }

    /// Turns `agent` on or off. Its models stay as they are for when it comes back.
    public mutating func setEnabled(_ enabled: Bool, for agent: AgentKind) {
        if enabled {
            disabledAgents.remove(agent.rawValue)
        } else {
            disabledAgents.insert(agent.rawValue)
        }
    }

    public mutating func setCodeGraphEnabled(_ enabled: Bool) {
        codeGraphEnabled = enabled
    }

    /// Why `agent` cannot be used, or nil when it is on.
    public func disabledRefusal(for agent: AgentKind) -> String? {
        isEnabled(agent) ? nil : "\(agent.displayName) is turned off in linkC's Settings > Providers"
    }

    /// The model id to launch, or nil when this agent has no model for this tier — the caller
    /// refuses rather than substituting one.
    public func model(for agent: AgentKind, tier: ModelTier) -> String? {
        guard let id = models[agent.rawValue]?[tier.rawValue] else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func defaultTier(for agent: AgentKind) -> ModelTier {
        defaultTiers[agent.rawValue].flatMap(ModelTier.init(rawValue:)) ?? .standard
    }

    /// The reasoning effort set for `agent` at `tier`, or nil when none is set there.
    public func effort(for agent: AgentKind, tier: ModelTier) -> ReasoningEffort? {
        efforts[agent.rawValue]?[tier.rawValue]
    }

    /// The effort a launch on `tier` runs at when nothing more specific asks: the one set for it,
    /// else the tier's default. Nil for an agent that cannot take an effort from linkC. The router,
    /// a delegated task and a launch all read it here, so they agree.
    public func tierEffort(for agent: AgentKind, tier: ModelTier) -> ReasoningEffort? {
        guard AgentEffortSupport.forAgent(agent).isSupported else { return nil }
        return effort(for: agent, tier: tier) ?? ReasoningEffort.default(for: tier)
    }

    /// Which tier a running model belongs to, for a session whose model was switched by hand.
    public func tier(forModel model: String, agent: AgentKind) -> ModelTier? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ModelTier.resolutionOrder.first {
            self.model(for: agent, tier: $0)?.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// Every model id configured for `agent`, across all tiers, in light → standard → deep
    /// order and de-duplicated case-insensitively. Merged into `ModelListCache.available` so a
    /// hand-typed tier id still shows even before the next CLI refresh.
    public func configuredModels(for agent: AgentKind) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tier in ModelTier.resolutionOrder {
            guard let id = model(for: agent, tier: tier) else { continue }
            guard seen.insert(id.lowercased()).inserted else { continue }
            result.append(id)
        }
        return result
    }

    /// `self`, plus `seed`'s mapping for every agent `self` never mentions — how a file saved
    /// before an agent existed picks that agent up. An agent `self` does mention keeps exactly
    /// what it has, emptied tiers included. The same for `efforts`: an agent with no effort table
    /// yet takes the seed's, so a file saved before efforts existed still gets the defaults.
    public func fillingInAgents(from seed: AgentModelSettings) -> AgentModelSettings {
        var result = self
        for (agent, tiers) in seed.models where result.models[agent] == nil {
            result.models[agent] = tiers
            if result.defaultTiers[agent] == nil, let tier = seed.defaultTiers[agent] {
                result.defaultTiers[agent] = tier
            }
        }
        for (agent, tiers) in seed.efforts where result.efforts[agent] == nil {
            result.efforts[agent] = tiers
        }
        return result
    }

    public mutating func setModel(_ id: String, for agent: AgentKind, tier: ModelTier) {
        models[agent.rawValue, default: [:]][tier.rawValue] = id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public mutating func setDefaultTier(_ tier: ModelTier, for agent: AgentKind) {
        defaultTiers[agent.rawValue] = tier.rawValue
    }

    public mutating func setEffort(_ effort: ReasoningEffort, for agent: AgentKind, tier: ModelTier) {
        efforts[agent.rawValue, default: [:]][tier.rawValue] = effort
    }
}
