import SwiftUI

/// A popover drawn at its Mac layout and scaled to the phone's width.
/// The popover lays out `constant` times its Mac width with Dynamic Type pinned to `type`, where iOS's text runs about
/// that much larger than the Mac's, so its lines break where they do on the Mac. Then the whole of it scales to the
/// width it fills on the phone. Every section, chart and row fits by construction, and a section added on the Mac needs
/// no pass for the phone, except that a fixed width holding text multiplies by `popoverWiden`.
struct PhoneFit<Content: View>: View {
    /// The popover's width on the Mac: Quotas and Pipeline 420, Macs 440, Battery 360.
    let design: CGFloat
    /// The width it fills on the phone.
    let width: CGFloat
    /// The most it's drawn at. Past that it lays out wider, so its charts get the room and its text stays a phone's size.
    var most: CGFloat = .infinity
    @ViewBuilder let content: Content

    /// iOS's text at `type` over the Mac's at the same style: caption and caption2 11 pt against 10, callout 13
    /// against 12, body 14 against 13. Laid out this much wider, a line holds what it holds on the Mac.
    static var constant: CGFloat {
        #if targetEnvironment(simulator)
        if let v = argument("-fitConstant").flatMap(Double.init) { return v }
        #endif
        return 1.1
    }

    /// The smallest Dynamic Type size, the closest iOS comes to the Mac's text, so the styles keep the Mac's
    /// proportions to each other. Pinned, so the phone's own text size setting doesn't break the layout.
    static var type: DynamicTypeSize { .xSmall }

    #if targetEnvironment(simulator)
    /// A launch argument's value, for trying other constants in the simulator.
    private static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        return args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }
    #endif

    var body: some View {
        let own = design * Self.constant
        let scale = min(width / own, most)
        let layout = max(own, width / scale)
        Scaled(width: layout, scale: scale) {
            content
                .environment(\.popoverWiden, Self.constant)
                .environment(\.popoverWidth, layout > own + 0.5 ? layout : nil)
                .environment(\.popoverScale, scale)
                // iOS 27.3 keeps a popover 28 pt from each side of the screen (27.2 kept it 10), 20 more than the gutter
                // around this one, and cuts off both sides of a wider one.
                .environment(\.popoverRoom, width - 40)
                .dynamicTypeSize(Self.type)
                .scaleEffect(scale, anchor: .topLeading)
        }
    }
}

/// A hover's panel on the phone (Platform.swift's `panel`): a popover over the screen, its content at the popover
/// screen's text size and widening, scaled as the screen is, so it reads as the rows around it do. The panel's own
/// fixed width sets its size, down to `popoverRoom`: a wider one shrinks to the width of the screen it opened over,
/// where iOS would cut both its sides off. The values are taken where the hover is and handed in, since a popover's content is
/// laid out apart from the screen.
struct PhonePanel<Panel: View>: ViewModifier {
    @Binding var isPresented: Bool
    /// The part of the view the popover points at, in the view's own coordinates, opening below it; nil for the whole of it.
    var spot: CGRect? = nil
    @ViewBuilder let panel: () -> Panel
    @Environment(\.popoverScale) private var scale
    @Environment(\.popoverWiden) private var widen
    @Environment(\.popoverRoom) private var room

    func body(content: Content) -> some View {
        content.popover(isPresented: $isPresented, attachmentAnchor: .rect(spot.map { .rect($0) } ?? .bounds), arrowEdge: spot == nil ? nil : .top) {
            Scaled(width: nil, scale: scale, room: room) {
                panel()
                    .environment(\.popoverWiden, widen)
                    .environment(\.popoverScale, scale)
                    .environment(\.popoverRoom, room)
                    .dynamicTypeSize(PhoneFit<EmptyView>.type)
                    .visualEffect { [scale, room] panel, laid in
                        panel.scaleEffect(Scaled.fitting(scale, laid.size.width, room), anchor: .topLeading)
                    }
            }
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// Lays its one view out `width` wide (or at its own width when nil) at its own height, and takes the room that view
/// fills once scaled by `scale`, or by less when that would pass `room`, in the same layout pass, so no frame waits on
/// a measured height.
private struct Scaled: Layout {
    let width: CGFloat?
    let scale: CGFloat
    var room: CGFloat = .infinity

    nonisolated static func fitting(_ scale: CGFloat, _ width: CGFloat, _ room: CGFloat) -> CGFloat {
        width > 0 ? min(scale, room / width) : scale
    }

    private func size(_ subviews: Subviews) -> CGSize {
        let fits = subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
        return CGSize(width: width ?? fits.width, height: fits.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let s = size(subviews)
        let scale = Self.fitting(scale, s.width, room)
        return CGSize(width: s.width * scale, height: s.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let s = size(subviews)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(s))
    }
}
