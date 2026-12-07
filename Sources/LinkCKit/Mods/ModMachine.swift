import Darwin
import Foundation
import JavaScriptCore
import os

/// The one `JSVirtualMachine` every mod's `JSContext` lives in, and the time limit on it.
///
/// A callback that runs longer than the limit is cut off by JavaScriptCore's watchdog
/// (`JSContextGroupSetExecutionTimeLimit`). The limit counts each entry into JavaScript: a load, a
/// `register`, an event handler, a command. Surrounding every entry with `beginRun()` / `endRun()` is
/// how the host tells a script the watchdog stopped from one that threw.
@MainActor
final class ModMachine {
    /// The 250 ms of the spec.
    static let defaultTimeLimit: TimeInterval = 0.25

    private typealias SetExecutionTimeLimit = @convention(c) (
        OpaquePointer?, Double, (@convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Bool)?, UnsafeMutableRawPointer?
    ) -> Void

    /// Whether the watchdog fired. Set from the callback, which JavaScriptCore calls while the script
    /// runs, so it is read under a lock.
    private final class Tripped: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: false)
        func trip() { value.withLock { $0 = true } }
        func take() -> Bool { value.withLock { let was = $0; $0 = false; return was } }
    }

    let virtualMachine: JSVirtualMachine
    private let tripped = Tripped()
    /// How long one entry into JavaScript may take.
    let timeLimit: TimeInterval

    init(timeLimit: TimeInterval = ModMachine.defaultTimeLimit) throws {
        guard let virtualMachine = JSVirtualMachine() else {
            throw ModFailure(message: "no JavaScript virtual machine")
        }
        self.virtualMachine = virtualMachine
        self.timeLimit = timeLimit
        // The call is in JavaScriptCore's private header, but it is an exported symbol of the system
        // framework: found by name, so a system without it is refused here instead of running mods
        // that nothing can stop.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else {
            throw ModFailure(message: "this macOS does not offer JSContextGroupSetExecutionTimeLimit: mods cannot be time-limited, so none will run")
        }
        let setLimit = unsafeBitCast(symbol, to: SetExecutionTimeLimit.self)
        guard let probe = JSContext(virtualMachine: virtualMachine) else {
            throw ModFailure(message: "no JavaScript context")
        }
        setLimit(
            JSContextGetGroup(probe.jsGlobalContextRef), timeLimit,
            { _, info in
                guard let info else { return true }
                Unmanaged<Tripped>.fromOpaque(info).takeUnretainedValue().trip()
                return true
            },
            Unmanaged.passUnretained(tripped).toOpaque())
    }

    func makeContext() -> JSContext {
        // `JSContext(virtualMachine:)` fails only when the machine is gone, and this object holds it.
        JSContext(virtualMachine: virtualMachine)!
    }

    /// Call before entering JavaScript: forgets an earlier cut-off.
    func beginRun() { _ = tripped.take() }

    /// Call after JavaScript returned: whether the watchdog cut the run off.
    func endRun() -> Bool { tripped.take() }
}
