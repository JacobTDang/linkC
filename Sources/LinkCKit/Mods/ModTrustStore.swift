import Foundation

/// What the user said about repo mods, and which mods they turned off.
///
/// A repo mod is code its repo ships, so it runs only after the user trusts it. The answer is kept per
/// (project, mod name) together with the version, the permissions and the code hash (`ModCodeSnapshot.hash`) it was
/// given for: a new version, a changed permission set or changed code is a different mod, and is asked
/// about again. An answer saved before the code hash existed has none, so it is asked about once more.
/// Persisted as one JSON value
/// in an injectable `UserDefaults` suite (as `SidebarState` is), so tests never touch the real domain.
@MainActor
public final class ModTrustStore {
    public enum Answer: String, Codable, Sendable {
        case trusted, declined
    }

    private struct Record: Codable {
        var version: String
        var permissionsHash: String
        /// Nil in an answer saved before the code hash existed.
        var codeHash: String?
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
    private let now: () -> Date

    /// Why the saved answers could not be read, until `setAsideUnreadable()` is called: the data is left
    /// where it is, nothing is written over it, and the host runs no mod, since it cannot tell which ones
    /// the user turned off or trusted.
    public private(set) var unreadable: String?

    public init(defaults: UserDefaults = .standard, now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
        guard let data = defaults.data(forKey: Self.key) else { return }
        do {
            stored = try JSONDecoder().decode(Stored.self, from: data)
        } catch {
            unreadable = "the saved answers about mods cannot be read (\(error.localizedDescription))"
            NSLog("[linkC] mod trust state is unreadable, mods stay off until it is reset — %@", String(describing: error))
        }
    }

    /// Moves the unreadable data to `modTrust.corrupt-<time>`, kept for the user to look at, and starts
    /// with no answers. Returns the new name.
    @discardableResult
    public func setAsideUnreadable() throws -> String {
        guard unreadable != nil, let data = defaults.data(forKey: Self.key) else {
            throw ModFailure(message: "the saved answers about mods are fine: there is nothing to set aside")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let aside = "\(Self.key).corrupt-\(formatter.string(from: now()))"
        defaults.set(data, forKey: aside)
        defaults.removeObject(forKey: Self.key)
        stored = Stored()
        unreadable = nil
        return aside
    }

    /// The answer for exactly this version, permission set and code of `manifest` in `project`, or nil when
    /// the user has not been asked about it.
    /// `commands` are the programs the mod's `exec` commands were found at: an answer holds for those only.
    public func answer(for manifest: ModManifest, codeHash: String, in project: String, pinning commands: [String: ModPinnedProgram] = [:]) -> Answer? {
        guard let record = stored.answers[ProjectPath.canonical(project)]?[manifest.name],
              record.version == manifest.version, record.permissionsHash == manifest.permissionsHash(pinning: commands),
              record.codeHash == codeHash else { return nil }
        return record.answer
    }

    /// What the user answered before, when the answer no longer holds because the code is not what they
    /// answered about: nil when they were never asked, when nothing changed, and for an answer saved before
    /// the code hash existed (nothing says its code changed).
    public func answerBeforeCodeChanged(for manifest: ModManifest, codeHash: String, in project: String) -> Answer? {
        guard let record = stored.answers[ProjectPath.canonical(project)]?[manifest.name],
              let recorded = record.codeHash, recorded != codeHash else { return nil }
        return record.answer
    }

    public func record(
        _ answer: Answer, for manifest: ModManifest, codeHash: String, in project: String, pinning commands: [String: ModPinnedProgram] = [:]
    ) {
        stored.answers[ProjectPath.canonical(project), default: [:]][manifest.name] = Record(
            version: manifest.version, permissionsHash: manifest.permissionsHash(pinning: commands), codeHash: codeHash, answer: answer)
        save()
    }

    public func isTurnedOff(_ mod: ModID) -> Bool { stored.turnedOff.contains(mod.id) }

    public func setTurnedOff(_ off: Bool, _ mod: ModID) {
        if off { stored.turnedOff.insert(mod.id) } else { stored.turnedOff.remove(mod.id) }
        save()
    }

    private func save() {
        guard unreadable == nil else {
            NSLog("[linkC] mod trust state was not saved: the old data is unreadable and is not written over")
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(stored), forKey: Self.key)
        } catch {
            NSLog("[linkC] mod trust state could not be saved — %@", String(describing: error))
        }
    }
}
