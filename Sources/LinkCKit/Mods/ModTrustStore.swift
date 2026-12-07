import Foundation

/// What the user said about repo mods, and which mods they turned off.
///
/// A repo mod is code its repo ships, so it runs only after the user trusts it. The answer is kept per
/// (project, mod name) together with the version and the permissions it was given for: a new version or
/// a changed permission set is a different mod, and is asked about again. Persisted as one JSON value
/// in an injectable `UserDefaults` suite (as `SidebarState` is), so tests never touch the real domain.
@MainActor
public final class ModTrustStore {
    public enum Answer: String, Codable, Sendable {
        case trusted, declined
    }

    private struct Record: Codable {
        var version: String
        var permissionsHash: String
        var answer: Answer
    }

    private struct Stored: Codable {
        /// By project path, then mod name.
        var answers: [String: [String: Record]] = [:]
        /// `ModID.id` of every mod the user turned off.
        var turnedOff: Set<String> = []
    }

    static let key = "modTrust"

    private var stored = Stored()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.key) else { return }
        do {
            stored = try JSONDecoder().decode(Stored.self, from: data)
        } catch {
            NSLog("[linkC] mod trust state is unreadable, starting fresh — %@", String(describing: error))
        }
    }

    /// The answer for exactly this version and permission set of `manifest` in `project`, or nil when
    /// the user has not been asked about it.
    public func answer(for manifest: ModManifest, in project: String) -> Answer? {
        guard let record = stored.answers[ProjectPath.canonical(project)]?[manifest.name],
              record.version == manifest.version, record.permissionsHash == manifest.permissionsHash else { return nil }
        return record.answer
    }

    public func record(_ answer: Answer, for manifest: ModManifest, in project: String) {
        stored.answers[ProjectPath.canonical(project), default: [:]][manifest.name] = Record(
            version: manifest.version, permissionsHash: manifest.permissionsHash, answer: answer)
        save()
    }

    public func isTurnedOff(_ mod: ModID) -> Bool { stored.turnedOff.contains(mod.id) }

    public func setTurnedOff(_ off: Bool, _ mod: ModID) {
        if off { stored.turnedOff.insert(mod.id) } else { stored.turnedOff.remove(mod.id) }
        save()
    }

    private func save() {
        do {
            defaults.set(try JSONEncoder().encode(stored), forKey: Self.key)
        } catch {
            NSLog("[linkC] mod trust state could not be saved — %@", String(describing: error))
        }
    }
}
