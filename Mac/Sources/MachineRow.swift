import SwiftUI

/// One machine in the Macs popover's list, whoever owns it: its name, load per core, CPU in use beside memory in use,
/// and status icons at the right, each in the same column on every row.
struct MachineRow<Status: View>: View {
    var symbol: String
    var symbolSize: CGFloat = 10
    var color: Color = .secondary
    var name: String
    /// Load per core, nil when it's unknown. From 2 it's amber and from 4 red, as the popover's headline.
    var perCore: Double?
    /// The bars, left to right, each 0 to 100 or nil when unknown: CPU and memory for a Mac.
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
            .frame(width: Self.nameW * widen, alignment: .leading)
            Text(perCore.map(MacsItem.loadText) ?? "–").font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
                .foregroundStyle(dim || perCore == nil ? .secondary : Header.ink(Self.loadLevel(perCore)))
                .frame(width: Self.loadW * widen, alignment: .trailing)
            HStack(spacing: Self.barGap) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, b in UseBar(fill: dim ? .init(value: nil, color: b.color) : b, height: 10) }
            }
            // A fixed column, so every row's bars line up under the header; icons that don't fit fold up (StatusIcons).
            HStack(spacing: 5) { status }
                .font(.caption2.weight(.semibold)).monospacedDigit().lineLimit(1)
                .frame(width: Self.statusW * widen, alignment: .trailing)
        }
    }

    static func loadLevel(_ perCore: Double?) -> Int { perCore.map { MacsReading.level($0, 2, 4) } ?? 0 }

    static var nameW: CGFloat { 96 }
    static var loadW: CGFloat { 26 }
    static var statusW: CGFloat { 92 }
    static var barGap: CGFloat { 6 }
}

/// One icon in a row's status column, with a count beside it when it has one: grey for why a Mac takes no more builds,
/// green for its room, amber for builds waiting, red for what stops work. The row's hover says each in words.
struct StatusIcon: Hashable {
    enum Tone { case grey, green, amber, red }
    var symbol: String
    var count: String? = nil
    var tone: Tone = .grey

    var color: Color {
        switch tone {
        case .grey: .secondary
        case .green: Theme.green
        case .amber: Theme.amber
        case .red: Theme.red
        }
    }
}

/// Hidden from VoiceOver: the row reads its hover text instead (`rowLabel`). When they don't fit the status column, the
/// grey reasons fold into the first one with a count of the rest (`+2`), so the amber and red ones always show.
struct StatusIcons: View {
    var icons: [StatusIcon]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(icons)
            row(Self.folded(icons))
        }
    }

    static func folded(_ icons: [StatusIcon]) -> [StatusIcon] {
        let grey = icons.filter { $0.tone == .grey && $0.count == nil }
        guard grey.count > 1 else { return icons }
        var first = grey[0]
        first.count = "+\(grey.count - 1)"
        return [first] + icons.filter { !($0.tone == .grey && $0.count == nil) }
    }

    private func row(_ icons: [StatusIcon]) -> some View {
        HStack(spacing: 5) { cells(icons) }.fixedSize()
    }

    @ViewBuilder
    private func cells(_ icons: [StatusIcon]) -> some View {
        ForEach(Array(icons.enumerated()), id: \.offset) { _, i in
            HStack(spacing: 2) {
                Image(systemName: i.symbol)
                if let c = i.count { Text(c) }
            }
            .foregroundStyle(i.color)
            .accessibilityHidden(true)
        }
    }
}

extension View {
    /// A list row's hover, which is also what VoiceOver reads for the whole row, since its icons have no words.
    func rowLabel(_ text: String) -> some View {
        tip(text).accessibilityElement(children: .ignore).accessibilityLabel(text).accessibilityAddTraits(.isButton)
    }
}

/// The list's column names over its first row: load, CPU and memory, lined up with MachineRow's columns.
struct MachineHeader: View {
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: MachineRow<EmptyView>.nameW * widen, height: 1)
            Text("load").frame(width: MachineRow<EmptyView>.loadW * widen, alignment: .trailing)
            HStack(spacing: MachineRow<EmptyView>.barGap) {
                Text("CPU").frame(maxWidth: .infinity, alignment: .leading)
                Text("memory").frame(maxWidth: .infinity, alignment: .leading)
            }
            Color.clear.frame(width: MachineRow<EmptyView>.statusW * widen, height: 1)
        }
        .font(.system(size: 9)).foregroundStyle(.tertiary)
        .padding(.horizontal, 4)
        .accessibilityHidden(true)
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

/// One bar on a true 0 to 100% scale, as the menu bar item's tiles draw it. An unknown value leaves only the track.
struct UseBar: View {
    struct Fill: Equatable {
        var value: Double?
        var color: Color
    }

    var fill: Fill
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                if let v = fill.value, v > 0 {
                    Capsule().fill(fill.color).frame(width: min(g.size.width, max(3, g.size.width * min(v, 100) / 100)))
                }
            }
        }
        .frame(height: height)
    }
}

extension UseBar.Fill {
    /// CPU in use, blue, then amber and red at the item's marks.
    static func cpu(_ v: Double?) -> Self {
        let level = MacsItem.cpuLevel(v)
        return .init(value: v, color: level > 0 ? Theme.level(level) : Color(nsColor: MacsItem.cpuColor))
    }
    /// Memory in use, teal, red past the item's 80%.
    static func memory(_ v: Double?) -> Self {
        .init(value: v, color: (v ?? 0) > MacsItem.memRed ? Theme.red : Color(nsColor: MacsItem.memColor))
    }
}
