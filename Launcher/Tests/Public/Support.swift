import Foundation
@testable import LauncherCore

// What the tests share: a stand-in for the commands, and made-up Macs and projects.

/// Answers CLI calls from a table and records them. Nothing real runs.
nonisolated final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private let respond: @Sendable (String, [String]) -> CommandResult

    init(_ respond: @escaping @Sendable (String, [String]) -> CommandResult) { self.respond = respond }

    var calls: [[String]] { lock.withLock { _calls } }
    /// What it would answer, without recording the call.
    func answer(_ executable: String, _ arguments: [String]) -> CommandResult { respond(executable, arguments) }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> CommandResult {
        lock.withLock { _calls.append([executable] + arguments) }
        return respond(executable, arguments)
    }
}

nonisolated func json(_ text: String) -> CommandResult { CommandResult(code: 0, stdout: Data(text.utf8)) }

let garden = Project(id: "p-garden", name: "Garden")
let kitchen = Project(id: "p-kitchen", name: "Kitchen")

extension Mac {
    static let desk = Mac(key: "Desk", label: "Desk", hostId: "h-desk", sshAlias: "desk-mac")
    static let shed = Mac(key: "Shed", label: "Shed", hostId: "h-shed", sshAlias: "shed-mac")
}

extension Hosts {
    /// The launcher on the desk's Mac, with the shed's beside it.
    static let deskAndShed = Hosts(here: .desk, other: .shed)
}

/// A model on the desk's Mac with its list shown in full, as after Down, unless `expanded` is false. The shed's Mac has
/// only the garden.
@MainActor
func gardenModel(expanded: Bool = true) -> LauncherModel {
    let model = LauncherModel(paradev: Paradev(runner: FakeRunner { _, _ in json("[]") }, hosts: .deskAndShed),
                              now: { Date(timeIntervalSince1970: 1_000_000) })
    model.apply(projects: [garden, kitchen])
    model.apply(remoteProjects: [garden])
    if expanded { model.expand() }
    return model
}
