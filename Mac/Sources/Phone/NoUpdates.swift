import SwiftUI

// FleetKit has nothing that updates Fleet, so the popovers' update row and version, which Updates.swift draws on the Mac,
// draw nothing here.

struct UpdateRow: View {
    var body: some View { EmptyView() }
}

struct FooterVersion: View {
    var follows = false
    var body: some View { EmptyView() }
}

/// The launcher is a Mac app (LauncherSwitch.swift).
struct LauncherRow: View {
    var body: some View { EmptyView() }
}

/// Pairing starts on the Mac (PairView.swift).
struct PairPhoneButton: View {
    var body: some View { EmptyView() }
}
