import Foundation

@MainActor
public protocol LaunchReporter: AnyObject {
    func launchStarted(_ plan: LaunchPlan, id: UUID)
    /// The session has its name, and ParaDev is asked for it next.
    func launchNamed(_ plan: LaunchPlan, id: UUID, title: String)
    func launchSucceeded(_ plan: LaunchPlan, id: UUID, workspace: CreatedWorkspace, title: String)
    func launchFailed(_ plan: LaunchPlan, message: String)
    /// Only with --dry-run: the create call it would have made.
    func launchSkipped(_ plan: LaunchPlan, arguments: [String])
}

/// Names a session, creates it through the CLI, and reports each step.
public final class Launcher {
    private let paradev: Paradev
    private let namer: Namer
    private let dryRun: Bool
    private let suffix: () -> String
    public weak var reporter: (any LaunchReporter)?
    /// Keeps the prompt of a session until it's there.
    public var launches: KeptLaunches?

    public init(paradev: Paradev, namer: Namer, dryRun: Bool = false, suffix: @escaping () -> String = CreateRequest.randomSuffix) {
        self.paradev = paradev
        self.namer = namer
        self.dryRun = dryRun
        self.suffix = suffix
    }

    /// `id` is the plan's prompt in `launches`, which tells the user about a failure instead of `reporter`.
    @discardableResult
    public func start(_ plan: LaunchPlan, keeping id: UUID? = nil) async -> CreatedWorkspace? {
        // The kept prompt's own, so two launches of the same words stay two to the reporter.
        let launch = id ?? UUID()
        reporter?.launchStarted(plan, id: launch)
        let names = await namer.names(for: plan.prompt, agent: plan.agent)
        reporter?.launchNamed(plan, id: launch, title: names.title)
        var request = CreateRequest(plan: plan, names: names, suffix: suffix())
        request.plan.attachments = await SamePicture.removeCopies(from: plan.attachments, unchecked: plan.unchecked)
        if dryRun {
            reporter?.launchSkipped(plan, arguments: paradev.namingLarge(request).arguments(here: paradev.here))
            if let id { await launches?.done(id) }
            return nil
        }
        // Before `creating`, since until ParaDev is asked a launch surely started nothing, however long the copies take.
        let copies: String?
        do {
            copies = try await paradev.placeLarge(&request)
        } catch {
            return await failed(plan, id, error, surely: true)
        }
        if let id, let launches, await !launches.creating(id, plan) {
            if let copies { await paradev.removeLarge(copies, on: plan.mac) }
            return nil
        }
        do {
            let workspace = try await paradev.create(request)
            reporter?.launchSucceeded(plan, id: launch, workspace: workspace, title: names.title)
            if let id { await launches?.done(id) }
            return workspace
        } catch {
            let surely = (error as? ParadevError)?.refused == true
            // One that may have started may be reading them.
            if surely, let copies { await paradev.removeLarge(copies, on: plan.mac) }
            return await failed(plan, id, error, surely: surely)
        }
    }

    /// `surely` says no session was started.
    private func failed(_ plan: LaunchPlan, _ id: UUID?, _ error: any Error, surely: Bool) async -> CreatedWorkspace? {
        if let id, let launches {
            await launches.fail(id, error.localizedDescription, surely: surely)
        } else {
            reporter?.launchFailed(plan, message: error.localizedDescription)
        }
        return nil
    }

    public func open(workspace id: String, on mac: Mac) async throws {
        try await paradev.open(workspace: id, on: mac)
    }

    public func restore(workspace id: String, on mac: Mac) async throws {
        try await paradev.restore(workspace: id, on: mac)
    }
}
