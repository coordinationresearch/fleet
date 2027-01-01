import Darwin
import Foundation

/// Lets one launcher run on this Mac, whichever build it is: two would answer the same shortcut and send the same kept
/// message. The lock is macOS's own on an open file, so it goes when the launcher does, even after a crash.
nonisolated public final class InstanceLock: Sendable {
    public static let path = NSString(string: "~/.local/state/paradev-launcher/launcher.lock").expandingTildeInPath
    /// How long a new launcher waits for the last one to finish quitting, as after an update.
    public static let patience: TimeInterval = 5

    private let file: Int32
    private init(file: Int32) { self.file = file }
    deinit { close(file) }

    public enum Taken: Sendable {
        case mine(InstanceLock)
        /// Another launcher runs, with this process ID when it wrote one.
        case another(Int32?)
        /// The file can't be used, so nobody can say.
        case unknown(String)
    }

    /// Takes the lock at `path`, trying for `patience` seconds. Hold on to what it returns: letting go of it lets another
    /// launcher run. The file holds the process ID of the launcher that has it.
    public static func take(at path: String = path, patience: TimeInterval = patience) -> Taken {
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Closed in the commands it starts, or one that outlives it would keep the lock.
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { return .unknown(String(cString: strerror(errno))) }
        let end = ProcessInfo.processInfo.systemUptime + patience
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                close(file)
                return .unknown(String(cString: strerror(code)))
            }
            guard ProcessInfo.processInfo.systemUptime < end else {
                defer { close(file) }
                return .another(holder(file))
            }
            usleep(100_000)
        }
        ftruncate(file, 0)
        let id = Array("\(getpid())\n".utf8)
        pwrite(file, id, id.count, 0)
        return .mine(InstanceLock(file: file))
    }

    private static func holder(_ file: Int32) -> Int32? {
        var bytes = [UInt8](repeating: 0, count: 16)
        let count = pread(file, &bytes, bytes.count, 0)
        guard count > 0 else { return nil }
        return Int32(String(decoding: bytes[..<count], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a launcher started with these arguments needs the lock. An ad hoc build runs beside the installed app, and
    /// one started to draw or check something sends no kept message. Any other option, such as --show or --dry-run, still runs a launcher.
    public static func applies(adHoc: Bool, arguments: [String]) -> Bool {
        !adHoc && ThisBuild.checks.isDisjoint(with: arguments.dropFirst())
    }
}
