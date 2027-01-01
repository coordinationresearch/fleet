#if DEBUG
import FleetPhoneKit
import Foundation

/// `-state <name>` opens the app in a state that's hard to bring about, drawn from the demo's reading. Only in a debug build.
enum States: String, CaseIterable {
    case firstRun = "first-run"
    case demo
    case connected
    case connecting
    case noLocalNetwork = "no-local-network"
    case elsewhere
    case noAnswer = "no-answer"
    case noAnswerYet = "no-answer-yet"
    case removed
    case noCamera = "no-camera"
    case badCode = "bad-code"
    case nothingWaits = "nothing-waits"
    case noParaDev = "no-paradev"
    case noStageHook = "no-stage-hook"
    case needsParaDev = "needs-paradev"

    static var asked: States? { UserDefaults.standard.string(forKey: "state").flatMap(States.init) }
    /// `-tab settings` opens on that tab.
    static var opensSettings: Bool { UserDefaults.standard.string(forKey: "tab") == "settings" }

    private static let keptFor: TimeInterval = 12 * 60

    @MainActor var pairing: Pairing {
        let demo = Model.demo()
        var status = demo.status
        func paired(_ reach: Reach, _ model: Model) -> Pairing { Pairing(mac: Pairing.demoMac(demo.status), reach: reach, model: model) }
        func kept(_ reach: Reach) -> Pairing { paired(reach, Model(demo: .inbox, status: status, fleet: demo.fleet, keptFor: Self.keptFor)) }
        func unpaired(_ reach: Reach) -> Pairing {
            let pairing = Pairing(reach: reach)
            pairing.lastName = "Studio"
            return pairing
        }
        switch self {
        case .firstRun: return Pairing()
        case .demo:
            let pairing = Pairing()
            pairing.openDemo()
            return pairing
        case .connected: return paired(.fine, demo)
        case .needsParaDev:
            SessionNav.shared.needsParaDev = true
            return paired(.fine, demo)
        case .connecting, .noAnswerYet:
            let pairing = paired(self == .connecting ? .connecting : .noAnswer, Model(demo: .inbox))
            pairing.mac?.answeredAt = nil
            pairing.mac?.route = nil
            return pairing
        case .noLocalNetwork: return kept(.noLocalNetwork)
        case .elsewhere: return kept(.elsewhere)
        case .noAnswer: return kept(.noAnswer)
        case .removed: return unpaired(.removed)
        case .noCamera: return unpaired(.noCamera)
        case .badCode: return unpaired(.badCode)
        case .nothingWaits:
            status?.workspaces?.removeAll(where: \.isWaiting)
            status?.waitingCount = 0
            return paired(.fine, Model(demo: .inbox, status: status, fleet: demo.fleet))
        case .noParaDev:
            return paired(.noParaDev, Model(demo: .inbox, status: Status(at: status?.at), fleet: demo.fleet))
        case .noStageHook:
            let rows = status?.workspaces
            status?.workspaces = rows?.map {
                var row = $0
                (row.stage, row.peek, row.scheduled, row.priority, row.waitSince, row.dueAt) = (nil, false, false, nil, nil, nil)
                return row
            }
            status?.waitingCount = nil
            status?.waitingAt = nil
            return paired(.noStageHook, Model(demo: .inbox, status: status, fleet: demo.fleet))
        }
    }
}
#endif
