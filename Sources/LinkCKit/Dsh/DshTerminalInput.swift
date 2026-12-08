import Foundation
import Darwin

/// The REPL's input from a terminal. The terminal is put in raw mode, so `DshLineEditor` does the editing
/// and a bracketed paste (linkC's delivery: the task as one paste, then Enter) arrives whole; Ctrl-C is
/// a byte, not a signal. While a run is live a thread watches for it and keeps everything else typed as
/// type-ahead for the next prompt. Standard input that is not a terminal is read the same way, with no
/// raw mode and no echo.
public final class DshTerminalInput: DshInput, @unchecked Sendable {
    private let fd: Int32
    private let isTerminal: Bool
    private let write: (String) -> Void
    private var original: termios?
    private var editor = DshLineEditor()

    private let lock = NSLock()
    private var typedAhead: [UInt8] = []
    private var watching = false
    private var watcherDone: DispatchSemaphore?

    /// How often the thread that watches for Ctrl-C looks at the terminal during a run.
    private static let watchInterval: Int32 = 100

    public init(fd: Int32 = STDIN_FILENO, write: @escaping (String) -> Void) {
        self.fd = fd
        self.isTerminal = isatty(fd) == 1
        // The terminal turns the REPL's "\n" into "\r\n" itself; the editor's echo of Enter is not sent twice.
        self.write = { write($0.replacingOccurrences(of: "\r\n", with: "\n")) }
    }

    /// Raw mode and bracketed paste, on a terminal. Call `restore` when done.
    public func enter() throws {
        guard isTerminal else { return }
        var settings = termios()
        guard tcgetattr(fd, &settings) == 0 else {
            throw LinkCError.process("could not read the terminal's settings: errno \(errno)")
        }
        lock.lock()
        original = settings
        lock.unlock()
        settings.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        settings.c_iflag &= ~tcflag_t(ICRNL | INLCR | IGNCR | IXON)
        withUnsafeMutablePointer(to: &settings.c_cc) {
            $0.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) {
                $0[Int(VMIN)] = 1
                $0[Int(VTIME)] = 0
            }
        }
        guard tcsetattr(fd, TCSANOW, &settings) == 0 else {
            throw LinkCError.process("could not put the terminal in raw mode: errno \(errno)")
        }
        write("\u{1b}[?2004h")
    }

    /// Puts the terminal back as `enter` found it. Safe to call from any thread and more than once: the
    /// closing signals (SIGHUP, SIGTERM) restore it on their own thread while the main one may do the same,
    /// and whichever is second waits until the first is done and finds nothing left to do.
    public func restore() {
        lock.lock()
        defer { lock.unlock() }
        guard var settings = original else { return }
        original = nil
        write("\u{1b}[?2004l")
        tcsetattr(fd, TCSANOW, &settings)
    }

    // MARK: - DshInput

    public func readLine() -> String? {
        var buffer: [UInt8] = takeTypedAhead()
        while true {
            if buffer.isEmpty {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let count = read(fd, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return finishAtEndOfInput() }
                buffer = Array(chunk[0..<count])
            }
            var index = 0
            while index < buffer.count {
                let byte = buffer[index]
                index += 1
                for output in editor.feed(byte) {
                    switch output {
                    case .echo(let text):
                        if isTerminal { write(text) }
                    case .submit(let line):
                        addTypedAhead(Array(buffer[index...]), atFront: true)
                        return line
                    case .eof:
                        return nil
                    }
                }
            }
            buffer = []
        }
    }

    /// At the end of the input a line typed with no Enter is still a line, and so is a paste that never closed.
    private func finishAtEndOfInput() -> String? {
        editor.finishAtEndOfInput()
    }

    public func beginRun(onInterrupt: @escaping @Sendable () -> Void) {
        guard isTerminal else { return }
        lock.lock()
        watching = true
        let done = DispatchSemaphore(value: 0)
        watcherDone = done
        lock.unlock()
        Thread.detachNewThread { [self] in
            defer { done.signal() }
            while isWatching {
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, Self.watchInterval) > 0, poller.revents & Int16(POLLIN) != 0 else { continue }
                var chunk = [UInt8](repeating: 0, count: 4096)
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { continue }
                var kept: [UInt8] = []
                for byte in chunk[0..<count] {
                    if byte == 0x03 { onInterrupt() } else { kept.append(byte) }
                }
                addTypedAhead(kept, atFront: false)
            }
        }
    }

    public func endRun() {
        lock.lock()
        watching = false
        let done = watcherDone
        watcherDone = nil
        lock.unlock()
        done?.wait()
    }

    private var isWatching: Bool {
        lock.lock()
        defer { lock.unlock() }
        return watching
    }

    private func takeTypedAhead() -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        let bytes = typedAhead
        typedAhead = []
        return bytes
    }

    private func addTypedAhead(_ bytes: [UInt8], atFront: Bool) {
        guard !bytes.isEmpty else { return }
        lock.lock()
        typedAhead = atFront ? bytes + typedAhead : typedAhead + bytes
        lock.unlock()
    }
}
