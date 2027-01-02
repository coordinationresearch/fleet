import AppKit
import LauncherCore

/// Copies of files dropped or pasted into the panel, kept in the app's Caches
/// folder until a session takes them. A screenshot's floating thumbnail hands
/// over a temporary file that can disappear, so the launcher keeps its own.
nonisolated enum Attachments {
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appending(path: AppID.installed + "/attachments")

    /// A copy of `file`, named as the original inside its own folder.
    static func keep(file: URL) -> URL? {
        let destination = newFolder()?.appending(path: file.lastPathComponent)
        guard let destination else { return nil }
        let reading = file.startAccessingSecurityScopedResource()
        defer { if reading { file.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.copyItem(at: file, to: destination)
            return destination
        } catch {
            log.error("Couldn't keep \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// An image with no file behind it, such as a screenshot copied to the clipboard, as a PNG.
    static func keep(image: NSImage) -> URL? {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]),
              let destination = newFolder()?.appending(path: "Pasted image.png") else { return nil }
        do {
            try png.write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }

    /// Deletes copies more than three days old, which their sessions have uploaded long since, but for `kept`: the files
    /// of messages that aren't sent yet.
    static func prune(keeping kept: Set<String>) {
        let kept = Set(kept.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent })
        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        let folders = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for item in folders where !kept.contains(item.lastPathComponent) {
            let created = (try? item.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < cutoff { try? FileManager.default.removeItem(at: item) }
        }
    }

    static func isImage(_ file: URL) -> Bool {
        ScreenshotFolders.isImage(file)
    }

    private static func newFolder() -> URL? {
        let unique = folder.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: true)
            return unique
        } catch {
            return nil
        }
    }
}
