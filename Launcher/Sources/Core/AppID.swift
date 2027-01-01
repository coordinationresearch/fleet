import Foundation

nonisolated public enum AppID {
    /// The installed app's bundle ID, which names its folders in Caches, its log and its trigger. An ad hoc build ends in
    /// ".dev" and shares them.
    public static let installed: String = {
        let id = Bundle.main.bundleIdentifier ?? "paradev-launcher"
        return isAdHoc ? String(id.dropLast(4)) : id
    }()

    /// An ad hoc build can run beside the installed app, so it leaves that app's shortcuts and its lock alone.
    public static let isAdHoc = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
}
