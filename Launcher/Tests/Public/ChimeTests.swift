import Foundation
import Synchronization
import Testing
@testable import LauncherCore

@Suite struct ChimeTests {
    /// The sounds a chime played, in order. The first one waits until `free` is signaled.
    nonisolated final class Player: Sendable {
        let played = Mutex<[String]>([])
        let started = DispatchSemaphore(value: 0), free = DispatchSemaphore(value: 0)

        func play(_ name: String) {
            let first = played.withLock { $0.append(name); return $0.count == 1 }
            started.signal()
            if first { free.wait() }
        }
    }

    @Test func twoSoundsAskedForTogetherBothPlay() {
        let player = Player(), chime = Chime(late: .seconds(60)) { player.play($0) }
        chime.ring("Purr")
        #expect(player.started.wait(timeout: .now() + 10) == .success, "it plays off the caller's thread")
        chime.ring("Glass")
        player.free.signal()
        #expect(player.started.wait(timeout: .now() + 10) == .success)
        #expect(player.played.withLock { $0 } == ["Purr", "Glass"])
    }

    @Test func theSoundsBehindAStuckOneAreSkippedAndTheNextPlays() {
        let player = Player(), chime = Chime(late: .seconds(1)) { player.play($0) }
        chime.ring("Purr")
        #expect(player.started.wait(timeout: .now() + 10) == .success)
        chime.ring("late 1")
        chime.ring("late 2")
        Thread.sleep(forTimeInterval: 1.2)
        player.free.signal()
        // A busy Mac can make one late too, so it's asked for until it plays.
        for _ in 0..<20 {
            chime.ring("Glass")
            if player.started.wait(timeout: .now() + 0.5) == .success { break }
        }
        #expect(player.played.withLock { Array($0.prefix(2)) } == ["Purr", "Glass"])
    }
}
