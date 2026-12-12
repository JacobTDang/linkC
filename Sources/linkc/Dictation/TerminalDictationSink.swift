import LinkCKit
import Foundation

/// Types dictated words into the terminal that has the keyboard, and submits them when asked.
@MainActor
final class TerminalDictationSink: DictationTextSink {
    private weak var model: AppModel?
    private weak var previewSession: TerminalSession?

    init(model: AppModel) {
        self.model = model
    }

    func insert(_ text: String) throws {
        guard let id = model?.dictationTargetId else { throw DictationError.noTarget }
        guard let session = model?.terminalSession(id), session.insertText(text) else { throw DictationError.targetEnded }
    }

    func submit() throws {
        guard let id = model?.dictationTargetId else { throw DictationError.noTarget }
        guard let session = model?.terminalSession(id), session.submitPrompt() else { throw DictationError.targetEnded }
    }

    func showPreview(_ text: String) {
        if text.isEmpty {
            previewSession?.terminalView.unmarkText()
            previewSession = nil
            return
        }
        let session = model?.dictationTargetId.flatMap { model?.terminalSession($0) }
        if previewSession !== session {
            previewSession?.terminalView.unmarkText()
            previewSession = session
        }
        guard let session else { return }
        session.terminalView.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                           replacementRange: NSRange(location: NSNotFound, length: 0))
    }
}
