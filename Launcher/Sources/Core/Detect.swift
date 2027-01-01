import Foundation

/// What the detector knows about a project: what it is, how many sessions it got lately, and the titles of its recent
/// workspaces, which name the features it's been used for.
nonisolated public struct ProjectProfile: Sendable, Equatable {
    public var id: String
    public var name: String
    public var about: String
    public var recent: [String]
    /// Sessions started in the last `sessionDays`.
    public var sessions: Int

    /// The window `sessions` counts over, and the one a project needs a session in to have its titles sent.
    public static let sessionDays = 14, liveDays = 30
    /// The most of a description sent, for a project with a recent session and for one without, and of each title.
    static let aboutLimit = 300, idleAboutLimit = 120, titleLimit = 60

    public init(id: String, name: String, about: String = "", recent: [String] = [], sessions: Int = 0) {
        self.id = id
        self.name = name
        self.about = about
        self.recent = recent
        self.sessions = sessions
    }
}

nonisolated public struct DetectionResult: Sendable, Equatable {
    /// `name` and `screenshot` stand in when the model didn't answer: a project the prompt names, or the one an
    /// attached screenshot's app belongs to. `ranking` is the launcher's own order (ProjectRanker), which leads until
    /// a sure model answers.
    public enum Source: String, Sendable, Equatable { case name, screenshot, model, ranking }
    /// Nil means a scratch session: the prompt isn't about one repository.
    public var projectId: String?
    public var confident: Bool
    public var source: Source

    public init(projectId: String?, confident: Bool, source: Source) {
        self.projectId = projectId
        self.confident = confident
        self.source = source
    }
}

public protocol ProjectDetector: Sendable {
    /// `screenshots` names the apps the attached screenshots show, first taken first.
    func detect(prompt: String, screenshots: [String], profiles: [ProjectProfile]) async -> DetectionResult?
}

/// A project the prompt names anywhere: "the garden timer", "kitchen timer", "kitchen-timer". Only the
/// fallback when the model doesn't answer: the name is the wrong project more often than the right one,
/// since a name is as often a comparison or something on screen.
nonisolated public enum NameMatch {
    public static func project(in prompt: String, projects: [Project]) -> Project? {
        let words = prompt.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).inverted)
            .filter { !$0.isEmpty }
        var candidates = Set(words.map(squash))
        for (a, b) in zip(words, words.dropFirst()) { candidates.insert(squash(a + b)) }
        let named = ProjectNotes.names(of: projects).filter { squash($0.name).count >= 3 && candidates.contains(squash($0.name)) }
        // Prefer the longest name, so "kitchen" loses to "kitchentimer".
        return named.max { squash($0.name).count < squash($1.name).count }?.project
    }

    static func squash(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}

/// Reads the opening of a project's README (or CLAUDE.md, or AGENTS.md).
nonisolated public enum ProjectAbout {
    public static func read(path: String, limit: Int = 900) -> String {
        for file in ["README.md", "readme.md", "CLAUDE.md", "AGENTS.md"] {
            let url = URL(fileURLWithPath: path).appendingPathComponent(file)
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: 4000)) ?? Data()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                return !t.isEmpty && !t.hasPrefix("![") && !t.hasPrefix("[!") && !t.hasPrefix("<") && !t.hasPrefix("```") && !t.hasPrefix("|")
            }
            let text = clean(lines.joined(separator: " "))
            if !text.isEmpty { return String(text.prefix(limit)) }
        }
        return ""
    }

    /// Keeps a link's text and drops its URL, and drops bare URLs, so the limit buys description.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Picks the project with a model, through the Vercel AI Gateway with this Mac's own key (`ThisBuild.gatewayKey`).
nonisolated public struct GatewayDetector: ProjectDetector {
    public static let endpoint = URL(string: "https://ai-gateway.vercel.sh/v1/chat/completions")!
    /// Sonnet is quick enough to answer while you type, and rarely wrong when it says it's sure. A launch's first pick costs
    /// the most; later ones read the cached repositories.
    public static let primary = "anthropic/claude-sonnet-5.5"
    public static let backup = "openai/gpt-6-luna"
    public var keyPath = ThisBuild.gatewayKey
    public var timeout: TimeInterval = 6

    public init() {}

    static let rules = """
    You route the first prompt of a coding agent session to one of the user's repositories. \
    Pick the repository whose code or content the work would change. Weigh the evidence in this order.
    1. screenshots: the apps the attached screenshots show. "It", "this" or "here" in the prompt \
    usually means what the screenshot shows, so the repository that makes that app is very likely \
    the answer, even when the prompt names another product that only appears inside it.
    2. What the prompt asks to change. A product can be named in passing: as a comparison \
    ("like we do in \(ThisBuild.exampleProject)"), as content on screen, as the source of something, or as the tool \
    the user works in. Only the product being changed counts.
    3. Each repository's description and recent workspace titles, which name its features.
    4. sessions: how many sessions each repository got in the last two weeks. It is a strong prior. \
    When the prompt could be about a screen or feature several apps have, pick the repository with \
    far more sessions, unless something above points elsewhere.
    Answer "scratch" only when the work belongs in no repository: general research, a question \
    about the world, or an errand. Set confident to false when it's a guess.
    """

    public func detect(prompt: String, screenshots: [String], profiles: [ProjectProfile]) async -> DetectionResult? {
        guard !profiles.isEmpty,
              let key = try? String(contentsOfFile: keyPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.body(prompt: prompt, screenshots: screenshots, profiles: profiles)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.parse(data, ids: Set(profiles.map(\.id)))
    }

    /// The request. The rules and the repositories are one cached block, so each pause in typing pays for the prompt
    /// alone; the cache needs the same bytes every time, hence the sorted keys.
    static func body(prompt: String, screenshots: [String], profiles: [ProjectProfile]) -> Data {
        let projects = profiles.map { profile -> [String: Any] in
            ["id": profile.id, "name": profile.name, "sessions": profile.sessions, "about": profile.about,
             "recentWorkspaces": profile.recent]
        }
        // Before the cut, which could leave half of a key.
        let prompt = Redact.secrets(prompt)
        var user: [String: Any] = ["prompt": String(prompt.prefix(4000))]
        if !screenshots.isEmpty { user["screenshots"] = screenshots }
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["projectId", "confident"],
            "properties": [
                "projectId": ["type": "string", "enum": profiles.map(\.id) + ["scratch"]],
                "confident": ["type": "boolean"],
            ],
        ]
        let body: [String: Any] = [
            "model": Self.primary,
            "messages": [
                ["role": "system", "content": [["type": "text", "text": Self.rules + "\n\nThe repositories:\n" + text(projects),
                                                "cache_control": ["type": "ephemeral"]]]],
                ["role": "user", "content": text(user)],
            ],
            "max_tokens": 1000, "reasoning_effort": "low", "stream": false,
            "response_format": ["type": "json_schema", "json_schema": ["name": "project_choice", "strict": true, "schema": schema]],
            "providerOptions": ["gateway": ["models": [Self.backup]]],
        ]
        return data(body)
    }

    private static func data(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func text(_ object: Any) -> String { String(decoding: data(object), as: UTF8.self) }

    static func parse(_ data: Data, ids: Set<String>) -> DetectionResult? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              let answer = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any],
              let id = answer["projectId"] as? String else { return nil }
        let confident = answer["confident"] as? Bool ?? false
        if id == "scratch" { return DetectionResult(projectId: nil, confident: confident, source: .model) }
        guard ids.contains(id) else { return nil }
        return DetectionResult(projectId: id, confident: confident, source: .model)
    }
}

/// Detects nothing, which leaves the fallback: a project the prompt names, a screenshot's app, the ranking, or a scratch
/// session.
nonisolated public struct NoDetector: ProjectDetector {
    public init() {}
    public func detect(prompt: String, screenshots: [String], profiles: [ProjectProfile]) async -> DetectionResult? { nil }
}
