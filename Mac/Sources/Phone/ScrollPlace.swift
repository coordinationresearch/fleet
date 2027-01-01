import SwiftUI

/// How far down a page he is, as a share of its height, since a fold changes the height too.
@MainActor
public final class ScrollPlace {
    public var share = 0.0
    public init() {}
}

extension View {
    /// Keeps where he's scrolled to in `place`, and goes back there when a fold makes the page again, once it's `ready`.
    @ViewBuilder
    public func keeps(_ place: ScrollPlace?, position: Binding<ScrollPosition>, ready: Bool = true) -> some View {
        if let place { modifier(KeepsPlace(place: place, position: position, ready: ready)) } else { self }
    }
}

private struct KeepsPlace: ViewModifier {
    let place: ScrollPlace
    @Binding var position: ScrollPosition
    let ready: Bool
    @State private var page = Page()
    /// His finger, or the flick it left, moves the page. A fold moves it too, and that isn't where he scrolled to.
    @State private var isHis = false
    /// The page is back where he was and stayed there, or he has scrolled it himself.
    @State private var isBack = false

    private struct Page: Equatable {
        var height: CGFloat = 0, most: CGFloat = 0, at: CGFloat = 0
        init() {}
        init(_ page: ScrollGeometry) {
            height = page.contentSize.height
            most = max(0, height + page.contentInsets.top + page.contentInsets.bottom - page.containerSize.height)
            at = max(0, page.contentOffset.y + page.contentInsets.top)
        }
        var share: CGFloat { height > 0 ? at / height : 0 }
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Page.self) { Page($0) } action: { was, now in
                page = now
                if isHis { place.share = now.share } else if was.height != now.height { goBack() }
            }
            .onScrollPhaseChange { _, now, context in
                isHis = now == .tracking || now == .interacting || now == .decelerating
                isBack = isBack || isHis
                if now == .idle, isBack { place.share = Page(context.geometry).share }
            }
            // Its height grows as the page is laid out, for as long as that takes on a busy phone, and opening an iPhone Duo
            // puts it back at the top after that.
            .task(id: ready) {
                guard ready else { return }
                var steady = 0
                for turn in 0..<30 where !isBack {
                    steady = isThere ? steady + 1 : 0
                    if steady == 6 { break }
                    // iOS ignores the place it was last sent to, even when the page has left it.
                    goBack(nudge: turn.isMultiple(of: 2) ? 0 : 0.5)
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                }
                isBack = true
            }
    }

    private var goal: CGFloat { min(place.share * page.height, page.most) }
    private var isThere: Bool { page.height > 0 && abs(page.at - goal) < 4 }

    private func goBack(nudge: CGFloat = 0) {
        if !isBack, place.share > 0, page.height > 0, !isThere { position.scrollTo(y: goal + nudge) }
    }
}
