import FleetPhoneKit
import FleetKit
import SwiftUI

enum FleetPage: Hashable {
    case item(FleetItem)
}

@MainActor
@Observable
final class FleetNav {
    static let shared = FleetNav()

    var path: [FleetPage] = [] {
        didSet {
            if case .item(let item) = path.last { last = item }
            settle()
        }
    }
    var isBeside = false {
        didSet { settle(folding: true) }
    }
    private(set) var last = FleetItem.pipeline
    var shown: FleetPage? { path.last ?? (isBeside ? .item(last) : nil) }
    let cardsPlace = ScrollPlace(), itemPlace = ScrollPlace()
    @ObservationIgnored private var placed: FleetPage?
    @ObservationIgnored private var was: FleetPage?
    var arrived: FleetItem?

    static let screens: Set<FleetItem> = [.quotas, .pipeline, .macs, .battery]

    private func settle(folding: Bool = false) {
        if shown != arrived.map(FleetPage.item) { arrived = nil }
        guard shown != was else { return }
        was = shown
        if folding, shown == nil || shown == placed { return }
        (placed, itemPlace.share) = (shown, 0)
    }

    private init() {
    }


    func warm() async {
        await FleetFeed.shared.warm()
        try? await Task.sleep(for: .seconds(2))
        await FleetFeed.shared.takeStills(missing: true, tint: Palette.text) { path.isEmpty }
    }

    func returned() {
        FleetFeed.shared.catchUp()
    }
}


struct FleetScreen: View {
    let item: FleetItem
    let model: Model
    let toast: CGFloat
    var isBeside = false
    @State private var pastHeader = false

    var body: some View {
        ZStack {
            Backdrop(under: .labels)
            FleetItemScreen(item: item, feed: .shared, toast: toast, expandAll: model.demo != nil && Demos.flag("-demoExpand"),
                            demoScroll: demoScroll, demoTip: demo("-demoTip"),
                            demoPanel: demo("-demoPanel"), pastHeader: $pastHeader,
                            onArrive: { if FleetNav.shared.shown == .item(item) { FleetNav.shared.arrived = item } },
                            isBeside: isBeside, place: DuoHinge.shared.hasHinge ? FleetNav.shared.itemPlace : nil,
                            staysOpen: { FleetNav.shared.shown == .item(item) }) { header }
                .scrollEdgeEffectStyle(.soft, for: .top)
        }
        .barTitle(item.title, shows: pastHeader && !isBeside)
    }

    private var header: some View {
        PageTitle(item.title, isBeside: isBeside)
            .accessibilityIdentifier("item title")
            .besideTab(isBeside)
            .padding(.horizontal, Metric.gutter)
    }

    private var demoScroll: Double? {
        guard model.demo != nil else { return nil }
        let said = Demos.argument("-demoScroll")
        return said == "end" ? .infinity : said.flatMap(Double.init)
    }

    private func demo(_ name: String) -> String? { model.demo == nil ? nil : Demos.argument(name) }
}

enum Demos {
    #if FLEET_PUBLIC && !DEBUG
    static func argument(_ name: String) -> String? { nil }
    #else
    static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        return args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }
    #endif


    #if FLEET_PUBLIC && !DEBUG
    static func flag(_ name: String) -> Bool { false }
    #else
    static func flag(_ name: String) -> Bool { ProcessInfo.processInfo.arguments.contains(name) }
    #endif

}
