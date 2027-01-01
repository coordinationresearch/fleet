import Foundation

nonisolated public struct Project: Sendable, Hashable, Identifiable, Decodable {
    public var id: String
    public var name: String
    /// The checkout on the Mac that listed it.
    public var path: String?

    public init(id: String, name: String, path: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
    }
}

nonisolated public struct Workspace: Sendable, Hashable, Identifiable, Decodable {
    public var id: String
    public var name: String
    public var projectId: String?
    public var lastActivity: Date?
    public var updated: Date?
    public var created: Date?
    public var archived: Bool
    /// ParaDev deleted its folder, which an archived workspace's teardown does, so it can't be restored.
    public var folderGone = false
    /// The sidebar folder ParaDev keeps as a tag ("✋ quick"), or nil.
    public var tags: String?

    public init(id: String, name: String, projectId: String?, lastActivityAt: String? = nil, updatedAt: String? = nil, createdAt: String? = nil,
                tags: String? = nil) {
        self.id = id
        self.tags = tags
        self.name = name
        self.projectId = projectId
        lastActivity = lastActivityAt.flatMap(Self.parse)
        updated = updatedAt.flatMap(Self.parse)
        created = createdAt.flatMap(Self.parse)
        archived = false
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, projectId, lastActivityAt, updatedAt, createdAt, archivedAt, tags, worktreeExists
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Untitled"
        projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
        lastActivity = Self.date(container, .lastActivityAt)
        updated = Self.date(container, .updatedAt)
        created = Self.date(container, .createdAt)
        archived = container.contains(.archivedAt) && !((try? container.decodeNil(forKey: .archivedAt)) ?? true)
        folderGone = (try? container.decodeIfPresent(Bool.self, forKey: .worktreeExists)) == false
        tags = (try? container.decodeIfPresent(String.self, forKey: .tags)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The most recent of its activity, update, and creation times.
    public var activity: Date? {
        [lastActivity, updated, created].compactMap { $0 }.max()
    }

    /// Paradev sends ISO 8601 strings for some times and epoch milliseconds for others
    /// (such as `lastActivityAt`). A value of any other shape counts as absent.
    private static func date(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Date? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) { return parse(text) }
        if let millis = try? container.decodeIfPresent(Double.self, forKey: key) { return Date(timeIntervalSince1970: millis / 1000) }
        return nil
    }

    private static func parse(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

nonisolated public struct CreatedWorkspace: Sendable, Equatable {
    public var id: String
    public var name: String?
    public var alreadyExists: Bool
}

/// What this Mac lacks: in ParaDev, before the launcher can start a session in a project, or the hook the queue needs.
nonisolated public enum Setup: Sendable, Equatable {
    case notInstalled, signedOut, noProjects, noHook

    /// As the user reads it.
    public var line: String {
        switch self {
        case .notInstalled: "ParaDev isn't installed"
        case .signedOut: "ParaDev isn't signed in"
        case .noProjects: "No projects in ParaDev yet"
        case .noHook: "The queue comes from Fleet's stage hook, which isn't installed"
        }
    }

    /// The command that fixes it, for Terminal. By its path: ParaDev puts `paradev` on the PATH only in its own terminals.
    public var command: String? { self == .signedOut ? Paradev.shown(Paradev.defaultCLI) + " auth login" : nil }

    /// What a start that hit it says, where there is no button.
    var reason: String { command.map { "\(line). In Terminal, run \($0)" } ?? line }

    /// Where to get what's missing.
    public var link: (title: String, url: URL)? {
        switch self {
        case .notInstalled: ("Get ParaDev", URL(string: "https://paradev.com")!)
        case .noHook: ("Install steps", URL(string: "https://github.com/coordinationresearch/fleet#stage-hook-see-what-each-session-waits-on")!)
        case .signedOut, .noProjects: nil
        }
    }

    /// Whether nothing works until it's fixed. Without a project a scratch session still starts, and without the hook only
    /// the queue and the cards are missing.
    public var blocks: Bool { self == .notInstalled || self == .signedOut }
}

nonisolated public struct ParadevError: Error, LocalizedError, Equatable {
    public var message: String
    /// `ws create` surely started nothing.
    public var refused = false
    /// What the user has to do before ParaDev answers at all, when that's why it failed.
    public var setup: Setup?
    public init(_ message: String, refused: Bool = false) { (self.message, self.refused) = (message, refused) }
    init(_ setup: Setup) { (message, refused, self.setup) = (setup.reason, true, setup) }
    public var errorDescription: String? { message }
}

/// Every ParaDev action goes through its command, `paradev`.
nonisolated public struct Paradev: Sendable {
    /// Looked up at each use, so a ParaDev installed or moved while the launcher is open is found.
    public static var defaultCLI: String { find(in: NSHomeDirectory()) }

    /// ParaDev's folder, which moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one
    /// set up since has only the new one.
    static func home(in home: String) -> String {
        let old = home + "/.superset"
        return FileManager.default.isExecutableFile(atPath: old + "/bin/paradev") ? old : home + "/.paradev"
    }
    static func find(in home: String) -> String { Self.home(in: home) + "/bin/paradev" }

    /// A path in the home folder as you'd type it, "~/…".
    static func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    public var runner: any CommandRunner
    /// The `paradev` it was given; nil uses this Mac's own.
    private let givenCLI: String?
    public var cli: String { givenCLI ?? Self.defaultCLI }
    public var hosts: Hosts
    public var here: Mac { hosts.here }
    /// Hands a link to macOS; the app passes `NSWorkspace`'s, which LauncherCore doesn't import.
    public var openLink: (@Sendable (URL) async throws -> Void)?
    /// The command that shows a page beside a session and puts one first in Recent, in the app in use on this Mac; nil does
    /// neither.
    public var upkeep: String?
    /// How messages get to an agent; nil is `ClaudeCourier`, which only types to a Claude on this Mac.
    var courier: (any Courier)?
    public var pageRetry: Duration = .milliseconds(700)
    /// How often, and for how long, `create` asks again while ParaDev restarts on this Mac. An update keeps its host service
    /// away for about 50 s. With the last ask's own 120 s it ends well before `Outbox.abandoned`.
    public var restartRetry: Duration = .seconds(3)
    public var restartWait: Duration = .seconds(120)
    /// How long `send` waits for Claude Code to draw its screen again after Ctrl+L.
    public var repaintWait: Duration = .milliseconds(1500)
    /// The app its links open in, asked at each open.
    public var app: @Sendable () -> ParadevApp = { .official }
    /// Where `create` notes each branch it starts on this Mac (`Routing.markPlaced`), so the session-start hook
    /// doesn't move a session the launcher already placed; nil notes nothing. The app passes `Routing.placedDir`.
    public var placedDir: String?

    public init(runner: any CommandRunner, cli: String? = nil, hosts: Hosts,
                openLink: (@Sendable (URL) async throws -> Void)? = nil) {
        self.runner = runner
        givenCLI = cli
        self.hosts = hosts
        self.openLink = openLink
    }

    public func projects(on mac: Mac) async throws -> [Project] {
        let arguments = ["projects", "list"] + mac.hostArguments(from: here) + ["--json"]
        return try decode([Project].self, from: await read(arguments, timeout: 20), arguments)
    }

    public func workspaces(on mac: Mac) async throws -> [Workspace] {
        try await list(on: mac, ["--json"]).filter { !$0.archived }
    }

    public func archived(on mac: Mac) async throws -> [Workspace] {
        try await list(on: mac, ["--archived", "--json"])
    }

    private func list(on mac: Mac, _ flags: [String]) async throws -> [Workspace] {
        /// A row whose ID can't be read has none, and the others still count.
        struct Host: Decodable {
            var hostId: String?
            enum CodingKeys: CodingKey { case hostId }
            init(from decoder: any Decoder) throws { hostId = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .hostId) }
        }
        let arguments = ["ws", "list"] + mac.hostArguments(from: here) + flags
        let output = try await read(arguments, timeout: 20)
        // Before anyone sees the list: its rows are known by this ID.
        if mac.isOnly, let id = (try? JSONDecoder().decode([Host].self, from: output))?.lazy.compactMap(\.hostId).first(where: { !$0.isEmpty }) {
            mac.learn(hostId: id)
        }
        return try decode([Workspace].self, from: output, arguments)
    }

    public func create(_ request: CreateRequest) async throws -> CreatedWorkspace {
        if let placedDir, request.plan.mac == here, let branch = request.branch {
            Routing.markPlaced(branch: branch, dir: placedDir)
        }
        let until = ContinuousClock.now + restartWait
        var result = await runner.run(cli, request.arguments(here: here), timeout: 120)
        while Self.hostIsDown(result) {
            // A canceled wait ends as the refusal it had, since nothing was started.
            try? await Task.sleep(for: restartRetry)
            // The Mac may have slept meanwhile, and a session asked for long ago mustn't start.
            guard !Task.isCancelled, ContinuousClock.now < until else { break }
            result = await runner.run(cli, request.arguments(here: here), timeout: 120)
        }
        guard result.ok else { throw failure(result) }
        guard let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw ParadevError("Paradev returned output the launcher couldn't read")
        }
        let data = object["data"] as? [String: Any]
        guard let workspace = (object["workspace"] ?? data?["workspace"]) as? [String: Any],
              let id = workspace["id"] as? String else {
            throw ParadevError("Paradev's reply had no workspace")
        }
        let exists = (object["alreadyExists"] ?? data?["alreadyExists"]) as? Bool ?? false
        return CreatedWorkspace(id: id, name: workspace["name"] as? String, alreadyExists: exists)
    }

    /// What the CLI says when this Mac's host service is gone, before it asks for anything (its resolveHostTarget.ts).
    private static let hostDown = ["Host service for this machine isn't running", "Host service manifest is stale (recorded PID is dead)"]

    /// What `ws create` says when it refused before any work.
    private static let refusals = ["No active organization", "Project is not set up on this host",
                                   "Project directory is no longer a directory on disk"]

    /// Whether `ws create` surely started nothing: it never ran, or it refused before any work. After any other failure the
    /// session may be there.
    static func refused(_ result: CommandResult) -> Bool {
        guard !result.timedOut else { return false }
        if result.code == -1 { return result.stderr.hasPrefix("could not start ") }
        return hostIsDown(result) || says(refusals, result)
    }

    /// Whether ParaDev isn't running on this Mac, as while an update restarts it. Nothing was asked of it, so asking again is safe.
    private static func hostIsDown(_ result: CommandResult) -> Bool { says(hostDown, result) }

    /// Whether it exited 1 with one of `words`, exactly, on its "Error: " line.
    private static func says(_ words: [String], _ result: CommandResult) -> Bool {
        let error = result.stderr.split(whereSeparator: \.isNewline).first { $0.hasPrefix("Error: ") }
        return !result.timedOut && result.code == 1 && error.map { words.contains($0.dropFirst(7).trimmingCharacters(in: .whitespaces)) } == true
    }

    /// Why a call failed, with words of its own when ParaDev isn't there or isn't signed in. Neither did anything.
    func failure(_ result: CommandResult) -> ParadevError {
        if Self.says(["Not logged in"], result) { return ParadevError(.signedOut) }
        // A busy Mac can also fail to start a program that's there. ParaDev's own command only starts the app's, and the
        // shell says 126 or 127 when the app is gone.
        let gone = result.code == -1 ? result.stderr.hasPrefix("could not start ") && !FileManager.default.isExecutableFile(atPath: cli)
            : [126, 127].contains(result.code) && result.stdout.isEmpty && result.stderr.contains("No such file or directory")
        if gone, !result.timedOut { return ParadevError(.notInstalled) }
        return ParadevError(result.reason, refused: Self.refused(result))
    }

    /// Shows a page, or the Pages list without a slug, in the workspace's sidebar in the app `open` just opened it in.
    /// Through `upkeep`, since the CLI's `panes open` reaches only the official app on the workspace's own Mac.
    /// The app takes the page once it has drawn the workspace, so a first visit needs a few tries.
    public func openPage(workspace id: String, slug: String?) async throws {
        guard let upkeep else { throw ParadevError("this launcher can't open pages") }
        let arguments = ["show-page", id] + (slug.map { [$0] } ?? [])
        var said = ""
        for attempt in 0..<5 {
            if attempt > 0 { try await Task.sleep(for: pageRetry) }
            let result = await runner.run(upkeep, arguments, timeout: 15)
            guard result.ok else { throw ParadevError(result.reason) }
            said = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if said == "this Mac: opened" { return }
        }
        throw ParadevError(said)
    }

    /// Puts a session the user just started or wrote to first in Recent in ParaDev Fleet's sidebar on this Mac. Without it the
    /// time comes through the Inbox, minutes later. The reason it didn't, or nil.
    public func wrote(workspace id: String) async -> String? {
        guard let upkeep else { return nil }
        let result = await runner.run(upkeep, ["wrote", id], timeout: 10)
        return result.ok ? nil : result.reason
    }

    /// The link `ws open` ends at. The CLI first starts, asks Paradev which host and looks the workspace up, which
    /// takes over a second, and longer for another Mac, so the launcher sends the link itself.
    public static func link(workspace id: String, in app: ParadevApp = .official) -> URL? {
        var parts = URLComponents()
        parts.scheme = app.scheme
        parts.host = "v2-workspace"
        parts.path = "/" + id
        return id.isEmpty ? nil : parts.url
    }

    /// Brings an archived workspace back to the sidebar, then opens it. The host is always named: without one the CLI
    /// looks in the cloud first.
    public func restore(workspace id: String, on mac: Mac) async throws {
        let result = await runner.run(cli, ["ws", "unarchive", id] + mac.hostArguments(from: here), timeout: 60)
        guard result.ok else { throw ParadevError("Not restored: \(failure(result).message)") }
        do { try await open(workspace: id, on: mac) } catch {
            throw ParadevError("Restored, but it didn't open: \(error.localizedDescription)")
        }
    }

    /// Opens the workspace in the desktop app by its link, or through the CLI when there's no `openLink` or macOS
    /// refuses the link, so the CLI's reason reaches the toast.
    public func open(workspace id: String, on mac: Mac) async throws {
        let app = app()
        if let openLink, let link = Self.link(workspace: id, in: app) {
            // The CLI opens only the official app, behind the fork, so a link the fork refuses is the toast's.
            do { return try await openLink(link) } catch { if app == .fork { throw error } }
        }
        let result = await runner.run(cli, ["ws", "open", id] + mac.hostArguments(from: here), timeout: 30)
        guard result.ok else { throw failure(result) }
    }

    private func read(_ arguments: [String], timeout: TimeInterval) async throws -> Data {
        let result = await runner.run(cli, arguments, timeout: timeout)
        guard result.ok else { throw failure(result) }
        return result.stdout
    }

    private func decode<T: Decodable>(_ type: T.Type, from output: Data, _ arguments: [String]) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: output)
        } catch {
            throw ParadevError("Couldn't read `\(arguments.prefix(2).joined(separator: " "))`: \(error.localizedDescription)")
        }
    }
}
