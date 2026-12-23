import SwiftUI

/// What a project is called and which app it is, wherever Fleet names one. The readings, archives and projects.json keep
/// their own key ("Notes", "notes" in mac-load), so the past and the other Macs' readings still line up.
struct ProjectName: Equatable, Sendable {
    var title: String
    /// Its app's bundle id, whose icon stands beside the name; nil draws none.
    var app: String?

    static let known: [String: ProjectName] = [:]

    static func of(_ key: String) -> ProjectName { known[key.lowercased()] ?? .init(title: key) }
    static func title(_ key: String) -> String { of(key).title }

    /// An Apps row's name, which mac-load starts with the repo's or the app's old name: "Notes main checkout: git".
    static func row(_ label: String) -> String {
        let old = "Notes"
        guard label.prefix(old.count).lowercased() == old.lowercased(), [nil, " ", ":"].contains(label.dropFirst(old.count).first) else { return label }
        return title(old) + label.dropFirst(old.count)
    }
}

#if os(macOS)
/// Each app's icon as installed on this Mac, read once a launch.
@MainActor enum ProjectIcons {
    private static var read: [String: NSImage?] = [:]

    static func icon(_ app: String) -> NSImage? {
        if let known = read[app] { return known }
        let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app).map { NSWorkspace.shared.icon(forFile: $0.path) }
        read[app] = .some(found)
        return found
    }
}
#endif

/// A project's app icon. A project without an app on this Mac, and every project on the iPhone, draws nothing, or its
/// initial where no name stands beside it (`initial`).
struct ProjectIcon: View {
    var project: String
    var size: CGFloat = 14
    var initial = false

    var body: some View {
        #if os(macOS)
        if let image = ProjectName.of(project).app.flatMap(ProjectIcons.icon) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size).accessibilityHidden(!initial).accessibilityLabel(ProjectName.title(project))
        } else { letter }
        #else
        letter
        #endif
    }

    @ViewBuilder private var letter: some View {
        if initial {
            Text(String(ProjectName.title(project).prefix(1))).font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                .frame(minWidth: size)
        }
    }
}
