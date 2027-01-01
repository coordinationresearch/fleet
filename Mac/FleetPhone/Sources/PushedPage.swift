import FleetKit
import SwiftUI

struct PushedPage<Trailing: View, Content: View>: View {
    let title: String
    var toast: CGFloat = 0
    var isBeside = false
    var place: ScrollPlace?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @State private var pastHeader = false
    @State private var position = ScrollPosition(edge: .top)

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(alignment: .leading, spacing: Metric.sectionGap) {
                    HStack {
                        PageTitle(title, isBeside: isBeside)
                        Spacer(minLength: 8)
                        trailing
                    }
                    .besideTab(isBeside)
                    .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).maxY < $0.size.height * 0.25 } action: { pastHeader = $0 }
                    content
                }
                .padding(.horizontal, Metric.gutter)
                .padding(.bottom, 40 + toast)
            }
            .scrollPosition($position)
            .keeps(place, position: $position)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollDismissesKeyboard(.interactively)
        }
        .barTitle(title, shows: pastHeader && !isBeside)
    }
}

struct PageTitle: View {
    let title: String
    let isBeside: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 42

    init(_ title: String, isBeside: Bool = false) { (self.title, self.isBeside) = (title, isBeside) }

    var body: some View {
        Text(title)
            .font(isBeside ? .largeTitle.weight(.bold) : .system(size: size, weight: .bold))
            .foregroundStyle(Palette.text)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityAddTraits(.isHeader)
    }
}

struct TitledGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) { (self.title, self.content) = (title, content()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).groupTitle()
            content
        }
    }
}

struct StandingRow: View {
    let color: Color
    let title: String
    var detail: String?

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.text)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(Palette.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.bold))
                .foregroundStyle(Palette.secondary)
                .accessibilityHidden(true)
        }
        .contentShape(.rect)
    }
}

extension View {
    func besideTab(_ isBeside: Bool) -> some View {
        frame(height: isBeside ? 2 * Metric.sideBarTop : nil)
            .padding(.bottom, isBeside ? -20 : 0)
    }

    func barTitle(_ title: String, shows: Bool) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(Palette.text)
                        .opacity(shows ? 1 : 0)
                        .animation(.easeOut(duration: 0.2), value: shows)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHidden(!shows)
                }
            }
    }
}
