import FleetPhoneKit
import Foundation
import Observation

/// The Mac this iPhone is paired with and how it stands with it, for the screens to draw. What a button does comes from
/// outside, as the closures: this holds no address to call and no key.
@MainActor @Observable final class Pairing {
    struct Mac: Equatable {
        var name: String
        var answeredAt: Date?
        /// The address that worked last, as people write it.
        var address: String?
        var route: Route?
    }

    /// Nil until a code is scanned, and again once the Mac is forgotten or no longer knows this iPhone.
    var mac: Mac?
    var reach = Reach.fine
    /// The name of the Mac the words are about. It outlives `mac` when that Mac removes this iPhone.
    var lastName: String?
    /// What the tabs draw.
    var model: Model
    /// The invented reading, while the demo is open.
    private(set) var demo: Model?

    // For the connection to fill.
    /// Nil in a build that can't pair: the button for it is off.
    var scan: (() -> Void)?
    var tryAgain: () -> Void = {}
    /// Deletes the key and the kept readings.
    var forgotten: () -> Void = {}

    init(mac: Mac? = nil, reach: Reach = .fine, model: Model = Model()) {
        (self.mac, self.reach, self.model) = (mac, reach, model)
        lastName = mac?.name
    }

    var name: String { mac?.name ?? lastName ?? "Your Mac" }
    var words: Reach.Words? { reach.words(mac: name) }

    func openDemo() { demo = .demo() }
    func leaveDemo() { demo = nil }

    func forget() {
        (mac, lastName, reach, model) = (nil, nil, .fine, Model())
        forgotten()
    }

    func act(_ action: Reach.Action) {
        switch action {
        case .tryAgain: tryAgain()
        case .settings: Opens.settings.go()
        case .guide: Opens.page(.guide).go()
        }
    }

    /// The invented Mac the demo's Settings tab shows.
    static func demoMac(_ status: Status?) -> Mac {
        Mac(name: "Studio", answeredAt: status?.at, address: "192.168.1.20", route: .local)
    }
}
