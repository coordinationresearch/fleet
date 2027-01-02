import Foundation

public struct ReadTrouble: Equatable, Sendable {
    public static let grace: TimeInterval = 15
    public static let retries: [TimeInterval] = [2, 5, 10]

    public private(set) var since: Date?
    public private(set) var failures = 0
    private var refusal: String?

    public init() {}

    public mutating func failed(_ error: Error, at now: Date) {
        if error is URLError {
            if since == nil || refusal != nil { since = now }
            refusal = nil
            failures += 1
        } else {
            since = since ?? now
            refusal = (error as? LocalizedError)?.errorDescription ?? "Your Mac didn't answer"
            failures = 0
        }
    }

    public mutating func returned(at now: Date) {
        guard since != nil, refusal == nil else { return }
        since = now
        failures = 0
    }

    public mutating func answered() { self = ReadTrouble() }

    public var retry: TimeInterval? {
        guard since != nil, refusal == nil, failures >= 1, failures <= Self.retries.count else { return nil }
        return Self.retries[failures - 1]
    }

    public func line(at now: Date) -> String? {
        guard let since else { return nil }
        if let refusal { return refusal }
        guard failures > 0, now.timeIntervalSince(since) >= Self.grace else { return nil }
        let silent = now.timeIntervalSince(since), says = silent < 60 ? "isn't answering" : "hasn't answered for \(Ago.span(silent))"
        return "Your Mac \(says)"
    }

    public func quiet(at now: Date) -> Bool { since != nil && line(at: now) == nil }
}
