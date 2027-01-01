import FleetPhoneKit
import SwiftUI

/// What stands between this iPhone and its Mac, or what the Mac still needs: what happened, what to do, and the button that
/// does it. Drawn as `ProblemCard` is, with the rest under its line.
struct ReachCard: View {
    let pairing: Pairing
    /// When the readings still on screen were made, and the time now.
    var kept: (at: Date, now: Date)?

    var body: some View {
        if let words = pairing.words {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    icon(words)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(words.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Palette.text)
                        Text(words.detail)
                            .font(.subheadline)
                            .foregroundStyle(Palette.quiet)
                        if pairing.reach.keepsReading, let kept {
                            Text(Reach.kept(kept.at, now: kept.now))
                                .font(.subheadline)
                                .foregroundStyle(Palette.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                if let action = words.action {
                    Button(action.title) { pairing.act(action) }
                        .buttonStyle(CapsuleButton(wraps: true))
                }
            }
            .glassCard(tint: words.isProblem ? Palette.red : nil, padding: 18)
        }
    }

    @ViewBuilder private func icon(_ words: Reach.Words) -> some View {
        if pairing.reach == .connecting {
            ProgressView().controlSize(.small).tint(Palette.secondary)
        } else if words.isProblem {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.red)
        } else {
            Image(systemName: "info.circle.fill").foregroundStyle(Palette.secondary)
        }
    }
}
