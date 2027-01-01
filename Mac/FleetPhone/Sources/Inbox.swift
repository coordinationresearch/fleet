import FleetPhoneKit
import SwiftUI

struct StatusLine: View {
    let status: Status?
    var keptAt: Date?
    var demoNow: Date?
    var noCount: NoCount?
    var old: [Queue.OldLine] = []

    var body: some View {
        Flow(spacing: 12) {
            ForEach(old, id: \.text) { Text($0.text).accessibilityLabel($0.spoken) }
            if let noCount {
                Text(noCount.text).accessibilityLabel(noCount.spoken)
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Palette.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

