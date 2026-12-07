import Foundation

extension AppCoordinator {
    /// `limit.cleared` for each limit the mods heard of whose time has come. Run on every sweep.
    func emitClearedModLimits(at now: Date) {
        for event in modLimits.cleared(now: now) { onModEvent?(event) }
    }
}
