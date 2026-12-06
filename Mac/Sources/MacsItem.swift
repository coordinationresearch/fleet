import AppKit
import Observation

/// The Macs menu bar item: one small graph per hosts.json Mac, this Mac leftmost, then the others in `macs` order. Each
/// graph is the last 3 minutes' CPU as a fill, with GPU and memory as lines. Beside it, load per core over available memory in GB. The graph's background turns amber or red with load, and
/// the whole graph goes grey when the Mac doesn't answer. Badges follow the numbers only while they're true:
/// throttling or drawing more than the adapter gives. A drive sits in the graph's bottom left corner while disk
/// guard can't get back to its floor, and a red top-left corner while a health check fails in a way that stops work there.
@MainActor
final class MacsItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: MacsStore

    init(store: MacsStore, target: AnyObject, action: Selector) {
        self.store = store
        item.button?.target = target
        item.button?.action = action
        observe()
    }

    var button: NSStatusBarButton? { item.button }

    /// The Mac under a click at x in the button's coordinates.
    func key(at x: CGFloat) -> String? {
        guard let button, let macs = store.reading?.macs, let image = button.image else { return nil }
        let inset = (button.bounds.width - image.size.width) / 2
        return Self.columns(macs).first { $0.x.contains((x - inset) / NSImage.barScale) }?.key
    }

    private func observe() {
        withObservationTracking { show() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func show() {
        guard let button = item.button else { return }
        button.image = Self.image(store.reading)
        button.imagePosition = .imageOnly
        button.toolTip = Self.tooltip(store.reading) ?? store.problem ?? "Loading"
        button.setAccessibilityLabel(button.toolTip)
        // The text reads to VoiceOver only: a hover tooltip on the menu bar got in the way.
        button.toolTip = nil
    }

    static func tooltip(_ r: MacsReading?) -> String? {
        guard let r, !r.macs.isEmpty else { return nil }
        return r.macs.map { m in
            guard m.reachable, let pc = m.per_core else { return "\(m.name): doesn't answer" + (m.error.map { " (\($0))" } ?? "") }
            var s = "\(m.name): \(m.status), \(String(format: "%.1f", pc)) per core"
            if let f = m.free_gb { s += String(format: ", %.0f GB available", f) }
            if let b = m.badge { s += ", \(b)" }
            if DiskAlert.badge(m, now: Date().timeIntervalSince1970) != nil, let g = m.disk_guard?.free_gib {
                s += String(format: ", %.0f GB disk free after cleanup", g)
            }
            let now = Date().timeIntervalSince1970
            if HealthAlert.corner(m, now: now) {
                s += ", failing " + HealthAlert.failing(m, now: now).filter(HealthAlert.stopping).map(\.name).joined(separator: ", ")
            }
            return s
        }.joined(separator: "\n")
    }

    nonisolated static let cpuColor = NSColor(srgbRed: 77 / 255, green: 160 / 255, blue: 255 / 255, alpha: 1)
    nonisolated static let gpuColor = NSColor(srgbRed: 48 / 255, green: 192 / 255, blue: 80 / 255, alpha: 1)
    nonisolated static let memColor = NSColor(srgbRed: 240 / 255, green: 160 / 255, blue: 48 / 255, alpha: 1)
    nonisolated static let samples = 18

    nonisolated static func levelColor(_ level: Int) -> NSColor { level >= 2 ? .systemRed : level == 1 ? .barAmber : .labelColor }

    /// hosts.json's named colors (green, teal, …) or #rrggbb, grey for anything else.
    nonisolated static func hostColor(_ name: String?) -> NSColor {
        switch name?.lowercased() ?? "" {
        case "green": return .systemGreen
        case "teal": return .systemTeal
        case "blue": return .systemBlue
        case "indigo": return .systemIndigo
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "mint": return .systemMint
        case "cyan": return .systemCyan
        case "brown": return .systemBrown
        case let s where s.hasPrefix("#") && s.count == 7:
            guard let v = Int(s.dropFirst(), radix: 16) else { return .systemGray }
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        default: return .systemGray
        }
    }

    /// This Mac's graph; the other Macs' bars take 11 pt, so the Mac in front of the user stands out
    ///.
    nonisolated static let graphW: CGFloat = 26, otherGraphW: CGFloat = 11, gap: CGFloat = 1, spacing: CGFloat = 3, height: CGFloat = 22
    nonisolated(unsafe) static let font: NSFont = {
        let f = NSFont.systemFont(ofSize: 9, weight: .bold, width: .condensed)
        let d = f.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                        NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: d, size: 9) ?? .monospacedDigitSystemFont(ofSize: 9, weight: .bold)
    }()
    /// The number column fits "8.8" and "88" in every Mac, so the item doesn't shift as numbers change.
    nonisolated static let numberW: CGFloat = ["8.8", "88"].map { ceil(NSAttributedString(string: $0, attributes: [.font: font]).size().width) }.max()!
    nonisolated static let badgeW: CGFloat = 9

    /// The load per core as the top number: one decimal under 10.
    nonisolated static func loadText(_ pc: Double?) -> String {
        guard let pc else { return "--" }
        return pc < 9.95 ? String(format: "%.1f", pc) : String(format: "%.0f", pc)
    }

    nonisolated static func freeText(_ gb: Double?) -> String { gb.map { "\(Int($0.rounded()))" } ?? "--" }

    struct Column {
        var key: String
        var mac: MacsReading.Mac
        var top: NSAttributedString
        var bottom: NSAttributedString
        var numW: CGFloat
        var graphW: CGFloat = MacsItemController.graphW
        var x: Range<CGFloat>
        var badges: [NSImage] = []
        /// The drive's level while disk guard is under its floor after cleanup.
        var drive: Int?
        /// A red corner while a health check fails in a way that stops work on that Mac.
        var sick = false
    }

    /// The badge after a Mac's numbers: throttling or adapter.
    nonisolated static func badges(_ m: MacsReading.Mac) -> [NSImage] {
        guard m.reachable else { return [] }
        let critical = MacsReading.thermalLevel(m.readings?.sensors?.thermal) >= 2
        return [m.badge.flatMap { badgeImage($0, critical: critical) }].compactMap { $0 }
    }

    /// Each Mac's place in the item, left to right: this one first, then the others in `macs` order, the same order as
    /// the popover's rows. hosts.json lists the Macs most powerful first.
    nonisolated static func columns(_ all: [MacsReading.Mac], now: Double = Date().timeIntervalSince1970) -> [Column] {
        let macs = all.filter { $0.here == true } + all.filter { $0.here != true }
        var x: CGFloat = 0
        return macs.enumerated().map { i, m in
            let off = !m.reachable
            func text(_ s: String, _ level: Int) -> NSAttributedString {
                NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: off ? NSColor.secondaryLabelColor : levelColor(level)])
            }
            let top = text(loadText(m.per_core), m.loadLevel)
            let bottom = text(freeText(m.free_gb), m.freeLevel)
            let numW = max(numberW, ceil(max(top.size().width, bottom.size().width)))
            // The other Macs' bars fill their whole height, so the low-disk drive goes after the numbers there instead.
            let here = m.here == true, drive = m.reachable ? DiskAlert.badge(m, now: now) : nil
            let icons = badges(m) + (here ? [] : [drive.flatMap(driveImage)].compactMap { $0 })
            let gw = here ? graphW : otherGraphW
            let w = gw + gap + numW + (icons.isEmpty ? 0 : badgeW)
            let start = x
            x += w + (i == macs.count - 1 ? 0 : spacing)
            return Column(key: m.key, mac: m, top: top, bottom: bottom, numW: numW, graphW: gw, x: start..<(start + w), badges: icons,
                          drive: here ? drive : nil, sick: HealthAlert.corner(m, now: now))
        }
    }

    nonisolated static func width(_ macs: [MacsReading.Mac]) -> CGFloat { columns(macs).last?.x.upperBound ?? graphW }

    static func image(_ r: MacsReading?) -> NSImage {
        let h = height
        let cols = columns(r?.macs ?? [])
        let gy: CGFloat = 3, gh: CGFloat = 16
        return NSImage.bar(NSSize(width: width(r?.macs ?? []), height: h)) { _ in
            if cols.isEmpty {
                NSColor.labelColor.withAlphaComponent(0.12).setFill()
                NSBezierPath(roundedRect: NSRect(x: 0, y: gy, width: graphW, height: gh), xRadius: 2, yRadius: 2).fill()
                return true
            }
            for c in cols {
                let m = c.mac, off = !m.reachable, x0 = c.x.lowerBound, graphW = c.graphW
                let lvl = off ? 0 : m.loadLevel
                let bg: NSColor = off ? NSColor.gray.withAlphaComponent(0.18)
                    : lvl == 0 ? NSColor.labelColor.withAlphaComponent(0.12) : levelColor(lvl).withAlphaComponent(0.22)
                bg.setFill()
                NSBezierPath(roundedRect: NSRect(x: x0, y: gy, width: graphW, height: gh), xRadius: 2, yRadius: 2).fill()

                let cpu = r?.series(m.key, 1) ?? [], gpu = r?.series(m.key, 2) ?? [], mem = r?.series(m.key, 3) ?? []
                func path(_ values: [Double], closed: Bool) -> NSBezierPath {
                    let p = NSBezierPath()
                    let vs = values.count == 1 ? [values[0], values[0]] : Array(values.suffix(samples))
                    let step = (graphW - 1) / CGFloat(samples - 1)
                    let pts = vs.enumerated().map { i, v in
                        NSPoint(x: x0 + graphW - 0.5 - CGFloat(vs.count - 1 - i) * step, y: gy + CGFloat(min(100, max(0, v))) / 100 * gh)
                    }
                    guard let first = pts.first, let last = pts.last else { return p }
                    if closed { p.move(to: NSPoint(x: first.x, y: gy)); p.line(to: first) } else { p.move(to: first) }
                    pts.dropFirst().forEach { p.line(to: $0) }
                    if closed { p.line(to: NSPoint(x: last.x, y: gy)); p.close() }
                    return p
                }
                if m.here != true {
                    // The other Macs show three bars of the latest CPU, GPU and memory, which read at 11 pt where a 17 pt graph didn't
                    //.
                    let barW: CGFloat = 2.5, barGap = (graphW - 2 - 3 * barW) / 2
                    for (i, (values, color)) in [(cpu, cpuColor), (gpu, gpuColor), (mem, memColor)].enumerated() {
                        guard let v = values.last else { continue }
                        let bh = max(1, CGFloat(min(100, max(0, v))) / 100 * gh)
                        (off ? NSColor.gray : color).setFill()
                        NSBezierPath(rect: NSRect(x: x0 + 1 + CGFloat(i) * (barW + barGap), y: gy, width: barW, height: bh)).fill()
                    }
                } else if !cpu.isEmpty {
                    (off ? NSColor.gray : cpuColor).withAlphaComponent(off ? 0.3 : 0.8).setFill()
                    path(cpu, closed: true).fill()
                }
                // A halo in the menu bar's own color keeps each line readable over the CPU fill and an amber background.
                for (values, color) in [(gpu, gpuColor), (mem, memColor)] where m.here == true && !values.isEmpty {
                    let p = path(values, closed: false)
                    p.lineJoinStyle = .round
                    if !off { NSColor.textBackgroundColor.withAlphaComponent(0.85).setStroke(); p.lineWidth = 2.75; p.stroke() }
                    (off ? NSColor.gray : color).setStroke()
                    p.lineWidth = 1.5
                    p.stroke()
                }
                if let level = c.drive, let icon = driveImage(level) {
                    let plate = NSRect(x: x0 + 1, y: gy + 1, width: 9, height: 8)
                    NSColor.textBackgroundColor.withAlphaComponent(0.85).setFill()
                    NSBezierPath(roundedRect: plate, xRadius: 1.5, yRadius: 1.5).fill()
                    icon.draw(in: fit(icon, in: plate.insetBy(dx: 1, dy: 1)))
                }
                if c.sick {
                    let p = NSBezierPath()
                    p.move(to: NSPoint(x: x0, y: gy + gh)); p.line(to: NSPoint(x: x0 + 7, y: gy + gh)); p.line(to: NSPoint(x: x0, y: gy + gh - 7)); p.close()
                    NSColor.systemRed.setFill()
                    p.fill()
                }
                let nx = x0 + graphW + gap
                c.top.draw(at: NSPoint(x: nx + c.numW - c.top.size().width, y: h / 2 - 0.5))
                c.bottom.draw(at: NSPoint(x: nx + c.numW - c.bottom.size().width, y: h / 2 - c.bottom.size().height + 0.5))
                // One badge sits centered; two stack, one beside each number, in a single column.
                let bx = nx + c.numW + 1
                let slots = c.badges.count == 1 ? [NSRect(x: bx, y: (h - 9) / 2, width: 8, height: 9)]
                    : [NSRect(x: bx, y: h / 2 + 0.5, width: 8, height: 8), NSRect(x: bx, y: h / 2 - 8.5, width: 8, height: 8)]
                for (icon, slot) in zip(c.badges, slots) { icon.draw(in: fit(icon, in: slot)) }
            }
            return true
        }
    }

    /// The largest rect with the icon's own aspect ratio, centered in `box`, so a narrow symbol isn't stretched to fill it.
    nonisolated static func fit(_ icon: NSImage, in box: NSRect) -> NSRect {
        let sz = icon.size
        guard sz.width > 0, sz.height > 0 else { return box }
        let k = min(box.width / sz.width, box.height / sz.height)
        let w = sz.width * k, hh = sz.height * k
        return NSRect(x: box.midX - w / 2, y: box.midY - hh / 2, width: w, height: hh)
    }

    /// A thermometer while throttling, amber at macOS's serious thermal pressure and red at critical, and a bolt in
    /// amber while drawing more than the adapter gives.
    nonisolated static func badgeImage(_ badge: String, critical: Bool = false) -> NSImage? {
        let throttling = badge == "throttling"
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(.init(paletteColors: [throttling && critical ? .systemRed : .systemOrange]))
        return NSImage(systemSymbolName: throttling ? "thermometer.high" : "bolt.fill", accessibilityDescription: badge)?
            .withSymbolConfiguration(config)
    }

    /// A drive in amber while disk guard is still under its floor after cleanup, red under 40 GiB free.
    nonisolated static func driveImage(_ level: Int) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(.init(paletteColors: [level >= 2 ? .systemRed : .systemOrange]))
        return NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: "disk low")?.withSymbolConfiguration(config)
    }
}

extension Host {
    /// hosts.json's color for this Mac, as the Macs item draws it.
    var nsColor: NSColor { MacsItemController.hostColor(color) }
}
