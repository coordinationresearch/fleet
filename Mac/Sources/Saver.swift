import Foundation
#if os(macOS)
import IOKit.ps
#endif

/// The battery saver's state from `saver.py --json` (macload/saver.py), and the `saver check-in` command. The wake
/// nudge (plan slice 9) and the Battery item's mode row (slice 1) both use it; `AwayStore.checkIn` runs the command
/// and shows its lines in the Macs popover's Away section.
struct SaverState: Codable, Equatable, Sendable {
    var mode: String
    var why: String
    /// On battery or a small adapter (a power bank reads as a 65 W charger); nil while saver's power reading is stale.
    var on_the_move: Bool?
    /// The Check-in move's outcome, which saver records: "moving", "done" (every session moved and no agent is left
    /// on this Mac), "partial", or nil before any move. Only "done" lets Fleet say the lid can close.
    var move: String? = nil
    /// Whether Low Power Mode is on now. Out doesn't follow it since 2026-12-16, so Out can run at full power; nil
    /// while pmset is unread, or from an older saver.py.
    var low_power: Bool? = nil
    /// The adapter's watts, nil on battery or from an older saver.py.
    var adapter_w: Double? = nil
    /// Seconds until Out ends by itself, while it sits on a real charger (saver.py's auto_end_tick); else nil.
    var auto_end_in: Double? = nil
    /// When auto_end_tick last ended Out ("2026-12-05T07:20:00", local time), or nil.
    var auto_ended: String? = nil
    /// End check-in was pressed while the move ran: no more sessions start, and Check-in ends once the session moving
    /// now finishes. Nil from an older saver.py.
    var ending: Bool? = nil

    static let script = Readers.macLoad.appendingPathComponent("saver.py")

    static func read() async -> SaverState? {
        guard let data = await Readers.run("/usr/bin/python3", ["-I", script.path, "--json"], timeout: 15) else { return nil }
        return try? JSONDecoder().decode(SaverState.self, from: data)
    }

    /// `saver check-in`: turns Check-in mode on, then runs `away --move` under the lock Fleet's Away button takes
    /// (slice 7), so Fleet runs it without lockf of its own.
    static func checkInCommand(script: URL = script) -> (URL, [String]) {
        (URL(fileURLWithPath: "/usr/bin/python3"), ["-I", script.path, "check-in"])
    }

    /// `saver out` and `saver off`, which the mode row's Go out and End out run. `--outcome` ends
    /// them with a line that says whether they ran, for `MacsStore.outcome`.
    static func command(_ verb: String, script: URL = script) -> (URL, [String]) {
        (URL(fileURLWithPath: "/usr/bin/python3"), ["-I", script.path, verb, "--outcome"])
    }

    /// What to say when `saver out` or `saver off` ended with fans that may not have changed (saver.py's set_fans), or
    /// nil. Out and the power modes stand either way, so saver's outcome doesn't count it.
    static func fanTrouble(_ output: String) -> String? {
        guard output.contains("The fans may not be ") else { return nil }
        let mode = output.contains("The fans may not be automatic") ? "Automatic" : "Follow load"
        return "The fans may not have switched to \(mode). Set them in the Macs popover."
    }

    /// What a press for `mode` shows before saver answers: the mode, with its reason and the move's outcome left for
    /// saver's next read, except that a Check-in shows its move as running, since pressing Check in starts one, and Out
    /// and Off show the Low Power Mode they set (`saver out` turns it on, `saver off` sets High).
    static func expecting(_ mode: String, from s: SaverState) -> SaverState {
        var s = s
        s.mode = mode
        s.why = ""
        s.move = mode == "check-in" ? "moving" : nil
        s.auto_end_in = nil
        if mode == "out" { s.low_power = true } else if mode == "off" { s.low_power = false }
        return s
    }

    /// `saver power low|high`, the Out banner's Full power and Low power: both sources' power mode, with Out left on.
    static func powerCommand(low: Bool, script: URL = script) -> (URL, [String]) {
        (URL(fileURLWithPath: "/usr/bin/python3"), ["-I", script.path, "power", low ? "low" : "high"])
    }

    /// macOS's own answer when saver's power reading is stale: true on battery.
    static func onBattery() -> Bool? {
        #if os(macOS)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
        return type == kIOPSBatteryPowerValue
        #else
        return nil
        #endif
    }
}
