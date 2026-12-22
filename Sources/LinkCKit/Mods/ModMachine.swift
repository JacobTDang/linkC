import Darwin
import Foundation
import JavaScriptCore
import os

/// The `JSVirtualMachine` one mod's `JSContext` lives in, and the time limit on it. Each mod has its own, made on the
/// mod's thread: JavaScriptCore lets one thread at a time into a machine, so mods sharing one would wait for each other.
///
/// A callback that runs longer than the limit is cut off by JavaScriptCore's watchdog
/// (`JSContextGroupSetExecutionTimeLimit`). The limit counts each entry into JavaScript: a load, a
/// `register`, an event handler, a command. Surrounding every entry with `beginRun()` / `endRun()` is
/// how the host tells a script the watchdog stopped from one that threw, and where it had got to.
final class ModMachine {
    private typealias SetExecutionTimeLimit = @convention(c) (
        OpaquePointer?, Double, (@convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Bool)?, UnsafeMutableRawPointer?
    ) -> Void
    private typealias CreateBacktrace = @convention(c) (OpaquePointer?, UInt32) -> OpaquePointer?
    private typealias SetUnhandledRejectionCallback = @convention(c) (
        OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?
    ) -> Void

    /// A run the watchdog stopped, and where the script was: the file (as the mod names it) and line of
    /// its innermost frame. Nil parts when JavaScriptCore would not say.
    struct CutOff: Equatable, Sendable {
        let file: String?
        let line: Int?
    }

    /// What the watchdog's callback leaves for `endRun`. The callback runs while the script does, so it is
    /// read under a lock. It lives as long as the virtual machine does (`init` attaches it to it): the
    /// callback is registered on the machine's context group, which can outlive this object.
    private final class Tripped: Sendable {
        private let cutOff = OSAllocatedUnfairLock<CutOff?>(initialState: nil)
        private let backtrace: CreateBacktrace?

        fileprivate init(backtrace: CreateBacktrace?) { self.backtrace = backtrace }

        func trip(in context: OpaquePointer?) {
            var text = ""
            if let backtrace, let string = backtrace(context, 20) {
                text = JSStringCopyCFString(nil, string) as String? ?? ""
                JSStringRelease(string)
            }
            let place = ModMachine.location(inBacktrace: text)
            cutOff.withLock { $0 = place }
        }

        func take() -> CutOff? { cutOff.withLock { let was = $0; $0 = nil; return was } }
    }

    /// The key `Tripped` is attached to the virtual machine under.
    nonisolated(unsafe) private static let associationKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    let virtualMachine: JSVirtualMachine
    private let tripped: Tripped
    private let setRejectionCallback: SetUnhandledRejectionCallback
    /// How long one entry into JavaScript may take.
    let timeLimit: TimeInterval

    /// Throws when this macOS lacks a call mods cannot be run safely without. For the host to say before it runs any.
    static func requireSupport() throws {
        _ = try limitSetter()
        _ = try rejectionSetter()
    }

    // The call is in JavaScriptCore's private header, but it is an exported symbol of the system
    // framework: found by name, so a system without it is refused here instead of running mods
    // that nothing can stop.
    private static func limitSetter() throws -> SetExecutionTimeLimit {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else {
            throw ModFailure(message: "this macOS does not offer JSContextGroupSetExecutionTimeLimit: mods cannot be time-limited, so none will run")
        }
        return unsafeBitCast(symbol, to: SetExecutionTimeLimit.self)
    }

    // Private too, and as needed: a promise rejection nothing catches would otherwise vanish, and a mod that
    // fails must say so.
    private static func rejectionSetter() throws -> SetUnhandledRejectionCallback {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSGlobalContextSetUnhandledRejectionCallback") else {
            throw ModFailure(message: "this macOS does not offer JSGlobalContextSetUnhandledRejectionCallback: a mod's uncaught promise rejections could not be reported, so no mod will run")
        }
        return unsafeBitCast(symbol, to: SetUnhandledRejectionCallback.self)
    }

    init(timeLimit: TimeInterval) throws {
        guard let virtualMachine = JSVirtualMachine() else {
            throw ModFailure(message: "no JavaScript virtual machine")
        }
        self.virtualMachine = virtualMachine
        self.timeLimit = timeLimit
        let setLimit = try Self.limitSetter()
        setRejectionCallback = try Self.rejectionSetter()
        // Also private, and only for saying where a script was: without it a cut-off names no place.
        let backtrace = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextCreateBacktrace")
            .map { unsafeBitCast($0, to: CreateBacktrace.self) }
        let tripped = Tripped(backtrace: backtrace)
        self.tripped = tripped
        objc_setAssociatedObject(virtualMachine, Self.associationKey, tripped, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard let probe = JSContext(virtualMachine: virtualMachine) else {
            throw ModFailure(message: "no JavaScript context")
        }
        setLimit(
            JSContextGetGroup(probe.jsGlobalContextRef), timeLimit,
            { context, info in
                guard let info else { return true }
                Unmanaged<Tripped>.fromOpaque(info).takeUnretainedValue().trip(in: context)
                return true
            },
            Unmanaged.passUnretained(tripped).toOpaque())
    }

    func makeContext() -> JSContext {
        // `JSContext(virtualMachine:)` fails only when the machine is gone, and this object holds it.
        JSContext(virtualMachine: virtualMachine)!
    }

    /// Has `handler(promise, reason)` called for each promise of `context` that is rejected with nothing to
    /// catch it, once the callbacks waiting to run have run.
    func trackRejections(in context: JSContext, handler: JSValue) throws {
        var exception: OpaquePointer?
        setRejectionCallback(context.jsGlobalContextRef, handler.jsValueRef, &exception)
        if exception != nil { throw ModFailure(message: "uncaught promise rejections cannot be watched in this mod's context") }
    }

    /// Call before entering JavaScript: forgets an earlier cut-off.
    func beginRun() { _ = tripped.take() }

    /// Call after JavaScript returned: nil, or where the watchdog cut the run off.
    func endRun() -> CutOff? { tripped.take() }

    /// The place of the first frame of a JavaScriptCore backtrace (`#0 spin() at lib/a%20b.ts:12`) that has
    /// one, with the file name as the mod wrote it.
    nonisolated static func location(inBacktrace text: String) -> CutOff {
        for frame in text.split(separator: "\n") {
            guard let range = frame.range(of: " at ", options: .backwards) else { continue }
            let place = frame[range.upperBound...]
            guard let colon = place.lastIndex(of: ":"), let line = Int(place[place.index(after: colon)...]) else { continue }
            let file = String(place[..<colon])
            guard !file.isEmpty else { continue }
            return CutOff(file: file.removingPercentEncoding ?? file, line: line)
        }
        return CutOff(file: nil, line: nil)
    }
}
