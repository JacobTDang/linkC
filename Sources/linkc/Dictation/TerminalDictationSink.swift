import LinkCKit

/// Types dictated words into the terminal that has the keyboard, without submitting them.
@MainActor
final class TerminalDictationSink: DictationTextSink {
    private weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
    }

    func insert(_ text: String) throws {
        guard let id = model?.dictationTargetId else { throw DictationError.noTarget }
        guard let session = model?.terminalSession(id), session.insertText(text) else { throw DictationError.targetEnded }
    }
}
