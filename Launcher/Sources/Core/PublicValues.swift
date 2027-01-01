import Foundation

/// The values that depend on who builds the launcher.
nonisolated public enum ThisBuild {
    public static let launcherID = AppID.installed
    public static let forkID = "com.coordinationresearch.paradev-fleet"
    public static let fleetID = "org.coordinationresearch.fleet"
    /// The AI Gateway's key. Without one, no prompt leaves this Mac.
    static let gatewayKey = NSHomeDirectory() + "/.config/fleet/gateway.key"
    static let hosts = ["~/.local/share/fleet/mac-load/hosts.json"]
    /// A project the detector's rules name as an example, which `--snapshot` also draws first.
    public static let exampleProject = "Garden"
    /// Options that draw or time something and quit, before anything could be sent.
    static let checks: Set = ["--snapshot", "--time-openings", "--show-card"]
    /// What other apps' agent sessions put before their variables' names, which no command here inherits.
    static let sessionVariables: [String] = []
}
