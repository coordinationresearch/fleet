import AppKit
import LauncherCore
import Observation

/// Loaded project pictures by project ID. Custom icons decode in place. GitHub
/// avatars are kept in the app's Caches folder, so they show at once after a
/// relaunch, and are fetched again once a day.
@Observable
final class ProjectImageCache {
    private(set) var images: [String: NSImage] = [:]

    @ObservationIgnored private var fetched: Set<URL> = []
    @ObservationIgnored private var avatars: [URL: NSImage] = [:]
    @ObservationIgnored private var sources: [String: ProjectImage] = [:]
    @ObservationIgnored private let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appending(path: AppID.installed + "/avatars")

    func update(_ sources: [String: ProjectImage]) {
        let previous = self.sources
        self.sources = sources
        var next: [String: NSImage] = [:]
        for (id, source) in sources {
            let kept = previous[id] == source ? images[id] : nil
            switch source {
            case .data(let data):
                next[id] = kept ?? NSImage(data: data)
            case .remote(let url):
                next[id] = kept ?? avatars[url] ?? NSImage(contentsOf: file(for: url))
                fetch(url)
            }
        }
        if next.keys != images.keys || next.contains(where: { images[$0.key] !== $0.value }) { images = next }
    }

    /// Downloads an avatar when the cached copy is missing or a day old, then
    /// shows it on every project with that owner.
    private func fetch(_ url: URL) {
        guard !fetched.contains(url) else { return }
        fetched.insert(url)
        let file = file(for: url)
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let modified, modified.timeIntervalSinceNow > -86_400 { return }
        let folder = folder
        Task { [weak self] in
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) else {
                self?.fetched.remove(url)
                return
            }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
            guard let self else { return }
            self.avatars[url] = image
            for (id, source) in self.sources where source == .remote(url) { self.images[id] = image }
        }
    }

    private func file(for url: URL) -> URL { folder.appending(path: Self.fileName(url)) }

    /// "github.com/octocat.png?size=64" is kept as "octocat.png".
    private static func fileName(_ url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? "\(abs(url.absoluteString.hashValue)).png" : name
    }
}
