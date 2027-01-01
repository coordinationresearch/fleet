import Foundation
import os

nonisolated public enum Agent: String, Sendable, CaseIterable {
    case claude
    case codex

    public var label: String { self == .claude ? "Claude" : "Codex" }
}

/// A model "/" names in the field, as `/sonnet` does in a Claude session: "/Sonnet" or
/// "/Opus high" starts the session on that model, and a Codex one ("/Astra") on Codex.
nonisolated public struct ModelPick: Sendable, Hashable {
    public var name: String
    public var agent: Agent
    /// What `paradev ws create --model` gets: Claude's alias, or Codex's model id.
    public var id: String
    public var effort: String?

    public init(name: String, agent: Agent, id: String, effort: String? = nil) {
        self.name = name
        self.agent = agent
        self.id = id
        self.effort = effort
    }

    /// The efforts both CLIs take, as `/effort` and `--effort` spell them.
    public static let efforts = ["low", "medium", "high", "xhigh", "max"]

    /// Claude's aliases follow the newest model of each family. Codex's ids come from its model cache, the newest
    /// version of each name, so a new Astra is picked up without a change here; these stand in when the cache can't be
    /// read.
    static let claude = ["Fable", "Opus", "Sonnet", "Haiku"].map { ModelPick(name: $0, agent: .claude, id: $0.lowercased()) }
    static let codexFallback = ["Astra": "gpt-6.3-astra", "Sol": "gpt-6.2-sol", "Terra": "gpt-6.1-terra", "Luna": "gpt-6-luna"]
    static let codexNames = ["Astra", "Sol", "Terra", "Luna"]
    static let codexCache = URL(fileURLWithPath: NSHomeDirectory() + "/.codex/models_cache.json")

    /// Every model "/" can name, Claude's first. The cache is read again whenever Codex rewrites it, so a running
    /// launcher never keeps an id Codex has dropped.
    public static var all: [ModelPick] {
        let changed = (try? FileManager.default.attributesOfItem(atPath: codexCache.path))?[.modificationDate] as? Date
        return read.withLock { read in
            if read == nil || read?.changed != changed {
                read = (changed, claude + codex(cache: try? Data(contentsOf: codexCache)))
            }
            return read!.models
        }
    }
    private static let read = OSAllocatedUnfairLock<(changed: Date?, models: [ModelPick])?>(initialState: nil)

    /// Codex's families, each the listed id ending in its name with the highest version ("gpt-6.4-astra" over
    /// "gpt-6.3-astra", whatever the cache's order), else the fallback.
    static func codex(cache: Data?) -> [ModelPick] {
        struct Cache: Decodable {
            struct Model: Decodable { var slug: String; var visibility: String? }
            var models: [Model]
        }
        let listed = cache.flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }?.models
            .filter { ($0.visibility ?? "list") == "list" }.map(\.slug) ?? []
        return codexNames.map { name in
            let ids = listed.filter { $0.hasPrefix("gpt-") && $0.hasSuffix("-" + name.lowercased()) }
            let id = ids.max { version($0).lexicographicallyPrecedes(version($1)) } ?? codexFallback[name]!
            return ModelPick(name: name, agent: .codex, id: id)
        }
    }

    /// "gpt-6.3-astra" as [6, 3].
    static func version(_ id: String) -> [Int] {
        id.split(separator: "-").dropFirst().first.map { $0.split(separator: ".").compactMap { Int($0) } } ?? []
    }

    /// The name with its effort, as the field shows it: "Opus high".
    public var label: String { effort.map { "\(name) \($0)" } ?? name }
}

nonisolated public enum Target: Sendable, Hashable {
    case project(Project)
    case scratch

    public var label: String {
        switch self {
        case .project(let project): project.name
        case .scratch: "Scratch session"
        }
    }

    public var projectId: String? {
        if case .project(let project) = self { return project.id }
        return nil
    }
}

/// What the user asked for when they pressed Return: start `agent` on `mac`.
nonisolated public struct LaunchPlan: Sendable, Hashable {
    public var target: Target
    public var prompt: String
    public var agent: Agent
    public var mac: Mac
    /// The project isn't known yet: `LauncherModel.resolve` detects it, then picks the Mac.
    public var detect: Bool
    /// Files to hand the agent with the prompt, such as dropped screenshots.
    public var attachments: [URL]
    /// Attachments that may be copies of another, which `Launcher.start` compares first.
    public var unchecked: [PossibleCopy]
    /// The model a "/Sonnet" picked, always one of `agent`'s; nil runs the agent's default.
    public var model: ModelPick?
    /// The mark a "/Urgent" picked, which the session's name starts with.
    public var priority: Priority?
    /// The Mac an "@Shed" named, which `resolve` keeps when it has the detected project.
    public var pinned: Mac?
    /// Open the workspace once it's created (⌘Return).
    public var opens: Bool

    public init(target: Target, prompt: String, agent: Agent, mac: Mac, detect: Bool = false,
                attachments: [URL] = [], unchecked: [PossibleCopy] = [], model: ModelPick? = nil, priority: Priority? = nil, pinned: Mac? = nil,
                opens: Bool = false) {
        self.target = target
        self.prompt = prompt
        self.agent = agent
        self.mac = mac
        self.detect = detect
        self.attachments = attachments
        self.unchecked = unchecked
        self.model = model?.agent == agent ? model : nil
        self.priority = priority
        self.pinned = pinned
        self.opens = opens
    }
}

nonisolated public struct Names: Sendable, Equatable, Decodable {
    public var title: String
    public var branchName: String

    public init(title: String, branchName: String) {
        self.title = title
        self.branchName = branchName
    }

    private enum CodingKeys: String, CodingKey { case title, branchName }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        branchName = try container.decodeIfPresent(String.self, forKey: .branchName) ?? ""
    }
}

/// A `paradev ws create` call, built from a plan and the session's names.
nonisolated public struct CreateRequest: Sendable, Equatable {
    public var plan: LaunchPlan
    public var title: String
    /// Nil for a scratch session, which has no branch.
    public var branch: String?

    public init(plan: LaunchPlan, names: Names, suffix: String) {
        self.plan = plan
        // As the stage hook writes a marked session that runs. Its 🏃 also gives the mark the emoji it needs after it.
        title = plan.priority.map { "\($0.mark) 🏃 \(names.title)" } ?? names.title
        if case .scratch = plan.target {
            branch = nil
        } else {
            let base = names.branchName.isEmpty ? Self.slug(plan.prompt) : names.branchName
            branch = base + "-" + suffix
        }
    }

    public func arguments(here: Mac) -> [String] {
        var arguments = ["ws", "create"] + plan.mac.hostArguments(from: here)
        switch plan.target {
        case .project(let project):
            arguments += ["--project", project.id, "--branch", branch ?? Self.slug(plan.prompt)]
        case .scratch:
            arguments += ["--session"]
        }
        arguments += ["--name", title, "--agent", plan.agent.rawValue, "--prompt", plan.prompt]
        if let model = plan.model {
            arguments += ["--model", model.id]
            if let effort = model.effort { arguments += ["--effort", effort] }
        }
        for file in plan.attachments { arguments += ["--attachment", file.path] }
        arguments += ["--json"]
        return arguments
    }

    /// The most a session's attachments may weigh together on their way through ParaDev: it refuses a file over 25 MiB for a Mac, and requests near 24 MB failed.
    public static let attachmentsMost = 22 * 1024 * 1024

    /// The files that are too much to send along: the largest ones, until the rest fit.
    static func tooLarge(_ files: [URL]) -> Set<URL> {
        let sized = files.map { (file: $0, size: size($0)) }.sorted { $0.size > $1.size }
        var total = sized.reduce(0) { $0 + $1.size }, large: Set<URL> = []
        for one in sized where total > attachmentsMost {
            large.insert(one.file)
            total -= one.size
        }
        return large
    }

    /// A file's bytes, or 0 for one that can't be read, which ParaDev then says itself.
    static func size(_ file: URL) -> Int {
        (try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    /// The first five words of the prompt, lowercased and joined by hyphens.
    public static func slug(_ text: String) -> String {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(5)
        return words.isEmpty ? "session" : words.joined(separator: "-")
    }

    public nonisolated static func randomSuffix() -> String {
        String((0..<4).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
    }
}

/// Names a session with the installed title policy, as Paradev itself does.
nonisolated public struct Namer: Sendable {
    public static let marker = "You name new workspaces from the user's initial prompt."

    public var runner: any CommandRunner
    /// The title policy's script; nil names each session by its first words and runs nothing.
    public var script: String?

    public init(runner: any CommandRunner, script: String?) {
        self.runner = runner
        self.script = script
    }

    public func names(for prompt: String, agent: Agent) async -> Names {
        let first = Names(title: String(prompt.prefix(18)), branchName: "")
        guard let script else { return first }
        let request = "\(Self.marker)\n<user-prompt>\n\(prompt)\n</user-prompt>"
        // name.py has its own 16-second deadline and falls back to a local label.
        let result = await runner.run("/usr/bin/python3", [script, agent.rawValue, request], timeout: 20)
        if result.ok, let names = try? JSONDecoder().decode(Names.self, from: result.stdout), !names.title.isEmpty {
            return names
        }
        return first
    }
}
