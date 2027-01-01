import Foundation
import Observation
#if !os(macOS)
import SwiftUI
#endif

/// One of Fleet's four menu bar items, as the phone opens it: a card on the Fleet tab and a screen behind it.
public enum FleetItem: String, CaseIterable, Sendable, Hashable, Identifiable {
    case quotas, pipeline, macs, battery

    public var id: String { rawValue }

    /// The feed's parts its screen reads, its own reading first. The glance gives the Macs screen each Mac's name on its
    /// network and the iPhones' rows, and the Pipeline screen the Macs to name each one's sessions by.
    var parts: [String] {
        switch self {
        // Spend now and today's bar in Spend by day are Live's, which the pipeline part carries.
        case .quotas: ["quotas", "pipeline"]
        case .pipeline: ["pipeline", "pipeline-history", "glance"]
        case .macs: ["macs", "macs-history", "glance"]
        // The power mode row under Battery comes from the Macs reading.
        case .battery: ["daily", "macs"]
        }
    }

    /// The popover's width on the Mac, which the phone lays it out at.
    var width: CGFloat {
        switch self {
        case .quotas, .pipeline: 420
        case .macs: 440
        case .battery: 360
        }
    }

    public var title: String {
        switch self {
        case .quotas: "Quotas"
        case .pipeline: "Pipeline"
        case .macs: "Macs"
        case .battery: "Battery"
        }
    }

    /// The icon on its card on the Fleet tab and beside its screen's title.
    public var symbol: String {
        switch self {
        case .quotas: "chart.bar.fill"
        case .pipeline: "arrow.triangle.merge"
        case .macs: "desktopcomputer"
        case .battery: "bolt.batteryblock.fill"
        }
    }
}

/// What the Mac answered for one part, as the app hands it over. FeedParts.swift has the part's own shape.
public struct FleetFetched: Sendable {
    /// The part's whole file, `{"v", "at", "source", "problem", "state"}`; nil when `same` or when there is none.
    public var data: Data?
    /// The phone already holds the newest copy.
    public var same: Bool
    /// When the part last came from the Mac that wrote it, and why that failed, for an app that reads through another Mac.
    public var fetchedAt: Date?
    public var error: String?

    public init(data: Data?, same: Bool, fetchedAt: Date?, error: String?) {
        self.data = data
        self.same = same
        self.fetchedAt = fetchedAt
        self.error = error
    }
}


/// The phone's copy of Fleet: the four items' stores, which read nothing of their own there, shown from the feed's parts
/// as `fetch` brings them. A screen reads its item's parts every 10 seconds while it shows, sending each part's `at` back
/// as `have`, so a part that hasn't changed costs a short answer. Each part keeps its file's `at` and `problem` and why
/// the last read failed, so a screen says how old it is and why. The Macs reading comes in the phone's order, hosts.json's
/// with the daily Mac first, and no Mac in it is this one: what a Mac shows only for itself shows under the daily Mac.
///
/// The public copy only reads. It has no way to press a control, and the popovers leave their controls out.
///
/// With `disk`, each part that comes is kept, and a part's first read after a launch shows the kept copy first and sends
/// its `at` as `have`. A kept copy that doesn't decode is dropped, and the part starts empty. While the first read of a
/// part after a launch or a return to the app (`catchUp`) is on its way, an old or never-read part says it's updating.
///
/// It compiles on the Mac too, so the Mac's tests reach it; only the phone's FleetKit uses it.
@MainActor
@Observable
public final class FleetFeed {
    public typealias Fetch = @Sendable (_ part: String, _ have: Double?) async throws -> FleetFetched

    /// Where the phone keeps each part's file: the app's cache. `load` gives the kept file or nil, `save` keeps one.
    public struct Disk: Sendable {
        public var load: @Sendable (_ part: String) -> Data?
        public var save: @Sendable (_ part: String, _ file: Data) -> Void

        public init(load: @escaping @Sendable (_ part: String) -> Data?, save: @escaping @Sendable (_ part: String, _ file: Data) -> Void) {
            self.load = load
            self.save = save
        }
    }

    let macs: MacsStore
    let battery: BatteryStore
    let usage: QuotasStore
    let pipeline: PipelineStore
    /// Each part this copy has asked for, by name.
    private(set) var parts: [String: Part] = [:]
    /// The parts whose first read after a launch or a return is on its way.
    private(set) var updating: Set<String> = []
    /// The sections he opened or closed in the popovers.
    @ObservationIgnored let folds: Folds
    #if !os(macOS)
    /// Each item screen's picture, which slides in ahead of its popover.
    @ObservationIgnored let stills = FleetStills()
    #endif
    @ObservationIgnored private let fetch: Fetch
    @ObservationIgnored private let disk: Disk?
    @ObservationIgnored private var reading: Set<String> = []
    /// The parts whose last ask was answered, for a caller that waited on it.
    @ObservationIgnored private var answered: Set<String> = []
    /// The look for each part's kept copy, once a launch. A read that comes while one runs waits for it.
    @ObservationIgnored private var opening: [String: Task<Void, Never>] = [:]
    /// The parts not read since the launch or the last return to the app.
    @ObservationIgnored private var catchingUp: Set<String> = Set(FleetFeed.limits.keys)

    /// One part as this copy last saw it.
    struct Part: Equatable {
        /// The file's `at`, when its store last read, as written: the next ask sends it back as `have`.
        var at: Double?
        /// The hosts.json label of the Mac that wrote it.
        var source: String?
        /// The store's own failure line, from the file.
        var problem: String?
        /// `FleetFetched`'s `fetchedAt` and `error`.
        var fetchedAt: Date?
        var pullError: String?
        /// Why this copy's last ask failed: no answer came, or the file didn't read.
        var failure: String?
    }

    /// Past this age a part fades and says how old it is.
    static let limits: [String: TimeInterval] = [
        "quotas": 15 * 60, "pipeline": 6 * 60, "pipeline-history": 30 * 60, "macs": 60, "macs-history": 15 * 60,
        "daily": 3 * 60, "glance": 60,
    ]

    /// The part's name on screen.
    static func label(_ part: String) -> String {
        switch part {
        case "macs-history": "Load history"
        case "pipeline-history": "Pipeline history"
        case "daily": "Battery"
        default: part.prefix(1).uppercased() + part.dropFirst()
        }
    }

    public init(fetch: @escaping Fetch, disk: Disk? = nil, foldsIn defaults: UserDefaults? = nil) {
        folds = Folds(in: defaults)
        self.fetch = fetch
        self.disk = disk
        macs = .remote()
        battery = .remote()
        // Neither reads anything until its start(), which the phone never calls.
        usage = QuotasStore()
        pipeline = PipelineStore()
    }

    /// Asks for each of the item's parts at once, waiting on one already being asked for.
    public func read(_ item: FleetItem) async {
        // Every kept part shows before any ask goes, so the screen opens whole.
        await open(item.parts)
        await withTaskGroup(of: Void.self) { group in
            for part in item.parts { group.addTask { await self.read(part) } }
        }
    }

    /// Asks for every item's part that's past its limit or was never read, all at once, so a screen opens on current
    /// numbers. The Fleet tab calls it while it shows, before he taps a card. The reads are a task of their own: his tap
    /// ends the tab's, and the screen it opens waits on these same reads.
    public func readOld(now: Date = .now) async {
        await warm()
        guard !Task.isCancelled else { return }
        let old = Self.limits.keys.filter { !freshness($0, now: now).isFresh }
        await Task {
            await withTaskGroup(of: Void.self) { group in
                for part in old { group.addTask { await self.read(part) } }
            }
        }.value
    }


    /// Asks for one part. One already being asked for is waited on instead, and asked for again only when that ask got no
    /// answer: the Fleet tab's may be running when he taps, and the screen's first read isn't over until it is.
    func read(_ part: String) async {
        if reading.contains(part) {
            while reading.contains(part) {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            if answered.contains(part) { return }
            // Another that waited has asked again already.
            guard !reading.contains(part) else { return }
        }
        reading.insert(part)
        answered.remove(part)
        defer { reading.remove(part) }
        await open(part)
        let first = catchingUp.contains(part)
        if first { updating.insert(part) }
        defer { if first { updating.remove(part) } }
        let have = parts[part]?.at
        let got: FleetFetched
        do {
            got = try await fetch(part, have)
        } catch {
            // The screen closed mid-read: no news about the Mac, so the next read is still the first.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            catchingUp.remove(part)
            parts[part, default: Part()].failure = (error as? LocalizedError)?.errorDescription ?? "Your Mac didn't answer"
            return
        }
        catchingUp.remove(part)
        answered.insert(part)
        var p = parts[part] ?? Part()
        p.fetchedAt = got.fetchedAt
        p.pullError = got.error
        p.failure = nil
        if let data = got.data {
            do {
                try await take(part, data, into: &p)
                disk?.save(part, data)
            } catch {
                p.failure = "\(Self.label(part)) didn't read: \(error.localizedDescription)"
            }
        }
        parts[part] = p
    }

    /// The part's kept copy, once a launch, before its first ask: shown with its own `at`, which the ask sends as
    /// `have`. One that doesn't decode shows nothing, as before there was a copy.
    private func open(_ part: String) async {
        guard let disk, parts[part] == nil || opening[part] != nil else { return }
        // A task of its own, so a screen that closes doesn't cut short what another waits on.
        let task = opening[part] ?? Task { await openKept(part, disk) }
        opening[part] = task
        await task.value
    }

    private func open(_ parts: [String]) async {
        await withTaskGroup(of: Void.self) { group in
            for part in parts { group.addTask { await self.open(part) } }
        }
    }

    /// Shows every part's kept copy, asking for nothing, so each item's screen opens on its numbers. The
    /// app calls it at launch, before a card can be tapped.
    public func warm() async {
        await open(Array(Self.limits.keys))
    }

    #if !os(macOS)
    /// Takes the item screens' pictures (FleetStills) in the app's tint: each missing one, or with `missing` false each
    /// out of date too.
    public func takeStills(missing: Bool, tint: Color, while free: () -> Bool) async {
        await stills.take(self, missing: missing, tint: tint, while: free)
    }

    /// Whether every item with a reading has its picture.
    public var stillsTaken: Bool { FleetItem.allCases.allSatisfy { stills.image($0, self) != nil } }
    #endif

    private func openKept(_ part: String, _ disk: Disk) async {
        // Off the main actor: a file is up to 1 MB, and the cache parses it to check it.
        guard let data = await Task.detached(priority: .userInitiated, operation: { disk.load(part) }).value else { return }
        var p = Part()
        guard (try? await take(part, data, into: &p)) != nil, parts[part] == nil else { return }
        parts[part] = p
    }

    /// The app came back to the front: each part's next read is its first since, and an old part says it's updating
    /// while that read is on its way.
    public func catchUp() {
        catchingUp = Set(Self.limits.keys)
    }

    /// Decodes the file off the main actor and shows it in its store.
    private func take(_ part: String, _ data: Data, into p: inout Part) async throws {
        switch part {
        case "macs":
            var file = try await Self.decode(MacsStore.State.self, data)
            file.state.reading = file.state.reading.map(Self.phoneOrder)
            macs.apply(file.state)
            p.note(file)
        case "macs-history":
            let file = try await Self.decode(MacsStore.History.self, data)
            macs.apply(file.state)
            p.note(file)
        case "daily":
            let file = try await Self.decode(Feed.Daily.self, data)
            battery.apply(file.state.battery)
            p.note(file)
        case "glance":
            let file = try await Self.decode(Glance.self, data)
            let hosts = Self.hosts(file.state)
            macs.useHosts(hosts)
            #if !os(macOS)
            if PhoneHosts.shared.hosts != hosts { PhoneHosts.shared.hosts = hosts }
            #endif
            p.note(file)
        case "quotas":
            let file = try await Self.decode(QuotasStore.State.self, data)
            usage.apply(file.state)
            p.note(file)
        case "pipeline":
            let file = try await Self.decode(PipelineStore.State.self, data)
            pipeline.apply(file.state)
            p.note(file)
        case "pipeline-history":
            let file = try await Self.decode(PipelineStore.HistoryState.self, data)
            pipeline.apply(file.state)
            p.note(file)
        default:
            throw Feed.Problem("no such part")
        }
    }

    nonisolated private static func decode<State: Decodable & Sendable>(_ type: State.Type, _ data: Data) async throws -> Feed.File<State> {
        try await Task.detached(priority: .userInitiated) { try Feed.decoder().decode(Feed.File<State>.self, from: data) }.value
    }

    /// hosts.json's order with the daily Mac first, which is how the glance lists them, and no Mac marked as this one:
    /// the feeding Mac's menu.py put itself first and marked itself `here`.
    nonisolated static func phoneOrder(_ r: MacsReading) -> MacsReading {
        var out = r
        out.macs = r.macs.filter { $0.role == "daily" } + r.macs.filter { $0.role != "daily" }
        for i in out.macs.indices { out.macs[i].here = false }
        if let quiet = r.quiet {
            out.quiet = quiet.mapValues { q in
                var q = q
                q.entry?.here = false
                return q
            }
        }
        return out
    }

    /// Each Mac in the glance as a hosts.json entry, for its tailnet name. Live names each Mac by its label and a demo
    /// by its key, so both are its hostnames (Host.this).
    nonisolated static func hosts(_ g: Glance) -> [Host] {
        (g.macs?.macs ?? []).map { Host(key: $0.key, name: $0.name, ssh: $0.key.lowercased(), role: $0.role ?? "worker",
                                        hostnames: [$0.key, $0.name], tailscale: $0.tailscale, color: $0.color) }
    }

    // MARK: freshness

    /// Whether a part is current: younger than its limit, older (how old and why), or never read (and why, when known).
    enum Freshness: Equatable {
        case fresh
        case stale(age: TimeInterval, why: String?)
        case never(why: String?)

        var isFresh: Bool { self == .fresh }
    }

    /// A stale part says why: this copy's last ask failed, the part's last trip from its Mac did, or the store's own
    /// problem, in that order. A reading from the future (the clocks disagree) counts as new.
    func freshness(_ part: String, now: Date) -> Freshness {
        let p = parts[part]
        let why = p?.failure ?? p?.pullError ?? p?.problem
        guard let at = p?.at else { return .never(why: p?.failure ?? p?.pullError) }
        let age = max(0, now.timeIntervalSince1970 - at)
        return age < (Self.limits[part] ?? 60) ? .fresh : .stale(age: age, why: why)
    }

    /// One line of a screen's toast: a part past its limit or never read, or a fresh part's own problem.
    public struct Line: Equatable, Identifiable, Sendable {
        public var part: String
        public var text: String
        /// Past its limit or never read, rather than a fresh part's note.
        public var stale: Bool
        /// Its first read after a launch or a return is on its way: the line says "updating" in place of why.
        public var updating = false
        /// The line with "old" for its age, so a toast he tapped away stays away while only the age counts up, and comes
        /// back when a part never read gets an old reading.
        public var cause: String
        public var id: String { part }

        static let never = "no reading yet"

        init(part: String, name: String, age: String? = nil, why: String?, stale: Bool, updating: Bool = false) {
            self.part = part
            self.stale = stale
            self.updating = updating
            text = [name, age, why].compactMap { $0 }.joined(separator: " · ")
            cause = [name, age.map { $0 == Self.never ? $0 : "old" }, why].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// The lines of an item's screen in the app's toast above the tab bar: "Load history · 2 min old · Studio didn't
    /// answer", "Load history · no reading yet", and a fresh part's own problem. The glance only names the Macs' tailnet
    /// hosts, so it has no line. A reason in `said`, the toast's red lines above these, isn't given again: "Load history
    /// · 2 min old", and no line for a fresh part that had only the reason to give. The screen's own reading has its line
    /// like the rest.
    /// On the Quotas screen the pipeline part is only spend now's: it says how old it is, and its own problems, which are
    /// about Pipeline's other readings, show on the Pipeline screen. While a part's first read after a launch or a return
    /// is on its way, an old one says "updating" in place of why: "Macs · 1 h old · updating".
    public func banner(_ item: FleetItem, now: Date, said: [String] = []) -> [Line] {
        item.parts.filter { $0 != "glance" }.compactMap { part in
            let borrowed = item == .quotas && part == "pipeline"
            let name = borrowed ? "Spend now" : Self.label(part)
            // Due counts too: the screen reads a moment after it opens, and its first words shouldn't change under him.
            let catching = updating.contains(part) || catchingUp.contains(part) ? Self.updatingWord : nil
            switch freshness(part, now: now) {
            case .fresh:
                guard !borrowed, let problem = parts[part]?.problem, !problem.isEmpty, !said.contains(problem) else { return nil }
                return Line(part: part, name: name, why: problem, stale: false)
            case let .stale(age, reason):
                let why = reason.flatMap { said.contains($0) ? nil : $0 }
                return Line(part: part, name: name, age: MacsView.old(age), why: catching ?? why, stale: true,
                            updating: catching != nil)
            case let .never(reason):
                let why = reason.flatMap { said.contains($0) ? nil : $0 }
                return Line(part: part, name: name, age: Line.never, why: catching ?? why, stale: true,
                            updating: catching != nil)
            }
        }
    }

    /// What an old part says in place of why while its read is on its way, as the Fleet tab's cards say it.
    static let updatingWord = "updating"
}


extension FleetFeed.Part {
    /// Takes a decoded file's envelope.
    mutating func note<State>(_ file: Feed.File<State>) {
        at = file.at
        source = file.source
        problem = file.problem
    }
}
