import Foundation

/// The launcher's part of the dials for how sessions reach the user, in
/// `reach.json`. This only reads the file.
nonisolated public struct ReachDials: Equatable, Sendable {
    /// `portable.card`: urgent and important waits show on the card, with its sounds and its countdown. The defaults
    /// here are the ones Fleet ships.
    public var card = true
    /// `portable.sound`: an important wait's toast makes a sound.
    public var sound = true
    /// `portable.again_min`: minutes after an important wait's toast before it shows once more. 0 is never.
    public var againMin = 30
    /// `portable.important_done`: an important session that is Done shows a toast.
    public var importantDone = false

    public init(card: Bool = true, sound: Bool = true, againMin: Int = 30, importantDone: Bool = false) {
        self.card = card
        self.sound = sound
        self.againMin = againMin
        self.importantDone = importantDone
    }

    /// `againMin` in seconds, nil for never.
    public var againAfter: TimeInterval? { againMin > 0 ? TimeInterval(againMin) * 60 : nil }

    public static let file = URL(fileURLWithPath: NSHomeDirectory() + "/.config/fleet/reach.json")

    /// The dials in `file`, and what's wrong with it. No file, or a dial that isn't in it, is the default. So is a file
    /// that can't be read, and a value `reach` wouldn't write, each with its problem.
    public static func read(_ file: URL) -> (dials: ReachDials, problems: [String]) {
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
            return (saved.dials, saved.problems)
        } catch CocoaError.fileReadNoSuchFile {
            return (ReachDials(), [])
        } catch {
            return (ReachDials(), ["reach.json can't be read, so the portable dials are at their defaults"])
        }
    }

    private struct Saved: Decodable {
        var dials = ReachDials()
        var problems: [String] = []

        enum CodingKeys: String, CodingKey {
            case card = "portable.card"
            case sound = "portable.sound"
            case againMin = "portable.again_min"
            case importantDone = "portable.important_done"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.card) {
                if let on = try? c.decode(Bool.self, forKey: .card) { dials.card = on } else { problems.append(Self.wrong(.card)) }
            }
            if c.contains(.sound) {
                if let on = try? c.decode(Bool.self, forKey: .sound) { dials.sound = on } else { problems.append(Self.wrong(.sound)) }
            }
            if c.contains(.againMin) {
                if let minutes = try? c.decode(Int.self, forKey: .againMin), (0...1440).contains(minutes) {
                    dials.againMin = minutes
                } else {
                    problems.append(Self.wrong(.againMin))
                }
            }
            if c.contains(.importantDone) {
                if let on = try? c.decode(Bool.self, forKey: .importantDone) {
                    dials.importantDone = on
                } else {
                    problems.append(Self.wrong(.importantDone))
                }
            }
        }

        static func wrong(_ key: CodingKeys) -> String { "reach.json's \(key.rawValue) isn't one `reach` writes, so it's at its default" }
    }
}

/// Reads the dials each time they're asked for, so `reach set` needs no restart, and reports a problem once until it
/// changes.
public final class ReachFile {
    private let file: URL
    private let report: (String) -> Void
    private var problems: [String] = []

    public init(_ file: URL = ReachDials.file, report: @escaping (String) -> Void) {
        self.file = file
        self.report = report
    }

    public func read() -> ReachDials {
        let (dials, problems) = ReachDials.read(file)
        for problem in problems where !self.problems.contains(problem) { report(problem) }
        self.problems = problems
        return dials
    }
}
