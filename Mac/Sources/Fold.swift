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
    /// A section opening or closing: no overshoot, since the popover's window moves with it.
    static let fold = Animation.smooth(duration: foldTime)
    static let foldTime = 0.3
}

/// The rows under a section's header. They open downward from it and close back up into it, fading as they go.
///
/// The rows take up more or less room at every frame, so the popover's window grows and shrinks with them and everything
/// under them keeps its distance from the window's bottom edge. A plain `withAnimation` around the toggle doesn't do
/// that: SwiftUI gives the window the final size at the first frame and moves only the drawing, so the sections below
/// ran up to 300 pt behind the window and slid around.
struct FoldRows<Content: View>: View {
    var open: Bool
    /// Room between the header and the first row, which comes and goes with the rows.
    var spacing: CGFloat
    @ViewBuilder var content: () -> Content

    @Environment(\.foldsMove) private var moves
    /// Whether the rows are drawn, which they still are while they close.
    @State private var here: Bool
    /// How much of the rows shows, 0 to 1.
    @State private var shown: CGFloat
    @State private var onScreen = false

    init(open: Bool, spacing: CGFloat, @ViewBuilder content: @escaping () -> Content) {
        (self.open, self.spacing, self.content) = (open, spacing, content)
        _here = State(initialValue: open)
        _shown = State(initialValue: open ? 1 : 0)
    }

    var body: some View {
        // The stack stays while it's empty, so the change below is seen with no rows drawn.
        VStack(alignment: .leading, spacing: 0) {
            if here {
                RowsReveal(shown: shown) { VStack(alignment: .leading, spacing: spacing) { content() }.padding(.top, spacing) }
                    .clipShape(RowsEdge(shown: shown))
                    .opacity(shown)
                    .modifier(RowsClicks(shown: shown))
            }
        }
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .onChange(of: open) {
            // A section that changes while its popover is closed is already open or closed when the popover comes up.
            guard moves, onScreen, !Platform.reduceMotion else {
                (here, shown) = (open, open ? 1 : 0)
                return
            }
            if open { here = true }
            withAnimation(.fold, completionCriteria: .removed) { shown = open ? 1 : 0 } completion: {
                // Opened again before it had closed: the rows stay.
                if shown == 0 { here = false }
            }
        }
    }
}

/// Takes `shown` of its rows' height and lays them out whole from the top, so no row squeezes as the section moves.
private struct RowsReveal: Layout {
    var shown: CGFloat
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let rows = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) else { return .zero }
        return CGSize(width: rows.width, height: Self.height(rows.height, shown: shown))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }

    /// The room given up is in whole points: a window is never half a point tall, and a height it had to round moved the
    /// headers above by half a point and back.
    static func height(_ whole: CGFloat, shown: CGFloat) -> CGFloat {
        shown >= 1 ? whole : max(0, whole - ((1 - max(0, shown)) * whole).rounded())
    }
}

/// The rows take clicks, and VoiceOver reads them, only once they're all there. `RowsEdge` cuts only their drawing, so
/// while they move, the hidden ones lie over the section below and would take its clicks.
private struct RowsClicks: ViewModifier, @MainActor Animatable {
    var shown: CGFloat
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func body(content: Content) -> some View { content.allowsHitTesting(shown >= 1).accessibilityHidden(shown < 1) }
}

/// Cuts the rows off at their bottom edge while they move. Open, it cuts nothing, so a row can draw past its own edge.
private struct RowsEdge: Shape {
    var shown: CGFloat
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let past: CGFloat = 400
        return Path(CGRect(x: rect.minX - past, y: rect.minY - past, width: rect.width + 2 * past,
                           height: rect.height + past + (shown >= 1 ? past : 0)))
    }
}

extension EnvironmentValues {
    /// False opens and closes a section at once, for a popover that shows whole from the first frame (a phone screen's
    /// picture, and the popover that takes its place) and for a check that reads the rows right after a press.
    @Entry var foldsMove = true
}

/// A popover's content at its own height, scrolling once it's taller than the screen leaves room for. It keeps that
/// height itself, so a section that opens doesn't make the popover build all its sections again at every frame.
struct PopoverScroll<Content: View>: View {
    var maxHeight: CGFloat
    var content: Content
    @State private var height: CGFloat = 500

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
        }
        .scrollIndicators(.never)
        .frame(height: min(height, maxHeight))
    }
}

/// The parts of a fold header's line. Every header names each number (a bare "12" or "66°" says nothing), puts what
/// needs him first, colors only the number a warning is about, and drops its last parts whole when it doesn't fit,
/// never ending in an ellipsis.
enum Header {
    /// Parts joined by a dot in tertiary ink, as one fold header line.
    static func joined(_ parts: [Text]) -> Text {
        parts.enumerated().reduce(Text("")) { t, e in t + (e.offset == 0 ? Text("") : Text(" · ").foregroundStyle(.tertiary)) + e.element }
    }

    /// A fold header's lines, longest first: all of `parts`, then each shorter run from the front down to `keep`, so
    /// the header drops its least important parts whole rather than cutting the line. A warning goes in the first
    /// `keep` parts, so a narrow header never drops it.
    static func lines(_ parts: [Text], keep: Int = 1) -> [Text] {
        guard !parts.isEmpty else { return [] }
        return stride(from: parts.count, through: min(max(1, keep), parts.count), by: -1).map { joined(Array(parts.prefix($0))) }
    }

    /// A number in primary ink, so it reads before the words around it.
    static func num(_ s: String, _ color: Color = .primary) -> Text { Text(s).fontWeight(.semibold).foregroundStyle(color) }

    /// A number, then its words in the line's secondary ink: "**66°** CPU".
    static func num(_ s: String, _ words: String, _ color: Color = .primary) -> Text { num(s, color) + Text(" " + words) }

    /// A number's color at a warning level: primary when fine, amber, red.
    static func ink(_ level: Int) -> Color { level > 0 ? Theme.level(level) : .primary }
}

/// A popover section that folds to its header: its name, a chevron after it, a small graphic, and its numbers in
/// one line, so a closed section still says what's in it. The Macs and Pipeline popovers both use it.
/// The rows open and close as `FoldRows` says; the chevron turns on its own spring.
struct Fold<Content: View>: View {
    var name: String
    var summary: String = ""
    /// The summary as styled lines, longest first: the first that fits shows, so a long one drops its tail parts
    /// whole instead of ending in an ellipsis. Empty draws `summary`.
    var lines: [Text] = []
    /// 1 tints `summary` amber, 2 red. `lines` color their own parts.
    var level = 0
    var open: Bool
    var accessory: AnyView?
    /// A caption that explains the open rows, such as a chart's legend, shown only while open.
    var note: String = ""
    /// The key of a line the open chart draws, at the header's end, shown only while open.
    var key: TrendKey?
    /// A control at the header's end, shown only while open and outside the header's own button.
    var control: AnyView?
    /// Room between the title and its rows when open, so a fold reads as one block.
    var spacing: CGFloat = SectionTitle.below
    /// The number that opens and closes it from the keyboard.
    var number: Character?
    var toggle: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button { toggle() } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        SectionTitle(name)
                        FoldChevron(open: open).keyOver(number)  // in its place, so a long summary keeps all its numbers
                        Spacer(minLength: 8)
                        // A closed fold says what's in it; an open one shows its rows, so the summary would repeat them.
                        if !open {
                            Group {
                                if let accessory { accessory }
                                if lines.isEmpty {
                                    Text(summary).font(.caption).monospacedDigit().foregroundStyle(level > 0 ? Theme.level(level) : .secondary).lineLimit(1)
                                } else {
                                    ViewThatFits(in: .horizontal) {
                                        ForEach(lines.indices, id: \.self) { i in
                                            lines[i].fixedSize()
                                        }
                                        lines[lines.count - 1].lineLimit(1)
                                    }
                                    // Each part carries its own color, so a warning colors only its own number.
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            #if os(iOS)
                            // The button's press animation otherwise leaves the old summary over the open fold.
                            .transition(.identity)
                            #endif
                        } else {
                            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            if let key { key }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open, let control { control }
            }
            FoldRows(open: open, spacing: spacing, content: content)
        }
        .sectionKey(number, name, open: open, toggle: toggle)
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

/// The sections he opened or closed, by popover and name, shared by the app's popovers. A click holds until his next
/// one, relaunches included: every install relaunches Fleet, so a section he had closed kept coming back open. It keeps open or closed, not "flipped", since some sections start open only at times (Heavy now)
/// and a kept flip would turn over with them.
@MainActor @Observable
final class Folds {
    /// The UserDefaults key, one dictionary of "Pipeline/Working" to open.
    nonisolated static let key = "folds"
    struct Choices: Equatable {
        var kept: [String: Bool] = [:]
        /// Opened by the app to show something inside, not by him, so never kept.
        var brought: Set<String> = []
    }
    private(set) var choices: Choices
    @ObservationIgnored private let defaults: UserDefaults?
    /// The sections that drew open since the popover opened, the ones he never clicked too, for the log of what stood
    /// open (SectionLog). One he then closes stays in it: it was in front of him.
    @ObservationIgnored private(set) var stoodOpen: Set<String> = []
    /// Read by every section, so changing it draws them all again.
    private var visit = 0
    /// Told of each click, after it's kept.
    @ObservationIgnored var clicked: ((String, Bool) -> Void)?

    /// With no `defaults`, as in snapshots and demos, nothing is read or kept.
    init(_ kept: [String: Bool] = [:], in defaults: UserDefaults? = nil) {
        self.defaults = defaults
        choices = Choices(kept: defaults?.dictionary(forKey: Self.key)?.compactMapValues { $0 as? Bool } ?? kept)
    }

    /// `opens` is how the section starts, until he clicks it.
    func isOpen(_ id: String, _ opens: Bool) -> Bool {
        _ = visit
        let open = choices.brought.contains(id) || (choices.kept[id] ?? opens)
        if open { stoodOpen.insert(id) }
        return open
    }

    /// Starts a popover's count: forgets what stood open and has every section on screen draw again, so one inside a
    /// closed fold isn't counted.
    func startVisit() {
        stoodOpen = []
        visit += 1
    }

    func click(_ id: String, open: Bool) {
        choices.brought.remove(id)
        choices.kept[id] = open
        defaults?.set(choices.kept, forKey: Self.key)
        clicked?(id, open)
    }

    /// One popover's choices, for its picture on the phone.
    func choices(in popover: String) -> Choices {
        Choices(kept: choices.kept.filter { $0.key.hasPrefix(popover + "/") }, brought: choices.brought.filter { $0.hasPrefix(popover + "/") })
    }

    /// Opens a section until he closes it or Fleet quits.
    func bring(_ id: String) { choices.brought.insert(id) }
}

extension EnvironmentValues {
    /// The app's kept folds. Nil gives each view its own, which start fresh.
    @Entry var folds: Folds?
}

/// One popover's sections in the app's `Folds`, or in the view's own when it has none.
@MainActor struct FoldState: @MainActor DynamicProperty {
    private let popover: String
    @Environment(\.folds) private var shared
    @State private var own = Folds()

    init(_ popover: String) { self.popover = popover }

    private var folds: Folds { shared ?? own }
    @MainActor func isOpen(_ name: String, _ opens: Bool) -> Bool { folds.isOpen("\(popover)/\(name)", opens) }
    /// His click on a section that now shows `open`.
    @MainActor func click(_ name: String, from open: Bool) { folds.click("\(popover)/\(name)", open: !open) }
    @MainActor func bring(_ name: String) { folds.bring("\(popover)/\(name)") }
}

/// Counts as parts of one short bar, left to right, for a section header.
struct PartsBar: View {
    var parts: [(Double, Color)]
    /// Nil takes the width it's offered.
    var width: CGFloat? = 40
    var height: CGFloat = 6
    var body: some View {
        // Under 1 too, so $0.50 all on one phase fills the bar; nothing at all leaves it empty.
        let total = max(parts.map(\.0).reduce(0, +), .leastNonzeroMagnitude)
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                HStack(spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                        Rectangle().fill(Theme.mark(p.1)).frame(width: g.size.width * max(p.0, 0) / total)
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(width: width, height: height)
    }
}

/// Small stacked bars, newest on the right: each bar's parts bottom to top in their colors, scaled to the tallest bar.
struct StackedMiniBars: View {
    var bars: [[(Double, Color)]]
    var body: some View {
        let peak = max(bars.map { $0.map(\.0).reduce(0, +) }.max() ?? 1, 0.0001)
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(bars.indices, id: \.self) { i in
                let total = bars[i].map(\.0).reduce(0, +)
                if total <= 0 {
                    BarShape().fill(Theme.track).frame(width: 2, height: 1)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(bars[i].enumerated().reversed()), id: \.offset) { _, p in
                            Rectangle().fill(Theme.mark(p.1)).frame(width: 2, height: 11 * CGFloat(max(p.0, 0) / peak))
                        }
                    }
                    .frame(minHeight: 1.5)
                    .clipShape(BarShape())
                }
            }
        }
        .frame(height: 11, alignment: .bottom)
        .accessibilityHidden(true)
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
    /// Draws an empty bar in its own color, for a run whose colors say more than its values.
    var colorsZeros = false
    init(values: [Int], color: Color) { self.values = values.map(Double.init); self.color = color }
    init(values: [Double], color: Color = .secondary, colors: [Color]? = nil, peak: Double? = nil, colorsZeros: Bool = false) {
        self.values = values; self.color = color; self.colors = colors; self.peak = peak; self.colorsZeros = colorsZeros
    }
    var body: some View {
        let peak = max(self.peak ?? values.max() ?? 1, 0.0001)
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                let bar = BarShape().fill(v < 0 ? .clear : v == 0 && !colorsZeros ? Theme.track : Theme.mark(colors?[safe: i] ?? color))
                    .frame(width: self.peak == nil ? 2 : 3, height: v <= 0 ? 1 : max(1.5, 11 * CGFloat(min(v, peak) / peak)))
                if self.peak != nil {
                    ZStack(alignment: .bottom) { BarShape().fill(Theme.track).frame(width: 3, height: 11); bar }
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

    /// Sums rows of parts into at most `bars` groups part by part, newest kept whole, for stacked header bars.
    static func binned(_ rows: [[Double]], bars: Int = 24) -> [[Double]] {
        guard rows.count > bars else { return rows }
        let size = Int((Double(rows.count) / Double(bars)).rounded(.up))
        let width = rows.map(\.count).max() ?? 0
        return stride(from: rows.count, to: 0, by: -size).map { end in
            rows[max(0, end - size)..<end].reduce(into: Array(repeating: 0.0, count: width)) { sum, row in
                for i in row.indices { sum[i] += row[i] }
            }
        }.reversed()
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
                Rectangle().fill(Theme.amberMark.opacity(0.45)).frame(width: x(floor))
                Rectangle().fill(Theme.greenMark.opacity(0.6)).frame(width: max(0, x(ceiling) - x(floor)))
                Rectangle().fill(Theme.redMark.opacity(0.45))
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
