import SwiftUI

/// One machine in the Macs popover's list, whoever owns it: its name, CPU in use over memory in use, load per core,
/// and a status at the right, each in the same column on every row.
struct MachineRow<Status: View>: View {
    var symbol: String
    var symbolSize: CGFloat = 10
    var color: Color = .secondary
    var name: String
    /// Load per core, nil when it's unknown.
    var perCore: Double?
    /// The bars, top first, each 0 to 100 or nil when unknown: CPU and memory for a Mac.
    var bars: [UseBar.Fill] = []
    /// A last reading from a machine that no longer answers: grey numbers over empty bars.
    var dim = false
    var picked = false
    @ViewBuilder var status: Status
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: symbolSize)).foregroundStyle(color.opacity(dim ? 0.4 : 1)).frame(width: 15 * widen)
                Text(name).font(.caption).fontWeight(picked ? .semibold : .regular).foregroundStyle(dim ? .secondary : .primary).lineLimit(1)
            }
            .frame(width: 88 * widen, alignment: .leading)
            VStack(spacing: 2) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, b in UseBar(fill: dim ? .init(value: nil, color: b.color) : b) }
            }
            .frame(width: 72 * widen)
            Text(perCore.map(MacsItem.loadText) ?? "–").font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
                .foregroundStyle(dim || perCore == nil ? .secondary : .primary)
                .frame(width: 24 * widen, alignment: .trailing)
            HStack(spacing: 4) { status }
                .font(.caption2).monospacedDigit().lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension View {
    /// A list row's padding, its tint while picked, and the whole row as its click target.
    func machineRow(picked: Bool = false) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).padding(.vertical, 4)
            .background(picked ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

/// One thin bar on a true 0 to 100% scale, as the menu bar item's tiles draw it. An unknown value leaves only the track.
struct UseBar: View {
    struct Fill: Equatable {
        var value: Double?
        var color: Color
    }

    var fill: Fill

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                if let v = fill.value, v > 0 {
                    Capsule().fill(fill.color).frame(width: max(3, g.size.width * min(v, 100) / 100))
                }
            }
        }
        .frame(height: 4)
    }
}

extension UseBar.Fill {
    /// CPU in use, blue as in the item.
    static func cpu(_ v: Double?) -> Self { .init(value: v, color: Color(nsColor: MacsItem.cpuColor)) }
    /// Memory in use, orange, red past the item's 80%.
    static func memory(_ v: Double?) -> Self {
        .init(value: v, color: (v ?? 0) > MacsItem.memRed ? Theme.red : Color(nsColor: MacsItem.memColor))
    }
}
