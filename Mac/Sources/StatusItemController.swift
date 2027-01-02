#if os(macOS)
import AppKit
import Observation
#endif
import Foundation

/// What the Quotas item draws, on every platform: which subs it draws as bars, how far past even pace they are, and the
/// burn against the ceiling with its band.
enum QuotasItem {
    /// The bars before the percent: the Claude subs, or the first of Codex and Devin when this Mac has no Claude; and
    /// the bars after it.
    static func bars(claude: [Sub], others: [Sub], expectedClaude: Int = 0) -> (main: [Sub], others: [Sub]) {
        let noClaude = claude.isEmpty && expectedClaude == 0 && !others.isEmpty
        return noClaude ? (Array(others.prefix(1)), Array(others.dropFirst())) : (claude, others)
    }

    /// The picked window's burn against the ceiling, the fastest pace that lasts the week, so it turns red just over
    /// 1×, and where it sits in the band:
    /// under the floor, where points will expire; inside; over the ceiling.
    @MainActor
    static func pace(_ store: QuotasStore) -> (ratio: Double, zone: Band.Zone)? {
        guard let rate = store.pickedRate, let band = store.band, band.floor > 0.05 else { return nil }
        return (min(band.ratio(rate.perHour), 9.9), band.zone(rate.perHour))
    }

    /// The pool's number for the item (one-builder-pool.md, decision 1): its percent left, nil while unknown, and each
    /// family's part of the pool's full size, drawn as a split bar beside the number as the header draws one under it,
    /// dimmed at its last size while it's unknown.
    struct PoolMark: Equatable {
        var percent: Int?
        var claude: Double
        var codex: Double
        var claudeOld = false
        var codexOld = false
    }
    /// The opacity of a part of the split bar whose reading is too old.
    static let dimmed = 0.35

}

#if os(macOS)
/// The menu bar item: a bar per sub for what's left this week, with the Claude fleet's distance from even pace and its
/// burn against the ceiling between the Claude subs and the other two.
@MainActor
final class StatusItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: QuotasStore
    /// Redraws the item when the pool's reading turns unknown, so it says so on time with no new data.
    private var expiry: Timer?

    init(store: QuotasStore, target: AnyObject, action: Selector) {
        self.store = store
        item.button?.target = target
        item.button?.action = action
        observe()
        // Picking a window in the Burn row changes the menu bar's number at once, not at the next refresh.
        // Not `queue: .main`: that makes a write to defaults from another thread wait for the main thread, and the alert
        // outbox writes them under a lock the main thread takes, which froze Fleet on 2026-12-11.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.show() }
        }
    }

    var button: NSStatusBarButton? { item.button }

    private func observe() {
        withObservationTracking { show() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func show() {
        guard let button = item.button else { return }
        let fleet = store.fleet
        let pool: QuotasItem.PoolMark? = nil
        button.attributedTitle = NSAttributedString()
        button.image = Self.image(claude: store.claude, others: store.others, expected: store.expected, burn: Self.pace(store), pool: pool)
        button.imagePosition = .imageOnly
        guard !fleet.subs.isEmpty else {
            let other = store.expected.claude == 0 ? store.others.first : nil
            button.setAccessibilityLabel(other.map { "\($0.label) has \(Int($0.left.rounded())) percent left this week." } ?? (store.refreshing ? "Loading" : "No usage read"))
            button.toolTip = nil
            return
        }
        let need = Int(fleet.subsNeeded.rounded(.up))
        let over = fleet.overPace.map { $0 == 0 ? "The week is on pace. " : "The week is \(abs($0)) percent \($0 > 0 ? "over" : "under") pace. " } ?? ""
        let poolWords = pool.map { p in p.percent.map { "The pool has \($0) percent left. " } ?? "The pool is unknown. " } ?? ""
        button.toolTip = poolWords + over + "The last 24 hours would need \(need) subs; you have \(fleet.subs.count). \(fleet.open.count) have room."
            + (Self.pace(store).map { " The last \(TimeRange(rawValue: store.pickedRate?.minutes ?? 0)?.label ?? "") burned \(Format.vsTarget($0.ratio)) against the fastest pace that lasts the week." } ?? "")
        button.setAccessibilityLabel(button.toolTip)
        // The text reads to VoiceOver only: a hover tooltip on the menu bar got in the way.
        button.toolTip = nil
    }

    /// QuotasItem.pace in its band's color: amber under the floor, green inside, red over the ceiling.
    static func pace(_ store: QuotasStore) -> (ratio: Double, color: NSColor)? {
        QuotasItem.pace(store).map { p in
            (p.ratio, color(p.zone))
        }
    }

    /// A band zone's color in the menu bar, as the popover's: red over, green at or under.
    nonisolated static func color(_ zone: Band.Zone) -> NSColor {
        zone == .over ? .alertRed : .barGreen
    }

    /// Small bars, each filled to what's left this week with a white tick where even pace would be: the Claude
    /// subs (two rows at half height past 6), then how far past those ticks they are together ("+22%"), then the burn
    /// against the ceiling ("+67%"), then Codex and Devin. Both numbers read against a target of 0.
    /// With no Claude here, Codex or Devin leads. Until the first read it draws `expected` empty bars, at least one, and "–%".
    static func image(claude read: [Sub], others readOthers: [Sub], expected: (claude: Int, others: Int) = (0, 0),
                      burn: (ratio: Double, color: NSColor)? = nil, pool: QuotasItem.PoolMark? = nil) -> NSImage {
        let (real, realOthers) = QuotasItem.bars(claude: read, others: readOthers, expectedClaude: expected.claude)
        let loading = real.isEmpty
        let blank = Sub(name: "", kind: .claude, weekUsed: -1)
        let claude = loading ? Array(repeating: blank, count: max(1, expected.claude)) : real
        let others = loading && realOthers.isEmpty ? Array(repeating: blank, count: expected.others) : realOthers
        // Codex or Devin leading on a Mac with no Claude keeps its percent left: the pace number is the Claude fleet's.
        let over = loading || real.first?.kind != .claude ? nil : Fleet(subs: real).overPace
        // The pool's percent leads in place of the pace number when there's a pool (one-builder-pool.md, decision 1).
        let pool = loading || real.first?.kind != .claude ? nil : pool
        let barW: CGFloat = 3, gap: CGFloat = 1, barH: CGFloat = 16, h: CGFloat = 22, pad: CGFloat = 3
        // A number running vertically, reading bottom to top, in rounded heavy type, with its % at two thirds size and
        // 70% opacity so the number stands out. A long one ("+150%") steps down a size until it fits the bar's height.
        func number(_ digits: String, _ color: NSColor) -> NSAttributedString {
            var out = NSMutableAttributedString()
            for size in [9.0, 8.0, 7.0] as [CGFloat] {
                let base = NSFont.systemFont(ofSize: size, weight: .heavy)
                let rounded = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
                let small = NSFont(descriptor: rounded.fontDescriptor.withSize(size * 2 / 3), size: size * 2 / 3) ?? rounded
                out = NSMutableAttributedString(string: digits, attributes: [.font: rounded, .foregroundColor: color])
                out.append(NSAttributedString(string: "%", attributes: [.font: small, .foregroundColor: color.faded(0.7)]))
                if out.size().width <= h - 1 { break }
            }
            return out
        }
        func signed(_ p: Int) -> String { p > 0 ? "+\(p)" : p < 0 ? "\u{2212}\(-p)" : "0" }
        // With no pace read yet, the percent left, amber under 15%, as before 2026-12-13.
        let leftPct = Fleet(subs: real).percentLeft
        let big = pool.map { p in number(p.percent.map { "\($0)" } ?? "?", p.percent.map { $0 < 15 ? .barAmber : .labelColor } ?? .secondaryLabelColor) }
            ?? over.map { number(signed($0), color(Fleet.zone(overPace: $0))) }
            ?? number(loading ? "–" : "\(leftPct)", !loading && leftPct < 15 ? .barAmber : .labelColor)
        // The pool's split bar: Claude's part of the pool, Codex's above it, what's used on top.
        let splitW: CGFloat = pool == nil ? 0 : barW + pad - gap
        // The picked window's burn against the ceiling, colored by the band.
        let burnText: NSAttributedString? = burn.map { b in number(signed(Format.percentOver(b.ratio)), b.color) }
        let textW = ceil(big.size().height)
        let burnW = burnText.map { ceil($0.size().height) } ?? 0
        func width(_ n: Int) -> CGFloat { CGFloat(n) * barW + CGFloat(max(0, n - 1)) * gap }
        // Past 6 Claude subs the bars stack in two rows at half height, the fuller half on top, so 12 subs take
        // the width of 6.
        let stacked = claude.count > 6
        let columns = stacked ? (claude.count + 1) / 2 : claude.count
        let total = width(columns) + pad + splitW + textW + (burnText == nil ? 0 : 1 + burnW) + (others.isEmpty ? 0 : pad + width(others.count))
        let mainSorted = claude.sorted { $0.left > $1.left }
        return NSImage.bar(NSSize(width: total, height: h)) { _ in
            let y0 = (h - barH) / 2
            /// A bar's colors, each a height from the bottom drawn over the one before it, cut to one shape as in the popover.
            /// `apart` starts each where the next ends, so nothing shows through a dimmed one.
            func stack(_ parts: [(NSColor, CGFloat)], x: CGFloat, y: CGFloat, height: CGFloat, apart: Bool = false) {
                let r = BarShape.corner(barW)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barW, height: height), xRadius: r, yRadius: r).addClip()
                for (i, (color, tall)) in parts.enumerated() {
                    let from = apart && i + 1 < parts.count ? parts[i + 1].1 : 0
                    color.setFill()
                    NSRect(x: x, y: y + from, width: barW, height: max(0, tall - from)).fill()
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            func bar(_ sub: Sub, at x: CGFloat, y y0: CGFloat = y0, height barH: CGFloat = barH) {
                if sub.weekUsed < 0 {
                    stack([(NSColor.labelColor.withAlphaComponent(0.25), barH)], x: x, y: y0, height: barH)
                    return
                }
                // Same colors as the popover: red spent on top, green left below.
                let left: [(NSColor, CGFloat)] = sub.left > 0.5 ? [(.barGreen, max(2, barH * CGFloat(sub.left) / 100))] : []
                stack([(.alertRed, barH)] + left, x: x, y: y0, height: barH)
                if let pace = sub.pace {
                    NSColor.labelColor.setFill()
                    // A stacked row's ticks stay inside their bars: at half height neighbors often share a level,
                    // and overhanging ticks joined into one line.
                    let over: CGFloat = stacked ? 0 : 0.5
                    NSRect(x: x - over, y: y0 + barH * (100 - pace) / 100 - 0.5, width: barW + 2 * over, height: 1).fill()
                }
            }
            var x: CGFloat = 0
            if stacked {
                let half = (barH - gap) / 2
                for (i, sub) in mainSorted.enumerated() {
                    let top = i < columns
                    bar(sub, at: CGFloat(top ? i : i - columns) * (barW + gap), y: top ? y0 + half + gap : y0, height: half)
                }
                x = CGFloat(columns) * (barW + gap)
            } else {
                for sub in mainSorted { bar(sub, at: x); x += barW + gap }
            }
            x += pad - gap
            if let pool {
                let c = barH * min(1, max(0, pool.claude)), k = barH * min(1, max(0, pool.codex))
                var parts: [(NSColor, CGFloat)] = [(.alertRed, barH)]
                if c + k > 0.5 { parts.append((pool.codexOld ? .codex.faded(QuotasItem.dimmed) : .codex, max(2, c + k))) }
                if c > 0.5 { parts.append((pool.claudeOld ? .barGreen.faded(QuotasItem.dimmed) : .barGreen, max(2, c))) }
                stack(parts, x: x, y: y0, height: barH, apart: pool.claudeOld || pool.codexOld)
                x += splitW
            }
            func vertical(_ t: NSAttributedString, width w: CGFloat) {
                guard let ctx = NSGraphicsContext.current?.cgContext else { return }
                ctx.saveGState()
                ctx.translateBy(x: x + w / 2, y: h / 2)
                ctx.rotate(by: .pi / 2)
                t.draw(at: NSPoint(x: -t.size().width / 2, y: -t.size().height / 2))
                ctx.restoreGState()
            }
            vertical(big, width: textW)
            x += textW
            if let burnText { x += 1; vertical(burnText, width: burnW); x += burnW }
            x += pad
            for sub in others { bar(sub, at: x); x += barW + gap }
            return true
        }
    }
}
#endif
