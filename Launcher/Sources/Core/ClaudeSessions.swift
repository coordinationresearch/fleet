import Darwin
import Foundation

/// Which conversation each terminal's Claude is in, by the record Claude Code keeps of itself. This is the one place that
/// decides whether a terminal has the conversation a message was written for.
nonisolated struct ClaudeSessions: Sendable {
    /// A program in front in its terminal: the one that gets what's typed there.
    struct Program: Sendable {
        var pid: Int32
        var born: Date
        /// nil when macOS wouldn't say.
        var arguments: [String]?
        var environment: [String: String] = [:]
    }

    var home = FileManager.default.homeDirectoryForCurrentUser
    var inFront: @Sendable () throws -> [Program] = Self.programs
    /// How long a record that doesn't read gets before the second try: Claude may be writing it.
    var again: Duration = .milliseconds(200)

    /// The first version whose record says since when it's in its conversation.
    private static let oldest = [2, 1, 347]

    static let ended = "Claude isn't running there now."
    static let two = "Two Claude sessions run in that terminal."
    static let otherWorkspace = "Its terminal is in another workspace now."
    static let tooOld = "That Claude Code is too old to say which conversation it's in. Update it, then start it again."

    /// The conversation open in `terminal`, when `one` may go there. Throws on anything but a clear yes.
    @concurrent func conversation(for one: KeptMessage, in terminal: String) async throws -> String {
        let record = try await record(terminal, workspace: one.workspaceId)
        if let session = one.session {
            guard record.sessionId == session else { throw ParadevError(KeptMessage.elsewhere) }
        } else if record.came > one.at {
            // One you resumed since is as wrong as a new one, so it isn't when the conversation began that counts.
            throw ParadevError(KeptMessage.left)
        }
        return record.sessionId
    }

    /// What Claude Code writes in `sessions/<pid>.json`.
    private struct Record: Decodable {
        var pid: Int32
        var sessionId: String
        var version: String
        /// In milliseconds: its start, and when it last went to another conversation (/clear, /resume, /branch).
        var startedAt: Double
        var sessionSince: Double?

        private enum Key: CodingKey { case pid, sessionId, version, startedAt, sessionSince }

        /// `sessionSince` may be absent. A null there, which a plain decode takes for that, says that Claude doesn't know.
        init(from decoder: any Decoder) throws {
            let from = try decoder.container(keyedBy: Key.self)
            pid = try from.decode(Int32.self, forKey: .pid)
            sessionId = try from.decode(String.self, forKey: .sessionId)
            version = try from.decode(String.self, forKey: .version)
            startedAt = try from.decode(Double.self, forKey: .startedAt)
            sessionSince = from.contains(.sessionSince) ? try from.decode(Double.self, forKey: .sessionSince) : nil
        }

        var came: Date { Date(timeIntervalSince1970: max(startedAt, sessionSince ?? 0) / 1000) }
    }

    private func record(_ terminal: String, workspace: String) async throws -> Record {
        if let record = try read(claude(in: terminal, workspace: workspace)) { return record }
        try await Task.sleep(for: again)
        // Who is in front is asked again too: it can have changed in that time.
        guard let record = try read(claude(in: terminal, workspace: workspace)) else { throw ParadevError(KeptMessage.unnamed) }
        return record
    }

    private func claude(in terminal: String, workspace: String) throws -> Program {
        let programs = try inFront()
        let claudes = programs.filter { $0.environment["SUPERSET_TERMINAL_ID"] == terminal && isClaude($0) }
        guard let claude = claudes.first else {
            throw ParadevError(programs.contains { $0.arguments == nil } ? KeptMessage.unnamed : Self.ended)
        }
        guard claudes.count == 1 else { throw ParadevError(Self.two) }
        guard claude.environment["SUPERSET_WORKSPACE_ID"] == workspace else { throw ParadevError(Self.otherWorkspace) }
        return claude
    }

    private func isClaude(_ program: Program) -> Bool {
        // Claude only: Codex keeps no such record, and nothing here types to it.
        program.arguments?.first.map { ($0 as NSString).lastPathComponent == "claude" } == true
            || FileManager.default.fileExists(atPath: file(program).path)
    }

    private func file(_ program: Program) -> URL {
        let own = program.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        return (own ?? home.appendingPathComponent(".claude")).appendingPathComponent("sessions/\(program.pid).json")
    }

    /// nil when it doesn't read, or is one an earlier program with this pid left.
    private func read(_ program: Program) throws -> Record? {
        guard let data = try? Data(contentsOf: file(program)) else { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else {
            struct Old: Decodable { var version: String }
            if let old = try? JSONDecoder().decode(Old.self, from: data), !Self.recent(old.version) { throw ParadevError(Self.tooOld) }
            return nil
        }
        guard Self.recent(record.version) else { throw ParadevError(Self.tooOld) }
        guard record.pid == program.pid, UUID(uuidString: record.sessionId) != nil,
              record.startedAt / 1000 >= program.born.timeIntervalSince1970 - 1 else { return nil }
        return record
    }

    private static func recent(_ version: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        return !parts.lexicographicallyPrecedes(oldest)
    }
}

// MARK: What macOS says

nonisolated extension ClaudeSessions {
    /// This user's programs that are in front in a terminal: a job's leader, or one the leader started, as a wrapper does.
    @Sendable static func programs() throws -> [Program] {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: geteuid())]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&name, 4, nil, &size, nil, 0) == 0 else { break }
            size += 64 * stride  // for those that start meanwhile
            var all = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
            guard sysctl(&name, 4, &all, &size, nil, 0) == 0 else { continue }
            return all.prefix(size / stride).compactMap { one in
                let (pid, group) = (one.kp_proc.p_pid, one.kp_eproc.e_pgid)
                guard one.kp_eproc.e_tdev != -1, group == one.kp_eproc.e_tpgid, group == pid || group == one.kp_eproc.e_ppid else { return nil }
                let start = one.kp_proc.p_un.__p_starttime
                let born = Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
                guard let (arguments, environment) = launch(pid) else {
                    return kill(pid, 0) == 0 ? Program(pid: pid, born: born, arguments: nil) : nil  // else it has ended
                }
                return Program(pid: pid, born: born, arguments: arguments, environment: environment)
            }
        }
        throw ParadevError(KeptMessage.unnamed)
    }

    /// The arguments and environment a program was started with: a count, its path, zeros, then each as a C string.
    static func launch(_ pid: Int32) -> (arguments: [String], environment: [String: String])? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var rest = bytes[4..<size]
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        let words = rest.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard count > 0, words.count >= count else { return nil }
        var environment: [String: String] = [:]
        for word in words[count...] {
            guard let at = word.firstIndex(of: "=") else { continue }
            let key = String(word[..<at])
            if environment[key] == nil { environment[key] = String(word[word.index(after: at)...]) }
        }
        return (Array(words[..<count]), environment)
    }
}
