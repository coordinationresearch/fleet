import FleetPhoneKit
import SwiftUI

@main
struct FleetApp: App {
    var body: some Scene {
        WindowGroup {
            StartView()
                .preferredColorScheme(.dark)
                .tint(Palette.text)
        }
    }
}

/// The Inbox: the shared list (ProjectsView.swift) under the shared view menu (InboxBar.swift). The blur under the
/// bar is iOS's own: the author's app draws its blur with a filter Apple keeps private.
struct RootView: View {
    let model: Model
    let pairing: Pairing
    @State private var tab = Tabs.opened
    @State private var folds: ProjectFolds
    @State private var whole: Set<String> = []
    @State private var place = ScrollPosition()
    @State private var barHeight: CGFloat = 52
    @State private var barScroll = InboxBarScroll()
    @State private var topInset: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    /// A finger moves the list, or the flick it gave.
    @State private var isScrolling = false
    @Environment(\.scenePhase) private var phase

    private enum Tabs {
        case inbox, fleet, settings

        static var opened: Tabs {
            #if DEBUG
            if States.opensSettings { return .settings }
            #endif
            return Demos.opensFleet ? .fleet : .inbox
        }
    }

    init(model: Model, pairing: Pairing) {
        self.model = model
        self.pairing = pairing
        _folds = State(initialValue: model.demo == nil ? ProjectFolds(in: .standard) : ProjectFolds())
    }

    var body: some View {
        TabView(selection: $tab.plays { $0 == $1 ? nil : .jump }) {
            Tab(value: Tabs.inbox) {
                inbox
            } label: {
                // Outlined: the tab bar otherwise fills the symbol, and only the label's own environment stops it.
                Label { Text("Inbox") } icon: { Image(uiImage: TabIcon.inbox) }.environment(\.symbolVariants, .none)
            }
            .badge(model.waiting.badge(at: model.now(.now)).map { Text($0) })
            Tab(value: Tabs.fleet) {
                FleetTab(model: model, showing: tab == .fleet && phase == .active, across: nil)
                    // Three numbers sit side by side on a card, so larger words than this run off the phone.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } label: {
                Label { Text("Fleet") } icon: { Image(uiImage: TabIcon.fleet) }.environment(\.symbolVariants, .none)
            }
            Tab(value: Tabs.settings) {
                ConnectionPage(model: model, pairing: pairing)
            } label: {
                Label { Text("Settings") } icon: { Image(uiImage: TabIcon.settings) }.environment(\.symbolVariants, .none)
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .task { await FleetNav.shared.warm() }
        .onChange(of: phase) { was, now in
            if was == .background, now != .background { FleetNav.shared.returned() }
        }
        .modifier(DemoMark(pairing: pairing))
        .modifier(AsksForParaDev(taps: .shared))
    }

    /// The demo's Mac always answers.
    private var reach: Reach { pairing.demo == nil ? pairing.reach : .fine }

    private var inbox: some View {
        ZStack(alignment: .top) {
            Backdrop()
            ScrollViewReader { list.environment(\.inboxList, $0) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
    }

    /// The view the list is in. With no stages there's nothing to sort by, and clean mode would leave every session out: All
    /// lists them under No stage.
    private var sort: ListSort { reach == .noStageHook ? .all : model.listSort }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    let now = model.now(context.date), noCount = reach == .fine ? model.noCount(at: now) : nil, old = model.queue.oldLines(now: now)
                    if reach != .fine {
                        ReachCard(pairing: pairing, kept: model.statusKeptAt.map { ($0, now) }).padding(.bottom, Metric.listGap)
                    }
                    // The One list view says this itself.
                    if sort != .cleanList, model.status?.workspaces?.isEmpty == false,
                       let calm = model.waiting.line(empty: true, at: now), case .nothing = calm {
                        EmptyState(calm: calm).padding(.bottom, Metric.listGap)
                    }
                    if noCount != nil || !old.isEmpty {
                        StatusLine(status: model.status, noCount: noCount, old: old)
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .padding(.bottom, Metric.listGap)
                    }
                }
                // Never without a list: the shared words for that are about the author's own Macs.
                if let status = model.status, status.workspaces != nil {
                    TimelineView(.everyMinute) { context in sessions(status, now: model.now(context.date)) }
                }
            }
            .padding(.horizontal, Metric.listGutter)
            .background { ScrollBarEnds(top: topInset + barHeight + 12, bottom: bottomInset) }
            .padding(.bottom, 90)
            // Never wider than the phone, or a long line at a large text size would push the bar off its sides.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        // iOS's own soft edge over what scrolls under the bar. It follows what the bar shows, so with the bar away it covers the
        // clock alone. The bar's room stays, or the list would jump as the bar goes.
        .safeAreaBar(edge: .top, spacing: 0) {
            ZStack(alignment: .top) {
                Color.clear.frame(height: barHeight + 12).allowsHitTesting(false)
                InboxBar(model: model, hasStages: reach != .noStageHook)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        barHeight = $0
                        barScroll.height = $0
                    }
                    .modifier(BarGoes(scroll: barScroll, stays: false))
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onScrollPhaseChange { _, phase in isScrolling = phase == .interacting || phase == .decelerating }
        .scrollPosition($place)
        .onChange(of: reach, initial: true) { if reach == .noStageHook { folds.bring([ProjectTree.idleKey]) } }
        .onChange(of: sort) { place.scrollTo(y: 0) }
        .onScrollGeometryChange(for: [CGFloat].self) { g in
            [g.contentOffset.y + g.contentInsets.top, g.contentSize.height - g.containerSize.height]
        } action: { _, now in barScroll.moved(to: now[0], most: now[1], his: isScrolling) }
        .coordinateSpace(.named(ProjectsView.space))
    }

    private func sessions(_ status: Status, now: Date) -> some View {
        let queue = model.queue
        return ProjectsView(rows: status.workspaces, recent: WorkspaceRow.recent(status, now: now),
                            queue: ListSections.queue(status, shown: queue, now: now), flat: FlatList(sort, status: status, queue: queue, now: now),
                            clean: sort.isClean ? CleanList(status, shown: queue, choices: model.cleanChoices, sort: sort, now: now) : nil,
                            model: model, now: now, folds: $folds, whole: $whole,
                            flyer: nil, landed: { _ in }, writing: { _ in }, removePress: { _ in }, marked: { _, _ in }, page: { _ in })
    }
}
