import SwiftUI

/// One machine in the Macs popover's list, whoever owns it: its name, a load bar, load per core, free memory, and a
/// status at the right, each in the same column on every row (user, 2026-12-17: tiles, a dashed line and a fold for
/// the Macs, the rented Mac and the land servers became "one more unified list").
struct MachineRow<Status: View>: View {
    var symbol: String
    var symbolSize: CGFloat = 10
    var color: Color = .secondary
    var name: String
    /// Load per core, nil when it's unknown.
    var perCore: Double?
    var loadLevel = 0
    var freeGB: Double?
    var freeLevel = 0
    /// A last reading from a machine that no longer answers: grey numbers over an empty meter.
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
            PlainMeter(perCore: dim ? 0 : perCore ?? 0)
            number(perCore.map(MacsItem.loadText), loadLevel).frame(width: 24 * widen, alignment: .trailing)
            number(freeGB.map { String(format: "%.0f GB", $0) }, freeLevel).frame(width: 42 * widen, alignment: .trailing)
            HStack(spacing: 4) { status }
                .font(.caption2).monospacedDigit().lineLimit(1)
                .frame(width: 112 * widen, alignment: .trailing)
        }
    }

    private func number(_ text: String?, _ level: Int) -> some View {
        Text(text ?? "–").font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
            .foregroundStyle(dim || text == nil ? .secondary : level > 0 ? Theme.level(level) : .primary)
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

/// Load per core as one full-length bar on 0 to 4, so half is amber's 2 and full is red's 4, colored by its level. Every
/// row's bar is the same length.
struct PlainMeter: View {
    var perCore: Double
    var body: some View {
        let c = perCore >= 4 ? Theme.red : perCore >= 2 ? Theme.amber : Theme.green
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(c).frame(width: max(perCore > 0 ? 6 : 0, g.size.width * min(perCore / 4, 1)))
            }
        }
        .frame(height: 6)
    }
}
