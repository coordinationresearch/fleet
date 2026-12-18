import Foundation

/// One press of a control in Fleet's popovers, as a value. The store whose button it is hands it to its
/// `ControlRunner`, which on this Mac runs the store's own code, as the buttons always have.
enum Control: Equatable, Sendable {
    /// A Mac's power mode (low, auto or high) for one power source (battery or charger), by the Mac's hosts.json key.
    case powerMode(mac: String, mode: String, source: String)
    /// A Mac's fans: follow, pinned or auto.
    case fans(mac: String, mode: String)
    /// Stops a process and what it started, by its pid and start time (microseconds since the epoch) from the Macs
    /// reading, so a pid reused since the reading is refused.
    case stop(mac: String, pid: Int, start: Int)
    /// Shuts one simulator down, by its UDID.
    case simShutdown(mac: String, udid: String)
    /// Runs networkQuality once on a Mac. Only on the Mac: no other runner has a speed test.
    case speedTest(mac: String)
    /// The battery saver's Go out, and its End out and End check-in (`saver off`).
    case saverOut, saverOff
    /// The Battery popover's charge limit: Top up to 100%, Cancel top-up, and Limit to 80%.
    case chargeTopUp, chargeCancel, chargeLimit

    /// The control's name, the same in every release.
    var name: String {
        switch self {
        case .powerMode: "powermode"
        case .fans: "fans"
        case .stop: "stop"
        case .simShutdown: "sim-shutdown"
        case .speedTest: "speedtest"
        case .saverOut: "saver.out"
        case .saverOff: "saver.off"
        case .chargeTopUp: "charge.topup"
        case .chargeCancel: "charge.cancel"
        case .chargeLimit: "charge.limit"
        }
    }

    /// The Mac it acts on, by hosts.json key; nil for the controls that act on the Mac whose Battery popover shows.
    var mac: String? {
        switch self {
        case .powerMode(let mac, _, _), .fans(let mac, _), .stop(let mac, _, _), .simShutdown(let mac, _), .speedTest(let mac): mac
        default: nil
        }
    }
}

/// What came of a press, in three kinds: it ran, it was refused and changed nothing, or it may have run (part of it,
/// or with no answer to say).
struct ControlOutcome: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable { case ran, refused, unsure }

    var kind: Kind
    /// What happened, in a line: the command's own output, Fleet's words, or the runner's answer.
    var line: String

    static func ran(_ line: String) -> ControlOutcome { ControlOutcome(kind: .ran, line: line) }
    static func refused(_ line: String) -> ControlOutcome { ControlOutcome(kind: .refused, line: line) }
    static func unsure(_ line: String) -> ControlOutcome { ControlOutcome(kind: .unsure, line: line) }
}

/// Who runs a store's presses. Each store's action methods build a `Control` and hand it here, and its views don't
/// change either way.
enum ControlRunner {
    /// This Mac, with the store's own code: each button does what it always did.
    case here
    /// Somewhere else, which answers what came of the press: another device's runner, or a test's recorder.
    case elsewhere(@MainActor (Control) async -> ControlOutcome)
}

/// A press shown before its answer: the control shows
/// `value` at once. A read that still says `from`, the value before the press, is the old state: it's set aside while
/// the press runs and for `holdFor` after it ran. Any other read ends the press.
struct Pressed<V: Equatable>: Equatable {
    var value: V
    var from: V?
    /// When reads of `from` stop being set aside: nil while the press runs.
    var until: Date?
    /// The values of earlier presses this one replaced before they settled: reads of them are old too.
    var passed: [V] = []
    /// Tells two presses of the same value apart, so an older press's end leaves a newer one alone.
    var id = UUID()

    /// A press of `value` that replaces `earlier`, if one is still showing: it keeps `earlier`'s `from`, and reads of
    /// `earlier`'s value are set aside too.
    static func replacing(_ earlier: Pressed?, with value: V, from read: V?) -> Pressed {
        guard let earlier else { return Pressed(value: value, from: read) }
        return Pressed(value: value, from: earlier.from, passed: earlier.passed + [earlier.value])
    }

    static var holdFor: TimeInterval { 20 }

    /// Whether `read` is the state from before the press, so the control keeps showing `value`.
    func setsAside(_ read: V?, now: Date) -> Bool {
        guard read != value, read == from || read.map(passed.contains) == true else { return false }
        return until.map { now < $0 } ?? true
    }

    /// What the control shows: `value` while `read` is set aside, else `read`.
    func shown(_ read: V?, now: Date) -> V? { setsAside(read, now: now) ? value : read }
}
