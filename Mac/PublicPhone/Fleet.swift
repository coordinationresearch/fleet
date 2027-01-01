import FleetKit
import FleetPhoneKit
import SwiftUI

// What the Fleet tab and its screens (FleetTab.swift, FleetScreens.swift) need that the author's own app has in files this
// one goes without.

extension FleetFeed {
    /// The phone's one copy of Fleet. It reads the invented parts in FleetDemo.swift, made again as each one ages, so nothing
    /// on a screen reads as old. Every part is there before the first tap, as a kept one is.
    static let shared = FleetFeed(fetch: { part, have in
        let now = Date.now, limit = FleetPart(rawValue: part)?.staleAfter ?? 60
        if let have, now.timeIntervalSince1970 - have < limit / 4 { return FleetFetched(data: nil, same: true, fetchedAt: now, error: nil) }
        let made = FleetDemo.part(part, now: now)
        return FleetFetched(data: made, same: false, fetchedAt: now, error: made == nil ? "No part \(part)" : nil)
    }, disk: Disk(load: { FleetDemo.part($0, now: .now) }, save: { _, _ in }), foldsIn: .standard)
}

extension FleetReading {
    /// The invented cards, read at `at`. `-demoMissing battery` leaves that Item out, as a Mac does with one it can't read.
    static func demo(at: Date) -> FleetReading {
        struct File: Decodable { var state: Glance }
        // The Pipeline screen names and colors projects from the Mac's own list, by the path in this variable.
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("demo-projects.json")
        try? Data(FleetDemo.projects.utf8).write(to: list)
        setenv("MAC_LOAD_PROJECTS", list.path, 1)
        FleetNav.shared.startDemo()
        var glance = FleetDemo.part("glance", now: at).flatMap { try? JSONDecoder().decode(File.self, from: $0).state }
        switch Demos.argument("-demoMissing").flatMap(FleetItem.init) {
        case .quotas: glance?.quotas = nil
        case .pipeline: glance?.pipeline = nil
        case .macs: glance?.macs = nil
        case .battery: glance?.battery = nil
        case nil: break
        }
        return FleetReading(reply: FleetReply(upstream: .init(host: FleetDemo.studio, fetchedAt: at), glance: glance))
    }

    /// Whether the Item has a card. A Mac leaves out the ones it isn't set up to read. With no reading at all each card says so.
    func hasCard(_ item: FleetItem) -> Bool {
        guard let glance else { return true }
        return switch item {
        case .quotas: glance.quotas != nil
        case .pipeline: glance.pipeline != nil
        case .macs: glance.macs != nil
        case .battery: glance.battery != nil
        }
    }
}

extension FleetNav {
    /// `-demoScreen quotas|pipeline|macs|battery` opens on that screen and `-demoRange <minutes>` picks every range, for
    /// screenshots. It holds for that launch only, and the ranges someone picked stay as they are.
    func startDemo() {
        if let item = Demos.argument("-demoScreen").flatMap(FleetItem.init), item.rawValue != Demos.argument("-demoMissing") { path = [.item(item)] }
        guard let range = Demos.argument("-demoRange").flatMap(Int.init) else { return }
        var asked = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        for key in ["macsGraphMinutes", "batteryGraphMinutes", "pipelineRange", "runwayMinutes"] { asked[key] = range }
        UserDefaults.standard.setVolatileDomain(asked, forName: UserDefaults.argumentDomain)
    }
}

extension Demos {
    /// The app opens on the Fleet tab: a screen over it was asked for, or `-demoTab fleet`.
    static var opensFleet: Bool { argument("-demoScreen") != nil || argument("-demoTab") == "fleet" }
}

/// Under the cards, a line for each Item with none: what it needs, and where to set that up.
struct NotSetUp: View {
    let reading: FleetReading

    private var missing: [FleetItem] { FleetItem.allCases.filter { !reading.hasCard($0) } }

    static func line(_ item: FleetItem) -> String {
        switch item {
        case .quotas: "Quotas isn't set up. On your Mac, sign in to Claude, Codex or Devin in CodexBar."
        case .pipeline: "Pipeline isn't set up. On your Mac, sign in to the GitHub CLI with gh auth login."
        case .macs: "Macs has no reading. On your Mac, open Macs in Fleet's menu bar to see why."
        case .battery: "Battery isn't set up. It needs Fleet on a MacBook."
        }
    }

    var body: some View {
        if !missing.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(missing) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: item.symbol).frame(width: 20).accessibilityHidden(true)
                        Text(Self.line(item)).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
            // Level with the words in the cards.
            .padding(.horizontal, 16)
        }
    }
}

// MARK: an open iPhone Duo, which this app doesn't lay out for

/// Where an iPhone Duo folds. Here every iPhone counts as having no hinge.
@MainActor final class DuoHinge {
    static let shared = DuoHinge()
    let hasHinge = false
}

extension EnvironmentValues {
    /// The bars go to the side of an open iPhone Duo.
    @Entry var barsOnSide = false
}

extension FleetTab {
    /// The cards with a screen beside them. `across` is always nil here.
    func split(_ wide: CGFloat) -> some View { EmptyView() }
}
