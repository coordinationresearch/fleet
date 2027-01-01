import CoreGraphics
import Foundation

/// Where the panel opens: centered across the
/// display, with its top 22% of the way down the visible frame. The top stays
/// put while rows load, so the panel grows downward. On a display too short
/// for the tallest panel, the top rises just enough to keep it on screen.
nonisolated public enum Placement {
    /// How far down the visible frame the top sits.
    public static let topFraction: CGFloat = 0.22
    /// The gap kept between the panel and the visible frame's edges.
    public static let edgeMargin: CGFloat = 12

    /// The y of the panel's top edge, in screen coordinates.
    public static func top(in visible: CGRect, tallest: CGFloat) -> CGFloat {
        let preferred = visible.maxY - visible.height * topFraction
        let lowest = visible.minY + edgeMargin + tallest
        return min(visible.maxY - edgeMargin, max(preferred, lowest))
    }

    /// The panel's frame for a height, keeping `top` and the bottom margin.
    /// When the content is taller than expected, the top rises rather than
    /// the bottom leaving the display.
    public static func frame(top: CGFloat, height: CGFloat, width: CGFloat, in visible: CGRect) -> CGRect {
        let raised = max(top, min(visible.maxY - edgeMargin, visible.minY + edgeMargin + height))
        return CGRect(x: visible.midX - width / 2, y: raised - height, width: width, height: height)
    }
}

/// Where Fleet says its Pipeline item is, and whether the item's popover is open: `~/.local/state/fleet/pipeline-item.json`.
nonisolated public struct PipelineItemFrame: Equatable, Sendable {
    /// The Fleet that wrote it.
    public var pid: Int32
    /// In AppKit screen coordinates.
    public var frame: CGRect
    /// False too from a Fleet too old to say.
    public var popoverOpen: Bool
    /// How often it has closed since that Fleet started.
    public var popoverCloses: Int

    public init?(_ data: Data) {
        guard let d = try? JSONDecoder().decode([String: Double].self, from: data), let pid = d["pid"].flatMap(Int32.init(exactly:)),
              let x = d["x"], let y = d["y"], let width = d["width"], let height = d["height"] else { return nil }
        self.pid = pid
        frame = CGRect(x: x, y: y, width: width, height: height)
        popoverOpen = d["popover"] == 1
        popoverCloses = d["popoverCloses"].flatMap(Int.init(exactly:)) ?? 0
    }
}

/// Where the urgent card hangs: from Fleet's Pipeline item, as that item's own popover does, or in
/// the top right corner when the item can't be found (Fleet quit).
nonisolated public struct CardSpot: Equatable, Sendable {
    /// The card's left edge and top, the arrow's tip included, in AppKit screen coordinates.
    public var left: CGFloat
    public var top: CGFloat
    /// The arrow's tip from the card's left edge; nil in the corner, which draws no arrow.
    public var arrow: CGFloat?

    /// The gap kept between the card and the display's edges.
    static let margin: CGFloat = 12
    /// Between the menu bar and the arrow's tip.
    static let gap: CGFloat = 1
    /// The nearest the tip comes to a side, so the arrow stays clear of the rounded corner.
    static let arrowInset: CGFloat = 32
    /// A menu bar item sits this close to its display's top: 38 pt on a notched Mac.
    static let menuBar: CGFloat = 60

    /// `item` is the Pipeline item's frame, on whichever display macOS reports it. Menu bar items line up from the right
    /// edge, so on another display it's the same distance from that one's.
    public static func on(_ display: Display, item: CGRect?, displays: [Display], width: CGFloat) -> CardSpot {
        let corner = CardSpot(left: display.visible.maxX - margin - width, top: display.visible.maxY - margin, arrow: nil)
        guard let item, item.width > 0,
              let home = displays.first(where: { $0.frame.contains(CGPoint(x: item.midX, y: item.midY)) }),
              home.frame.maxY - item.midY <= menuBar else { return corner }
        let tip = display.frame.maxX - (home.frame.maxX - item.midX)
        let lowest = display.visible.minX + margin, highest = display.visible.maxX - margin - width
        guard highest >= lowest else { return corner }
        let left = min(highest, max(lowest, tip - width / 2))
        guard tip >= left, tip <= left + width else { return corner }
        return CardSpot(left: left, top: display.visible.maxY - gap, arrow: min(width - arrowInset, max(arrowInset, tip - left)))
    }

    public struct Display: Equatable, Sendable {
        public var frame: CGRect
        /// Without the menu bar and Dock.
        public var visible: CGRect
        public init(frame: CGRect, visible: CGRect) {
            self.frame = frame
            self.visible = visible
        }
    }
}
