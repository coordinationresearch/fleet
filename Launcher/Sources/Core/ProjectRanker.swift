import Foundation

/// Ranks the projects for what's typed so far, on this Mac and in well under a millisecond, so the launcher always has
/// five to show while the model is asked. How many sessions each project got lately, raised by each word of the prompt
/// that its names, note and recent titles use more than the others' do. A word a project never uses doesn't lower it:
/// the busiest projects have the most words, and lost to empty ones that way.
nonisolated struct ProjectRanker: Sendable {
    /// How many projects the list shows before "All projects".
    static let shown = 5
    /// The newest workspace titles read for each project; the model reads ten.
    static let titles = 40
    /// How much a project's own names, then its note, count beside one workspace title.
    static let nameWeight: Double = 6
    static let noteWeight: Double = 3
    /// What the words count for beside the session counts.
    static let wordsWeight: Double = 0.85
    /// How many words of every project's a project's own are smoothed with.
    static let smoothing: Double = 20
    static let stop: Set<String> = Set("""
        a about all also an and any are as at be been but by can could did do does done dont first fix for from get got
        had has have he here how i if im in into is it its just let lets like look make me more most my need no not now of
        on or our out please see she should so some still than that the them then there these they think this those to up
        us want was we were what when where which who why will with would you your
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private struct Entry {
        var id: String
        /// Its name and aliases, each squashed to one word.
        var names: [String]
        var prior: Double
        var words: [String: Double]
        var size: Double
    }
    private let entries: [Entry]
    private let usual: [String: Double]
    private let hasSessions: Bool

    /// `profiles` in the order ties keep. `about` is read as given: the launcher passes its own notes, not READMEs,
    /// which the weights weren't tuned with.
    init(_ profiles: [ProjectProfile], aliases: (String) -> [String] = { ProjectNotes.note($0)?.aliases ?? [] }) {
        let sessions = profiles.reduce(0) { $0 + $1.sessions }
        var every: [String: Double] = [:]
        entries = profiles.map { profile in
            var own: [String: Double] = [:]
            for title in profile.recent { for word in Self.words(title) { own[word, default: 0] += 1 } }
            for word in Self.words(profile.about) { own[word, default: 0] += Self.noteWeight }
            let names = [profile.name] + aliases(profile.id)
            for word in Self.unique(names.flatMap(Self.nameWords)) { own[word, default: 0] += Self.nameWeight }
            for (word, count) in own { every[word, default: 0] += count }
            return Entry(id: profile.id, names: names.map { Self.raw($0).joined() },
                         prior: log((Double(profile.sessions) + 0.1) / (Double(sessions) + 0.1 * Double(profiles.count))),
                         words: own, size: own.values.reduce(0, +))
        }
        let total = every.values.reduce(0, +)
        usual = every.mapValues { $0 / total }
        hasSessions = sessions > 0
    }

    /// Every project's id, best first, and whether anything pointed anywhere: with no sessions and no known word, the
    /// order is the one it was given.
    func rank(_ prompt: String) -> (ids: [String], pointed: Bool) {
        let raw = Self.raw(prompt)
        // Two words said apart may be one name: "personal website".
        let pairs = zip(raw, raw.dropFirst()).map { $0 + $1 }
        let asked = Self.unique(Self.words(prompt) + pairs).compactMap { word in usual[word].map { (word, $0) } }
        let scored = entries.enumerated().map { index, entry in
            var score = entry.prior
            for (word, usual) in asked {
                let here = ((entry.words[word] ?? 0) + Self.smoothing * usual) / (entry.size + Self.smoothing)
                score += Self.wordsWeight * max(0, log(here / usual))
            }
            return (score: score, index: index, id: entry.id)
        }
        var ids = scored.sorted { ($1.score, $0.index) < ($0.score, $1.index) }.map(\.id)
        // One you name outright shows however long it's been: second, since a name is as often said in passing.
        let said = Set(raw + pairs)
        var named: (id: String, length: Int)?
        for entry in entries {
            for name in entry.names where name.utf8.count > max(2, named?.length ?? 0) && said.contains(name) {
                named = (entry.id, name.utf8.count)
            }
        }
        if let named { ids = Self.placing(named.id, sure: false, in: ids) }
        return (ids, hasSessions || !asked.isEmpty)
    }

    /// `ids` with the model's pick placed: first when it was sure, else no lower than second. Where the two disagree,
    /// a sure model is right far more often than this ranking, and an unsure one less often.
    static func placing(_ pick: String, sure: Bool, in ids: [String]) -> [String] {
        let place = sure ? 0 : 1
        guard !ids.prefix(place + 1).contains(pick) else { return ids }
        var ids = ids.filter { $0 != pick }
        ids.insert(pick, at: min(place, ids.count))
        return ids
    }

    /// Runs of ASCII letters and digits that start with a letter.
    static func raw(_ text: String) -> [String] {
        var found: [String] = [], word = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            switch scalar {
            case "a"..."z": word.append(scalar)
            case "0"..."9" where !word.isEmpty: word.append(scalar)
            default:
                if !word.isEmpty { found.append(String(word)); word = .init() }
            }
        }
        if !word.isEmpty { found.append(String(word)) }
        return found
    }

    /// A text's words, each once: two characters or more, without `stop`'s, each cut to its stem.
    static func words(_ text: String) -> [String] {
        unique(raw(text).filter { $0.utf8.count > 1 && !stop.contains($0) }.map(stem))
    }

    private static func stem(_ word: String) -> String {
        for end in ["ing", "ies", "es", "ed", "s"] where word.utf8.count > end.utf8.count + 3 && word.hasSuffix(end) {
            return String(word.dropLast(end.count))
        }
        return word
    }

    /// A name's words, its CamelCase parts, and the whole squashed, so "kitchen timer" finds KitchenTimer.
    private static func nameWords(_ name: String) -> [String] {
        var parts = "", last: Character = " "
        for character in name {
            if ("a"..."z").contains(last), ("A"..."Z").contains(character) { parts.append(" ") }
            parts.append(character)
            last = character
        }
        return words(name) + words(parts) + [raw(name).joined()]
    }

    private static func unique(_ words: [String]) -> [String] {
        var seen: Set<String> = []
        return words.filter { seen.insert($0).inserted }
    }
}
