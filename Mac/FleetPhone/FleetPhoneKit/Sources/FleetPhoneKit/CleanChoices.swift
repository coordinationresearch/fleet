import Foundation

public struct CleanChoices: Equatable, Sendable, Codable {
    public typealias Stage = ProjectTree.Stage

    public private(set) var always: Set<String>
    private var stages: [String: [String: Bool]] = [:]
    private var whole: Set<String> = []
    private var folded: Set<String> = []

    public static let optional: [Stage] = [.done, .running, .scheduled, .later]
    public static let key = "cleanChoices"
    public static let asking = CleanChoices(always: [])

    public init(always: [Stage] = [.done]) { self.always = Set(always.map(\.rawValue)) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        always = try c.decode(Set<String>.self, forKey: .always)
        stages = try c.decodeIfPresent([String: [String: Bool]].self, forKey: .stages) ?? [:]
        whole = try c.decodeIfPresent(Set<String>.self, forKey: .whole) ?? []
        folded = try c.decodeIfPresent(Set<String>.self, forKey: .folded) ?? []
    }

    public init(in defaults: UserDefaults) {
        self = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    public func keep(in defaults: UserDefaults) { defaults.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    public func isAlways(_ stage: Stage) -> Bool { stage.asks || always.contains(stage.rawValue) }

    public func isFolded(_ project: String) -> Bool { folded.contains(project) }

    public func shows(_ stage: Stage, in project: String) -> Bool {
        whole.contains(project) || isOwn(stage, in: project)
    }

    func isOwn(_ stage: Stage, in project: String) -> Bool { stages[project]?[stage.rawValue] ?? isAlways(stage) }

    public mutating func press(project: String, hasOwnRows: Bool) {
        if folded.remove(project) != nil {
            if !hasOwnRows { whole.insert(project) }
        } else if whole.remove(project) == nil, !hasOwnRows {
            whole.insert(project)
        } else {
            for stage in [Stage.none, .later] where stages[project]?[stage.rawValue] == true { stages[project]?[stage.rawValue] = nil }
            if stages[project]?.isEmpty == true { stages[project] = nil }
            if hasOwnRows { folded.insert(project) }
        }
    }

    public mutating func toggle(_ stage: Stage, in project: String) {
        if folded.remove(project) != nil, shows(stage, in: project) { return }
        let shown = Stage.allCases.map { ($0, $0 == stage ? !shows($0, in: project) : shows($0, in: project)) }
        let pressed = shown.filter { $1 != isAlways($0) }.map { ($0.rawValue, $1) }
        whole.remove(project)
        stages[project] = pressed.isEmpty ? nil : Dictionary(uniqueKeysWithValues: pressed)
    }

    public mutating func toggleAlways(_ stage: Stage) {
        if always.remove(stage.rawValue) == nil { always.insert(stage.rawValue) }
        stages = stages.mapValues { $0.filter { $0.key != stage.rawValue } }.filter { !$0.value.isEmpty }
    }
}

extension ProjectTree.Stage {
    public var asks: Bool { WorkspaceRow.waitingStages.contains(rawValue) }
}
