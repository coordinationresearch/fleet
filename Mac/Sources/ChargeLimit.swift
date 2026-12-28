import Foundation
#if os(macOS)
import ObjectiveC
#endif

/// How far macOS took a write to the charge limit: all of it, none of it (it refused the first call, so nothing
/// changed), or part (it set the limit but didn't turn it on, so the limit it keeps changed while charging stays as it
/// was).
enum ChargeWrite: Equatable, Sendable { case took, refused, partly }

/// macOS's own Charge Limit (System Settings > Battery > Charging, macOS 26.4 and later), read and set
/// through PowerUISmartChargeClient in the private PowerUI framework, as System Settings does. It needs
/// no root. The calls and their types follow batt (github.com/charlie0129/batt, pkg/powerui/powerui.m);
/// on macOS 27 Apple gates the SMC charge keys, so this is the only way in. `pmset -g battlimit` shows the
/// result. Set at 80% on all three Macs on 2026-11-25.
@MainActor
enum ChargeLimit {
    /// What Fleet sets by default and goes back to after a top-up.
    static let standard = 80

    #if os(macOS)
    /// PowerUI's client. Tests pass their own object to `read`, `gauging` and `set`, which call it as they call this.
    static let client: NSObject? = {
        guard dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/Versions/A/PowerUI", RTLD_NOW) != nil,
              let cls = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type else { return nil }
        let alloc = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
        return alloc?.perform(NSSelectorFromString("initWithClientName:"), with: "fleet")?.takeUnretainedValue() as? NSObject
    }()

    /// PowerUI's error out-params are `NSError **` (autoreleasing, +0): each call's type takes them as
    /// `AutoreleasingUnsafeMutablePointer`. As `UnsafeMutablePointer<NSError?>`, Swift took the error as its own and
    /// released it, and the autorelease pool released it again: Fleet crashed at launch on Forge, the
    /// first Mac with no charge limit, where `smartChargingUIState:...withError:` answers with an error (code 4).
    typealias ErrorOut = AutoreleasingUnsafeMutablePointer<NSError?>

    private static func imp<T>(_ name: String, _: T.Type, on client: NSObject?) -> (NSObject, Selector, T)? {
        guard let c = client else { return nil }
        let sel = NSSelectorFromString(name)
        guard c.responds(to: sel), let m = c.method(for: sel) else { return nil }
        return (c, sel, unsafeBitCast(m, to: T.self))
    }

    /// The limit in percent while one is on, 100 while charging goes to full, nil where macOS has no charge limit.
    static func read() -> Int? { read(on: client) }

    static func read(on client: NSObject?) -> Int? {
        typealias Supported = @convention(c) (AnyObject, Selector) -> Bool
        typealias Limit = @convention(c) (AnyObject, Selector, ErrorOut?) -> UInt8
        typealias Enabled = @convention(c) (AnyObject, Selector, ErrorOut?) -> UInt64
        guard let (c, s, supported) = imp("isMCLSupported", Supported.self, on: client), supported(c, s),
              let (_, ls, limit) = imp("getMCLLimitWithError:", Limit.self, on: client),
              let (_, es, enabled) = imp("isMCLCurrentlyEnabled:", Enabled.self, on: client) else { return nil }
        var error: NSError?
        let on = enabled(c, es, &error)
        guard error == nil else { return nil }
        let pct = Int(limit(c, ls, &error))
        guard error == nil else { return nil }
        return on != 0 && (1..<100).contains(pct) ? pct : 100
    }

    /// Whether macOS is charging to full past the limit to recalibrate the battery gauge, as it does after the
    /// battery runs flat (its log: "Battery mitigations are in place, MCL will be ignored"; Nova at 98% on
    /// 2026-12-10 after dying twice overnight). PowerUI names the state, so this compares the name, not its number (18).
    static func gauging() -> Bool { gauging(on: client) }

    static func gauging(on client: NSObject?) -> Bool {
        typealias State = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>,
                                          UnsafeMutablePointer<ObjCBool>, ErrorOut?) -> Bool
        typealias Name = @convention(c) (AnyClass, Selector, UInt64) -> NSString?
        guard let (c, s, read) = imp("smartChargingUIState:chargeLimit:chargingOverrideAllowed:withError:", State.self, on: client),
              let utils = NSClassFromString("PowerUISmartChargeUtilities") else { return false }
        let ns = NSSelectorFromString("stringForSmartChargingUIState:")
        guard let m = class_getClassMethod(utils, ns) else { return false }
        var state: UInt64 = 0, limit: UInt64 = 0, override = ObjCBool(false), error: NSError?
        guard read(c, s, &state, &limit, &override, &error), error == nil else { return false }
        return unsafeBitCast(method_getImplementation(m), to: Name.self)(utils, ns, state) == "ChargingUpForGauging"
    }

    /// Sets the limit; 100 turns it off so the battery charges to full. Says how far macOS took it.
    @discardableResult
    static func set(_ pct: Int) -> ChargeWrite { set(pct, on: client) }

    @discardableResult
    static func set(_ pct: Int, on client: NSObject?) -> ChargeWrite {
        typealias SetLimit = @convention(c) (AnyObject, Selector, UInt8, ErrorOut?) -> Bool
        typealias Toggle = @convention(c) (AnyObject, Selector, ErrorOut?) -> Bool
        if pct >= 100 {
            guard let (c, s, disable) = imp("disableMCL:", Toggle.self, on: client) else { return .refused }
            return steps(pct, setLimit: { _ in false }, enable: { false }, disable: {
                var error: NSError?
                return disable(c, s, &error) && error == nil
            })
        }
        guard let (c, s, setLimit) = imp("setMCLLimit:error:", SetLimit.self, on: client), let (_, es, enable) = imp("enableMCL:", Toggle.self, on: client) else {
            return .refused
        }
        return steps(pct, setLimit: { pct in
            var error: NSError?
            return setLimit(c, s, pct, &error) && error == nil
        }, enable: {
            var error: NSError?
            return enable(c, es, &error) && error == nil
        }, disable: { false })
    }
    #else
    /// iOS has no charge limit to read or set.
    static func read() -> Int? { nil }
    static func gauging() -> Bool { false }
    @discardableResult static func set(_ pct: Int) -> ChargeWrite { .refused }
    #endif

    /// PowerUI's calls for a write, in order, and how far it got: 100 turns the limit off in one call; any other
    /// limit from 50 to 99 is set, then turned on, so a failure at the second call took part of it.
    static func steps(_ pct: Int, setLimit: (UInt8) -> Bool, enable: () -> Bool, disable: () -> Bool) -> ChargeWrite {
        if pct >= 100 { return disable() ? .took : .refused }
        guard (50..<100).contains(pct), setLimit(UInt8(pct)) else { return .refused }
        return enable() ? .took : .partly
    }
}

/// The popover's top-up: charge to full now, and put the limit back once the Mac is unplugged.
/// `restore` is the limit to go back to, kept across restarts so a relaunch mid top-up still restores it.
struct ChargeTopUp: Codable, Equatable {
    var restore: Int?

    /// What to set after a reading, if anything: the saved limit once the charger is gone.
    func afterReading(external: Bool) -> Int? {
        external ? nil : restore
    }
}

/// How the battery sits against the charge limit, for the menu bar.
enum LimitState: Equatable, Sendable {
    /// No limit, a top-up, off the charger, charging up to the limit, more than `slack` under it, or draining there for
    /// longer than a spike (`outrun`).
    case none
    /// On the charger, at the limit or up to `slack` under it, and not charging: macOS holds it there, and lets the
    /// battery cover load the adapter doesn't (-0.4 to -6.9 W at 80% on 2026-12-07). That isn't draining, and it has
    /// no time to empty.
    case holding(Int)
    /// Over the limit on the charger and not charging: macOS is bringing it down, as it does.
    case settling(Int)
    /// Charging past the limit by more than `slack`, or held over it on the charger for an hour without draining.
    case notHolding(Int)
    /// macOS charging to full past the limit on purpose, to recalibrate the battery gauge (ChargeLimit.gauging).
    /// It charges as if there were no limit, and the limit takes over again once the gauge has its full reading.
    case calibrating(Int)

    static let slack = 5

    /// The limit while macOS keeps to it (holding at it, or settling down to it), which the item marks on its icon.
    var keeping: Int? {
        switch self {
        case .holding(let l), .settling(let l): l
        case .none, .notHolding, .calibrating: nil
        }
    }

    /// Whether the limit stops the battery where it is: no time to full or empty, and no projection.
    var stops: Bool {
        switch self {
        case .holding, .settling, .notHolding: true
        case .none, .calibrating: false
        }
    }

    /// `day` is the minute samples, newest last; `now` in seconds; `gauging` is ChargeLimit.gauging.
    static func of(_ r: BatteryReading, limit: Int?, toppingUp: Bool, day: [BatterySample], now: Double, gauging: Bool = false) -> LimitState {
        guard let limit, limit < 100, !toppingUp, r.external else { return .none }
        if gauging { return .calibrating(limit) }
        if r.pct <= limit {
            return r.state != .charging && r.pct >= limit - slack && !outrun(r, day: day, now: now) ? .holding(limit) : .none
        }
        if r.state == .charging && r.pct > limit + slack { return .notHolding(limit) }
        let hour = day.filter { now - $0.t <= 3600 }
        let stuck = hour.count >= 50 && (hour.first.map { now - $0.t >= 3300 } ?? false)
            && hour.allSatisfy { $0.ac && $0.pct > limit + slack && $0.batt > -0.5 }
        return stuck ? .notHolding(limit) : .settling(limit)
    }

    /// Whether the load has outrun the charger: the battery has given more than 10 W in every sample across the last five
    /// minutes, with no gap a sleep could have left, and still does. Under the limit that's draining, where a shorter
    /// spike is macOS holding it.
    static func outrun(_ r: BatteryReading, day: [BatterySample], now: Double) -> Bool {
        let last = Array(day.suffix(6))  // a minute apart, or up to 70 s: readings come every 10 s
        guard r.batteryW < -10, last.count == 6, last.allSatisfy({ $0.ac && $0.batt < -10 }) else { return false }
        let times = last.map(\.t)
        return times[5] - times[0] > 299 && now - times[5] <= 90 && zip(times.dropFirst(), times).allSatisfy { $0 - $1 <= 90 }
    }
}
