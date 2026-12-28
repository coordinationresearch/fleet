import SwiftUI

/// One machine in the Macs popover's list, whoever owns it: its name, load per core in the menu bar tile's colors, CPU
/// in use over memory in use, and status icons at the right, each in the same column on every row. Since 2026-12-24 the bars are stacked for larger names, and every icon is gray (option A of
/// a mock); the row's hover has the words.
struct MachineRow<Status: View>: View {
    var symbol: String
    var symbolSize: CGFloat = 12
    var name: String
    /// Load per core, nil when it's unknown.
    var perCore: Double?
    /// The bars, top to bottom, each 0 to 100 or nil when unknown: CPU and memory for a Mac.
    var bars: [UseBar.Fill] = []
    /// Something stops work there: the load gets the menu bar tile's red outline.
    var stopped = false
    /// A last reading from a machine that no longer answers: grey numbers over empty bars.
    var dim = false
    var picked = false
    /// The number that picks the row from the keyboard, over its symbol while he holds ⌘.
    var number: Character?
    @ViewBuilder var status: Status
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        HStack(spacing: Self.gap) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: symbolSize * widen)).foregroundStyle(dim ? .tertiary : .secondary).frame(width: 18 * widen)
                    .keyOver(number)
                Text(name).font(.system(size: 13 * widen, weight: picked ? .semibold : .regular)).foregroundStyle(dim ? .secondary : .primary).lineLimit(1)
            }
            .frame(width: Self.nameW * widen, alignment: .leading)
            LoadTile(perCore: perCore, stopped: stopped, dim: dim)
            VStack(spacing: 3) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, b in UseBar(fill: dim ? .init(value: nil, color: b.color) : b, height: 6) }
            }
            // A fixed column, so every row's bars line up under the header; icons that don't fit fold up (StatusIcons).
            HStack(spacing: 6) { status }
                .font(.system(size: 12 * widen, weight: .medium)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
                .frame(width: Self.statusW * widen, alignment: .trailing)
        }
    }

    static func loadLevel(_ perCore: Double?) -> Int { MacsItem.loadLevel(perCore) }

    static var nameW: CGFloat { 114 }
    static var statusW: CGFloat { 88 }
    static var gap: CGFloat { 10 }
}

/// A row's load per core as the menu bar draws it: a plain number on a tile tinted amber from 2 and red from 4, outlined
/// in red while something stops work there, grey for a machine that doesn't answer.
struct LoadTile: View {
    var perCore: Double?
    var stopped = false
    var dim = false
    @Environment(\.popoverWiden) private var widen

    static let width: CGFloat = 34

    var body: some View {
        let off = dim || perCore == nil, shape = RoundedRectangle(cornerRadius: 4)
        Text(perCore.map(MacsItem.loadText) ?? "–").font(.system(size: 13 * widen, weight: .bold).width(.condensed)).monospacedDigit().lineLimit(1)
            .foregroundStyle(off ? .secondary : .primary)
            .frame(width: Self.width * widen, height: 20 * widen)
            .background(off ? Color(nsColor: .tileOff) : Self.fill(MacsItem.loadLevel(perCore)), in: shape)
            .overlay { if stopped { shape.strokeBorder(Color(nsColor: .barRed), lineWidth: 1) } }
    }

    private static func fill(_ level: Int) -> Color {
        MacsItem.tileTint(level).map { Color(nsColor: $0.color).opacity($0.alpha) } ?? .primary.opacity(MacsItem.tilePlain)
    }
}

/// One icon in a row's status column, with a count beside it when it has one, all in one gray. The row's hover says each in words.
struct StatusIcon: Hashable {
    var symbol: String
    var count: String? = nil
    /// Shows on its own even when the others fold.
    var stays = false
}

/// Hidden from VoiceOver: the row reads its hover text instead (`rowLabel`). When they don't fit the status column, the
/// reasons with no count fold into the first one with a count of the rest (`+2`), and when that is still too wide they go,
/// so the counts always show and nothing reaches the bars.
struct StatusIcons: View {
    var icons: [StatusIcon]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(icons)
            row(Self.folded(icons))
            row(Self.kept(icons))
        }
    }

    static func folded(_ icons: [StatusIcon]) -> [StatusIcon] {
        let reasons = icons.filter { $0.count == nil && !$0.stays }
        guard reasons.count > 1 else { return icons }
        var first = reasons[0]
        first.count = "+\(reasons.count - 1)"
        return [first] + kept(icons)
    }

    /// The icons that never fold: those with a count, and a failed screen check.
    static func kept(_ icons: [StatusIcon]) -> [StatusIcon] { icons.filter { $0.count != nil || $0.stays } }

    private func row(_ icons: [StatusIcon]) -> some View {
        HStack(spacing: 6) { cells(icons) }.fixedSize()
    }

    @ViewBuilder
    private func cells(_ icons: [StatusIcon]) -> some View {
        ForEach(Array(icons.enumerated()), id: \.offset) { _, i in
            HStack(spacing: 2) {
                Image(systemName: i.symbol)
                if let c = i.count { Text(c) }
            }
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

/// The list's column names over its first row, lined up with MachineRow's columns.
struct MachineHeader: View {
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        HStack(spacing: MachineRow<EmptyView>.gap) {
            Color.clear.frame(width: MachineRow<EmptyView>.nameW * widen, height: 1)
            Text("load").frame(width: LoadTile.width * widen)
            Text("CPU over memory").frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: MachineRow<EmptyView>.statusW * widen, height: 1)
        }
        .font(.system(size: 10 * widen)).foregroundStyle(.tertiary)
        .padding(.horizontal, 6)
        .accessibilityHidden(true)
    }
}

extension View {
    /// A list row's padding, its tint while picked, and the whole row as its click target.
    func machineRow(picked: Bool = false) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6).padding(.vertical, 4)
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
