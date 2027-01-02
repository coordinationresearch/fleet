import SwiftUI

extension View {
    /// A machine's icon as lines only, in every list that draws one. By default a laptop's, a monitor's and an iPhone's
    /// screen fill with grey, so they looked filled beside a Mac Studio's outline.
    public func machineOutline() -> some View {
        symbolRenderingMode(.monochrome).symbolVariant(.none)
    }
}

/// One machine in the Macs popover's list, whoever owns it: its name, load per core in the menu bar tile's colors, CPU
/// and GPU over the last two hours beside its memory in use, and status icons at the right, each in the same column on every
/// row. Since 2026-12-24 every icon is gray (option A of a mock); the row's
/// hover has the words. Since 2026-12-31 a Mac has the graph where its CPU bar was (option A of a mock).
struct MachineRow<Status: View>: View {
    var symbol: String
    var symbolSize: CGFloat = 12
    var name: String
    /// Load per core, nil when it's unknown.
    var perCore: Double?
    /// Two hours of its CPU and GPU, for a machine that has them: the graph, with `bars`' last one, its memory, standing beside
    /// it. Without, the bars lie on top of each other.
    var history: [LoadHistory.Bucket]?
    /// When that history was last read. What's newer in it was read live.
    var historyAt: Date?
    /// How far back that graph goes: 10 minutes for a Mac with no clone, which keeps no records.
    var span: TimeRange = .h2
    /// CPU and memory in use now, each 0 to 100 or nil when unknown.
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
                Image(systemName: symbol).machineOutline().font(.system(size: symbolSize * widen)).foregroundStyle(dim ? .tertiary : .secondary).frame(width: 18 * widen)
                    .keyOver(number)
                Text(name).font(.system(size: 13 * widen, weight: picked ? .semibold : .regular)).foregroundStyle(dim ? .secondary : .primary).lineLimit(1)
            }
            .frame(width: Self.nameW * widen, alignment: .leading)
            LoadTile(perCore: perCore, stopped: stopped, dim: dim)
            if let history {
                HStack(spacing: 5) {
                    LoadSpark(buckets: history, span: span, readAt: historyAt)
                        .background(Theme.track.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    if let memory = bars.last { UpBar(fill: dim ? .init(value: nil, color: memory.color) : memory) }
                }
                .frame(height: 20 * widen)
            } else {
                VStack(spacing: 3) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, b in UseBar(fill: dim ? .init(value: nil, color: b.color) : b, height: 6) }
                }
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
    var span: TimeRange = .h2
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        HStack(spacing: MachineRow<EmptyView>.gap) {
            Color.clear.frame(width: MachineRow<EmptyView>.nameW * widen, height: 1)
            Text("load").frame(width: LoadTile.width * widen)
            // It has to fit the bars' column: a wider one pushes the whole popover's content out at the sides.
            Text("CPU and GPU, \(span.label) · memory").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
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
                    Capsule().fill(Theme.mark(fill.color)).frame(width: min(g.size.width, max(3, g.size.width * min(v, 100) / 100)))
                }
            }
        }
        .frame(height: height)
    }
}

/// A UseBar standing up, beside a graph.
struct UpBar: View {
    var fill: UseBar.Fill

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                Capsule().fill(Theme.track)
                if let v = fill.value, v > 0 {
                    Capsule().fill(Theme.mark(fill.color)).frame(height: min(g.size.height, max(3, g.size.height * min(v, 100) / 100)))
                }
            }
        }
        .frame(width: 5)
    }
}

/// Two hours of CPU, a filled line that turns amber and red at the item's marks, and of GPU, a green one. Each reading sits at its
/// own time, so a Mac that stopped answering leaves the right end empty, and minutes with none are a gap.
struct LoadSpark: View {
    var buckets: [LoadHistory.Bucket]
    var span: TimeRange = .h2
    var readAt: Date?
    var now: Date = .now

    /// Longer than this between two readings is a gap.
    static let gap: TimeInterval = 200
    /// Except from a history that was whole when it was read to the first live reading since: the other Macs' comes every
    /// 10 minutes (HistoryCopy.due).
    static let readGap: TimeInterval = 15 * 60

    var body: some View {
        Canvas { ctx, size in
            let cpu = Color(nsColor: MacsItem.cpuColor)
            let heat = Gradient(stops: [.init(color: Theme.redMark, location: 0.06), .init(color: Theme.amberMark, location: 0.24), .init(color: cpu, location: 0.4)])
            let shade = GraphicsContext.Shading.linearGradient(heat, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
            for run in Self.runs(buckets, \.cpu, span: span, readAt: readAt, now: now) {
                let line = Self.path(run, in: size)
                var area = line
                area.addLine(to: CGPoint(x: run[run.count - 1].x * size.width, y: size.height))
                area.addLine(to: CGPoint(x: run[0].x * size.width, y: size.height))
                area.closeSubpath()
                var under = ctx
                under.opacity = 0.3
                under.fill(area, with: shade)
                ctx.stroke(line, with: shade, style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
            }
            for run in Self.runs(buckets, \.gpu, span: span, readAt: readAt, now: now) {
                ctx.stroke(Self.path(run, in: size), with: .color(Theme.gpu), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }

    /// The readings of the last `span` as unbroken lines, x from 0 to 1 and y in percent, each evened out over its neighbors.
    static func runs(_ buckets: [LoadHistory.Bucket], _ of: KeyPath<LoadHistory.Bucket, Double?>, span: TimeRange = .h2, readAt: Date? = nil, now: Date) -> [[CGPoint]] {
        let span = span.seconds, from = now.addingTimeInterval(-span)
        var runs: [[(t: Date, v: Double)]] = []
        var before: Date?
        for b in buckets where b.t >= from && b.t <= now.addingTimeInterval(60) {
            defer { before = b.t }
            guard let v = b[keyPath: of] else { continue }
            if let last = runs.last?.last, b.t.timeIntervalSince(last.t) <= (last.t == before && sinceRead(last.t, b.t, readAt) ? readGap : gap) { runs[runs.count - 1].append((b.t, v)) } else { runs.append([(b.t, v)]) }
        }
        return runs.map { run in
            run.indices.map { i in
                let near = run[max(0, i - 2)...min(run.count - 1, i + 1)]
                return CGPoint(x: min(1, run[i].t.timeIntervalSince(from) / span), y: near.reduce(0) { $0 + $1.v } / Double(near.count))
            }
        }
    }

    private static func sinceRead(_ last: Date, _ next: Date, _ readAt: Date?) -> Bool {
        guard let readAt else { return false }
        return last >= readAt.addingTimeInterval(-gap) && last <= readAt && next > readAt
    }

    private static func path(_ run: [CGPoint], in size: CGSize) -> Path {
        Path { p in
            let points = run.map { CGPoint(x: $0.x * size.width, y: 1 + (1 - min(100, max(0, $0.y)) / 100) * (size.height - 2)) }
            p.move(to: points[0])
            if points.count == 1 { p.addLine(to: CGPoint(x: points[0].x + 1, y: points[0].y)) } else { p.addLines(points) }
        }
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
