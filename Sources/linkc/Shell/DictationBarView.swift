import SwiftUI

/// What the hint bar shows while dictation listens: the waveform and the words not yet typed.
struct DictationReadout: Equatable {
    /// `LevelMeter.width` block characters, newest last.
    let waveform: String
    /// The words still being revised.
    let transcript: String
}

/// The left of the hint bar while dictation listens: the waveform, the keys that send and stop it, and the words not
/// yet typed. Plain values only, so a render of it needs no app model.
struct DictationBarView: View {
    let readout: DictationReadout
    /// The words not yet typed follow the key hint. Off while an error shares the bar with the waveform.
    var showsTranscript = true

    var body: some View {
        HStack(spacing: 0) {
            Text(readout.waveform).foregroundStyle(Theme.ui).fixedSize()
            Text("  ⌥Q").foregroundStyle(Theme.textPrimary).fixedSize()
            Text(" send").foregroundStyle(Theme.textTertiary).fixedSize()
            Text("  esc").foregroundStyle(Theme.textPrimary).fixedSize()
            Text(" stop").foregroundStyle(Theme.textTertiary).fixedSize()
            if showsTranscript, !readout.transcript.isEmpty {
                // The gap is its own text: head truncation takes the start of a text first, and would take the gap.
                Text("  ").fixedSize()
                Text(readout.transcript)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            if showsTranscript { Spacer(minLength: 0) }
        }
        .font(Theme.mono())
        .frame(maxWidth: showsTranscript ? .infinity : nil, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Dictating. Press Option Q to send, or Escape to stop without sending.")
    }
}
