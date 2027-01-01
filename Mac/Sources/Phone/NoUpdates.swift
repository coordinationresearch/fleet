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
