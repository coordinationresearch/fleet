import Foundation

/// The collector the Macs item runs: the installed menu.py, which reads every Mac in hosts.json, or the copy inside the
/// public app (public/overlay/macload/alone.py), which reads only the Mac it's on, for someone who has no clone.
struct MacsCollector: Equatable, Sendable {
    var python: String
    /// What goes to Python before the command's own words.
    var arguments: [String]
    /// The script, which `Host.near` looks beside for hosts.json.
    var script: String
    /// Whether it's the bundled copy.
    var alone = false

    /// The bundled copy only while neither the installed collector nor its hosts.json is there: with either, someone set
    /// up the clone here, and a half-finished install says so instead of dropping their other Macs. `override` is
    /// FLEET_MACS_MENU, which always wins. Nil when there's nothing to run.
    static func pick(override: String?, installed: URL, bundled: String?, python: String?,
                     exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> MacsCollector? {
        let menu = override ?? installed.appendingPathComponent("menu.py").path
        if exists(menu) { return MacsCollector(python: "/usr/bin/python3", arguments: ["-I", menu], script: menu) }
        guard override == nil, !exists(installed.appendingPathComponent("hosts.json").path),
              let bundled, exists(bundled), let python else { return nil }
        // -B, since a __pycache__ inside the app would break its signature. The real Python and never /usr/bin/python3,
        // which opens macOS's installer when the tools go away between the check and the run.
        return MacsCollector(python: python, arguments: ["-I", "-B", bundled], script: bundled, alone: true)
    }

    static func current() -> MacsCollector? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("mac-load/alone.py").path
        return pick(override: MacsStore.menuOverride, installed: Readers.macLoadInstalled, bundled: bundled, python: Readers.python())
    }

    func run(_ words: [String], timeout: TimeInterval) async -> Data? {
        await Readers.run(python, arguments + words, timeout: timeout)
    }
}

extension MacsReading {
    /// How long a missed reading of an `alone` Mac shows the last good one, as menu.py's HOLD_SECS does for other Macs.
    static let holdFor: TimeInterval = 60

    /// The last good reading of an `alone` Mac, from `at`, once a later one missed. Up to `holdFor` it stays, marked with
    /// its age. Past that the Mac has no current reading, and its last one goes in `quiet` with its time and why.
    func missed(at: Date, why: String, now: Date) -> MacsReading {
        let age = max(0, now.timeIntervalSince(at))
        var out = self
        out.quiet = [:]
        out.macs = macs.map { mac in
            var held = mac
            if age <= Self.holdFor {
                held.stale_s = Int(age)
                held.stale_error = why
                return held
            }
            out.quiet?[mac.key] = Quiet(ts: at.timeIntervalSince1970, entry: mac, why: why, reach: nil)
            return Mac(key: mac.key, name: mac.name, role: mac.role, color: mac.color, symbol: mac.symbol, here: mac.here,
                       status: "unreachable", level: 1, error: why, alone: true)
        }
        return out
    }
}
