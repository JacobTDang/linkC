import CoreGraphics

/// Whether somebody can be looking at this Mac's screen.
@MainActor
enum ScreenAttendance {
    /// The screen is locked, asleep, or showing another user's session: nothing linkC draws can be seen.
    static var isScreenOff: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        // No dictionary means no window session, so no screen either.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let isLocked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        let isOnConsole = session[kCGSessionOnConsoleKey as String] as? Bool ?? true
        return isLocked || !isOnConsole
    }

    /// How long since a key was pressed, or the pointer moved or clicked.
    static var idleTime: Duration {
        // `kCGAnyInputEventType`, which Swift does not import.
        guard let anyInput = CGEventType(rawValue: ~0) else { preconditionFailure("CGEventType refused kCGAnyInputEventType") }
        return .seconds(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
    }
}
