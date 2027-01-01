import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The app a screenshot was taken in.
nonisolated public struct ScreenshotApp: Sendable, Hashable {
    public var name: String
    public var bundleId: String?

    public init(name: String, bundleId: String? = nil) {
        self.name = name
        self.bundleId = bundleId
    }

    /// The project this app's screenshots are about: the one whose notes list the app, none when that project isn't
    /// set up here (its name alone could fit another project), or else one named like the app.
    public func project(in projects: [Project]) -> Project? {
        if let bundleId, ProjectNotes.all.contains(where: { $0.apps.contains(bundleId) }) {
            return ProjectNotes.project(app: bundleId, in: projects)
        }
        return NameMatch.project(in: name, projects: projects.filter(ProjectNotes.detectable))
    }
}

/// A window on screen, frontmost first in a list, in the global points a screenshot's rectangle uses.
nonisolated public struct ScreenWindow: Sendable, Equatable {
    public var app: ScreenshotApp
    public var bounds: CGRect
    public var layer: Int

    public init(app: ScreenshotApp, bounds: CGRect, layer: Int = 0) {
        self.app = app
        self.bounds = bounds
        self.layer = layer
    }
}

/// What was on screen when, so a screenshot's rectangle names the app it shows. The frontmost app is the wrong
/// one when the screenshot shows another app's window beside it.
nonisolated public struct WindowHistory: Sendable {
    private var entries: [(at: Date, windows: [ScreenWindow])] = []
    /// Longer than the panel offers a screenshot for.
    static let keeps: TimeInterval = 600
    /// Normal windows up to menus and popovers (`NSWindow.Level.popUpMenu`). Higher ones are clear overlays, such as
    /// a dictation app's, and lower ones the desktop.
    static let layers = 0...101
    /// Owners of clear windows over the whole screen, under the menus' level: the Dock's while a hidden Dock shows (a
    /// drag to the screen's edge reveals it), Notification Center's, and Cua Driver's for its cursor.
    static let clear: Set<String> = ["com.apple.dock", "com.apple.notificationcenterui", "com.trycua.driver"]

    public init() {}

    public mutating func record(_ windows: [ScreenWindow], at date: Date) {
        let windows = windows.filter {
            let owner = $0.app.bundleId ?? ""
            return Self.layers.contains($0.layer) && !FrontmostHistory.ignored.contains(owner) && !Self.clear.contains(owner)
        }
        entries.removeAll { date.timeIntervalSince($0.at) > Self.keeps }
        entries.append((date, windows))
    }

    /// The app with the most of `rect` showing at the last reading before `date`, at most `within` seconds earlier,
    /// or nil when there's none or most of `rect` shows no window. A `whole` window capture names the largest window
    /// inside `rect` (which takes in its shadow), even one other windows cover.
    public func app(in rect: CGRect, at date: Date, whole: Bool = false, within: TimeInterval = 30) -> ScreenshotApp? {
        guard rect.width > 0, rect.height > 0,
              let windows = entries.last(where: { $0.at <= date })
                .flatMap({ date.timeIntervalSince($0.at) <= within ? $0.windows : nil }) else { return nil }
        if whole, let window = windows.filter({ rect.insetBy(dx: -2, dy: -2).contains($0.bounds) })
            .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) { return window.app }
        let steps = 16
        var counts: [ScreenshotApp: Int] = [:]
        for row in 0..<steps {
            for column in 0..<steps {
                let point = CGPoint(x: rect.minX + rect.width * (CGFloat(column) + 0.5) / CGFloat(steps),
                                    y: rect.minY + rect.height * (CGFloat(row) + 0.5) / CGFloat(steps))
                if let top = windows.first(where: { $0.bounds.contains(point) }) { counts[top.app, default: 0] += 1 }
            }
        }
        guard counts.values.reduce(0, +) * 2 >= steps * steps else { return nil }
        return counts.max { ($0.value, $1.key.name) < ($1.value, $0.key.name) }?.key
    }
}

/// Where on screen a screenshot was taken, from the attribute macOS writes on the file, which moves and copies keep.
nonisolated public enum ScreenshotRect {
    static let attribute = "com.apple.metadata:kMDItemScreenCaptureGlobalRect"
    /// "window" for a window captured whole (Space then a click), "selection" for a dragged region.
    static let type = "com.apple.metadata:kMDItemScreenCaptureType"

    public static func read(_ file: URL) -> CGRect? {
        attribute(attribute, of: file).flatMap(parse)
    }

    public static func isWindow(_ file: URL) -> Bool {
        attribute(type, of: file).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? String } == "window"
    }

    private static func attribute(_ name: String, of file: URL) -> Data? {
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let got = data.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, size, 0, 0) }
        return got == size ? data : nil
    }

    static func parse(_ data: Data) -> CGRect? {
        guard let numbers = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [NSNumber],
              numbers.count == 4 else { return nil }
        let n = numbers.map(\.doubleValue)
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
}

/// Which app was frontmost when, so a screenshot's time names the app it shows.
/// The screenshot tool and the launcher itself never count: each takes the
/// front only while the user shoots or opens the panel.
nonisolated public struct FrontmostHistory: Sendable {
    public static let ignored: Set<String> = [
        "com.apple.screencaptureui", "com.apple.screenshot.launcher", ThisBuild.launcherID, ThisBuild.launcherID + ".dev",
    ]
    private var entries: [(since: Date, app: ScreenshotApp)] = []
    private let limit: Int

    public init(limit: Int = 200) { self.limit = limit }

    public mutating func record(_ app: ScreenshotApp, at date: Date) {
        if let bundleId = app.bundleId, Self.ignored.contains(bundleId) { return }
        if entries.last?.app == app { return }
        entries.append((date, app))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    /// The app that was frontmost at `date`, or nil before the first record.
    public func app(at date: Date) -> ScreenshotApp? {
        entries.last { $0.since <= date }?.app
    }
}

/// When a screenshot was taken. macOS writes the file only when the corner
/// thumbnail slides away, about 5 seconds after the shot, so a click on another
/// app in between made the creation date name that app instead. The time in the file's name,
/// "Screenshot 2026-01-02 at 3.04.05 PM", is the shot's own second.
nonisolated public enum ScreenshotTime {
    /// The end of the second named in `name`, in this Mac's time zone, when it's
    /// within a minute before `created`; otherwise `created`. The end, because an
    /// app switched to earlier in that second was the one shot, and a click on
    /// another app under a second after the shot is less likely.
    public static func taken(name: String, created: Date, calendar: Calendar = .current) -> Date {
        named(name, created: created, calendar: calendar) ?? created
    }

    /// Whether `name` is macOS's for a shot taken just before `created`, and not an old screenshot copied in or another
    /// picture. The thumbnail can stay open for minutes while the user marks the shot up.
    static func isJustTaken(name: String, created: Date, calendar: Calendar) -> Bool {
        named(name, created: created, within: 600, calendar: calendar) != nil
    }

    private static func named(_ name: String, created: Date, within: TimeInterval = 60, calendar: Calendar) -> Date? {
        let pattern = /(\d{4})-(\d{2})-(\d{2}) at (\d{1,2})\.(\d{2})\.(\d{2})(?:\s*([AP]M))?/
        guard let m = name.firstMatch(of: pattern),
              let year = Int(m.1), let month = Int(m.2), let day = Int(m.3),
              var hour = Int(m.4), let minute = Int(m.5), let second = Int(m.6) else { return nil }
        if let half = m.7 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "PM" ? 12 : 0)
        }
        let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let first = calendar.date(from: parts) else { return nil }
        // In the hour that repeats when daylight saving ends, the name can mean
        // either 1:30, and the calendar gives the first.
        let time = [first, first.addingTimeInterval(3600)].first {
            $0 <= created.addingTimeInterval(1) && created.timeIntervalSince($0) <= within
        }
        return time.map { min($0.addingTimeInterval(0.999), created) }
    }
}

/// A screenshot on disk. `name` is the one macOS gave it, which stays the same
/// while the filer moves and renames the file, so the panel offers it once.
nonisolated public struct Screenshot: Sendable, Hashable {
    public var url: URL
    public var name: String
    public var created: Date

    public init(url: URL, name: String? = nil, created: Date) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.created = created
    }
}

/// Where a screenshot can be. On a Mac with a screenshot filer, macOS saves it to
/// `recent`, the filer copies it to the top of `saved`, its archive, then into
/// `<YYYY-MM>/` under a new name, with its old name in `index.jsonl`. macOS falls
/// back to the Desktop, so reading only the save folder would miss some.
nonisolated public struct ScreenshotFolders: Sendable {
    public var saved: URL
    public var desktop: URL
    /// The filer's folder of the newest screenshots, nil on a Mac without it.
    public var recent: URL?
    /// The folder macOS saves to, when it's none of the others: one the user picked in the screenshot tool's Options.
    public var chosen: URL?
    public var prefix: String
    /// How much of the index's end to read: many captures' text, since only the last few minutes' matter.
    static let indexTail: UInt64 = 1 << 20

    public init(saved: URL, desktop: URL, recent: URL? = nil, chosen: URL? = nil, prefix: String) {
        self.saved = saved
        self.desktop = desktop
        self.recent = recent
        self.chosen = chosen
        self.prefix = prefix
    }

    /// The folders besides `recent` that macOS or the filer leaves a screenshot in under its own name.
    public var inboxes: [URL] {
        var seen = Set([recent?.standardizedFileURL.path])
        return [chosen, desktop, saved].compactMap { $0 }.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private var index: URL { saved.appending(path: "index.jsonl") }

    /// The screenshots created since `cutoff`, filed or not. Each folder is read
    /// in the order the filer moves a file through them and returned last first,
    /// so `pick` takes the newest path of one that moved between two reads.
    public func screenshots(since cutoff: Date, now: Date, timeZone: TimeZone = .current) -> [Screenshot] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // The user puts other pictures in `recent` too, so only a name with the time of its shot counts there.
        let shown = recent.map { Self.images(in: $0).filter { ScreenshotTime.isJustTaken(name: $0.name, created: $0.created, calendar: calendar) } } ?? []
        let waiting = (shown + inboxes.flatMap { Self.images(in: $0) }).filter { $0.name.hasPrefix(prefix) && $0.created >= cutoff }
        return filed(since: cutoff, now: now, timeZone: timeZone) + waiting.reversed()
    }

    private func filed(since cutoff: Date, now: Date, timeZone: TimeZone) -> [Screenshot] {
        // The filer names months in the Gregorian calendar, whichever one this Mac shows.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        let months = Set([cutoff, now].map { date in
            let parts = gregorian.dateComponents([.year, .month], from: date)
            return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
        })
        let recent = months.flatMap { month in
            Self.images(in: saved.appending(path: month)).filter { $0.created >= cutoff }.map { (path: "\(month)/\($0.name)", shot: $0) }
        }
        guard !recent.isEmpty else { return [] }
        let names = originalNames()
        // The filer writes a capture's record before it moves the file, so one without a record isn't a capture.
        // It also files pictures the user puts in `recent`, whose old names don't say they were just taken.
        return recent.compactMap { path, shot in
            names[path].flatMap { name in
                name.hasPrefix(prefix) && ScreenshotTime.isJustTaken(name: name, created: shot.created, calendar: gregorian) ? Screenshot(url: shot.url, name: name + "." + shot.url.pathExtension, created: shot.created) : nil
            }
        }
    }

    /// The name macOS gave each capture at the end of the index, without its extension, by its path in the archive.
    private func originalNames() -> [String: String] {
        struct Record: Decodable { var path: String, was: String }
        guard let file = try? FileHandle(forReadingFrom: index) else { return [:] }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(),
              (try? file.seek(toOffset: size > Self.indexTail ? size - Self.indexTail : 0)) != nil,
              let data = try? file.readToEnd() else { return [:] }
        var names: [String: String] = [:]
        // The first line of a tail is usually cut short; it doesn't decode, and is too old to matter.
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let record = try? JSONDecoder().decode(Record.self, from: line) { names[record.path] = record.was }
        }
        return names
    }

    public static func isImage(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) ?? false
    }

    /// The images at the top of `folder`, or none when it can't be read.
    public static func images(in folder: URL) -> [Screenshot] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey],
                                                                  options: .skipsHiddenFiles)) ?? []
        return files.compactMap { file in
            guard isImage(file), let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate else { return nil }
            return Screenshot(url: file, created: created)
        }
    }
}

/// Picks the screenshots the panel offers when it opens.
nonisolated public enum RecentScreenshots {
    /// How long after a screenshot the panel still offers it.
    public static let window: TimeInterval = 180
    public static let limit = 4

    /// The newest screenshots taken within `window` of `now`, oldest first, one
    /// per name (a screenshot dragged from its thumbnail stays in the temporary
    /// folder, and one left alone moves to the save folder), and none named in
    /// `skipping`, which the user already sent or removed.
    public static func pick(_ files: [Screenshot], now: Date, skipping: Set<String>) -> [Screenshot] {
        var seen = skipping
        let recent = files
            .filter { now.timeIntervalSince($0.created) <= window && $0.created <= now.addingTimeInterval(5) }
            .sorted { $0.created > $1.created } // Stable, so the first path given for a name wins.
            .filter { seen.insert($0.name).inserted }
        return Array(recent.prefix(limit).reversed())
    }
}

/// An attached image that came with no file, and an attached screenshot it may be a copy of.
nonisolated public struct PossibleCopy: Sendable, Hashable {
    public var image: URL
    public var screenshot: URL

    public init(image: URL, screenshot: URL) {
        self.image = image
        self.screenshot = screenshot
    }
}

/// Whether two files hold the same picture (`LauncherModel.attach(image:)`).
/// Decodes both in full when their sizes match, so never call it on the main thread.
nonisolated public enum SamePicture {
    /// Most a channel may differ: the dropped copy is re-encoded, and its color converted.
    static let tolerance = 4

    public static func check(_ a: URL, _ b: URL) -> Bool {
        guard let a = CGImageSourceCreateWithURL(a as CFURL, nil), let b = CGImageSourceCreateWithURL(b as CFURL, nil),
              let size = size(a), size == self.size(b), // Reads the headers alone, so most pairs stop here.
              let left = pixels(a), let right = pixels(b), left.count == right.count else { return false }
        return left.withUnsafeBufferPointer { left in
            right.withUnsafeBufferPointer { right in
                left.indices.allSatisfy { abs(Int(left[$0]) - Int(right[$0])) <= tolerance }
            }
        }
    }

    /// `files` without the images that are copies of a screenshot, compared off the main thread.
    public static func removeCopies(from files: [URL], unchecked: [PossibleCopy]) async -> [URL] {
        guard !unchecked.isEmpty else { return files }
        let copies = await Task.detached(priority: .userInitiated) {
            Set(unchecked.filter { check($0.image, $0.screenshot) }.map(\.image))
        }.value
        return files.filter { !copies.contains($0) }
    }

    private static func size(_ source: CGImageSource) -> [Int]? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
              let height = properties?[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return [width, height]
    }

    private static func pixels(_ source: CGImageSource) -> [UInt8]? {
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? bytes : nil
    }
}
