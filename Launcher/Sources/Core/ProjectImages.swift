import Foundation
import SQLite3

/// A project's picture, before it's loaded.
nonisolated public enum ProjectImage: Equatable, Sendable {
    /// A custom icon set in Paradev's project settings, stored as a data URI.
    case data(Data)
    /// The linked GitHub owner's avatar.
    case remote(URL)
}

/// Project pictures by Paradev's own rule (`resolveProjectIconUrl` in the
/// desktop app): a custom icon wins, the "none" sentinel hides the picture,
/// and otherwise the GitHub owner's avatar shows. The CLI doesn't list icons,
/// so they come from the host service's database, opened read-only.
nonisolated public enum ProjectImages {
    /// ParaDev's `host` folder, which holds one folder per organization, each with a `host.db`.
    public static var hostRoot: URL { URL(fileURLWithPath: Paradev.home(in: NSHomeDirectory())).appending(path: "host") }

    public static func resolve(icon: String?, repoOwner: String?) -> ProjectImage? {
        if icon == "none" { return nil }
        if let icon, !icon.isEmpty { return decodeDataURI(icon) }
        if let owner = repoOwner?.trimmingCharacters(in: .whitespaces), !owner.isEmpty,
           let escaped = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "https://github.com/\(escaped).png?size=64") {
            return .remote(url)
        }
        return nil
    }

    /// "data:image/png;base64,…" as bytes. Other icon values give nothing.
    public static func decodeDataURI(_ value: String) -> ProjectImage? {
        guard value.hasPrefix("data:image/"), let comma = value.firstIndex(of: ",") else { return nil }
        let header = value[..<comma]
        guard header.hasSuffix(";base64"),
              let data = Data(base64Encoded: String(value[value.index(after: comma)...]), options: .ignoreUnknownCharacters)
        else { return nil }
        return .data(data)
    }

    /// Every project's picture across the host databases under `root`, by project ID.
    public static func load(root: URL = hostRoot) -> [String: ProjectImage] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var images: [String: ProjectImage] = [:]
        for folder in folders {
            let database = folder.appending(path: "host.db")
            guard FileManager.default.fileExists(atPath: database.path) else { continue }
            for (id, image) in read(database) where images[id] == nil { images[id] = image }
        }
        return images
    }

    static func read(_ database: URL) -> [String: ProjectImage] {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [:] }
        sqlite3_busy_timeout(handle, 200)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT id, icon, repo_owner FROM projects WHERE deleted_at IS NULL"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        var images: [String: ProjectImage] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = text(statement, 0) else { continue }
            if let image = resolve(icon: text(statement, 1), repoOwner: text(statement, 2)) { images[id] = image }
        }
        return images
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }
}
