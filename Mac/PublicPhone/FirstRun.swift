import FleetPhoneKit
import SwiftUI

/// Which of the app's three faces shows: the demo, the paired Mac's tabs, or the first screen.
struct StartView: View {
    @State private var pairing = StartView.opened()

    private static func opened() -> Pairing {
        #if DEBUG
        if let state = States.asked {
            let pairing = state.pairing
            pairing.scan = {}
            return pairing
        }
        #endif
        return Pairing()
    }

    var body: some View {
        if let demo = pairing.demo {
            RootView(model: demo, pairing: pairing).id("demo")
        } else if pairing.mac != nil {
            RootView(model: pairing.model, pairing: pairing).id("mac")
        } else {
            FirstRun(pairing: pairing)
        }
    }
}

/// No Mac is paired: what Fleet is, how to pair one, and the demo. It's also where a pairing that failed or ended says so.
struct FirstRun: View {
    let pairing: Pairing
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The mark makes room for what went wrong, and for the largest text.
    private var small: Bool { typeSize.isAccessibilitySize || pairing.reach.isAboutPairing }

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(spacing: small ? 24 : 32) {
                    Glyph(width: small ? 80 : 132, glow: true)
                        .padding(.top, small ? 16 : 44)
                    VStack(spacing: 12) {
                        Text("Fleet")
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(Palette.text)
                            .accessibilityAddTraits(.isHeader)
                        Text("See which agents wait on you and how your Macs are doing.")
                            .font(.title3)
                            .foregroundStyle(Palette.quiet)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    if pairing.reach.isAboutPairing { ReachCard(pairing: pairing) }
                    VStack(alignment: .leading, spacing: 16) {
                        NumberedLine(1, "On your Mac, open Fleet from the menu bar and press Pair an iPhone.")
                        NumberedLine(2, "Scan the code it shows.")
                    }
                    .glassCard()
                    VStack(spacing: 12) {
                        Button("Scan the code", systemImage: "qrcode.viewfinder") { pairing.scan?() }
                            .buttonStyle(CapsuleButton(tint: Palette.green))
                            .disabled(pairing.scan == nil)
                        Button("See a demo") { pairing.openDemo() }
                            .buttonStyle(CapsuleButton())
                    }
                    Text("No Fleet on your Mac yet? Download it there, free, from \(Text(verbatim: Address.download).foregroundStyle(Palette.text))")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Metric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .background(alignment: .top) { HeaderGlow().padding(.horizontal, -Metric.gutter).offset(y: -120) }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// One numbered step, with its number in a green circle.
struct NumberedLine: View {
    let n: Int
    let text: String

    init(_ n: Int, _ text: String) { (self.n, self.text) = (n, text) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(n)")
                .font(.subheadline.weight(.bold).monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(Palette.black)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Palette.green))
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
            Text(text)
                .font(.body.weight(.medium))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
