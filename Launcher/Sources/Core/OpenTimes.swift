import Foundation

/// How long the panel took to open: from the key press to the first frame with it on screen.
nonisolated public struct OpenTime: Codable, Equatable, Sendable {
    /// When it opened, in seconds since 1970.
    public let at: Double
    /// Milliseconds from the key press until the launcher's main thread took it.
    public let waited: Int
    /// Milliseconds the launcher then took to bring the panel up and lay it out.
    public let built: Int
    /// The main thread's processor time up to the first frame, drawing included, in ms.
    public let work: Int
    /// Milliseconds from the key press to the first frame.
    public let total: Int

    public init(at: Double, waited: Int, built: Int, work: Int, total: Int) {
        self.at = at
        self.waited = waited
        self.built = built
        self.work = work
        self.total = total
    }
}

/// The last openings, in one file that a health check can read, so a
/// panel that turns slow again shows up without the user noticing it first.
nonisolated public struct OpenTimes: Sendable {
    /// Under this, a press and its panel read as one event.
    public static let budget = 100
    /// The processor time an opening may take on the main thread, in ms. Other apps' load doesn't change it, so a worker
    /// can judge a build by it (`--time-openings`). Building every row of a long list goes far over it, the rows
    /// in view stay well under.
    public static let workBudget = 60
    static let kept = 50

    let file: URL

    public init(file: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/paradev-launcher/openings.json")) {
        self.file = file
    }

    public func read() -> [OpenTime] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([OpenTime].self, from: data)) ?? []
    }

    public func add(_ time: OpenTime) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Array((read() + [time]).suffix(Self.kept))).write(to: file, options: .atomic)
    }

    /// The middle of `times`' totals, or of another of their numbers, or nil with none.
    public static func median(_ times: [OpenTime], _ part: (OpenTime) -> Int = \.total) -> Int? {
        let sorted = times.map(part).sorted()
        return sorted.isEmpty ? nil : sorted[sorted.count / 2]
    }
}
