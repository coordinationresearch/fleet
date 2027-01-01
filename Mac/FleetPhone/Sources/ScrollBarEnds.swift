import SwiftUI
import UIKit

struct ScrollBarEnds: UIViewRepresentable {
    let top: CGFloat, bottom: CGFloat

    func makeUIView(context: Context) -> ScrollBarEndsView { ScrollBarEndsView() }

    func updateUIView(_ view: ScrollBarEndsView, context: Context) {
        view.ends = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }
}

final class ScrollBarEndsView: UIView {
    var ends = UIEdgeInsets.zero { didSet { place() } }
    private weak var list: UIScrollView?
    private var moving: NSKeyValueObservation?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        place()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    private func place() {
        var above = window == nil ? nil : superview
        while let view = above, !(view is UIScrollView) { above = view.superview }
        let found = above as? UIScrollView
        if found !== list || moving == nil {
            list = found
            moving = found?.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.setEnds() } }
        }
        setEnds()
    }

    private func setEnds() {
        guard let list else { return }
        if list.automaticallyAdjustsScrollIndicatorInsets { list.automaticallyAdjustsScrollIndicatorInsets = false }
        if list.verticalScrollIndicatorInsets != ends { list.verticalScrollIndicatorInsets = ends }
    }
}
