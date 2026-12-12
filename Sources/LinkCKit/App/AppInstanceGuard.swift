import Foundation

/// The app's first decision, before it restores a session or starts anything: run, or exit.
///
/// A linkC started inside one of linkC's own terminals, or beside a linkC already running, would restore
/// every session again, and each restored dsh tab could start yet another. Either way it exits.
public enum AppInstanceGuard {
    /// The id build-app.sh writes into Info.plist.
    public static let bundleIdentifier = "com.linkc.app"

    public enum Decision: Equatable, Sendable {
        case start
        case exit(reason: String)
    }

    /// `runningPids`: the processes running with linkC's bundle id, this one possibly among them.
    public static func decide(environment: [String: String], ownPid: pid_t, runningPids: [pid_t]) -> Decision {
        if let session = environment["LINKC_SESSION"] {
            return .exit(reason: "LINKC_SESSION is set (\"\(session)\"), so this copy was started inside a linkC terminal")
        }
        if let other = runningPids.first(where: { $0 != ownPid }) {
            return .exit(reason: "linkC is already running (pid \(other))")
        }
        return .start
    }
}
