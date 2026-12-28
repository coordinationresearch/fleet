import Foundation
import SwiftUI

/// A Claude account that one Mac can't use: its login there expired, or that Mac's cswap never had it.
struct LoginTrouble: Equatable, Sendable, Codable {
    var mac: String
    /// cswap there lacks the account, rather than holding a dead login.
    var missing: Bool
    /// When a fresh reading first showed it. Nil when only a kept reading has.
    var since: Date?
    /// relogin's newest try there: when it started, how it ended (nil while it runs), and why it failed.
    var tried: Date?
    var ok: Bool?
    var why: String?
    /// The try ended before relogin began a login, so it sent no email and is made again within the hour.
    var early: Bool?
}

/// One line of relogin's tries.json, on the Mac that ran it.
struct LoginTry: Equatable, Sendable, Codable {
    var email: String
    /// hosts.json's label.
    var mac: String
    var at: Double
    var ok: Bool?
    var why: String?
    /// Fleet's own line, from when it started relogin. relogin's are later, so they win once it begins a login.
    var early: Bool?

    static func parse(_ data: Data?) -> [LoginTry] {
        struct File: Decodable { var tries: [LoginTry] }
        return data.flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.tries ?? []
    }

    #if os(macOS)
    /// The tries this Fleet started.
    static var started: [LoginTry] {
        get { UserDefaults.standard.data(forKey: "logins.started").flatMap { try? JSONDecoder().decode([LoginTry].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "logins.started") }
    }

    static func here() -> [LoginTry] {
        parse(try? Data(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/relogin/tries.json")))
    }
    #endif
}

/// Dates each login's trouble and says which the daily Mac should try to fix.
enum LoginWatch {
    /// UserDefaults' key for the clocks: account, Mac and kind to when a fresh reading first showed it.
    static let clockKey = "logins.since"
    /// relogin stops by itself within 35 minutes.
    static let tryLimit: TimeInterval = 40 * 60
    /// Leaves alone an account that is being added or taken off the Macs one by one, and an expiry relogin is already on.
    static let firstTry: TimeInterval = 3600
    /// Each try sends a sign-in email and takes Safari on a worker for minutes.
    static let retry: TimeInterval = 12 * 3600

    static func key(_ sub: Sub, _ mac: String, missing: Bool) -> String {
        "\(Alerts.loginAccount(sub)).\(mac).\(missing ? "missing" : "expired")"
    }

    /// Each sub with its troubles, dated. `own` names this Mac, and `fresh` the Macs read this time, this one included:
    /// only those start or clear a clock, so a Mac out of reach keeps its own.
    static func mark(_ subs: [Sub], own: String, fresh: Set<String>, tries: [LoginTry], hosts: [Host],
                     clock: inout [String: Double], now: Date) -> [Sub] {
        var live: Set<String> = []
        let out = subs.map { sub in
            var s = sub
            s.loginTroubles = sub.troubles(own: own).map { t in
                var t = t
                let key = key(sub, t.mac, missing: t.missing)
                live.insert(key)
                if clock[key] == nil, fresh.contains(t.mac) { clock[key] = now.timeIntervalSince1970 }
                t.since = clock[key].map { Date(timeIntervalSince1970: $0) }
                let host = hosts.first { $0.name == t.mac }
                let last = tries.filter { $0.email.caseInsensitiveCompare(sub.email ?? "") == .orderedSame
                    && (host?.answers(to: $0.mac) ?? ($0.mac == t.mac)) }.max { $0.at < $1.at }
                // A login that worked before this trouble began is an older story.
                if let last, last.ok != true || last.at > clock[key] ?? 0 {
                    (t.tried, t.ok, t.why, t.early) = (Date(timeIntervalSince1970: last.at), last.ok, last.why, last.early)
                }
                return t
            }
            if s.loginTroubles?.isEmpty == true { s.loginTroubles = nil }
            return s
        }
        for key in clock.keys where !live.contains(key) {
            if fresh.contains(where: { key.hasSuffix(".\($0).missing") || key.hasSuffix(".\($0).expired") }) { clock[key] = nil }
        }
        return out
    }

    /// The trouble to try next, the longest standing first.
    static func due(_ subs: [Sub], fresh: Set<String>, now: Date) -> (sub: Sub, trouble: LoginTrouble)? {
        subs.flatMap { sub in (sub.loginTroubles ?? []).map { (sub: sub, trouble: $0) } }
            .filter { sub, t in
                guard sub.email != nil, fresh.contains(t.mac), let since = t.since, now.timeIntervalSince(since) >= firstTry else { return false }
                // A try from before this trouble began was for the one it fixed.
                guard let tried = t.tried, tried >= since else { return true }
                return now.timeIntervalSince(tried) >= (t.early == true ? firstTry : retry)
            }
            .min { ($0.trouble.since ?? now) < ($1.trouble.since ?? now) }
    }
}

extension Sub {
    /// Where its login is out, without dates: this Mac's own first.
    func troubles(own: String) -> [LoginTrouble] {
        (needsLogin && disabled != true ? [LoginTrouble(mac: own, missing: false)] : [])
            + loginExpiredOn.map { LoginTrouble(mac: $0, missing: false) } + missingOn.map { LoginTrouble(mac: $0, missing: true) }
    }
    var loginExpired: Bool { (needsLogin && disabled != true) || !loginExpiredOn.isEmpty }
    var loginOut: Bool { loginExpired || !missingOn.isEmpty }
}

/// What the red box on an account's details says: one for its expired logins and one for the Macs that lack it.
struct LoginNotice: Equatable {
    var title: String
    var line: String
    var since: Date?

    static func all(_ sub: Sub, now: Date = .now) -> [LoginNotice] {
        // A feed from an older build names the Macs without dates.
        let troubles = sub.loginTroubles ?? sub.troubles(own: "")
        return [false, true].compactMap { missing in
            let these = troubles.filter { $0.missing == missing }
            guard !these.isEmpty else { return nil }
            let macs = these.map(\.mac).filter { !$0.isEmpty }
            let names = macs.count > 2 ? "\(macs[0]) and \(macs.count - 1) more Macs" : macs.joined(separator: " and ")
            let title = missing ? "Not logged in" : "Login expired"
            return LoginNotice(title: names.isEmpty ? title : "\(title) on \(names)", line: line(these, now: now),
                               since: these.compactMap(\.since).min())
        }
    }

    /// How the newest try went, naming its Mac when the title has several.
    static func line(_ troubles: [LoginTrouble], now: Date) -> String {
        guard let last = troubles.filter({ $0.tried != nil }).max(by: { $0.tried! < $1.tried! }), let at = last.tried else { return "No login tried yet" }
        let when = past(at, now: now), on = troubles.count > 1 ? " on \(last.mac)" : ""
        switch last.ok {
        case true?: return "Logged in\(on) \(when), not seen yet"
        case false?: return "Last try\(on) \(when): \(last.why ?? "it didn't finish")"
        case nil: return now.timeIntervalSince(at) < LoginWatch.tryLimit ? "Logging it in\(on) now" : "Last try\(on) \(when): it didn't finish"
        }
    }

    /// "7:40pm" today, "yesterday 7:40pm", "Wed 7:40pm" within the week, else "Dec 15".
    static func past(_ d: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return Format.time(d) }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) { return "yesterday " + Format.time(d) }
        return now.timeIntervalSince(d) < 6 * 86_400 ? Format.weekday(d) + " " + Format.time(d) : Format.day(d)
    }

    /// "12 min", "3 hours", "10 days".
    static func age(_ since: Date, now: Date) -> String {
        let m = max(1, Int(now.timeIntervalSince(since) / 60)), h = m / 60
        if m < 60 { return "\(m) min" }
        if h < 48 { return h == 1 ? "1 hour" : "\(h) hours" }
        return "\(h / 24) days"
    }
}

/// The row's warning that a login is out somewhere, which its details explain.
struct LoginMark: View {
    static let gap: CGFloat = 5
    static var width: CGFloat { ceil(size * 1.2) }
    private static var size: CGFloat { PlatformFont.preferredFont(forTextStyle: .caption1).pointSize }
    var sub: Sub
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").resizable().scaledToFit()
            .frame(width: Self.width, height: Self.width).foregroundStyle(Theme.red)
            .accessibilityLabel(LoginNotice.all(sub).map(\.title).joined(separator: ", "))
    }
}

/// The red box: what's out and where, for how long, and how the last try to fix it went.
struct LoginBox: View {
    var sub: Sub
    var body: some View {
        EachMinute {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(LoginNotice.all(sub), id: \.title) { n in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(n.title).fontWeight(.medium)
                            Text(n.line).font(.caption).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if let since = n.since { Text(LoginNotice.age(since, now: .now)).fontWeight(.semibold).foregroundStyle(Theme.red).fixedSize() }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
