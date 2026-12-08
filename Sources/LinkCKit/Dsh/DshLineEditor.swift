import Foundation

/// The REPL's line editor: it is fed the bytes a terminal sends and says what to echo, when a line is
/// submitted, and when the input ends. The terminal is in raw mode, so editing is done here: typing,
/// Backspace, Ctrl-U, Ctrl-D at an empty line, Ctrl-C at the prompt, and bracketed paste — linkC
/// delivers a task as one paste and then Enter, and the paste's own newlines stay in the line.
/// Arrow keys and other escape sequences are swallowed.
struct DshLineEditor {
    enum Output: Equatable {
        case echo(String)
        case submit(String)
        case eof
    }

    private enum Escape {
        case none
        case escape
        case csi([UInt8])
        case ss3
    }

    private var line: [UInt8] = []
    private var escape = Escape.none
    private var inPaste = false
    private var afterCarriageReturn = false
    private var partial: [UInt8] = []
    private var partialLength = 0

    mutating func feed(_ byte: UInt8) -> [Output] {
        switch escape {
        case .escape:
            escape = byte == UInt8(ascii: "[") ? .csi([]) : (byte == UInt8(ascii: "O") ? .ss3 : .none)
            return []
        case .ss3:
            escape = .none
            return []
        case .csi(var parameters):
            if (0x40...0x7E).contains(byte) {
                escape = .none
                let sequence = String(decoding: parameters + [byte], as: UTF8.self)
                if sequence == "200~" { inPaste = true }
                if sequence == "201~" { inPaste = false }
            } else {
                parameters.append(byte)
                escape = .csi(parameters)
            }
            return []
        case .none:
            break
        }
        if byte == 0x1B {
            escape = .escape
            return []
        }
        if !partial.isEmpty || byte >= 0x80 { return continueScalar(byte) }
        let wasCarriageReturn = afterCarriageReturn
        afterCarriageReturn = false
        if inPaste { return paste(byte, afterCarriageReturn: wasCarriageReturn) }
        switch byte {
        case 0x0D, 0x0A:
            let text = String(decoding: line, as: UTF8.self)
            line = []
            return [.echo("\r\n"), .submit(text)]
        case 0x7F, 0x08:
            return backspace()
        case 0x15:
            return eraseRow()
        case 0x04:
            return line.isEmpty ? [.eof] : []
        case 0x03:
            line = []
            return [.echo("^C\r\n"), .submit("")]
        case 0x00..<0x20:
            return []
        default:
            line.append(byte)
            return [.echo(String(UnicodeScalar(byte)))]
        }
    }

    /// The input ended: what was collected is the line, a paste that never closed included, so a task sent
    /// as a paste is not lost to a pipe that closed before its end marker. Nil when nothing was collected.
    mutating func finishAtEndOfInput() -> String? {
        let text = String(decoding: line, as: UTF8.self)
        line = []
        partial = []
        escape = .none
        inPaste = false
        afterCarriageReturn = false
        return text.isEmpty ? nil : text
    }

    private mutating func paste(_ byte: UInt8, afterCarriageReturn wasCarriageReturn: Bool) -> [Output] {
        switch byte {
        case 0x0D:
            afterCarriageReturn = true
            line.append(0x0A)
            return [.echo("\r\n")]
        case 0x0A:
            guard !wasCarriageReturn else { return [] }
            line.append(0x0A)
            return [.echo("\r\n")]
        case 0x09, 0x20...0x7E:
            line.append(byte)
            return [.echo(String(UnicodeScalar(byte)))]
        default:
            return []
        }
    }

    /// A byte of a multi-byte character: echoed once the character is whole.
    private mutating func continueScalar(_ byte: UInt8) -> [Output] {
        if partial.isEmpty {
            switch byte {
            case 0xC0...0xDF: partialLength = 2
            case 0xE0...0xEF: partialLength = 3
            case 0xF0...0xF7: partialLength = 4
            default: return []
            }
        } else if byte & 0xC0 != 0x80 {
            partial = []
            return feed(byte)
        }
        partial.append(byte)
        guard partial.count == partialLength else { return [] }
        line += partial
        let text = String(decoding: partial, as: UTF8.self)
        partial = []
        return [.echo(text)]
    }

    private mutating func backspace() -> [Output] {
        guard let last = line.popLast() else { return [] }
        var removed = last
        while removed & 0xC0 == 0x80, let next = line.popLast() { removed = next }
        return removed == 0x0A ? [] : [.echo("\u{8} \u{8}")]
    }

    /// Ctrl-U: what is typed on the current row is erased, and the line starts over.
    private mutating func eraseRow() -> [Output] {
        let row = String(decoding: line, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        line = []
        return row.isEmpty ? [] : [.echo(String(repeating: "\u{8} \u{8}", count: row.count))]
    }
}
