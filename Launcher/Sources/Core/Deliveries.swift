import Foundation

/// The launcher's part of the response log: which waits it told the user about,
/// by toast or card, and how each ended. One line per wait and kind when it's shown, and one when that wait ends, in
/// `deliveries/<yyyy-MM-dd>.launcher.jsonl` beside the board, never trimmed:
///
///     {"v": 1, "t": "sent", "at", "channel": "banner"|"second banner"|"card", "kind": "high"|"urgent", "id", "ws", "host_id"}
///     {"v": 1, "t": "ended", "at", "kind", "id", "by": "prompt"|"dialog"|"chap"|"stage"|"unmarked"}
///
/// An important (⭐) wait's toast is stored as "banner" and its second as "second banner", what they were at first,
/// since Fleet scores by those words. The second has the first's `id` and a channel of its own, and
/// `"repeat": true` when you were sent the first: that one is the wait's, however long ago it went.
///
/// `id` is "<host id>|<ws>|<since>". Fleet scores each kind from them. The waits told and not yet ended
/// are in `deliveries.json`, so one that ends after a restart still gets its line. A crash between the two writes can
/// repeat a line, so a reader takes the first of each `t`, `kind` and `id`, and leaves out a wait that ended before it was
/// sent: you prompted just before. The lines stay out of ~/Desktop, which the
/// launcher would need a permission prompt to write.
public final class Deliveries {
    struct Sent: Codable, Equatable {
        var key: UrgentBoard.Key
        /// Moves earlier with the board's, as the same wait. `id` keeps the first.
        var since: Date
        var kind: String
        var id: String
        /// The wait is for a dialog, so the dialog's close ends it.
        var dialog = false
        /// Set once it's no longer open without a prompt or an answer to show for it yet.
        var left: Left?
    }

    struct Left: Codable, Equatable {
        var at: Date
        var by: UrgentBoard.End
    }

    /// Your prompt reaches the board after the rename or unmark it caused when its notice is late, so an end without one
    /// waits this long for it.
    public static let hold: TimeInterval = 120
    /// The channel of a wait's second toast.
    public static let second = "second banner"
    /// The hook stamps a prompt on its own Mac's clock, the board a list on this one's.
    static let skew: TimeInterval = 5

    private let dir: URL
    private let file: URL
    private(set) var open: [Sent]

    public init(state: URL) {
        dir = state.appendingPathComponent("deliveries")
        file = state.appendingPathComponent("deliveries.json")
        open = FileManager.default.contents(atPath: file.path).flatMap { try? JSONDecoder().decode([Sent].self, from: $0) } ?? []
    }

    /// `wait` was shown on `channel`. The same wait shown again as the same kind (a card that comes back) adds nothing,
    /// except its second toast, which adds a line.
    public func sent(_ wait: UrgentBoard.Wait, channel: String, dialog: Bool, at: Date) {
        let kind = wait.level.rawValue
        let told = open.first { $0.key == wait.key && $0.kind == kind && wait.since <= $0.since }
        guard told == nil || channel == Self.second else { return }
        let id = told?.id ?? "\(wait.key.host)|\(wait.key.ws)|\(wait.since.timeIntervalSince1970)"
        var line: [String: Any] = ["t": "sent", "channel": channel, "kind": kind, "id": id, "ws": wait.key.ws, "host_id": wait.key.host]
        if told != nil { line["repeat"] = true }
        guard append(line, at: at), told == nil else { return }
        open.append(Sent(key: wait.key, since: wait.since, kind: kind, id: id, dialog: dialog))
        save()
    }

    /// Writes the end of each told wait `board` no longer has open.
    public func settle(_ board: UrgentBoard, now: Date) {
        guard !open.isEmpty else { return }
        let before = open
        open = open.compactMap { told in
            var told = told
            var end: Left?
            switch board.fate(of: told.key, since: told.since, dialog: told.dialog) {
            case .open(let since, let dialog):
                told.since = since
                told.dialog = dialog
                told.left = nil
            case .unknown:
                break
            case .ended(let at, let by):
                let at = at ?? now
                // Nothing that came after it left ended it.
                let first = at <= (told.left?.at ?? .distantFuture).addingTimeInterval(Self.skew)
                if by == .prompt || by == .chap, first {
                    end = Left(at: at, by: by)
                } else if by == .dialog, first, told.left?.by != .dialog {
                    told.left = Left(at: at, by: by)
                } else if let left = told.left {
                    if now.timeIntervalSince(left.at) >= Self.hold { end = left }
                } else {
                    told.left = Left(at: at, by: by)
                }
            }
            // A line that didn't write stays owed.
            if let end, append(["t": "ended", "kind": told.kind, "id": told.id, "by": end.by.rawValue], at: end.at) { return nil }
            return told
        }
        if open != before { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(open) else { return }
        try? data.write(to: file, options: .atomic)
    }

    @discardableResult
    private func append(_ fields: [String: Any], at: Date) -> Bool {
        var object = fields
        object["v"] = 1
        object["at"] = at.timeIntervalSince1970
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        return JSONLines.append(object, to: dir.appendingPathComponent(day.string(from: at) + ".launcher.jsonl"))
    }
}

/// A log with one JSON object per line, readable only by its owner.
nonisolated enum JSONLines {
    /// False when the line didn't write.
    static func append(_ object: [String: Any], to file: URL) -> Bool {
        guard let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = Foundation.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        return (try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: line + Data("\n".utf8))) != nil
    }
}

extension UrgentBoard {
    /// What ended a wait. Your prompt and your answer to the dialog count as acting on it.
    public enum End: String, Codable, Sendable { case prompt, dialog, chap, stage, unmarked }
    public enum Fate: Equatable, Sendable {
        case open(since: Date, dialog: Bool)
        /// Its Mac hasn't been read since a launch that found no saved board.
        case unknown
        case ended(at: Date?, by: End)
    }

    /// Whether the wait that began at `since` is still `key`'s open wait, and what ended it if not: the first of your
    /// prompt, the Inbox's answer and, for a `dialog`'s wait, its close, else its mark or stage (Running, Later). The
    /// three go first, since your prompt also takes an automatic ⭐ off.
    public func fate(of key: Key, since: Date, dialog: Bool = false) -> Fate {
        let read = listedHosts.contains(key.host) && factsAt[key.host] != nil
        guard let e = entries[key] else { return read ? .ended(at: nil, by: .unmarked) : .unknown }
        // The board moves an open wait's start earlier, never later: a later one is a new wait.
        if let open = e.wait, open.since <= since { return .open(since: open.since, dialog: e.dialog.since == open.since) }
        let ends: [(at: Date, by: End)] = [
            // A stop within `sameStamp` of your prompt came after it (Entry.ran).
            e.mine.flatMap { $0.addingTimeInterval(-Self.sameStamp) > since ? ($0, .prompt) : nil },
            e.answered.flatMap { $0 > since ? ($0, .chap) : nil },
            // Every facts read without a dialog moves `lastClose`, so it says nothing about a stop's wait.
            dialog && e.dialog.lastClose > since ? (e.dialog.lastClose, .dialog) : nil,
        ].compactMap { $0 }
        if let first = ends.min(by: { $0.at < $1.at }) { return .ended(at: first.at, by: first.by) }
        guard read else { return .unknown }
        return .ended(at: nil, by: e.listed?.level == nil ? .unmarked : .stage)
    }
}
