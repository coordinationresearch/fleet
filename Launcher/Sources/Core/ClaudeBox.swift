import Foundation

/// Claude Code's input box, only when all of it shows: its ❯ line right under a border, and a border under its text. Without
/// both, a draft's blank row can't be told from an empty box.
nonisolated struct ClaudeBox {
    let line: String
    /// The rows of its text under the ❯ line.
    let rows: [String]
    /// The rows under its lower border.
    let under: [String]
    /// What's highlighted in a menu right above it, with what the menu says of it.
    let picked: String?

    /// What `terminals read --json` returned.
    struct Screen {
        var box: ClaudeBox?
        /// Claude's screen with its box gone or half drawn, which Ctrl+L draws again.
        var lost = false

        /// nil for output with no screen in it.
        init?(_ data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = object["text"] as? String else { return nil }
            let lines = text.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "[ \\r]+$", with: "", options: .regularExpression) }
            guard let at = lines.lastIndex(where: { $0.drop { " │".contains($0) }.hasPrefix("❯") }) else {
                let last = lines.last { !ClaudeBox.bare($0).isEmpty }.map(ClaudeBox.bare) ?? ""
                lost = last.hasPrefix("⏵⏵") || last.hasPrefix("⏸")
                return
            }
            let line = lines[at], end = lines[(at + 1)...].firstIndex(where: ClaudeBox.border)
            if line.hasPrefix("❯"), at > 0, ClaudeBox.top(lines[at - 1]), let end {
                box = ClaudeBox(line: line, rows: Array(lines[(at + 1)..<end]), under: Array(lines[(end + 1)...]),
                                picked: ClaudeBox.picked(lines[..<(at - 1)]))
            } else {
                lost = line.hasPrefix(ClaudeBox.prompt) && ClaudeBox.bare(line.dropFirst(2)).isEmpty
            }
        }
    }

    /// A dialog's "❯ 1. Yes" has a plain space.
    private static let prompt = "❯\u{a0}"
    /// What an empty box says while a message waits for a Claude that works.
    private static let queued = "Press up to edit queued messages"

    private static func bare(_ text: some StringProtocol) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func border(_ row: String) -> Bool { !row.isEmpty && row.allSatisfy { $0 == "─" } }
    /// A session's title can be in the upper border.
    private static func top(_ row: String) -> Bool {
        border(row) || row.range(of: "^─{3,} [^─❯\\r\\n]{1,70} ─+$", options: .regularExpression) != nil
    }

    /// Claude draws a menu against the box, its highlighted row as "  ❯ /context    Show what fills the context" (2.1.358).
    /// Words you sent begin with their ❯, with no space before it.
    private static func picked(_ above: ArraySlice<String>) -> String? {
        above.reversed().prefix { !bare($0).isEmpty }.first { $0.hasPrefix(" ") && bare($0).hasPrefix("❯ ") }.map { bare(bare($0).dropFirst(2)) }
    }

    private var words: String { Self.bare(line.dropFirst(2)) }

    /// Whether what's under it can be Claude's own. A shell's rows, where Claude ended, go on below those.
    private var ownsRest: Bool { under.filter { !$0.allSatisfy { "─━═ ".contains($0) } }.count <= 8 }

    /// Ready, with nothing in it.
    var empty: Bool { line.hasPrefix(Self.prompt) && words.isEmpty && rows.isEmpty && ownsRest }

    /// The box's own text is this one, down to its border, whatever is under it.
    func stands(_ text: String) -> Bool {
        guard line.hasPrefix(Self.prompt), !words.isEmpty, text.hasPrefix(words) else { return false }
        var rest = text.dropFirst(words.count).drop { $0 == " " }
        for row in rows {  // a long one goes on in the rows below, two columns in
            let more = Self.bare(row)
            guard row.hasPrefix("  "), !more.isEmpty, rest.hasPrefix(more) else { return false }
            rest = rest.dropFirst(more.count).drop { $0 == " " }
        }
        return rest.isEmpty
    }

    /// The box has the text and nothing else, and no row under it has the text's start, as a shell's line would.
    func holds(_ text: String) -> Bool {
        stands(text) && ownsRest && !under.contains { text.count >= 12 ? $0.contains(text.prefix(12)) : $0.hasSuffix(text) }
    }

    /// Enter takes the text as it's written. With a menu over a text that starts with "/", Enter runs what's highlighted
    /// there: for "/co" that's another command. One typed by its other name shows as "/clear (reset)".
    func runs(_ text: String) -> Bool {
        guard text.hasPrefix("/"), let picked else { return true }
        let name = picked.components(separatedBy: "  ")[0]
        return name == text || name.hasPrefix("/") && name.hasSuffix(" (\(text.dropFirst()))")
    }

    /// The text is in the box, alone or beside other words, and so wasn't sent. A short one has to be alone: "y" is in most drafts.
    func shows(_ text: String) -> Bool {
        func close(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        return stands(text) || text.count >= 12 && close(([words] + rows).joined()).contains(close(text))
    }

    /// The text left the box: it's empty, or says that a message waits.
    func took(_ text: String) -> Bool {
        !stands(text) && (empty || line.hasPrefix(Self.prompt) && words == Self.queued && rows.isEmpty && ownsRest)
    }
}
