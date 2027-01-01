import FleetPhoneKit
import SwiftUI

/// The Settings tab: the paired Mac and how it stands, how to reach it from elsewhere, the demo and the privacy policy. In
/// the demo it shows the demo's invented Mac, and the way out in place of what would act on a real one.
struct ConnectionPage: View {
    let model: Model
    let pairing: Pairing
    @State private var asksToForget = false

    private var isDemo: Bool { pairing.demo != nil }
    private var mac: Pairing.Mac? { isDemo ? Pairing.demoMac(model.status) : pairing.mac }
    private var reach: Reach { isDemo ? .fine : pairing.reach }

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(alignment: .leading, spacing: Metric.sectionGap) {
                    Text("Settings")
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(Palette.text)
                        .accessibilityAddTraits(.isHeader)
                    group("Connection") { connection }
                    group("Away from home") {
                        Text("On the same network as your Mac, Fleet needs nothing else. Anywhere else, it needs Tailscale on both your Mac and this iPhone.")
                            .font(.subheadline)
                            .foregroundStyle(Palette.quiet)
                            .fixedSize(horizontal: false, vertical: true)
                            .glassCard()
                    }
                    group("About") { about }
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                        Text("Fleet \(version)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Palette.tertiary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, Metric.gutter)
                .padding(.top, 22)
                .padding(.bottom, 40)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if reach != .fine { ReachCard(pairing: pairing) }
            VStack(alignment: .leading, spacing: 16) {
                TimelineView(.everyMinute) { context in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle()
                            .fill(reach == .fine || !(pairing.words?.isProblem ?? false) ? Palette.green : Palette.red)
                            .frame(width: 10, height: 10)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mac?.name ?? pairing.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Palette.text)
                            Group {
                                Text(Reach.answered(mac?.answeredAt, now: model.now(context.date)))
                                if let address = mac?.address, let route = mac?.route {
                                    // On its own line at a large text size, where it would break inside a number.
                                    ViewThatFits(in: .horizontal) {
                                        Text("\(route.title), \(Text(verbatim: address).monospacedDigit())").lineLimit(1)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(route.title)
                                            Text(verbatim: address).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                                        }
                                    }
                                }
                                if isDemo { Text("An invented Mac, for the demo") }
                            }
                            .font(.subheadline)
                            .foregroundStyle(Palette.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
                if isDemo {
                    Button("Leave the demo") { pairing.leaveDemo() }
                        .buttonStyle(CapsuleButton(wraps: true))
                } else {
                    // The card over this one has it while something's wrong.
                    if pairing.words?.action != .tryAgain {
                        Button("Try again", systemImage: "arrow.clockwise") { pairing.tryAgain() }
                            .buttonStyle(CapsuleButton(wraps: true))
                    }
                    Button("Forget this Mac", systemImage: "trash", role: .destructive) { asksToForget = true }
                        .buttonStyle(CapsuleButton(ink: Palette.red, wraps: true))
                        .confirmationDialog("Forget \(pairing.name)?", isPresented: $asksToForget, titleVisibility: .visible) {
                            Button("Forget this Mac", role: .destructive) { pairing.forget() }
                        } message: {
                            Text("This iPhone deletes its key and the last readings. To see \(pairing.name) here again, scan a new code.")
                        }
                }
            }
            .glassCard()
        }
    }

    private var about: some View {
        VStack(spacing: 0) {
            if !isDemo {
                row("See a demo", symbol: "chevron.right") { pairing.openDemo() }
                Palette.rule.frame(height: 1)
            }
            row("Privacy policy", symbol: "arrow.up.right") { Opens.page(.privacy).go() }
        }
        .padding(.vertical, -14)
        .glassCard()
    }

    private func row(_ title: String, symbol: String, go: @escaping () -> Void) -> some View {
        Button(action: go) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: symbol)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Palette.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 14)
            .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
    }

    private func group(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).groupTitle()
            content()
        }
    }
}
