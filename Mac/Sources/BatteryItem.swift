#if os(macOS)
import AppKit
import Observation
#endif
import Foundation

/// What the Battery item shares with the popover, on every platform.
enum BatteryItem {
    /// Red under 10 minutes or 10%, amber under 30 minutes or 20%, and amber when the limit isn't holding.
    /// Draining on the charger isn't amber: its orange bolt says it.
    static func level(_ r: BatteryReading, minutes: Double?, limit: LimitState = .none) -> Int {
        if case .notHolding = limit { return 1 }
        if limit.keeping != nil { return 0 }
        guard r.discharging else { return 0 }
        if (minutes.map { $0 < 10 } ?? false) || r.pct <= 10 { return 2 }
        if (minutes.map { $0 < 30 } ?? false) || r.pct <= 20 { return 1 }
        return 0
    }
}

#if os(macOS)
/// The Battery menu bar item, for the Mac Fleet runs on. On the charger and not charging it's a
/// battery icon. Charging adds a bolt, the percent, and time to full. On battery it's the percent
/// over time left. Draining on the charger adds an orange bolt, with the numbers in the label color. Against the charge
/// limit (ChargeLimit): holding at it or coming down to it on the charger is the plain icon with a tick at the limit
///, and a limit that isn't holding (LimitState.notHolding)
/// is the percent in amber with "lim" and an orange bolt. On the charger at under 140 W (BatteryReading.shortW) the bolt
/// is amber, in the icon and beside the percent. macOS charging past the limit to recalibrate (LimitState.calibrating)
/// draws as plain charging. In a battery saver mode (Saver.swift) the item sits on a
/// rounded fill (SaverFill): yellow for Out, Apple's Low Power color, and blue for Check-in. The fill takes the
/// padding macOS puts around the image, so the item's width doesn't change (the user, 2026-12-05: "we're already very
/// low on width in the top bar"). Otherwise color in the item means warnings only.
/// Its autosave name keeps it wherever the user ⌘-drags it.
@MainActor
final class BatteryItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: BatteryStore

    init(store: BatteryStore, target: AnyObject, action: Selector) {
        self.store = store
        item.autosaveName = "battery"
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
        let r = store.reading
        let left = store.minutesLeft?.minutes, toFull = store.minutesToFull?.minutes
        let limit = store.limitState
        let saver = store.saver?.mode
        let image = Self.image(r, minutes: r?.state == .charging ? toFull : left, limit: limit, saver: saver)
        button.image = image
        button.imagePosition = .imageOnly
        // The fill already holds macOS's padding, so the item is exactly the image's width.
        item.length = SaverFill.on(saver) ? image.size.width : NSStatusItem.variableLength
        defer {
            if let line = SaverMark.tooltip(store.saver) { button.toolTip = (button.toolTip ?? "") + " " + line }
            button.setAccessibilityLabel(button.toolTip)
            // The text reads to VoiceOver only: a hover tooltip on the menu bar got in the way.
            button.toolTip = nil
        }
        guard let r else { button.toolTip = "Reading the battery"; return }
        let draw = "drawing \(Int(r.drawW.rounded())) W" + (r.adapter.map { " of the \(Int($0.watts)) W adapter" } ?? "")
            + (r.shortW.map { _ in ", short of \(Int(BatteryReading.fullW)) W" } ?? "")
            + (r.unusedW.map { ", a \(Int($0)) W adapter plugged in and unused" } ?? "")
        switch (limit, r.state) {
        case (.holding(let l), _): button.toolTip = "Held at the \(l)% charge limit, \(r.pct)% now, \(draw)."
        case (.settling(let l), _): button.toolTip = "\(l)% limit, \(r.pct)% now, coming down on the charger, \(draw)."
        case (.notHolding(let l), .charging): button.toolTip = "Charge limit not holding: charging at \(r.pct)% past the \(l)% limit, \(draw)."
        case (.notHolding(let l), _): button.toolTip = "Charge limit not holding: \(r.pct)% for an hour on the charger, over the \(l)% limit, \(draw)."
        case (.calibrating, .draining):
            button.toolTip = "\(r.pct)%, draining on the charger, so macOS's charge to full to recalibrate waits"
                + (left.map { ", \(BatteryMath.words($0)) left" } ?? "") + ", \(draw)."
        case (.calibrating(let l), _): button.toolTip = "\(r.pct)%, macOS charging to full to recalibrate the battery, then back to the \(l)% limit"
            + (toFull.map { ", full in \(BatteryMath.words($0))" } ?? "") + ", \(draw)."
        default: break
        }
        if limit != .none { return }
        switch r.state {
        case .ac: button.toolTip = "\(r.pct)%, on the charger, \(draw)."
        case .charging where r.toppingOff: button.toolTip = "100%, topping off the last few percent" + (toFull.map { ", done in \(BatteryMath.words($0))" } ?? "") + ", \(draw)."
        case .charging: button.toolTip = "\(r.pct)%, charging" + (toFull.map { ", full in \(BatteryMath.words($0))" } ?? "") + ", \(draw)."
        case .battery: button.toolTip = "\(r.pct)% on battery" + (left.map { ", \(BatteryMath.words($0)) left" } ?? "") + ", \(draw)."
        case .draining: button.toolTip = "\(r.pct)%, draining on the charger" + (left.map { ", \(BatteryMath.words($0)) left" } ?? "") + ", \(draw)."
        }
    }

    /// The item's image. `saver` is saver's mode ("off", "out", "check-in"); Out and Check-in draw it on SaverFill.
    static func image(_ r: BatteryReading?, minutes: Double?, limit: LimitState = .none, saver: String? = nil) -> NSImage {
        let lvl = r.map { BatteryItem.level($0, minutes: minutes, limit: limit) } ?? 0
        let img = base(r, minutes: minutes, limit: limit, over: SaverFill.ink(saver, level: lvl))
        guard let fill = SaverFill.fill(saver, level: lvl) else { return img }
        return SaverFill.filled(img, fill)
    }

    /// The numbers' color: the warning color at level 1 or 2, else the label color.
    static func ink(_ level: Int) -> NSColor {
        level == 0 ? .labelColor : MacsItemController.levelColor(level)
    }

    /// The icon's fill: red at 10% or under, else the label color.
    static func iconFill(pct: Int) -> NSColor {
        pct <= 10 ? .systemRed : .labelColor
    }

    /// The image without a saver fill. `over` is the one ink for everything when it sits on a fill.
    static func base(_ r: BatteryReading?, minutes: Double?, limit: LimitState = .none, over: NSColor? = nil) -> NSImage {
        let h: CGFloat = 22
        let short = r?.shortW != nil
        if let l = limit.keeping { return icon(pct: r?.pct, height: h, over: over, limit: l, short: short) }
        let held = { if case .notHolding = limit { return true } else { return false } }()
        guard let r, held || (r.state != .ac && !r.toppingOff) else { return icon(pct: r?.pct, height: h, over: over, short: short) }
        let lvl = BatteryItem.level(r, minutes: minutes, limit: limit)
        let color = over ?? ink(lvl)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
        let top = NSAttributedString(string: "\(r.pct)%", attributes: [.font: font, .foregroundColor: color])
        let under = held ? "lim" : minutes.map { BatteryMath.clock($0) } ?? "–:––"
        let bottom = NSAttributedString(string: under, attributes: [.font: font, .foregroundColor: color])
        let numW = ceil(max(top.size().width, bottom.size().width))
        let bolt = held || r.state == .charging || r.state == .draining
        let boltW: CGFloat = bolt ? 7 : 0, gap: CGFloat = bolt ? 2 : 0
        return NSImage.bar(NSSize(width: boltW + gap + numW, height: h)) { _ in
            if bolt {
                (over ?? (held || r.state == .draining ? NSColor.systemOrange : short ? NSColor.barAmber : NSColor.labelColor)).setFill()
                boltPath(in: NSRect(x: 0, y: (h - 12) / 2, width: boltW, height: 12)).fill()
            }
            let x = boltW + gap
            top.draw(at: NSPoint(x: x + numW - top.size().width, y: h / 2 - 0.5))
            bottom.draw(at: NSPoint(x: x + numW - bottom.size().width, y: h / 2 - bottom.size().height + 0.5))
            return true
        }
    }

    /// A battery outline filled to the charge, with a bolt for the charger: what's left while it's
    /// plugged in and not charging. The bolt is cut out of the fill with a thin gap around it, so
    /// it reads on a full battery and on a half-full one alike. `limit` adds a tick through the outline at that
    /// charge, sticking out above and below it, while macOS keeps the battery to the limit. `short` draws the bolt
    /// amber: on the charger at under BatteryReading.fullW.
    static func icon(pct: Int?, height h: CGFloat, over: NSColor? = nil, limit: Int? = nil, short: Bool = false) -> NSImage {
        let bodyW: CGFloat = 17, bodyH: CGFloat = 10, nubW: CGFloat = 1.5
        return NSImage.bar(NSSize(width: bodyW + nubW + 1, height: h)) { _ in
            let body = NSRect(x: 0.5, y: (h - bodyH) / 2, width: bodyW, height: bodyH)
            (over ?? .labelColor).withAlphaComponent(over == nil ? 0.45 : 0.6).setStroke()
            let outline = NSBezierPath(roundedRect: body, xRadius: 2.5, yRadius: 2.5)
            outline.lineWidth = 1
            outline.stroke()
            (over ?? .labelColor).withAlphaComponent(over == nil ? 0.45 : 0.6).setFill()
            NSBezierPath(roundedRect: NSRect(x: body.maxX + 1, y: h / 2 - 2, width: nubW, height: 4), xRadius: 0.75, yRadius: 0.75).fill()
            let inner = body.insetBy(dx: 1.5, dy: 1.5)
            if let pct {
                (over ?? iconFill(pct: pct)).setFill()
                NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: max(1.5, inner.width * CGFloat(min(100, pct)) / 100), height: inner.height),
                             xRadius: 1.2, yRadius: 1.2).fill()
            }
            let bolt = boltPath(in: NSRect(x: body.midX - 3, y: body.minY + 0.5, width: 6, height: bodyH - 1))
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            bolt.lineWidth = 1.6
            bolt.lineJoinStyle = .round
            bolt.stroke()
            bolt.fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            (over ?? (short ? .barAmber : .labelColor)).setFill()
            boltPath(in: NSRect(x: body.midX - 2.4, y: body.minY + 1.4, width: 4.8, height: bodyH - 2.8)).fill()
            if let limit {
                (over ?? .labelColor).setFill()
                let x = inner.minX + inner.width * CGFloat(min(100, limit)) / 100
                NSBezierPath(roundedRect: NSRect(x: x - 0.6, y: body.minY - 2.5, width: 1.2, height: bodyH + 5), xRadius: 0.6, yRadius: 0.6).fill()
            }
            return true
        }
    }

    static func boltPath(in r: NSRect) -> NSBezierPath {
        let p = NSBezierPath()
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        p.move(to: pt(0.62, 1))
        p.line(to: pt(0, 0.43))
        p.line(to: pt(0.45, 0.43))
        p.line(to: pt(0.36, 0))
        p.line(to: pt(1, 0.58))
        p.line(to: pt(0.55, 0.58))
        p.close()
        return p
    }
}

/// The Battery item's fill in a saver mode, picked by the user on 2026-12-05 from the "Out mode: make it obvious"
/// page: systemYellow (#FFCC00 on a light bar, #FFD60A on a dark one), the color of Apple's own battery in Low Power
/// Mode, for Out, and systemBlue (Atlas's color) for Check-in. The fill is as wide as macOS's own padding around a
/// status item's image (5 pt each side: the selection highlight in your 2026-12-05 screenshot was 66 px for a
/// 46 px image) and about 28 pt tall.
enum SaverFill {
    /// Design points each side, which NSImage.bar scales to 5 pt.
    static let pad: CGFloat = 5 / NSImage.barScale
    /// Design points, about 28 pt on screen: 5 pt short of a notched Mac's menu bar at each edge.
    static let height: CGFloat = 24.5
    static let radius: CGFloat = 4.8
    /// Dark red for the 20% warning on yellow, about 5:1; the usual amber would vanish there.
    static let warnInk = NSColor(srgbRed: 0xA8 / 255.0, green: 0x20 / 255.0, blue: 0x0D / 255.0, alpha: 1)

    static func on(_ mode: String?) -> Bool { fill(mode, level: 0) != nil }

    /// `image` centered on a rounded fill `pad` wider on each side and `height` tall, for any menu bar item that shows
    /// a state by its fill rather than by growing.
    static func filled(_ image: NSImage, _ fill: NSColor) -> NSImage {
        let inner = NSSize(width: image.size.width / NSImage.barScale, height: image.size.height / NSImage.barScale)
        let size = NSSize(width: inner.width + 2 * pad, height: height)
        return NSImage.bar(size) { rect in
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            image.draw(in: NSRect(x: pad, y: (size.height - inner.height) / 2, width: inner.width, height: inner.height))
            return true
        }
    }

    /// Red at the 10% warning in either mode; amber at the 20% one in Check-in, whose blue can't carry a colored ink.
    static func fill(_ mode: String?, level: Int) -> NSColor? {
        switch mode {
        case "out": level >= 2 ? .systemRed : .systemYellow
        case "check-in": level >= 2 ? .systemRed : level == 1 ? .barAmber : .systemBlue
        default: nil
        }
    }

    /// The one ink on the fill: near-black on yellow, dark red at Out's 20% warning, white on red, blue and amber.
    static func ink(_ mode: String?, level: Int) -> NSColor? {
        switch mode {
        case "out": level >= 2 ? .white : level == 1 ? warnInk : NSColor(white: 0, alpha: 0.88)
        case "check-in": .white
        default: nil
        }
    }
}
#endif

/// How a battery saver mode looks in the popover: SaverBadge shows the mode's symbol in its color (the user,
/// 2026-11-25 22:55). The menu bar item uses SaverFill instead, so it doesn't widen.
enum SaverMark {
    /// The badge's color, system colors that adapt to light and dark: yellow for Out, as SaverFill, blue for Check-in (Atlas's
    /// hosts.json color, since every session runs there). Nil when the mode is off or unknown. The menu bar item
    /// doesn't use it: color there means warnings only.
    static func color(_ mode: String?) -> PlatformColor? {
        switch mode {
        case "out": .systemYellow
        case "check-in": .systemBlue
        default: nil
        }
    }

    /// The mode's SF Symbol in the popover badge: a leaf for Out (macOS Low Power Mode),
    /// a moon for Check-in (the lid closed).
    static func symbol(_ mode: String?) -> String? {
        switch mode {
        case "out": "leaf.fill"
        case "check-in": "moon.fill"
        default: nil
        }
    }

    /// "Out mode" or "Check-in mode", for the popover and the tooltip.
    static func word(_ mode: String?) -> String? {
        switch mode {
        case "out": "Out mode"
        case "check-in": "Check-in mode"
        default: nil
        }
    }

    /// The lid advice waits for saver's record of the move: it says the lid can close only once the move finished
    /// with nothing left on this Mac.
    static func tooltip(_ s: SaverState?) -> String? {
        switch (s?.mode, s?.move) {
        case ("out", _): "Out mode: builds and tests run on the worker."
        case ("check-in", "done"): "Check-in mode: sessions run on the worker, so the lid can close."
        case ("check-in", "moving"): "Check-in mode: sessions are moving to the worker, so keep the lid open until it's done."
        case ("check-in", _): "Check-in mode: some sessions stayed on this Mac and pause while the lid is closed."
        default: nil
        }
    }
}
