import FleetPhoneKit
import SwiftUI

/// The demo's mark and its way out, over the tab bar on every screen of the demo.
struct DemoMark: ViewModifier {
    let pairing: Pairing

    func body(content: Content) -> some View {
        if pairing.demo != nil {
            content.tabViewBottomAccessory { DemoBar { pairing.leaveDemo() } }
        } else {
            content
        }
    }
}

private struct DemoBar: View {
    let leave: () -> Void
    /// Scrolled down, iOS moves the bar beside the tab button, where it's half as wide.
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        HStack(spacing: 8) {
            Text("Demo").fontWeight(.semibold).foregroundStyle(Palette.text)
            if placement != .inline { Text("Invented data").foregroundStyle(Palette.secondary) }
            Spacer(minLength: 4)
            Button("Leave", action: leave)
                .fontWeight(.semibold)
                .foregroundStyle(Palette.text)
                .buttonStyle(.plain)
                .accessibilityLabel("Leave the demo")
        }
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        // iOS gives the bar one height.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 18)
    }
}
