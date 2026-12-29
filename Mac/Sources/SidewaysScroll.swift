import SwiftUI

/// The clear layer over a chart that draws only what shows: it takes a sideways swipe, a wheel or a drag and moves
/// `back`, how far the chart is scrolled from its right end in points. A vertical scroll goes on to the popover.
struct SidewaysScroll: View {
    @Binding var back: CGFloat
    /// How far back it goes.
    var most: CGFloat
    /// The pointer's x over the chart, or the last tap's on the phone; nil once it leaves.
    var point: (CGFloat?) -> Void = { _ in }
    /// The Mac's popover around the chart closed. It keeps its views, so `onDisappear` never says so.
    var closed: () -> Void = {}

    var body: some View {
        #if os(macOS)
        Surface(move: { d in back = min(most, max(0, back + d)) }, point: point, closed: closed)
        #else
        Swipes(back: $back, most: most, point: point)
        #endif
    }

    #if os(macOS)
    /// An NSView, since SwiftUI's sideways ScrollView keeps the vertical swipes made over it from the popover around it.
    private struct Surface: NSViewRepresentable {
        var move: (CGFloat) -> Void
        var point: (CGFloat?) -> Void
        var closed: () -> Void

        func makeNSView(context: Context) -> Pad { Pad() }
        func updateNSView(_ pad: Pad, context: Context) { (pad.move, pad.point, pad.closed) = (move, point, closed) }
    }

    final class Pad: NSView {
        var move: (CGFloat) -> Void = { _ in }
        var point: (CGFloat?) -> Void = { _ in }
        var closed: () -> Void = {}
        /// Which way the swipe under way goes, settled by its first movement and kept through its glide.
        private(set) var sideways: Bool?

        override init(frame: NSRect) {
            super.init(frame: frame)
            NotificationCenter.default.addObserver(self, selector: #selector(popoverClosed), name: NSPopover.didCloseNotification, object: nil)
        }
        required init?(coder: NSCoder) { nil }

        /// Only the popover this view is in counts: a smaller one opened over it closes on its own.
        @objc private func popoverClosed(_ note: Notification) {
            if let around = (note.object as? NSPopover)?.contentViewController?.view, isDescendant(of: around) { closed() }
        }

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func scrollWheel(with event: NSEvent) {
            let wheel = event.phase.isEmpty && event.momentumPhase.isEmpty
            if wheel || event.phase.contains(.began) || event.phase.contains(.mayBegin) { sideways = nil }
            if swiped(event.scrollingDeltaX, event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas) { return }
            nextResponder?.scrollWheel(with: event)
        }

        /// Takes a sideways movement; false hands it on.
        func swiped(_ x: CGFloat, _ y: CGFloat, precise: Bool = true) -> Bool {
            if sideways == nil, x != 0 || y != 0 { sideways = abs(x) > abs(y) }
            guard sideways == true else { return false }
            // A wheel's notch counts lines.
            move(x * (precise ? 1 : 12))
            return true
        }

        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) { move(event.deltaX) }

        override func updateTrackingAreas() {
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
            super.updateTrackingAreas()
        }
        override func mouseMoved(with event: NSEvent) { point(convert(event.locationInWindow, from: nil).x) }
        override func mouseExited(with event: NSEvent) { point(nil) }
    }
    #else
    private struct Swipes: View {
        @Binding var back: CGFloat
        var most: CGFloat
        var point: (CGFloat?) -> Void
        @State private var position = ScrollPosition(edge: .trailing)
        /// What the finger last set, so only a move from elsewhere (the Now button) scrolls.
        @State private var reported: CGFloat = 0

        var body: some View {
            GeometryReader { g in
                ScrollView(.horizontal) {
                    Color.clear.contentShape(Rectangle())
                        .frame(width: g.size.width + most, height: g.size.height)
                        .onTapGesture { p in point(p.x - (most - back)) }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .defaultScrollAnchor(.trailing)
                .scrollPosition($position)
                .onScrollGeometryChange(for: CGFloat.self) { s in
                    max(0, s.contentSize.width - s.containerSize.width - s.contentOffset.x)
                } action: { _, b in
                    let b = min(most, b)
                    reported = b
                    guard abs(back - b) > 0.5 else { return }
                    back = b
                    point(nil)
                }
                .onChange(of: back) { _, b in
                    if abs(b - reported) > 1 { withAnimation(.easeOut(duration: 0.3)) { position.scrollTo(x: most - b) } }
                }
            }
        }
    }
    #endif
}

/// Hours on a chart's x axis: `end` is the right edge's, in whatever hours the chart counts.
struct HourAxis: Equatable {
    var end: Double
    var perHour: Double
    var width: Double
    /// The plot's left edge.
    var left = 0.0
    /// How many times wider an hour after 0 is than one before it.
    var ahead = 1.0

    /// Hours counted in widths of a past one.
    private func wide(_ h: Double) -> Double { h > 0 ? h * ahead : h }
    private func narrow(_ w: Double) -> Double { w > 0 ? w / ahead : w }

    var start: Double { narrow(wide(end) - width / perHour) }
    func x(_ h: Double) -> Double { left + width - (wide(end) - wide(h)) * perHour }
    func hour(_ x: Double) -> Double { narrow(wide(end) - (left + width - x) / perHour) }
    /// The right edge once it's scrolled `back` past hours from here.
    func scrolled(_ back: Double) -> HourAxis { var a = self; a.end = narrow(wide(end) - back); return a }

    /// The hour `by` away from `from`, kept within `all`, and the right edge that keeps it showing.
    func stepped(from: Double, by: Double, in all: ClosedRange<Double>) -> (at: Double, end: Double) {
        let at = min(all.upperBound, max(all.lowerBound, from + by))
        return (at, at < start ? end - (start - at) : max(end, at))
    }
}

/// A line of points left, drawn at what they buy: where an offer starts or ends the line steps, since the same points
/// buy twice as much or half as much from then on.
enum WorthLine {
    struct Point: Equatable { var h: Double; var points: Double }

    /// `points` (oldest first, in hours from `zero`) at their worth, with both sides of every offer's edge between them.
    static func at(_ points: [Point], zero: Date) -> [Point] {
        guard let first = points.first else { return [] }
        func worth(_ p: Point, _ cost: Double) -> Point { Point(h: p.h, points: p.points / cost) }
        func when(_ h: Double) -> Date { zero.addingTimeInterval(h * 3600) }
        var out = [worth(first, Offer.cost(when(first.h)))]
        for (a, b) in zip(points, points.dropFirst()) {
            for (was, next) in edges(from: when(a.h), to: when(b.h)) {
                let h = next.start.timeIntervalSince(zero) / 3600
                let p = Point(h: h, points: a.points + (b.points - a.points) * (h - a.h) / (b.h - a.h))
                out += [worth(p, was.cost), worth(p, next.cost)]
            }
            out.append(worth(b, Offer.cost(when(b.h))))
        }
        return out
    }

    private static func edges(from: Date, to: Date) -> [(Offer.Span, Offer.Span)] {
        guard to > from else { return [] }
        let pieces = Offer.pieces(from: from, to: to)
        var out = Array(zip(pieces, pieces.dropFirst()))
        // An edge exactly at `to` is inside no piece.
        if let last = pieces.last, Offer.cost(to) != last.cost { out.append((last, Offer.Span(start: to, end: to, cost: Offer.cost(to)))) }
        return out
    }

    static func path(_ points: [Point], axis: HourAxis, y: (Double) -> Double) -> Path {
        Path { p in
            for (i, q) in points.enumerated() {
                let at = CGPoint(x: axis.x(q.h), y: y(q.points))
                if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
            }
        }
    }
}
