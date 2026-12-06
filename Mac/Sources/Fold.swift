import AppKit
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
    @State private var shown = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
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
            .rotationEffect(.degrees(open ? 90 : 0))
            .animation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .chevron, value: open)
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + NSFont.preferredFont(forTextStyle: .title3).capHeight / 2 }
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

/// Small bars for a run of counts, newest on the right, scaled to the run's peak.
struct MiniBars: View {
    var values: [Int]
    var color: Color
    var body: some View {
        let peak = max(values.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, v in
                RoundedRectangle(cornerRadius: 0.5).fill(v == 0 ? Theme.track : color)
                    .frame(width: 2, height: v == 0 ? 1 : max(1.5, 11 * CGFloat(v) / CGFloat(peak)))
            }
        }
        .frame(height: 11, alignment: .bottom)
    }
}
