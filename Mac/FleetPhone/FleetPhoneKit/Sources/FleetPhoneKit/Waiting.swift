import Foundation

public struct NoCount: Equatable, Sendable {
    public let text: String
    public let spoken: String

    public init(since: Date?, now: Date) {
        let age = since.flatMap { Age.text(now.timeIntervalSince($0)) }
        text = age.map { "No waiting count for \($0)" } ?? (since == nil ? "No waiting count yet" : "No waiting count")
        spoken = since.map { "Waiting count unknown since \($0.formatted(date: .omitted, time: .shortened))" } ?? "Waiting count unknown"
    }
}

public struct WaitingCount: Equatable, Sendable {
    public private(set) var count: Int?
    public private(set) var at: Date?
    public private(set) var failed: Bool
    private var fetchedAt: Date?

    public static let cutoff: TimeInterval = 5 * 60

    public init() {
        count = nil
        at = nil
        failed = false
        fetchedAt = nil
    }

    public init(count: Int?, at: Date?, fetchedAt: Date?, failed: Bool = false) {
        self.count = count
        self.at = at.map { at in fetchedAt.map { min(at, $0) } ?? at }
        self.failed = failed
        self.fetchedAt = fetchedAt
    }

    public init(_ status: Status, fetchedAt: Date?, failed: Bool = false) {
        self.init(count: status.waitingCount, at: status.waitingAt, fetchedAt: fetchedAt, failed: failed)
    }

    public func less(_ n: Int) -> WaitingCount {
        var c = self
        c.count = count.map { max(0, $0 - max(0, n)) }
        return c
    }

    public mutating func readFailed() { failed = true }

    public enum Answer: Equatable, Sendable {
        case count(Int, at: Date)
        case unknown(since: Date?)
    }

    public func answer(at now: Date) -> Answer {
        guard !failed, let count, let at, now.timeIntervalSince(at) < Self.cutoff else { return .unknown(since: at) }
        return .count(count, at: at)
    }

    public func nextChange(after now: Date) -> Date? {
        guard case let .count(_, at) = answer(at: now) else { return nil }
        return at.addingTimeInterval(Self.cutoff)
    }

    public func badge(at now: Date) -> String? {
        guard case let .count(n, _) = answer(at: now) else { return "?" }
        return n > 0 ? String(n) : nil
    }

    public enum Line: Equatable, Sendable {
        case nothing(Date)
        case unknown(Date?)
    }

    static let open: TimeInterval = 60 + 15

    public func line(empty: Bool, at now: Date) -> Line? {
        switch answer(at: now) {
        case let .unknown(since): failed || isOpen(at: now) ? .unknown(since) : nil
        case let .count(0, at): empty ? .nothing(at) : nil
        case .count: nil
        }
    }

    private func isOpen(at now: Date) -> Bool {
        fetchedAt.map { now.timeIntervalSince($0) < Self.open } ?? true
    }
}
