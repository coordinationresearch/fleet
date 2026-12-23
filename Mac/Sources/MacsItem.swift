#if os(macOS)
import AppKit
import Observation
#endif
import Foundation

/// What the Macs item shares with the popover, on every platform: the graph's colors and length, hosts.json's colors,
/// and the load number's text.
enum MacsItem {
    static let cpuColor = PlatformColor(srgbRed: 77 / 255, green: 160 / 255, blue: 255 / 255, alpha: 1)
    static let gpuColor = PlatformColor(srgbRed: 48 / 255, green: 192 / 255, blue: 80 / 255, alpha: 1)
    /// Teal, so orange and red on a bar always mean a warning.
    static let memColor = PlatformColor.systemTeal
    static let samples = 18
    /// Memory in use past this share is drawn red: heavy's memory gate closes a Mac with under a fifth of its RAM free.
    static let memRed: Double = 80
    /// CPU in use from these shares is drawn amber, then red, the marks the popover's Busy graph blends through.
    static let cpuAmber: Double = 75, cpuRed: Double = 90
    /// CPU in use's level: 0 plain, 1 amber, 2 red.
    static func cpuLevel(_ v: Double?) -> Int { v.map { MacsReading.level($0, cpuAmber, cpuRed) } ?? 0 }

    /// hosts.json's named colors (green, teal, …) or #rrggbb, grey for anything else.
    static func hostColor(_ name: String?) -> PlatformColor {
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
            return PlatformColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        default: return .systemGray
        }
    }

    /// The load per core as the top number: one decimal under 10.
    static func loadText(_ pc: Double?) -> String {
        guard let pc else { return "--" }
        return pc < 9.95 ? String(format: "%.1f", pc) : String(format: "%.0f", pc)
    }

    /// The graph's corner: the worst of a Mac's warnings, 0 none, 1 amber, 2 red. Its health mark, low disk, throttling
    /// (red at critical thermal pressure), and drawing more than the adapter gives.
    static func flag(_ m: MacsReading.Mac, now: Double) -> Int {
        guard m.reachable else { return 0 }
        let health = HealthAlert.corner(m, now: now) ? 2 : HealthAlert.failing(m, now: now).isEmpty ? 0 : 1
        let thermal = m.badge == "throttling" ? (MacsReading.thermalLevel(m.readings?.sensors?.thermal) >= 2 ? 2 : 1) : 0
        let adapter = m.badge == "over adapter" ? 1 : 0
        return max(health, DiskAlert.badge(m, now: now) ?? 0, thermal, adapter)
    }
}

extension Host {
    /// hosts.json's color for this Mac, as the Macs item draws it.
    var nsColor: PlatformColor { MacsItem.hostColor(color) }
}

#if os(macOS)
/// The Macs menu bar item: one 19 pt tile per Mac in hosts.json, rented ones too, this Mac leftmost, then the others in
/// `macs` order, as the popover's rows. Each tile has the load per core over two bars on 0 to 100%: CPU in use (blue,
/// amber from 75%, red from 90%) and memory in use (teal, red over 80%, where heavy stops sending builds). The tile
/// turns amber while builds wait on that Mac and red while a health failure stops work there, and goes grey with "–"
/// when the Mac doesn't answer. Every state recolors the tile, so the item keeps its width.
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
        let now = Date().timeIntervalSince1970
        return r.macs.map { m in
            guard m.reachable, let pc = m.per_core else { return "\(m.name): doesn't answer" + (m.error.map { " (\($0))" } ?? "") }
            let use = r.usage(m)
            var s = "\(m.name): \(String(format: "%.1f", pc)) per core"
            if let c = use.cpu { s += String(format: ", %.0f%% CPU", c) }
            if let u = use.mem { s += String(format: ", %.0f%% memory", u) }
            if let b = m.builds { s += ", " + b.words }
            if let w = m.waiting, w > 0 { s += ", \(w) waiting" }
            if HealthAlert.corner(m, now: now) {
                s += ", failing " + HealthAlert.failing(m, now: now).filter(HealthAlert.stopping).map(\.name).joined(separator: ", ")
            }
            return s
        }.joined(separator: "\n")
    }

    nonisolated static func levelColor(_ level: Int) -> NSColor { level >= 2 ? .systemRed : level == 1 ? .barAmber : .labelColor }

    nonisolated static let tileW: CGFloat = 19, spacing: CGFloat = 2, height: CGFloat = 22
    nonisolated(unsafe) static let font: NSFont = {
        let f = NSFont.systemFont(ofSize: 10, weight: .bold, width: .condensed)
        let d = f.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                        NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: d, size: 10) ?? .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
    }()

    struct Column {
        var key: String
        var mac: MacsReading.Mac
        var x: Range<CGFloat>
        /// The tile's tint: 0 none, 1 amber (builds wait there), 2 red (a failure stops work there).
        var tint = 0
    }

    /// The tile's tint for a Mac: red while a fresh health failure stops work there, amber while builds wait on it.
    nonisolated static func tint(_ m: MacsReading.Mac, now: Double) -> Int {
        guard m.reachable else { return 0 }
        if HealthAlert.corner(m, now: now) { return 2 }
        return (m.waiting ?? 0) > 0 ? 1 : 0
    }

    /// Each Mac's place in the item, left to right: this one first, then the others in `macs` order, the same order as
    /// the popover's rows. hosts.json lists the Macs most powerful first, rented ones last.
    nonisolated static func columns(_ all: [MacsReading.Mac], now: Double = Date().timeIntervalSince1970) -> [Column] {
        let macs = all.filter { $0.here == true } + all.filter { $0.here != true }
        return macs.enumerated().map { i, m in
            let x = CGFloat(i) * (tileW + spacing)
            return Column(key: m.key, mac: m, x: x..<(x + tileW), tint: tint(m, now: now))
        }
    }

    nonisolated static func width(_ macs: [MacsReading.Mac]) -> CGFloat { columns(macs).last?.x.upperBound ?? tileW }

    static func image(_ r: MacsReading?) -> NSImage {
        let cols = columns(r?.macs ?? [])
        func fill(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        return NSImage.bar(NSSize(width: width(r?.macs ?? []), height: height)) { _ in
            if cols.isEmpty {
                fill(NSRect(x: 0, y: 1, width: tileW, height: 20), NSColor.labelColor.withAlphaComponent(0.09), 3)
                return true
            }
            for c in cols {
                let m = c.mac, off = !m.reachable, x = c.x.lowerBound
                let back: NSColor = off ? NSColor.gray.withAlphaComponent(0.18)
                    : c.tint == 2 ? NSColor.systemRed.withAlphaComponent(0.34)
                    : c.tint == 1 ? NSColor.barAmber.withAlphaComponent(0.30) : NSColor.labelColor.withAlphaComponent(0.09)
                fill(NSRect(x: x, y: 1, width: tileW, height: 20), back, 3)
                let n = NSAttributedString(string: off ? "–" : MacsItem.loadText(m.per_core),
                                           attributes: [.font: font, .foregroundColor: off ? NSColor.secondaryLabelColor : NSColor.labelColor])
                n.draw(at: NSPoint(x: x + (tileW - n.size().width) / 2, y: 8.6))
                let use = r?.usage(m) ?? (cpu: nil, mem: nil)
                let mem = use.mem.map { $0 > MacsItem.memRed ? NSColor.systemRed : MacsItem.memColor } ?? MacsItem.memColor
                let cpuLevel = MacsItem.cpuLevel(use.cpu)
                let cpu = cpuLevel > 0 ? levelColor(cpuLevel) : MacsItem.cpuColor
                for (y, v, color) in [(5.6, use.cpu, cpu), (2.4, use.mem, mem)] {
                    let bar = NSRect(x: x + 2, y: y, width: tileW - 4, height: 2.4)
                    fill(bar, NSColor.labelColor.withAlphaComponent(0.14), 1)
                    if let v, v > 0 { fill(NSRect(x: bar.minX, y: y, width: max(1, bar.width * CGFloat(min(100, max(0, v))) / 100), height: 2.4), color, 1) }
                }
            }
            return true
        }
    }
}
#endif
