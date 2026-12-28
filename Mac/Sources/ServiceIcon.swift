import SwiftUI

/// The service's logo at the start of a Quotas row, in place of a status dot: the bar already says how full the week
/// is. Tinted only for what the bar can't show, such as an expired login. The logos are
/// CodexBar's ProviderIcon SVGs (MIT), in ServiceIcons.xcassets as templates, so the iPhone build draws them too.
struct ServiceIcon: View {
    static let size: CGFloat = 14
    /// Between a row's icon and its name.
    static let gap: CGFloat = 6
    /// The indent that lines a row's second line up with its name.
    static let indent: CGFloat = size + gap

    /// The asset's name: "claude", "codex" (OpenAI's mark, for Codex and the API row) or "devin".
    var name: String
    var tint: Color = .secondary

    init(_ kind: Sub.Kind, tint: Color = .secondary) {
        self.name = kind.rawValue
        self.tint = tint
    }

    init(name: String, tint: Color = .secondary) {
        self.name = name
        self.tint = tint
    }

    var body: some View {
        Image(name, bundle: Bundle(for: BundleToken.self))
            .renderingMode(.template).resizable().scaledToFit()
            .frame(width: Self.size, height: Self.size)
            .foregroundStyle(tint)
    }

    /// The bundle that holds the catalog: the app on the Mac, FleetKit's framework on the iPhone.
    private final class BundleToken {}
}
