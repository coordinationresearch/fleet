import Darwin
import Foundation

/// The launch rules' listener: a Unix socket in a folder only this user can open, so no web page, other user or other
/// Mac reaches it and there's no token to keep. Each connection sends one line, gets one line back, and is closed.
nonisolated public final class RulesSocket: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async -> Data

    /// The longest request read, its newline included.
    static let lineLimit = 64 * 1024
    /// Connections that may wait to be accepted, macOS's most; one more is refused as if nothing served here.
    static let waiting: Int32 = 128

    public let path: String
    private let handle: Handler
    private let queue = DispatchQueue(label: ThisBuild.launcherID + ".rules")
    private var source: DispatchSourceRead?
    /// Holds `<path>.lock` while this launcher serves.
    private var lock: Int32 = -1

    public init(path: String = LaunchRules.socketPath, handle: @escaping Handler) {
        self.path = path
        self.handle = handle
    }

    public struct Failed: Error, CustomStringConvertible {
        public var step: String
        public var code: Int32
        public var description: String { "\(step): \(String(cString: strerror(code)))" }
    }

    /// Starts accepting. Throws EADDRINUSE while another launcher answers here, whose socket is left alone; a file a
    /// launcher left behind is replaced.
    public func start() throws {
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Two launchers starting together would each find the other's socket not answering yet, and replace it.
        let lock = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failed(step: "lock", code: errno) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw Failed(step: "another launcher serves here", code: EADDRINUSE)
        }
        var serving = false
        defer { if !serving { close(lock) } }
        if Self.answers(path) { throw Failed(step: "another launcher answers here", code: EADDRINUSE) }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw Failed(step: "a file that isn't a socket is here", code: EEXIST) }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failed(step: "socket", code: errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        guard Self.withAddress(path, { bind(fd, $0, $1) }) == 0 else {
            let code = errno
            close(fd)
            throw Failed(step: "bind", code: code)
        }
        // Nobody can connect before listen, so the mode is set in time.
        guard chmod(path, 0o600) == 0, listen(fd, Self.waiting) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw Failed(step: "listen", code: code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [handle] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                Self.serve(client, handle)
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        self.lock = lock
        serving = true
    }

    public func stop() {
        guard let source else { return }
        source.cancel()
        self.source = nil
        unlink(path)
        // The lock file stays: removing it would let two launchers lock different files.
        close(lock)
        lock = -1
    }

    /// Whether something accepts a connection at `path`.
    static func answers(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withAddress(path) { connect(fd, $0, $1) } == 0
    }

    /// Runs `body` with the socket address for `path`; -1 with ENAMETOOLONG when it doesn't fit.
    static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(size)
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) } }
    }

    private static func serve(_ client: Int32, _ handle: @escaping Handler) {
        // An accepted socket inherits O_NONBLOCK; reads here block, bounded by readLine's SO_RCVTIMEO.
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        // Refused when the peer already hung up; answering it then would end the launcher with SIGPIPE.
        guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(client)
            return
        }
        var wait = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        DispatchQueue.global(qos: .userInitiated).async {
            guard let line = readLine(client) else {
                writeAll(client, LaunchRules.refuse(.badRequest))
                close(client)
                return
            }
            Task {
                writeAll(client, await handle(line))
                close(client)
            }
        }
    }

    /// The first line without its newline, nil when 3 s in all, the peer closing, or the size limit comes first.
    static func readLine(_ client: Int32, deadline: Date = Date().addingTimeInterval(3)) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < lineLimit {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            // Each read waits only as long as the line has left; a zero timeout would wait forever.
            var wait = timeval(tv_sec: Int(left), tv_usec: max(1, Int32((left - left.rounded(.down)) * 1_000_000)))
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            let n = buffer.withUnsafeMutableBytes { read(client, $0.baseAddress!, min($0.count, lineLimit - data.count)) }
            guard n > 0, Date() < deadline else { return nil }
            data.append(contentsOf: buffer[..<n])
            if let end = data.firstIndex(of: UInt8(ascii: "\n")) { return data[..<end] }
        }
        return nil
    }

    static func writeAll(_ client: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(client, raw.baseAddress! + sent, raw.count - sent)
                guard n > 0 else { return }
                sent += n
            }
        }
    }
}
