import LinkCKit
import SwiftUI

/// A pane's context bar: a short track filled to the session's context percent, and the percent.
struct ContextGaugeView: View {
    let gauge: ContextGauge

    var body: some View {
        let colour = gauge.tone.map(Theme.tone) ?? Theme.textSecondary
        HStack(spacing: 5) {
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.hairline)
                Rectangle().fill(colour).frame(width: 36 * gauge.fill)
            }
            .frame(width: 36, height: 4)
            Text(gauge.text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(colour)
                .monospacedDigit()
        }
        .help("Context window \(gauge.text) full")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context \(gauge.text) full")
    }
}
