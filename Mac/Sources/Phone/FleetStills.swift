import SwiftUI

/// A picture of the top of each item's popover, taken ahead while no item screen is open, so a screen slides in on its
/// last numbers while its live popover, 0.1 to 0.3 s of the main thread, is still being built (FleetItemScreen).
/// Without one, on a tap before it's taken, the screen slides in under its title and the popover fades in.
@MainActor
final class FleetStills {
    /// How the phone draws: light or dark, and its text size.
    struct Look: Equatable {
        var style: UIUserInterfaceStyle
        var text: UIContentSizeCategory
    }

    /// What a picture shows: a new reading, a new width or look, a section opened or closed, or five more minutes on its
    /// ages takes it again.
    struct Key: Equatable {
        var readings: [Double?]
        var ages: [Double?]
        var width: CGFloat
        var look: Look?
        var folds: Folds.Choices
    }

    private struct Still { var key: Key; var image: UIImage }
    private var stills: [FleetItem: Still] = [:]
    /// The items whose screen has been open since their picture: he may have folded a section there.
    private var opened: Set<FleetItem> = []
    private var taking = false
    private var warning: (any NSObjectProtocol)?

    init() {
        warning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stills = [:] }
        }
    }

    /// The item's picture, unless the phone's look or the open sections have changed since it was taken.
    func image(_ item: FleetItem, _ feed: FleetFeed) -> UIImage? {
        guard let still = stills[item], still.key.look == Self.window.flatMap(Self.look), still.key.folds == Self.folds(item, feed) else { return nil }
        return still.image
    }

    func open(_ item: FleetItem) { opened.insert(item) }

    /// Takes each missing picture, and with `missing` false each one that's out of date, one at a time with a rest
    /// between, never while he's scrolling, and stops when its task is cancelled or `free` says an item screen is open.
    func take(_ feed: FleetFeed, missing: Bool, tint: Color, while free: () -> Bool) async {
        guard !taking else { return }
        taking = true
        defer { taking = false }
        for item in FleetItem.allCases {
            guard !Task.isCancelled, free(), let window = Self.window else { return }
            let key = key(item, feed, window)
            let old = stills[item]
            // Nothing read yet: a picture of placeholders is worse than none.
            guard key.readings.contains(where: { $0 != nil }) else { continue }
            guard old == nil || (!missing && (old?.key != key || opened.contains(item))) else { continue }
            await Self.idle()
            guard !Task.isCancelled, free() else { return }
            if let image = Self.draw(item, feed, tint: tint, in: window) {
                stills[item] = Still(key: key, image: image)
                opened.remove(item)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func key(_ item: FleetItem, _ feed: FleetFeed, _ window: UIWindow) -> Key {
        let at = item.parts.map { feed.parts[$0]?.at }
        return Key(readings: at, ages: at.map { $0.map { ((Date.now.timeIntervalSince1970 - $0) / 300).rounded(.down) } },
                   width: window.bounds.width, look: Self.look(window), folds: Self.folds(item, feed))
    }

    /// The item's own sections, so one closed in Pipeline leaves the other pictures good.
    private static func folds(_ item: FleetItem, _ feed: FleetFeed) -> Folds.Choices {
        let popover = switch item {
        case .macs: "Macs"
        case .battery: "Battery"
        case .quotas: "Quotas"
        case .pipeline: "Pipeline"
        }
        return feed.folds.choices(in: popover)
    }

    private static func look(_ window: UIWindow) -> Look? {
        window.rootViewController.map { Look(style: $0.traitCollection.userInterfaceStyle, text: $0.traitCollection.preferredContentSizeCategory) }
    }

    /// Returns once the main run loop is in its default mode, which it leaves while a finger or a flick scrolls.
    private static func idle() async {
        await withCheckedContinuation { go in RunLoop.main.perform(inModes: [.default]) { go.resume() } }
    }

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
    }

    /// Draws the popover as its screen does, in the window behind the app: ImageRenderer leaves out what UIKit draws.
    private static func draw(_ item: FleetItem, _ feed: FleetFeed, tint: Color, in window: UIWindow) -> UIImage? {
        let size = CGSize(width: window.bounds.width - 2 * ItemPopover.gutter, height: window.bounds.height)
        let host = UIHostingController(rootView: ItemPopover(item: item, feed: feed, expandAll: false, width: size.width, foldsMove: false)
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
            .tint(tint))
        host.safeAreaRegions = []
        if let style = look(window)?.style { host.overrideUserInterfaceStyle = style }
        guard let view = host.view else { return nil }
        view.frame = CGRect(origin: .zero, size: size)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        window.insertSubview(view, at: 0)
        defer { view.removeFromSuperview() }
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
        format.opaque = false
        var drew = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drew = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return drew ? image : nil
    }
}

/// One item's popover at the phone's width, for its screen and its picture.
struct ItemPopover: View {
    let item: FleetItem
    let feed: FleetFeed
    let expandAll: Bool
    let width: CGFloat
    /// Beside the Fleet tab's cards, on an open iPhone Duo.
    var isBeside = false
    /// Whether a section's rows move as it opens and closes: only for the folds he opens himself, once the screen is up.
    let foldsMove: Bool

    /// The screen's edge to the popover, whose own padding then lines its text up with the app's 20 pt gutter.
    static let gutter: CGFloat = 8

    var body: some View {
        // No other iPhone is 500 points across.
        PhoneFit(design: item.width, width: width, most: isBeside || width > 500 ? 0.92 : .infinity) { popover }
            .pictureGrays()
            .environment(\.controlsOn, false)
            .environment(\.cardsOpen, expandAll)
            .environment(\.foldsMove, foldsMove)
            .environment(\.folds, feed.folds)
    }

    init(item: FleetItem, feed: FleetFeed, expandAll: Bool, width: CGFloat, isBeside: Bool = false, foldsMove: Bool) {
        (self.item, self.feed, self.expandAll, self.width, self.isBeside, self.foldsMove) = (item, feed, expandAll, width, isBeside, foldsMove)
    }

    @ViewBuilder
    private var popover: some View {
        switch item {
        case .macs: MacsView(store: feed.macs, scrolls: false, expandAll: expandAll)
        case .battery: BatteryView(store: feed.battery, macs: feed.macs)
        case .quotas: QuotasView(store: feed.usage, live: feed.pipeline.live, scrolls: false)
        case .pipeline: PipelineView(store: feed.pipeline, scrolls: false, expandAll: expandAll)
        }
    }
}
