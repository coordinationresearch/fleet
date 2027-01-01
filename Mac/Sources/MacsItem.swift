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

    /// Load per core's level: 0 plain, 1 amber from 2, 2 red from 4. The menu bar's tile and the popover
    /// row's both read it, so they can't disagree.
    static func loadLevel(_ perCore: Double?) -> Int { perCore.map { MacsReading.level($0, 2, 4) } ?? 0 }

    /// A tile's tint at a load level, in the menu bar and the popover's rows: nil when plain, `tilePlain` of the label color.
    static func tileTint(_ level: Int) -> (color: PlatformColor, alpha: CGFloat)? {
        level >= 2 ? (.barRed, 0.34) : level == 1 ? (.barAmber, 0.30) : nil
    }
    static let tilePlain: CGFloat = 0.09
    /// All Macs' tile while a build starts within a minute.
    static let tileQuick: (color: PlatformColor, alpha: CGFloat) = (.barGreen, 0.30)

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
/// The Macs menu bar item: All Macs as a large tile, then this Mac, every other Mac in hosts.json, rented ones too, and
/// the land servers as small tiles in two rows, in the popover's order (docs/plans/fleet-overview.md). The large tile has
/// how long a build waits to start, amber from 5 minutes and red from 15, over one bar of every core: busy in blue, and in
/// amber what's idle on a Mac that memory or disk closes to builds. A small tile has its load per core, turns amber from 2
/// and red from 4, as its row's does in the popover, gets a red outline while a health failure stops work there, and goes
/// grey with "–" when it doesn't answer. With an odd number of small tiles this Mac's is two rows tall, so no place is
/// empty, and has two bars on 0 to 100%: CPU in use (blue, amber from 75%, red from 90%) and memory in use (teal, red over
/// 80%, where heavy stops sending builds). Every state recolors a tile, so the item keeps its width. A click anywhere on
/// the item opens or closes the popover, which picks what to show. The public build has no All Macs:
/// this Mac takes the large tile, with the bars.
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

    /// The land servers' tile, always there so the item keeps its width; the public build has none.
    private var servers: Tile? {
        nil
    }

    /// The large tile; the public build has none.
    private var allMacs: AllMacs? {
        nil
    }

    private func observe() {
        withObservationTracking { show() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func show() {
        guard let button = item.button else { return }
        button.image = Self.image(store.reading, servers: servers, all: allMacs)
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
            guard m.reachable, let pc = m.per_core else { return "\(m.name): \(m.alone == true ? "no reading" : "doesn't answer")" + (m.error.map { " (\($0))" } ?? "") }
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

    /// Design points: the large tile, the gap after it, and the small tiles in two rows, 1.5 apart across and 1 down.
    nonisolated static let mainW: CGFloat = 24, gap: CGFloat = 3, cellW: CGFloat = 16, cellH: CGFloat = 9.5, spacing: CGFloat = 1.5
    nonisolated static let height: CGFloat = 22, tileH: CGFloat = 20
    /// The number's font, condensed with digits of one width: 12 pt on the large tile, 9 pt on the small ones, and 10.5 on
    /// this Mac's when it's two rows tall.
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
        /// Has this Mac's CPU and memory bars under its number.
        var bars = false
    }

    /// The large tile's All Macs: the wait, and the shares of every core that are busy, and idle on a closed Mac.
    struct AllMacs: Equatable {
        /// Seconds a build waits to start, nil when no build ran in the last 2 hours or it isn't known.
        var wait: Double?
        /// False while the wait's reading failed or is old: the tile is grey.
        var known = false
        var busy = 0.0, closed = 0.0
    }

    /// The tile's tint for a Mac: its load per core's level, by the same rule as its row's in the popover.
    nonisolated static func tint(_ m: MacsReading.Mac) -> Int {
        m.reachable ? MacsItem.loadLevel(m.per_core) : 0
    }


    /// Each machine's place in the item: this Mac, then the others in `macs` order and the land servers, across the top row
    /// and then the bottom one, the same order as the popover's rows. hosts.json lists the Macs most
    /// powerful first, rented ones last. With `beside`, All Macs has the large tile's place and every machine is a small
    /// tile, this Mac's two rows tall when their count is odd. Without it this Mac has the large tile, and one other
    /// machine takes the full height.
    nonisolated static func tiles(_ all: [MacsReading.Mac], servers: Tile? = nil, beside: Bool = false, now: Double = Date().timeIntervalSince1970) -> [Tile] {
        guard !all.isEmpty else { return [] }
        let macs = all.filter { $0.here == true } + all.filter { $0.here != true }
        var out = macs.map { Tile(key: $0.key, load: $0.reachable ? $0.per_core : nil, tint: tint($0), stopped: HealthAlert.corner($0, now: now)) }
        if let servers { out.append(servers) }
        var x = mainW + gap, first = 0
        if !beside {
            out[0].rect = NSRect(x: 0, y: 1, width: mainW, height: tileH)
            first = 1
        } else if out.count % 2 == 1 {
            out[0].rect = NSRect(x: x, y: 1, width: cellW, height: tileH)
            x += cellW + spacing
            first = 1
        }
        out[0].bars = first == 1
        let rest = out.count - first, across = (rest + 1) / 2
        for i in 0..<rest {
            out[first + i].rect = NSRect(x: x + CGFloat(i % across) * (cellW + spacing), y: rest > 1 && i < across ? 1 + tileH - cellH : 1,
                                         width: cellW, height: rest > 1 ? cellH : tileH)
        }
        return out
    }

    nonisolated static func width(_ tiles: [Tile]) -> CGFloat { tiles.map(\.rect.maxX).max() ?? mainW }

    static func image(_ r: MacsReading?, servers: Tile? = nil, all: AllMacs? = nil) -> NSImage {
        let tiles = Self.tiles(r?.macs ?? [], servers: servers, beside: all != nil)
        let main = tiles.first.flatMap { r?.mac($0.key) }
        func fill(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        func draw(_ n: NSAttributedString, _ x: CGFloat, _ middle: CGFloat, _ font: NSFont) {
            n.draw(at: NSPoint(x: x - n.size().width / 2, y: middle - font.capHeight / 2 + font.descender))
        }
        let track = NSColor.labelColor.withAlphaComponent(0.14)
        return NSImage.bar(NSSize(width: width(tiles), height: height)) { _ in
            let large = NSRect(x: 0, y: 1, width: mainW, height: tileH)
            if tiles.isEmpty {
                if all == nil { fill(large, NSColor.labelColor.withAlphaComponent(MacsItem.tilePlain), 3) }
                return true
            }
            for t in tiles {
                let off = t.load == nil, radius: CGFloat = t.rect.width == mainW ? 3 : t.bars ? 2.6 : 2.2
                let back: NSColor = off ? NSColor.tileOff
                    : MacsItem.tileTint(t.tint).map { $0.color.withAlphaComponent($0.alpha) } ?? NSColor.labelColor.withAlphaComponent(MacsItem.tilePlain)
                fill(t.rect, back, radius)
                if t.stopped {
                    NSColor.barRed.setStroke()
                    let edge = NSBezierPath(roundedRect: t.rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
                    edge.lineWidth = 1
                    edge.stroke()
                }
                let font = Self.font(t.rect.width == mainW ? 12 : t.bars ? 10.5 : 9)
                // The digits' middle: over the bars on this Mac's tile, the tile's own on the others.
                draw(NSAttributedString(string: off ? "–" : MacsItem.loadText(t.load),
                                        attributes: [.font: font, .foregroundColor: off ? NSColor.secondaryLabelColor : NSColor.labelColor]),
                     t.rect.midX, t.bars ? 14.6 : t.rect.midY, font)
            }
            guard let here = tiles.first, here.bars else { return true }
            let use = main.flatMap { r?.usage($0) } ?? (cpu: nil, mem: nil)
            let mem = use.mem.map { $0 > MacsItem.memRed ? NSColor.barRed : MacsItem.memColor } ?? MacsItem.memColor
            let cpuLevel = MacsItem.cpuLevel(use.cpu)
            let cpu = cpuLevel > 0 ? levelColor(cpuLevel) : MacsItem.cpuColor
            for (y, v, color) in [(5.6, use.cpu, cpu), (2.4, use.mem, mem)] {
                let bar = NSRect(x: here.rect.minX + 2, y: y, width: here.rect.width - 4, height: 2.4)
                fill(bar, track, bar.height / 2)
                if let v, v > 0 { fill(NSRect(x: bar.minX, y: y, width: max(1, bar.width * CGFloat(min(100, max(0, v))) / 100), height: 2.4), color, bar.height / 2) }
            }
            return true
        }
    }
}

#endif
