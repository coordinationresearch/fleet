import Foundation

nonisolated public struct CommandResult: Sendable, Equatable {
    public var code: Int32
    public var stdout: Data
    public var stderr: String
    /// The run passed its deadline: the process was stopped, or it ended but something it started still held a pipe.
    /// The output is what arrived before then.
    public var timedOut: Bool

    public init(code: Int32, stdout: Data = Data(), stderr: String = "", timedOut: Bool = false) {
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var ok: Bool { code == 0 && !timedOut }
    public var output: String { String(decoding: stdout, as: UTF8.self) }

    /// The first non-empty line of stderr, else of stdout, for an error message.
    public var reason: String {
        for text in [stderr, output] {
            if let line = text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
                return line
            }
        }
        return "exit code \(code)"
    }
}

public protocol CommandRunner: Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> CommandResult
    /// This runner, whose programs and all they start have `file` as their input. A lock on it (`FileLock`) then lasts
    /// until the last of them has ended.
    func holding(_ file: FileHandle) -> any CommandRunner
}

extension CommandRunner {
    /// One that starts no program has nothing to hold it.
    public func holding(_ file: FileHandle) -> any CommandRunner { self }
}

/// Runs a real process off the main thread and reads both pipes to the end, so
/// large output (a snapshot) can't fill a pipe and stall the child. At the deadline it sends SIGTERM, then SIGKILL
/// after `grace`, and stops reading the pipes `grace` later, so a process that ignores SIGTERM, or a descendant
/// still holding a pipe, can't hold the call past `timeout + 3 × grace`.
nonisolated public struct ProcessRunner: CommandRunner {
    public var grace: TimeInterval
    private var input = FileHandle.nullDevice

    public init(grace: TimeInterval = 2) { self.grace = grace }

    public func holding(_ file: FileHandle) -> any CommandRunner {
        var other = self
        other.input = file
        return other
    }

    public nonisolated func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> CommandResult {
        let grace = grace, input = input
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runBlocking(executable, arguments, input, timeout: timeout, grace: grace))
            }
        }
    }

    /// What a command inherits, without the variables of a session. An agent's install starts the launcher with its own, and by them
    /// another app would take the launcher's calls for that agent's.
    static func environment(from all: [String: String]) -> [String: String] {
        let sessions = ThisBuild.sessionVariables + ["CODEX_"], one: Set = ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID"]
        var environment = all.filter { name, _ in name == "CODEX_HOME" || !(one.contains(name) || sessions.contains(where: name.hasPrefix)) }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return environment
    }

    private nonisolated static func runBlocking(_ executable: String, _ arguments: [String], _ input: FileHandle, timeout: TimeInterval,
                                                grace: TimeInterval) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment(from: ProcessInfo.processInfo.environment)
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let pipes = DispatchGroup()
        let outReader = PipeReader(out.fileHandleForReading, pipes)
        let errReader = PipeReader(err.fileHandleForReading, pipes)
        do {
            try process.run()
        } catch {
            outReader.stop()
            errReader.stop()
            return CommandResult(code: -1, stderr: "could not start \(executable): \(error.localizedDescription)")
        }
        let deadline = DispatchTime.now() + timeout
        var timedOut = false
        if exited.wait(timeout: deadline) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + grace) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + grace)
            }
        }
        // Once the process is gone, its pipes close unless something it started still holds one.
        if pipes.wait(timeout: timedOut ? .now() + grace : max(deadline, .now())) == .timedOut {
            timedOut = true
        }
        outReader.stop()
        errReader.stop()
        let code = process.isRunning ? -1 : process.terminationStatus
        return CommandResult(code: code, stdout: outReader.data, stderr: String(decoding: errReader.data, as: UTF8.self),
                             timedOut: timedOut)
    }
}

/// Collects a pipe's output as it arrives, until end of file or `stop()`, which leaves the pipe unread from then on.
nonisolated private final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private var collected = Data()
    private var open = true
    private let handle: FileHandle
    private let group: DispatchGroup

    init(_ handle: FileHandle, _ group: DispatchGroup) {
        self.handle = handle
        self.group = group
        group.enter()
        handle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty { self.stop() } else { self.lock.withLock { self.collected.append(chunk) } }
        }
    }

    var data: Data { lock.withLock { collected } }

    func stop() {
        let first = lock.withLock {
            defer { open = false }
            return open
        }
        guard first else { return }
        handle.readabilityHandler = nil
        group.leave()
    }
}
