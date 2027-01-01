import Foundation

/// The ✓ of each action whose test passed, one at a time: two can pass between two reads, and a toast takes the place of the one
/// that's up. Another toast can take a ✓'s place too, and those still waiting come after it.
nonisolated public struct Ticks<Toast> {
    /// A ✓ is the toast that's up. Whoever draws them says so.
    public var up = false
    public private(set) var waiting: [Toast] = []

    public init() {}

    /// The ✓ to show now, nil when it waits for its turn.
    public mutating func add(_ toast: Toast) -> Toast? {
        guard up || !waiting.isEmpty else { return toast }
        waiting.append(toast)
        return nil
    }

    /// The next one, when a toast's time is over.
    public mutating func next() -> Toast? {
        up = false
        return waiting.isEmpty ? nil : waiting.removeFirst()
    }
}

extension Ticks: Sendable where Toast: Sendable {}
