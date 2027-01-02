import SwiftUI

/// One menu bar item's popover as a phone screen: the Mac's own view of the feed's stores, laid out at its Mac width and
/// scaled to the screen (PhoneFit). The app's toast above the tab bar names the parts past their limit or never read
/// (`FleetFeed.banner`), its own reading among them, so nothing moves the popover, which stays at full strength in its
/// colors. It reads its parts every 10 seconds while the app is in front. The Mac-only buttons hide, and in the public
/// code so does every control.
public struct FleetItemScreen<Header: View>: View {
    let item: FleetItem
    let feed: FleetFeed
    /// The height of the app's toast over the screen's end, which scrolls clear of it.
    let toast: CGFloat
    /// Every fold and card open, for a demo's screenshots.
    let expandAll: Bool
    /// A demo opens scrolled down this many screens, with the tip that starts with `demoTip` or the hover panel
    /// `demoPanel` (Platform.swift) open.
    let demoScroll: Double?
    let demoTip: String?
    let demoPanel: String?
    /// Set once the header has scrolled up under the bar, so the bar can take over the title.
    @Binding var pastHeader: Bool
    /// Called once the popover is built, for the app to bring in its toast: while it's being built nothing animates.
    let onArrive: () -> Void
    /// Beside the Fleet tab's cards, on an open iPhone Duo.
    let isBeside: Bool
    /// Where he's scrolled to, kept while a fold makes this screen again. Nil on an iPhone that doesn't fold.
    let place: ScrollPlace?
    /// Whether the item is still the one that's open, when a fold is why this screen left.
    let staysOpen: () -> Bool
    /// The app's title over the popover, which scrolls with it.
    let header: Header

    @Environment(\.scenePhase) private var phase
    @State private var position = ScrollPosition(edge: .top)
    /// The slide in is under way, so building the popover, 0.1 to 0.3 s of the main thread, no longer holds up its start.
    @State private var arrived = false
    /// The popover has been up a moment, so a section he opens or closes from here on moves.
    @State private var settled = false

    /// The popover's picture, which slides in ahead of it (FleetStills). Nil until one is taken.
    @State private var still: UIImage?

    public init(item: FleetItem, feed: FleetFeed, toast: CGFloat = 0, expandAll: Bool = false, demoScroll: Double? = nil, demoTip: String? = nil,
                demoPanel: String? = nil, pastHeader: Binding<Bool>, onArrive: @escaping () -> Void = {},
                isBeside: Bool = false, place: ScrollPlace? = nil, staysOpen: @escaping () -> Bool = { false }, @ViewBuilder header: () -> Header) {
        self.item = item
        self.feed = feed
        self.toast = toast
        self.expandAll = expandAll
        self.demoScroll = demoScroll
        self.demoTip = demoTip
        self.demoPanel = demoPanel
        _pastHeader = pastHeader
        _still = State(initialValue: expandAll ? nil : feed.stills.image(item, feed))
        self.onArrive = onArrive
        (self.isBeside, self.place, self.staysOpen) = (isBeside, place, staysOpen)
        self.header = header()
    }

    public var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    header.onGeometryChange(for: Bool.self) { h in
                        h.frame(in: .scrollView).maxY < h.size.height * 0.25
                    } action: { pastHeader = $0 }
                    if arrived {
                        ItemPopover(item: item, feed: feed, expandAll: expandAll, width: g.size.width - 2 * ItemPopover.gutter,
                                    isBeside: isBeside, foldsMove: settled)
                            .padding(.horizontal, ItemPopover.gutter)
                            .transition(.opacity)
                    } else if let still, abs(still.size.width - (g.size.width - 2 * ItemPopover.gutter)) < 1 {
                        // Only at the width it was taken at: the phone may have turned since.
                        Image(uiImage: still)
                            .padding(.horizontal, ItemPopover.gutter)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.bottom, 40 + toast)
            }
            .scrollPosition($position)
            .keeps(place, position: $position, ready: arrived)
            .task(id: g.size.height) {
                guard let demoScroll, demoScroll > 0 else { return }
                // After the first reads have laid the popover out: the bottom, or screens less a strip each, which the
                // next capture repeats.
                try? await Task.sleep(for: .seconds(1.5))
                if demoScroll.isInfinite {
                    position.scrollTo(edge: .bottom)
                } else {
                    position.scrollTo(y: demoScroll * max(g.size.height - 80, 200))
                }
            }
        }
        .background {
            // Over its picture the popover shows at once: a fade between the two would dim both.
            SlideStarted { withAnimation(still == nil ? .easeOut(duration: 0.15) : nil) { arrived = true } }
        }
        .onAppear { feed.stills.open(item) }
        .environment(\.demoTip, demoTip)
        .environment(\.demoPanel, demoPanel)
        .task(id: phase == .active && arrived) {
            guard phase == .active, arrived else { return }
            onArrive()
            // The kept numbers fade in first: a new reading that lands meanwhile would build the popover twice.
            try? await Task.sleep(for: .milliseconds(300))
            settled = true
            still = nil
            while !Task.isCancelled {
                await feed.read(item)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

/// Calls `then` a few frames into the slide that brings its screen in, or once the screen has arrived if that's sooner.
/// iOS draws the slide outside the app, so work on the main thread holds up its start but not the rest of it.
private struct SlideStarted: UIViewControllerRepresentable {
    let then: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(then) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private var then: (() -> Void)?

        init(_ then: @escaping () -> Void) {
            self.then = then
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:)") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            // `animated` is false here even in a push: SwiftUI passes that to a controller inside a view.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.call() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            call()
        }

        private func call() {
            then?()
            then = nil
        }
    }
}
