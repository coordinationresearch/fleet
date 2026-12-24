#if os(macOS)
import AppKit
import Observation
#endif
import Foundation

/// What the Macs item shares with the popover, on every platform: the graph's colors and length, hosts.json's colors,
/// and the load number's text.
enum MacsItem {
    static let cpuColor = PlatformColor.cpu
    static let gpuColor = PlatformColor.gpu
    static let memColor = PlatformColor.memory
    static let samples = 18
    /// Memory in use past this share is drawn red: heavy's memory gate closes a Mac with under a fifth of its RAM free.
    static let memRed: Double = 80
    /// CPU in use from these shares is drawn amber, then red, the marks the popover's Busy graph blends through.
    static let cpuAmber: Double = 75, cpuRed: Double = 90
    /// CPU in use's level: 0 plain, 1 amber, 2 red.
    static func cpuLevel(_ v: Double?) -> Int { v.map { MacsReading.level($0, cpuAmber, cpuRed) } ?? 0 }

    /// Load per core's level: 0 plain, 1 amber from 2, 2 red from 4. The tile's tint and the popover row's number both
    /// read it, so they can't disagree.
    static func loadLevel(_ perCore: Double?) -> Int { perCore.map { MacsReading.level($0, 2, 4) } ?? 0 }

    /// hosts.json's named colors (green, teal, …) or #rrggbb, grey for anything else.
    static func hostColor(_ name: String?) -> PlatformColor { .named(name) }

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
/// The Macs menu bar item: this Mac as a large tile, then every other Mac in hosts.json, rented ones too, and the land
/// servers as small tiles in two rows, in the popover's order. Every tile has the load per core. This Mac's has two bars
/// under it on 0 to 100%: CPU in use (blue, amber from 75%, red from 90%) and memory in use (teal, red over 80%, where
/// heavy stops sending builds). A tile turns amber from 2 per core and red from 4, as the number does in the popover,
/// gets a red outline while a health failure stops work there, and goes grey with "–" when it doesn't answer. Builds
/// waiting show in the popover only. Every state recolors a tile, so the item keeps its width.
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

    /// The machine whose tile the pointer just clicked, nil for a press with no pointer on the item (VoiceOver, a shortcut).
    /// It reads the pointer itself: on macOS 27 a status item's click event is always at the item's center (docs/facts.md).
    var clickedKey: String? {
        guard let button, let window = button.window, [.leftMouseDown, .leftMouseUp].contains(NSApp.currentEvent?.type),
              window.frame.insetBy(dx: 0, dy: -1).contains(NSEvent.mouseLocation) else { return nil }
        return key(at: button.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
    }

    /// The machine under a click in the button's coordinates: a Mac's key, or `landKey`.
    private func key(at p: NSPoint) -> String? {
        guard let button, let macs = store.reading?.macs, let image = button.image else { return nil }
        let x = p.x - (button.bounds.width - image.size.width) / 2, y = p.y - (button.bounds.height - image.size.height) / 2
        return Self.key(at: NSPoint(x: x / NSImage.barScale, y: (button.isFlipped ? image.size.height - y : y) / NSImage.barScale),
                        in: Self.tiles(macs, servers: servers))
    }

    /// The land servers' tile, always there so the item keeps its width; the public build has none.
    private var servers: Tile? {
        nil
    }

    private func observe() {
        withObservationTracking { show() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func show() {
        guard let button = item.button else { return }
        button.image = Self.image(store.reading, servers: servers)
        button.imagePosition = .imageOnly
        var words = Self.tooltip(store.reading)
        button.toolTip = words ?? store.problem ?? "Loading"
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

    nonisolated static func levelColor(_ level: Int) -> NSColor { level >= 2 ? .barRed : level == 1 ? .barAmber : .labelColor }

    /// Design points: this Mac's tile, the gap after it, and the small tiles in two rows, 1.5 apart across and 1 down.
    nonisolated static let mainW: CGFloat = 24, gap: CGFloat = 3, cellW: CGFloat = 16, cellH: CGFloat = 9.5, spacing: CGFloat = 1.5
    nonisolated static let height: CGFloat = 22, tileH: CGFloat = 20
    /// The number's font, condensed with digits of one width: 12 pt on this Mac's tile, 9 pt on the others.
    nonisolated static func font(_ size: CGFloat) -> NSFont {
        let f = NSFont.systemFont(ofSize: size, weight: .bold, width: .condensed)
        let d = f.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                        NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: d, size: size) ?? .monospacedDigitSystemFont(ofSize: size, weight: .bold)
    }

    struct Tile {
        var key: String
        /// Load per core, nil when the machine doesn't answer: the tile is grey with "–".
        var load: Double?
        /// The tile's tint, its load's level: 0 none, 1 amber, 2 red.
        var tint = 0
        /// A failure stops work there: the tile gets a red outline.
        var stopped = false
        var rect = NSRect.zero
    }

    /// The tile's tint for a Mac: its load per core's level, by the same rule as its row's number in the popover.
    nonisolated static func tint(_ m: MacsReading.Mac) -> Int {
        m.reachable ? MacsItem.loadLevel(m.per_core) : 0
    }


    /// Each machine's place in the item: this Mac at the left, then the others in `macs` order and the land servers,
    /// across the top row and then the bottom one, the same order as the popover's rows. hosts.json
    /// lists the Macs most powerful first, rented ones last. One other machine takes the full height.
    nonisolated static func tiles(_ all: [MacsReading.Mac], servers: Tile? = nil, now: Double = Date().timeIntervalSince1970) -> [Tile] {
        guard !all.isEmpty else { return [] }
        let macs = all.filter { $0.here == true } + all.filter { $0.here != true }
        var out = macs.map { Tile(key: $0.key, load: $0.reachable ? $0.per_core : nil, tint: tint($0), stopped: HealthAlert.corner($0, now: now)) }
        if let servers { out.append(servers) }
        out[0].rect = NSRect(x: 0, y: 1, width: mainW, height: tileH)
        let others = out.count - 1, across = (others + 1) / 2
        for i in 0..<others {
            out[i + 1].rect = NSRect(x: mainW + gap + CGFloat(i % across) * (cellW + spacing), y: others > 1 && i < across ? 1 + tileH - cellH : 1,
                                     width: cellW, height: others > 1 ? cellH : tileH)
        }
        return out
    }

    /// The tile at a point, in design points from the item's bottom left. Half the gap beside a tile is part of it, and so
    /// is the menu bar above the top row and below the bottom one, up to the screen's edge. Nil in an empty place.
    nonisolated static func key(at p: NSPoint, in tiles: [Tile]) -> String? {
        let middle = 1 + tileH / 2
        return tiles.first { t in
            p.x >= t.rect.minX - spacing / 2 && p.x < t.rect.maxX + spacing / 2
                && (t.rect.height == tileH || (t.rect.midY > middle) == (p.y >= middle))
        }?.key
    }

    nonisolated static func width(_ tiles: [Tile]) -> CGFloat { tiles.map(\.rect.maxX).max() ?? mainW }

    static func image(_ r: MacsReading?, servers: Tile? = nil) -> NSImage {
        let tiles = Self.tiles(r?.macs ?? [], servers: servers)
        let main = tiles.first.flatMap { r?.mac($0.key) }
        func fill(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        return NSImage.bar(NSSize(width: width(tiles), height: height)) { _ in
            if tiles.isEmpty {
                fill(NSRect(x: 0, y: 1, width: mainW, height: tileH), NSColor.labelColor.withAlphaComponent(0.09), 3)
                return true
            }
            for (i, t) in tiles.enumerated() {
                let off = t.load == nil, radius: CGFloat = i == 0 ? 3 : 2.2
                let back: NSColor = off ? NSColor.tileOff
                    : t.tint == 2 ? NSColor.barRed.withAlphaComponent(0.34)
                    : t.tint == 1 ? NSColor.barAmber.withAlphaComponent(0.30) : NSColor.labelColor.withAlphaComponent(0.09)
                fill(t.rect, back, radius)
                if t.stopped {
                    NSColor.barRed.setStroke()
                    let edge = NSBezierPath(roundedRect: t.rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
                    edge.lineWidth = 1
                    edge.stroke()
                }
                let font = Self.font(i == 0 ? 12 : 9)
                let n = NSAttributedString(string: off ? "–" : MacsItem.loadText(t.load),
                                           attributes: [.font: font, .foregroundColor: off ? NSColor.secondaryLabelColor : NSColor.labelColor])
                // The digits' middle: over the bars on this Mac's tile, the tile's own on the others.
                let middle = i == 0 ? 14.6 : t.rect.midY
                n.draw(at: NSPoint(x: t.rect.midX - n.size().width / 2, y: middle - font.capHeight / 2 + font.descender))
            }
            let use = main.flatMap { r?.usage($0) } ?? (cpu: nil, mem: nil)
            let mem = use.mem.map { $0 > MacsItem.memRed ? NSColor.barRed : MacsItem.memColor } ?? MacsItem.memColor
            let cpuLevel = MacsItem.cpuLevel(use.cpu)
            let cpu = cpuLevel > 0 ? levelColor(cpuLevel) : MacsItem.cpuColor
            for (y, v, color) in [(5.6, use.cpu, cpu), (2.4, use.mem, mem)] {
                let bar = NSRect(x: 2, y: y, width: mainW - 4, height: 2.4)
                fill(bar, NSColor.labelColor.withAlphaComponent(0.14), 1)
                if let v, v > 0 { fill(NSRect(x: bar.minX, y: y, width: max(1, bar.width * CGFloat(min(100, max(0, v))) / 100), height: 2.4), color, 1) }
            }
            return true
        }
    }
}
#endif
