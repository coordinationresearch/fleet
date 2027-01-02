import AppKit
import LauncherCore

/// What a launcher can have beside the app's own parts, each built in one place (`AppDelegate.own`). With none of it, every
/// call here is skipped: nothing runs, watches or shows for it.
protocol AppParts: AnyObject {
    /// Before anything asks ParaDev.
    func configure(_ paradev: inout Paradev)
    func inbox(runner: any CommandRunner, hosts: Hosts) -> (any Inbox)?
    func namer(runner: any CommandRunner) -> Namer
    /// Whether it reads the stage hook's facts on a Mac that keeps no pinned-priority board.
    var readsFacts: Bool { get }
    /// The model is there, and nothing was read or drawn yet.
    func modelMade(in app: AppDelegate, runner: any CommandRunner, hosts: Hosts)

    /// A `--snapshot` of its own; the app then does nothing more.
    func snapshot(in app: AppDelegate, to dir: URL) -> Bool
    /// After a made-up queue's pictures.
    func drawQueue(_ model: LauncherModel, _ images: ProjectImageCache, to dir: URL)
    /// After the urgent card's pictures.
    func drawCard(_ made: UrgentFixture, hosts: Hosts, to dir: URL)
    /// A rehearsal of toasts; the app then does nothing more.
    func rehearse(in app: AppDelegate, hosts: Hosts) -> Bool

    /// Takes up the answers the last run left.
    func keepAnswers(in app: AppDelegate)
    /// Before and after the pinned-priority board starts, or would on a Mac that keeps one.
    func starting(in app: AppDelegate, hosts: Hosts)
    func started(in app: AppDelegate, runner: any CommandRunner, hosts: Hosts)
    /// The launch rules are about to be served, at `path` when it was given.
    func startTakes(in app: AppDelegate, beside path: String?)
    /// The launch rules' socket answers from now on.
    func serving(in app: AppDelegate)
    func followOpenWorkspace(in app: AppDelegate)

    func refreshing(in app: AppDelegate)
    func reconciled(began: Date?)
    /// A Mac's list and facts were read.
    func read(_ mac: Mac, list: [Workspace]?, facts: HookFacts?, started: Date)
    /// The user wrote in this workspace.
    func replied(_ key: UrgentBoard.Key, at: Date, in app: AppDelegate)
    func doors(in app: AppDelegate) -> RuleDoors
    func perform(_ effect: Effect, in app: AppDelegate)
    func quit()
}

/// What it answers on the launch rules' socket (`LaunchRules.respond`); nil refuses the op.
struct RuleDoors {
    var open: ((UrgentBoard.Key, String, _ peer: Bool) async -> Bool)?
    var send: ((UrgentBoard.Key, String, String) -> ActSend)?
    var hide: ((UrgentBoard.Key, String, _ visit: String?) -> Void)?
    var hold: ((UrgentBoard.Key, String, _ take: Bool, _ visit: String) -> Bool)?
    var take: ((TakePress) async -> TakeReply)?
}
