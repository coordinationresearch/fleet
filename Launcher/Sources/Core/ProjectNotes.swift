import Foundation

/// What the launcher knows about a project that its ParaDev name and README don't say: the other names it goes by,
/// its apps, and one line on what work belongs there. Keyed by ParaDev project ID, which every Mac shares and a rename
/// keeps.
nonisolated public struct ProjectNote: Sendable, Equatable {
    public var id: String
    /// Other names that pick it: "garden: …", "@Garden", or the fallback's name match.
    public var aliases: [String] = []
    /// Bundle ids of the apps it makes, or whose screenshots are about it.
    public var apps: [String] = []
    /// Replaces the README's opening in what the model reads.
    public var about: String?
    /// Never picked by detection: an archived repo. It can still be picked by name.
    public var retired = false
}

nonisolated public enum ProjectNotes {
    public static let all: [ProjectNote] = []

    private static let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    public static func note(_ id: String) -> ProjectNote? { byId[id] }

    /// Whether detection may pick the project: not a retired one, and not a checkout kept for reading
    /// in a `_reference` folder.
    public static func detectable(_ project: Project) -> Bool {
        note(project.id)?.retired != true && project.path?.contains("/_reference/") != true
    }

    /// The project whose apps include `bundleId`.
    public static func project(app bundleId: String, in projects: [Project]) -> Project? {
        guard let note = all.first(where: { $0.apps.contains(bundleId) }) else { return nil }
        return projects.first { $0.id == note.id }
    }

    /// Every name that picks a project: its own, then its aliases. Another project's own name is never an alias.
    public static func names(of projects: [Project]) -> [(name: String, project: Project)] {
        let own = Set(projects.map { $0.name.lowercased() })
        return projects.map { ($0.name, $0) } + projects.flatMap { project in
            (note(project.id)?.aliases ?? []).filter { !own.contains($0.lowercased()) }.map { ($0, project) }
        }
    }
}
