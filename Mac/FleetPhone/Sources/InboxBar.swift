import FleetPhoneKit
import SwiftUI


struct BarGoes: ViewModifier {
    let scroll: InboxBarScroll
    let stays: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        let away = scroll.away && !stays && !voiceOver
        ZStack(alignment: .top) {
            if !away { content.transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10))) }
        }
        .animation(.smooth(duration: 0.25), value: away)
    }
}

struct BlurGoes: ViewModifier {
    let scroll: InboxBarScroll
    let stays: Bool
    let by: CGFloat
    let empty: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        let away = scroll.away && !stays && !voiceOver
        content
            .offset(y: away ? -by - InboxBlur.past - empty : 0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: away)
    }
}

struct InboxBlur: View {
    var isBeside = false
    @Environment(\.accessibilityReduceTransparency) private var reduced

    private static let inside: CGFloat = 26
    static let past: CGFloat = 14

    private var solid: Bool { reduced || !EdgeBlur.works }

    var body: some View {
        ZStack {
            if !solid { EdgeBlur(edge: .top, radius: 4, ramp: 32).padding(.horizontal, -40) }
            dark(solid ? 1 : isBeside ? 0 : 0.15)
        }
        .padding(.bottom, -Self.past)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dark(_ most: Double) -> some View {
        let stops = (0...8).map { i in
            let t = Double(i) / 8
            return Gradient.Stop(color: Palette.ground.opacity(most * (1 - t * t * (3 - 2 * t))), location: t)
        }
        return VStack(spacing: 0) {
            Palette.ground.opacity(most)
            LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom).frame(height: Self.inside + Self.past)
        }
    }
}

struct ViewMenu: View {
    let model: Model
    let swap: InboxSwap
    let covered: Bool
    static let button: CGFloat = 48

    var body: some View {
        Menu {
            choices
        } label: {
            label
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(model.listSort.title, isEnabled: !covered && swap.listing)
        .accessibilityLabel(Text("\(model.listSort.title), \(InboxSubtitle(model: model).label)"), isEnabled: !covered && swap.listing)
        .accessibilityHint("Choose how to see the Inbox")
    }

    @ViewBuilder private var choices: some View {
        Section {
            ForEach(ListSort.allCases, id: \.self) { sort in
                Toggle(isOn: Binding(get: { model.listSort == sort }, set: { _ in model.listSort = sort })) {
                    Label(sort.label, systemImage: InboxPick.list(sort).symbol)
                    Text(detail(sort))
                }
            }
        }
        alwaysShow
    }

    @ViewBuilder private var alwaysShow: some View {
        if model.listSort.isClean {
            Section("Always show") {
                ForEach(CleanChoices.optional, id: \.self) { stage in
                    Toggle("\(stage.icon ?? "") \(stage.title)", isOn: Binding(get: { model.cleanChoices.isAlways(stage) },
                                                                             set: { _ in model.cleanChoices.toggleAlways(stage) }))
                }
            }
            .menuActionDismissBehavior(.disabled)
        }
    }

    private func detail(_ sort: ListSort) -> String {
        switch sort {
        case .cleanProjects: "Hold a project to pick its stages"
        case .cleanList: "In Queue's order"
        case .all: "Priority, Recent, Queue, and folders"
        }
    }


    private var label: some View {
        ZStack(alignment: .leading) {
            title
        }
        .frame(maxWidth: covered ? Self.button : .infinity, minHeight: 48, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var title: some View {
        listTitle
    }

    private var listTitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                BarTitle(text: model.listSort.title)
                MenuChevron()
            }
            InboxSubtitle(model: model)
        }
    }
}


private struct MenuChevron: View {
    var body: some View {
        Image(systemName: "chevron.down")
            .font(.footnote.weight(.bold))
            .foregroundStyle(Palette.secondary)
            .accessibilityHidden(true)
    }
}


struct BarTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.title2.weight(.bold))
            .foregroundStyle(Palette.text)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

