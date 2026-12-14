import SwiftUI

/// A popover section's title, as your planner app draws its totals: title3, bold, in the primary ink, in the
/// caller's case. Every section
/// header in Fleet's popovers draws its name with this, and anything beside it stays caption-sized and secondary.
struct SectionTitle: View {
    /// Room between one section and the next, as macOS settings panes leave between theirs.
    static let gap: CGFloat = 24
    /// Room between a section's title and its first row.
    static let below: CGFloat = 14

    var name: String
    init(_ name: String) { self.name = name }
    var body: some View { Text(name).font(.title3.weight(.bold)).foregroundStyle(.primary).lineLimit(1).fixedSize() }
}

extension Animation {
    /// The chevron's spring: quick, with a little overshoot, on the chevron's turn alone.
    static let chevron = Animation.spring(duration: 0.26, bounce: 0.4)
}

/// Fades its content in when it appears, as a details window does: the layout snaps at once and only
/// opacity animates. Each popover follows its content's size, so animating a fold's height resized the popover
/// every frame and everything above and below the fold slid around.
private struct FadeIn: ViewModifier {
    @State private var shown = Platform.reduceMotion
    func body(content: Content) -> some View {
        content.opacity(shown ? 1 : 0).onAppear { withAnimation(.snappy(duration: 0.2)) { shown = true } }
    }
}

extension View {
    /// A fold's rows: they fade in once the fold has opened, and go at once when it closes.
    func fadesIn() -> some View { modifier(FadeIn()) }
}

/// A popover section that folds to its header: its name, a chevron after it, a small graphic, and its numbers in
/// one line, so a closed section still says what's in it. The Macs and Pipeline popovers both use it.
/// Opening snaps the layout and fades the rows in; the chevron turns on its own spring.
struct Fold<Content: View>: View {
    var name: String
    var summary: String
    /// 1 tints the summary amber, 2 red.
    var level = 0
    var open: Bool
    var accessory: AnyView?
    /// A caption that explains the open rows, such as a chart's legend, shown only while open.
    var note: String = ""
    /// Room between the title and its rows when open, so a fold reads as one block.
    var spacing: CGFloat = SectionTitle.below
    var toggle: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Button { toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SectionTitle(name)
                    FoldChevron(open: open)
                    Spacer(minLength: 8)
                    // A closed fold says what's in it; an open one shows its rows, so the summary would repeat them
                    //.
                    if !open {
                        Group {
                            if let accessory { accessory }
                            Text(summary).font(.caption).monospacedDigit().foregroundStyle(level > 0 ? Theme.level(level) : .secondary).lineLimit(1)
                        }
                    } else if !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { content().fadesIn() }
        }
    }
}

/// A fold's chevron: a step under the title's size and lighter than it, its middle on the middle of the title's
/// capitals, turning on its own spring.
struct FoldChevron: View {
    var open: Bool
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.title3.weight(.semibold)).imageScale(.small)
            .foregroundStyle(Color.primary.opacity(0.5))
            // The spring turns the chevron and nothing else: applied to the whole view it also sprang the chevron's
            // position when the header moved as a fold opened, so it bobbed up and down beside a title that
            // snapped.
            .animation(Platform.reduceMotion ? nil : .chevron) {
                $0.rotationEffect(.degrees(open ? 90 : 0))
            }
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + PlatformFont.preferredFont(forTextStyle: .title3).capHeight / 2 }
            .accessibilityHidden(true)
    }
}

/// Which sections were clicked away from their default, by name. A flip holds for as long as Fleet runs.
struct Folds {
    var toggled: Set<String> = []
    var expandAll = false
    func isOpen(_ name: String, _ opens: Bool) -> Bool { expandAll || (opens != toggled.contains(name)) }
    mutating func flip(_ name: String) {
        if toggled.contains(name) { toggled.remove(name) } else { toggled.insert(name) }
    }
}

/// Counts as parts of one short bar, left to right, for a section header.
struct PartsBar: View {
    var parts: [(Double, Color)]
    var width: CGFloat = 40
    var body: some View {
        let total = max(parts.map(\.0).reduce(0, +), 1)
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                HStack(spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                        Rectangle().fill(p.1).frame(width: g.size.width * max(p.0, 0) / total)
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(width: width, height: 6)
    }
}

/// Small bars for a run of values, newest on the right, scaled to the run's peak. Each bar takes `color`, or its
/// own from `colors` when given. A fixed `peak` scales them against a whole, such as 100% of a week, and draws
/// each bar on a full-height track, so an empty one still shows as a gauge.
struct MiniBars: View {
    var values: [Double]
    var color: Color = .secondary
    var colors: [Color]? = nil
    var peak: Double? = nil
    init(values: [Int], color: Color) { self.values = values.map(Double.init); self.color = color }
    init(values: [Double], color: Color = .secondary, colors: [Color]? = nil, peak: Double? = nil) {
        self.values = values; self.color = color; self.colors = colors; self.peak = peak
    }
    var body: some View {
        let peak = max(self.peak ?? values.max() ?? 1, 0.0001)
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                let bar = RoundedRectangle(cornerRadius: 0.5).fill(v <= 0 ? Theme.track : colors?[safe: i] ?? color)
                    .frame(width: self.peak == nil ? 2 : 3, height: v <= 0 ? 1 : max(1.5, 11 * CGFloat(min(v, peak) / peak)))
                if self.peak != nil {
                    ZStack(alignment: .bottom) { RoundedRectangle(cornerRadius: 0.5).fill(Theme.track).frame(width: 3, height: 11); bar }
                } else {
                    bar
                }
            }
        }
        .frame(height: 11, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

extension MiniBars {
    /// At most `bars` of a line's points, evenly spaced and the newest kept, for a header whose values are rates
    /// that don't add up.
    static func sampled(_ values: [Double], bars: Int = 24) -> [Double] {
        guard values.count > bars else { return values }
        guard bars > 1 else { return values.suffix(1) }
        let step = Double(values.count - 1) / Double(bars - 1)
        return (0..<bars).map { values[Int((Double($0) * step).rounded())] }
    }

    /// Sums a run into at most `bars` groups, newest kept whole, so a header covers its whole span.
    static func binned(_ values: [Double], bars: Int = 24) -> [Double] {
        guard values.count > bars else { return values }
        let size = Int((Double(values.count) / Double(bars)).rounded(.up))
        return stride(from: values.count, to: 0, by: -size).map { end in values[max(0, end - size)..<end].reduce(0, +) }.reversed()
    }
}

/// A header-sized meter: amber under `floor`, green to `ceiling`, red past it, with a mark at `value`.
struct MiniMeter: View {
    var value: Double, floor: Double, ceiling: Double
    var width: CGFloat = 40
    var body: some View {
        let top = max(ceiling * 1.25, value * 1.1, 0.0001)
        let x = { (v: Double) in self.width * CGFloat(min(max(v, 0), top) / top) }
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                Rectangle().fill(Theme.amber.opacity(0.45)).frame(width: x(floor))
                Rectangle().fill(Theme.green.opacity(0.6)).frame(width: max(0, x(ceiling) - x(floor)))
                Rectangle().fill(Theme.red.opacity(0.45))
            }
            .frame(width: width, height: 6).clipShape(Capsule())
            RoundedRectangle(cornerRadius: 1).fill(Color.primary).frame(width: 2, height: 10)
                .offset(x: min(max(x(value) - 1, 0), width - 2))
        }
        .frame(width: width, height: 10)
        .accessibilityHidden(true)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
