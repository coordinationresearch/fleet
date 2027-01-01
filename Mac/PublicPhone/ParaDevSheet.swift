import FleetPhoneKit
import SwiftUI

/// A tapped session didn't open in ParaDev. iOS doesn't say why, and Fleet can't see someone's ParaDev account or their
/// Mac's settings, so it names all a session needs.
struct ParaDevSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 420

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(RoundButton(size: 44))
                    Text("Sessions open in ParaDev")
                        .font(.headline)
                        .foregroundStyle(Palette.text)
                        .accessibilityAddTraits(.isHeader)
                }
                Text("ParaDev is another company's app, and it didn't open. To open a session you need:")
                    .font(.body)
                    .foregroundStyle(Palette.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 16) {
                    NumberedLine(1, "ParaDev's iPhone app, signed in to the account your Mac uses.")
                    NumberedLine(2, "ParaDev Pro, its paid plan.")
                    NumberedLine(3, "Remote Access turned on, in ParaDev's Settings on your Mac.")
                }
                Button("See ParaDev in the App Store") {
                    Opens.page(.paraDev).go()
                    dismiss()
                }
                .buttonStyle(CapsuleButton(tint: Palette.green, wraps: true))
            }
            .padding(.horizontal, Metric.gutter)
            .padding(.top, 22)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
    }
}

/// Shows the sheet once a tap didn't open ParaDev.
struct AsksForParaDev: ViewModifier {
    @Bindable var taps: SessionNav

    func body(content: Content) -> some View {
        content.sheet(isPresented: $taps.needsParaDev) { ParaDevSheet() }
    }
}
