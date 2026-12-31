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
    /// In Out at full power on a charger, builds run on this Mac until its battery is at 30% (saver.py's builds_here,
    /// 2026-12-26). Nil from an older saver.py.
    var builds_here: Bool? = nil
    /// The adapter's watts, nil on battery or from an older saver.py.
    var adapter_w: Double? = nil
    /// Seconds until Out ends by itself, while it sits on a real charger (saver.py's auto_end_tick); else nil.
    var auto_end_in: Double? = nil
    /// When auto_end_tick last ended Out ("2026-12-05T07:20:00", local time), or nil.
    var auto_ended: String? = nil
    /// End check-in was pressed while the move ran: no more sessions start, and Check-in ends once the session moving
    /// now finishes. Nil from an older saver.py.
    var ending: Bool? = nil
    /// A Check in waits for Out's move to finish the sessions it's on, with Check-in not on yet (saver.py's
    /// check_in_waits, 2026-12-30). Nil from an older saver.py.
    var check_in_waiting: Bool? = nil
    /// Out's move of this Mac's sessions to the workers (saver.py's out-move), nil out of Out or from an older saver.py.
    var out_move: OutMove? = nil

    struct OutMove: Codable, Equatable, Sendable {
        /// "waiting" (for its first run or the next try), "moving" or "done".
        var state: String
        var moved = 0
        /// Moved, but an agent may still run here too. nil from a saver.py that doesn't say.
        var look: Int? = nil
        /// How many a later try may still move; nil before a run has listed them.
        var left: Int? = nil
        /// Sessions that don't move, such as one on main.
        var stays = 0
        var total: Int? = nil
        /// False when the last run ended before it could list the sessions, as with no worker answering.
        var reached: Bool? = nil
        /// It waits, since the Mac is at full power on a weak charger with battery to spare (saver.py's full_on_weak,
        /// 2026-12-27). nil from an older saver.py.
        var held: Bool? = nil

        /// How far it is, for the banner's bar: nil once it's done, while it's held, or before a run has listed the sessions.
        var progress: Double? {
            let gone = moved + (look ?? 0)
            guard state != "done", held != true, let all = total ?? left.map({ gone + $0 }), all > 0 else { return nil }
            return Double(gone) / Double(all)
        }

        /// What has gone so far, a sentence each: the ones that need a look, then the ones that moved.
        var gone: [String] {
            let looks = look ?? 0
            return [looks > 0 ? "\(looks) need\(looks == 1 ? "s" : "") a look." : nil,
                    moved > 0 ? "\(moved)\(looks > 0 ? "" : " session\(moved == 1 ? "" : "s")") moved." : nil].compactMap { $0 }
        }

        /// The Out banner's line, or nil when there's nothing to say. A session that needs him goes first.
        var line: String? {
            let open = "Keep the lid open."
            let looks = look ?? 0
            let need = looks > 0 ? "\(looks) need\(looks == 1 ? "s" : "") a look" : nil
            let gone = moved > 0 ? "\(moved)\(need == nil ? " session\(moved == 1 ? "" : "s")" : "") moved" : nil
            switch state {
            case "moving":
                return total.map { "Moving sessions, \(moved + looks) of \($0). \(open)" } ?? "Moving sessions. \(open)"
            case "waiting":
                if gone == nil, need == nil, left == nil {
                    return reached == false ? "No session moved yet, still trying. \(open)" : "Sessions are about to move. \(open)"
                }
                let rest = left.map { "\($0) still to go" } ?? "the rest still to go"
                return [need, [gone ?? "No session moved yet", rest].joined(separator: ", "), open]
                    .compactMap { $0.map { $0.hasSuffix(".") ? $0 : $0 + "." } }.joined(separator: " ")
            default:
                let counts = [gone, stays > 0 ? "\(stays) stay\(stays == 1 ? "s" : "")\(need == nil ? " here" : "")" : nil].compactMap { $0 }
                if counts.isEmpty && need == nil { return nil }
                if need == nil && gone == nil { return "No session moved, " + counts[0] + "." }
                return [need.map { $0 + " before you close the lid." }, counts.isEmpty ? nil : counts.joined(separator: ", ") + "."]
                    .compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    /// This read as the mode row shows it: a Check in that waits for Out's move is Check-in, so End check-in is there to
    /// stop it. saver's own `mode` stays Out or off until Check-in is on, since heavy and away go by it.
    var shown: SaverState {
        guard check_in_waiting == true, mode != "check-in" else { return self }
        var s = self
        s.mode = "check-in"
        s.move = "moving"
        return s
    }

    /// Whether Out keeps the sessions here for now. A Low power press ends that at once, before saver answers.
    var staying: Bool { out_move?.held == true && low_power != true }

    /// Out's banner lines: how its move goes, then where builds run once that isn't the worker. nil when neither has
    /// anything to say.
    var outLines: String? {
        let burning = builds_here == true && low_power != true
        if staying, let move = out_move {
            let what = burning ? "essions, builds and tests stay" : "essions stay"
            let rest = (move.gone.isEmpty ? "S" + what : "The other s" + what) + " here until you unplug or the battery is at 30%."
            return (move.gone + [rest]).joined(separator: " ")
        }
        let builds = burning ? "Builds and tests run here until the battery is at 30%." : nil
        let lines = [out_move?.line, builds].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    static let script = Readers.macLoad.appendingPathComponent("saver.py")

    static func read() async -> SaverState? {
        guard let data = await Readers.run("/usr/bin/python3", ["-I", script.path, "--json"], timeout: 15) else { return nil }
        return try? JSONDecoder().decode(SaverState.self, from: data)
    }

    /// `saver check-in`: turns Check-in mode on, then runs `away --move` under the lock Fleet's Away button takes
    /// (slice 7), so Fleet runs it without lockf of its own. `pressed` is when he pressed Check in: an End check-in
    /// after it stops the check-in, even one that ran before this command got going.
    static func checkInCommand(script: URL = script, pressed: Date = .now) -> (URL, [String]) {
        (URL(fileURLWithPath: "/usr/bin/python3"), ["-I", script.path, "check-in", "--pressed", "\(pressed.timeIntervalSince1970)"])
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
        return "Fans may not be on \(mode). Set them in the Macs popover."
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
        s.check_in_waiting = nil
        s.out_move = mode == "out" ? OutMove(state: "waiting") : nil
        s.builds_here = nil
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
