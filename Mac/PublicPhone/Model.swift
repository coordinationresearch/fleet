import FleetPhoneKit
import Foundation
import Observation

/// What the shared screens read. They're drawn from the same files as the author's own app, whose model also sends, so this
/// one has only the members those files name outside `#if !FLEET_PUBLIC`. It reads and never sends: no member here may reach
/// the network or act on a Mac. When the build stops on a member this doesn't have, the new code belongs in that guard,
/// unless the public app should have it too.
@MainActor @Observable final class Model {
    /// An invented reading, whose clock stands at the time it was made and which keeps nothing on the phone.
    enum Demo { case inbox }
    let demo: Demo?

    private(set) var status: Status?
    private(set) var waiting = WaitingCount()
    /// When a reading kept from before was made, while it shows in place of a new one.
    private(set) var statusKeptAt: Date?
    private(set) var statusTrouble = ReadTrouble()
    private(set) var loading = false

    /// The Fleet tab's cards, and why the last read of them failed.
    private(set) var fleet = FleetReading()
    private(set) var fleetTrouble = ReadTrouble()
    private(set) var fleetLoading = false
    /// The app has a Mac to read.
    var hasToken: Bool { false }

    var listSort = ListSort(in: .standard) {
        didSet { if demo == nil { listSort.keep(in: .standard) } }
    }
    var cleanChoices = CleanChoices(in: .standard) {
        didSet { if demo == nil { cleanChoices.keep(in: .standard) } }
    }

    /// New sessions on their way from the phone. This app starts none.
    struct Outbox { var entries: [OutboxEntry] { [] } }
    let outbox = Outbox()
    /// Tiles show letters.
    let pictures: PictureShelf? = nil

    /// How old a demo's reading is: its clock stands this long after it.
    private let keptFor: TimeInterval

    /// `keptFor` draws a demo as a reading kept from before, which nothing newer replaced.
    init(demo: Demo? = nil, status: Status? = nil, fleet: FleetReading = FleetReading(), keptFor: TimeInterval? = nil) {
        self.demo = demo
        self.status = status
        self.fleet = fleet
        self.keptFor = keptFor ?? 0
        if keptFor != nil { statusKeptAt = status?.at }
        if let status { waiting = WaitingCount(status, fetchedAt: status.at, failed: keptFor != nil) }
    }

    /// The reading in demo.json as if made now, and the Fleet tab's invented ones at the same time (FleetDemo.swift).
    static func demo() -> Model {
        let now = Date.now
        let data = Bundle.main.url(forResource: "demo", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        let status = data.flatMap { try? Status.decode(Data(FleetDemo.inbox(String(decoding: $0, as: UTF8.self), now: now).utf8)) }
        return Model(demo: .inbox, status: status, fleet: .demo(at: now))
    }

    var projects: [Project] { status?.projects ?? [] }
    var queue: Queue { status.map { Queue($0) } ?? Queue() }

    /// Reads the cards. The demo's stand still.
    func refreshFleet() async {}

    func now(_ date: Date) -> Date { demo == nil ? date : status?.at?.addingTimeInterval(keptFor) ?? date }

    /// For the status line, while the count is unknown.
    func noCount(at now: Date) -> NoCount? {
        guard status != nil, statusTrouble.since == nil, case .unknown(let since)? = waiting.line(empty: false, at: now) else { return nil }
        return NoCount(since: since, now: now)
    }
}
