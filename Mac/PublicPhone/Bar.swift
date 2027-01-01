import FleetPhoneKit
import SwiftUI

// Not InboxBar.swift: that's the shared file with the view menu, and a target can't have two files of one name.

/// The bar over the list: its title, which opens the view menu.
struct InboxBar: View {
    let model: Model
    /// Something marks what each session waits on. Without it the views have nothing to sort by, so there's no menu.
    var hasStages = true
    /// The room two round buttons take at the bar's end in the author's own app. A menu opens centered on its button, so without
    /// this it opens away from the title.
    private static let buttons = 2 * (ViewMenu.button + 12)

    var body: some View {
        Group {
            if hasStages {
                ViewMenu(model: model, swap: InboxSwap(), covered: false)
            } else {
                // As the menu's own label, without its chevron.
                VStack(alignment: .leading, spacing: 2) {
                    BarTitle(text: "Sessions")
                    InboxSubtitle(model: model)
                }
                .frame(minHeight: ViewMenu.button)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.trailing, Self.buttons)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// The line under the title: how many sessions, and when the Mac read them.
struct InboxSubtitle: View {
    let model: Model

    var label: String { [sessions, updated].compactMap { $0 }.joined(separator: " · ") }

    private var sessions: String? { model.status?.sessionCount.map { "\($0)" + ($0 == 1 ? " session" : " sessions") } }
    private var updated: String { model.status?.at.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" } ?? "Not read yet" }

    private var text: Text {
        guard let count = model.status?.sessionCount else { return Text(verbatim: updated) }
        return Text("\(Text(verbatim: "\(count)").fontWeight(.bold))\(Text(verbatim: (count == 1 ? " session · " : " sessions · ") + updated))")
    }

    var body: some View {
        HStack(spacing: 6) {
            if model.loading {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(model.status?.at != nil && model.statusKeptAt == nil ? Palette.green : Palette.tertiary)
                    .frame(width: 7, height: 7)
            }
            ViewThatFits(in: .horizontal) {
                text.font(.footnote.weight(.medium)).accessibilityLabel(label)
                text.font(.caption2.weight(.medium)).accessibilityLabel(label)
                text.font(.footnote.weight(.medium)).minimumScaleFactor(0.5).accessibilityLabel(label)
            }
            .foregroundStyle(Palette.quiet)
            .lineLimit(1)
        }
    }
}
