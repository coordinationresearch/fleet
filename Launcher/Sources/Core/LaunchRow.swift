import Foundation

/// What you picked in the row under the prompt, each nil until you do.
nonisolated public struct Chosen: Equatable, Sendable {
    public var target: Target?
    public var agent: Agent?
    public var model: ModelPick?
    public var mac: Mac?
}

/// The row under the prompt, as ParaDev Fleet's ⌘N has it: what Return starts, and where.
nonisolated public struct LaunchRow: Equatable, Sendable {
    /// Nil while nothing says which project.
    public var target: Target?
    public var mac: Mac
    /// The Mac's load per core, nil when it hasn't been read.
    public var load: Double?
    public var agent: Agent
    /// The model picked, else the agent's own default; nil when that can't be read.
    public var model: ModelPick?
}

extension LauncherModel {
    /// Nil where no new session starts: in Jump to, a menu or a reply.
    public var launchRow: LaunchRow? {
        guard level == .top else { return nil }
        let target: Target? = switch selectedRow?.kind {
        case .target(let picked): picked
        default: chosen.target ?? autoTarget
        }
        let mac = pickedMac ?? route(target ?? .scratch)
        let agent = agent ?? .claude
        return LaunchRow(target: target, mac: mac, load: loads[mac], agent: agent, model: model ?? defaults(agent, on: mac))
    }

    /// Reads this Mac's defaults again. The others' come with their load.
    public func readDefaults() {
        apply(defaults: Dictionary(uniqueKeysWithValues: Agent.allCases.compactMap { agent in ModelPick.standard(agent).map { (agent, $0) } }), on: here)
    }

    /// The projects its menu lists, the latest used first.
    public var launchProjects: [Project] { rankedProjects(prompt: "") }

    /// The Macs its menu lists: each that has the project.
    public var launchMacs: [Mac] {
        let target = launchRow?.target ?? .scratch
        return sessionMacs.filter { has($0, target) }
    }
}

extension ModelPick {
    /// The model a session starts on when you pick none, from the agent's own settings on this Mac.
    public static func standard(_ agent: Agent) -> ModelPick? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        switch agent {
        case .claude:
            return claudeDefault((try? Data(contentsOf: home.appending(path: ".claude/settings.json"))) ?? Data())
        case .codex:
            return codexDefault((try? String(contentsOf: home.appending(path: ".codex/config.toml"), encoding: .utf8)) ?? "")
        }
    }

    /// Prints a Mac's defaults: "claude=opus|medium", then Codex's own two settings. Nothing else in either file leaves it.
    nonisolated static let remoteRead = "f=~/.claude/settings.json; echo; "
        + "echo \"claude=$(/usr/bin/plutil -extract model raw -o - $f 2> /dev/null)|$(/usr/bin/plutil -extract effortLevel raw -o - $f 2> /dev/null)\"; "
        + "sed -nE '/^[[:space:]]*\\[/q; /^[[:space:]]*model(_reasoning_effort)?[[:space:]]*=/p' ~/.codex/config.toml 2> /dev/null"

    /// The defaults in what a Mac answered, nil when it didn't get that far.
    nonisolated static func defaults(remote output: String) -> [Agent: ModelPick]? {
        guard let at = output.range(of: "\nclaude=") else { return nil }
        let lines = output[at.upperBound...].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let claude = lines[0].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        var found: [Agent: ModelPick] = [:]
        if claude.count == 2 { found[.claude] = named(claude[0].lowercased(), effort: claude[1], agent: .claude) }
        if lines.count > 1 { found[.codex] = codexDefault(String(lines[1])) }
        return found
    }

    nonisolated static func claudeDefault(_ settings: Data) -> ModelPick? {
        struct Settings: Decodable { var model: String?; var effortLevel: String? }
        guard let read = try? JSONDecoder().decode(Settings.self, from: settings), let id = read.model?.lowercased() else { return nil }
        return named(id, effort: read.effortLevel, agent: .claude)
    }

    nonisolated static func codexDefault(_ config: String) -> ModelPick? {
        var values: [String: String] = [:]
        for line in config.split(whereSeparator: \.isNewline) {
            if line.drop(while: \.isWhitespace).hasPrefix("[") { break }  // The keys before the first table are the top level's.
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let quote = parts[1].first, quote == "\"" || quote == "'" else { continue }
            values[parts[0]] = String(parts[1].dropFirst().prefix { $0 != quote })  // A comment may follow.
        }
        return values["model"].flatMap { named($0, effort: values["model_reasoning_effort"], agent: .codex) }
    }

    /// "opus", "claude-opus-5-6" and "opus[1m]" are all Opus.
    nonisolated private static func named(_ id: String, effort: String?, agent: Agent) -> ModelPick? {
        guard var model = all.first(where: { $0.agent == agent && id.contains($0.name.lowercased()) }) else { return nil }
        model.effort = effort.flatMap { efforts.contains($0) ? $0 : nil }
        return model
    }
}
