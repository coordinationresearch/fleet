import Foundation

/// Plays short sounds without the main thread waiting on them. macOS's audio service can stop answering, and then
/// `NSSound.play()` never returns, which froze the launcher before its toast was drawn.
nonisolated public final class Chime: Sendable {
    private let late: Duration
    private let play: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "launcher.chime", qos: .userInitiated)

    /// `play` starts the named sound. It may take forever. A sound whose turn comes over `late` after it was asked for is
    /// skipped, so the ones behind a stuck one don't all play once the audio service answers.
    public init(late: Duration = .seconds(2), play: @escaping @Sendable (String) -> Void) {
        self.late = late
        self.play = play
    }

    /// Starts the sound after any asked for before it, and returns at once.
    public func ring(_ name: String) {
        let asked = ContinuousClock.now
        queue.async { [late, play] in
            if ContinuousClock.now - asked <= late { play(name) }
        }
    }
}
