import AppKit
import Observation

/// The menu bar item: a bar per sub for what's left this week, with the
/// Claude fleet's percent left between the Claude subs and the other two.
@MainActor
final class StatusItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: UsageStore

    init(store: UsageStore, target: AnyObject, action: Selector) {
        self.store = store
        item.button?.target = target
        item.button?.action = action
        observe()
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
        button.attributedTitle = NSAttributedString()
        button.image = Self.image(claude: store.claude, others: store.others, expected: store.expected, burn: Self.pace(store))
        button.imagePosition = .imageOnly
        guard !fleet.subs.isEmpty else {
            let other = store.expected.claude == 0 ? store.others.first : nil
            button.setAccessibilityLabel(other.map { "\($0.label) has \(Int($0.left.rounded())) percent left this week." } ?? (store.refreshing ? "Loading" : "No usage read"))
            button.toolTip = nil
            return
        }
        let need = Int(fleet.subsNeeded.rounded(.up))
        button.toolTip = "The last 24 hours would need \(need) subs; you have \(fleet.subs.count). \(fleet.open.count) have room."
            + (Self.pace(store).map { " The last 4 hours burned \(String(format: "%.1f", $0.ratio))× the pace that wastes nothing." } ?? "")
        button.setAccessibilityLabel(button.toolTip)
        // The text reads to VoiceOver only: a hover tooltip on the menu bar got in the way.
        button.toolTip = nil
    }

    /// The last 4 hours' burn against the floor that wastes nothing, colored by the band:
    /// amber under the floor, where points will expire; green inside; red over the ceiling, where the subs run dry.
    static func pace(_ store: UsageStore) -> (ratio: Double, color: NSColor)? {
        guard let burn = store.burn, let band = store.band, band.floor > 0.05 else { return nil }
        let perHour = burn.perHour[Burn.menuBar] ?? 0
        let color: NSColor = switch band.zone(perHour) { case .under: .systemOrange; case .inside: .systemGreen; case .over: .systemRed }
        return (min(band.ratio(perHour), 9.9), color)
    }

    /// Small bars, each filled to what's left this week with a white tick where even pace would be: the Claude
    /// subs, then the percent left across them, then Codex and Devin. With no Claude here, Codex or Devin leads.
    /// Until the first read it draws `expected` empty bars, at least one, and "–%".
    static func image(claude read: [Sub], others readOthers: [Sub], expected: (claude: Int, others: Int) = (0, 0),
                      burn: (ratio: Double, color: NSColor)? = nil) -> NSImage {
        let noClaude = read.isEmpty && expected.claude == 0 && !readOthers.isEmpty
        let real = noClaude ? Array(readOthers.prefix(1)) : read
        let realOthers = noClaude ? Array(readOthers.dropFirst()) : readOthers
        let loading = real.isEmpty
        let blank = Sub(name: "", kind: .claude, weekUsed: -1)
        let claude = loading ? Array(repeating: blank, count: max(1, expected.claude)) : real
        let others = loading && realOthers.isEmpty ? Array(repeating: blank, count: expected.others) : realOthers
        let leftPct = Fleet(subs: real).percentLeft
        // The percent runs vertically, reading bottom to top, in rounded heavy type.
        let base = NSFont.systemFont(ofSize: 9, weight: .heavy)
        let rounded = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 9) } ?? base
        let color = !loading && leftPct < 15 ? NSColor.systemOrange : NSColor.labelColor
        // The % sign at two thirds size and 70% opacity, so the number stands out.
        let small = rounded.fontDescriptor.withSize(6).withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 6) } ?? rounded
        let big = NSMutableAttributedString(string: loading ? "–" : "\(leftPct)", attributes: [.font: rounded, .foregroundColor: color])
        // Faded inside a dynamic color: withAlphaComponent on labelColor fixes it to the app's
        // appearance, which drew the % white on a light menu bar.
        func faded(_ color: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                var resolved = color
                appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
                return resolved.withAlphaComponent(resolved.alphaComponent * 0.7)
            }
        }
        big.append(NSAttributedString(string: "%", attributes: [.font: small, .foregroundColor: faded(color)]))
        // The last 4 hours' burn against the floor, colored by the band.
        let burnText: NSAttributedString? = burn.map { b in
            let r = b.ratio, c = b.color
            let s = NSMutableAttributedString(string: String(format: "%.1f", r), attributes: [.font: rounded, .foregroundColor: c])
            s.append(NSAttributedString(string: "×", attributes: [.font: small, .foregroundColor: faded(c)]))
            return s
        }
        let barW: CGFloat = 3, gap: CGFloat = 1, barH: CGFloat = 16, h: CGFloat = 22, pad: CGFloat = 3
        let textW = ceil(big.size().height)
        let burnW = burnText.map { ceil($0.size().height) } ?? 0
        func width(_ n: Int) -> CGFloat { CGFloat(n) * barW + CGFloat(max(0, n - 1)) * gap }
        let total = width(claude.count) + pad + textW + (burnText == nil ? 0 : 1 + burnW) + (others.isEmpty ? 0 : pad + width(others.count))
        let mainSorted = claude.sorted { $0.left > $1.left }
        return NSImage.bar(NSSize(width: total, height: h)) { _ in
            let y0 = (h - barH) / 2
            func bar(_ sub: Sub, at x: CGFloat) {
                let r: CGFloat = 1
                // Same colors as the popover: red spent on top, green left below.
                if sub.weekUsed < 0 {
                    NSColor.labelColor.withAlphaComponent(0.25).setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: y0, width: barW, height: barH), xRadius: r, yRadius: r).fill()
                    return
                }
                NSColor.systemRed.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: y0, width: barW, height: barH), xRadius: r, yRadius: r).fill()
                if sub.left > 0.5 {
                    NSColor.systemGreen.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: y0, width: barW, height: max(2, barH * sub.left / 100)), xRadius: r, yRadius: r).fill()
                }
                if let pace = sub.pace {
                    NSColor.labelColor.setFill()
                    NSRect(x: x - 0.5, y: y0 + barH * (100 - pace) / 100 - 0.5, width: barW + 1, height: 1).fill()
                }
            }
            var x: CGFloat = 0
            for sub in mainSorted { bar(sub, at: x); x += barW + gap }
            x += pad - gap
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
