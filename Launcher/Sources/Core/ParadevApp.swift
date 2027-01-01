import Foundation

/// The two ParaDev apps a Mac can run: the official one, and ParaDev Fleet, a fork that can run
/// beside it. Both show the same sessions, so the launcher opens them in the one in use.
nonisolated public enum ParadevApp: Sendable, CaseIterable {
    case fork, official

    public var bundleId: String {
        switch self {
        case .fork: ThisBuild.forkID
        case .official: "com.superset.desktop"
        }
    }

    /// The link scheme only this app registers.
    public var scheme: String {
        switch self {
        case .fork: "superset-fleet"
        case .official: "superset"
        }
    }

    public static func isParadev(_ bundleId: String?) -> Bool {
        allCases.contains { $0.bundleId == bundleId }
    }

    /// Where a session opens: the fork while it runs or once it's installed in /Applications, since opening the
    /// official one takes the paradev:// links back.
    public static func inUse(running: Set<String>, forkInstalled: Bool = false) -> ParadevApp {
        running.contains(fork.bundleId) || forkInstalled ? .fork : .official
    }

    /// The fork's installed copy. A release build elsewhere (a build folder) doesn't count.
    public static let forkInstallPath = "/Applications/Paradev Fleet.app"
}
