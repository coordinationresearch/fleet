import Foundation

/// A message you wrote that isn't known to have arrived. It's one file, saved before the panel closes, and its words are in
/// it until the message is in its conversation or you discard it.
nonisolated public struct KeptMessage: Codable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        /// Saved, and nothing asked yet.
        case draft
        /// Asked, or being typed, and no answer yet.
        case asked
        /// Codex has it, and the conversation doesn't yet.
        case queued
        /// Nothing could say whether it arrived.
        case unsure
        /// It's surely not on its way.
        case stopped
    }

    public var id: UUID
    public var workspaceId: String
    public var name: String
    public var hostId: String
    /// The Mac's name, for a message whose Mac left hosts.json.
    public var macName: String
    public var text: String
    public var files: [String]
    public var screenshotNames: [String]
    /// The agent, its terminal and its conversation, each kept from when it's known, so a later try never goes to another.
    public var agent: ThreadAgent?
    public var terminal: String?
    public var session: String?
    /// Exactly what's sent, the files' paths included. A key whose words changed is refused. Files copied to
    /// another Mac are in a new folder each time, so those words change with every key.
    public var words: String?
    /// When you pressed Return for each key. The nth is "<id>/<n>", so any launcher that sends this message again asks with
    /// the same one.
    public var keys: [Date] = []
    /// The newest key can't send any more, or you pressed Return past the warning: the next ask makes another.
    public var spent = false
    /// A key may have sent it, so another may repeat it.
    public var maybe = false
    public var state: State = .draft
    /// Why it isn't sent, as you read it.
    public var why: String?
    /// Since when it's in this state.
    public var at: Date
    /// The launcher that saved it as a draft or asked.
    public var pid: Int32

    public init(_ message: ThreadMessage, at: Date, pid: Int32 = getpid()) {
        (id, workspaceId, name) = (message.id, message.workspaceId, message.name)
        (hostId, macName, text) = (message.mac.hostId, message.mac.label, message.text)
        (files, screenshotNames) = (message.attachments.map(\.path), message.screenshotNames)
        (self.at, self.pid) = (at, pid)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Its Mac, by the name it had when hosts.json doesn't list it any more.
    public func mac(in hosts: Hosts) -> Mac {
        hosts.mac(hostId: hostId) ?? Mac(key: macName, label: macName, hostId: hostId, sshAlias: "")
    }

    public func message(in hosts: Hosts) -> ThreadMessage {
        ThreadMessage(id: id, workspaceId: workspaceId, name: name, mac: mac(in: hosts), text: text,
                      attachments: files.map { URL(fileURLWithPath: $0) }, screenshotNames: screenshotNames)
    }

    /// Whether `other` is the same words and files for the same thread.
    func same(_ other: KeptMessage) -> Bool {
        (workspaceId, hostId, text, files) == (other.workspaceId, other.hostId, other.text, other.files)
    }

    func key(_ n: Int) -> String { "\(id.uuidString)/\(n)" }

    // MARK: What you read

    public var mayHaveArrived: Bool { state == .unsure || maybe }
    public var waiting: Bool { state == .queued }
    /// The prompt of a session you started, which has no workspace yet (KeptLaunches.swift).
    public var launch: Bool { workspaceId.isEmpty }

    public var title: String { title(name) }

    /// The toast's, short enough that the "?" of a long name is still there.
    public var toastTitle: String { title(LauncherModel.short(name, to: 28)) }

    func title(_ name: String) -> String {
        if launch { return mayHaveArrived ? "Started \(name)?" : "Couldn't start \(name)" }
        return waiting ? "Waiting in \(name)" : mayHaveArrived ? "Sent to \(name)?" : "Not sent to \(name)"
    }

    public var problem: String? {
        why ?? (waiting ? "Codex has it and hasn't started on it." : state == .draft ? "The launcher closed before it was sent." : nil)
    }

    /// What you should know before you send it again.
    public var warning: String? {
        let again = !mayHaveArrived ? nil : launch ? "It may have started, so starting it again may make a second one."
            : "It may have arrived, so sending it again may make it arrive twice."
        let all = [problem, again].compactMap { $0 }
        return all.isEmpty ? nil : all.map(Self.sentence).joined(separator: " ")
    }

    /// Your words on one line and why they're here, for the row's tooltip.
    public var tooltip: String {
        "“\(text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(160))”\n" + (warning ?? "")
    }

    /// The toast's text when it's kept. A click on "Not sent" brings it back, and on "Sent to X?" opens the thread.
    public var toast: String {
        if launch {
            let next = mayHaveArrived ? "Look in Paradev before you start it again. Click to bring your prompt back."
                : "Your prompt is in the launcher. Click to bring it back."
            return [problem.map(Self.sentence), next].compactMap { $0 }.joined(separator: " ")
        }
        // One reason says already to look there first.
        let next = mayHaveArrived ? "Click to check the thread" + (problem == Self.moved ? "" : " before you send it again") + ". Your text is in the launcher."
            : "Your text is in the launcher. Click to bring it back."
        return [problem.map(Self.sentence), next].compactMap { $0 }.joined(separator: " ")
    }

    static func sentence(_ text: String) -> String { text.last.map { ".!?".contains($0) } == true ? text : text + "." }

    /// What it reads when the terminal has another conversation than the message's.
    static let elsewhere = "Its terminal is on another conversation now. Edit the text to send it there."

    /// Nobody can say whether it still has the message's.
    static let moved = "Its terminal may be on another conversation now. Look there before you send it again."

    static let unnamed = "Fleet couldn't tell which conversation is open there."

    /// Nothing says which conversation you meant, and that terminal's Claude came to this one after your Return.
    static let left = "Its terminal went to another conversation after you pressed Return. Press Return again to send it there."
}

/// A lock on a file, which lasts until this is gone and so is every program that was given `file`.
nonisolated final class FileLock: Sendable {
    let file: FileHandle

    private init(_ descriptor: Int32) { file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }

    /// nil when another still has it after `wait` seconds. Whoever has the lock may remove its file, so one got on a file
    /// that isn't there any more counts for nothing.
    static func take(_ url: URL, wait: TimeInterval = 0, make: Bool = true) throws -> FileLock? {
        let end = ProcessInfo.processInfo.systemUptime + wait
        while true {
            let descriptor = open(url.path, O_RDWR | O_CLOEXEC | (make ? O_CREAT : 0), 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let lock = FileLock(descriptor)
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                var mine = stat(), there = stat()
                if fstat(descriptor, &mine) == 0, stat(url.path, &there) == 0, mine.st_ino == there.st_ino { return lock }
                continue
            }
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard ProcessInfo.processInfo.systemUptime < end else { return nil }
            usleep(10_000)
        }
    }
}

/// The folder of kept messages. Every launcher on this Mac reads and writes it, none owns it, and a missing file means
/// the message was sent or discarded, so nothing here makes one again. Whoever changes or deletes one has its `.lock` from
/// the read to the write, so nobody writes over what another launcher did meanwhile.
nonisolated struct Drafts: Sendable {
    let folder: URL
    /// How long an edit waits for another launcher's.
    var patience: TimeInterval = 5
    /// Writes a new file, for tests that fill the disk.
    var write: @Sendable (Data, URL) throws -> Void = Drafts.flush

    enum Change: Sendable {
        case made(KeptMessage)
        /// The edit didn't fit what the file says now, which this is.
        case left(KeptMessage)
        case gone
    }

    struct Loaded: Sendable {
        var messages: [KeptMessage] = []
        /// Files that are there and didn't read.
        var unread: [String] = []
        /// Why the folder itself didn't.
        var failure: String?
        var whole: Bool { unread.isEmpty && failure == nil }
    }

    func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    private func lock(_ id: UUID) -> URL { folder.appendingPathComponent(".\(id.uuidString).lock") }
    private func typed(_ id: UUID) -> URL { folder.appendingPathComponent(".\(id.uuidString).typing") }

    /// Runs `work` while nobody else edits this message.
    private func alone<T>(_ id: UUID, _ work: () throws -> T) throws -> T {
        guard let held = try FileLock.take(lock(id), wait: patience) else { throw POSIXError(.EBUSY) }
        defer {
            unlink(lock(id).path)
            withExtendedLifetime(held) {}
        }
        return try work()
    }

    /// The right to type this message, for as long as anything may still be typed: until the launcher saved how it went,
    /// and each command it started has ended. nil when another has it. Only an edit takes it or looks (`typing`), so one
    /// that looks can't be in the way of one that takes it.
    func startTyping(_ id: UUID) throws -> FileLock? { try FileLock.take(typed(id)) }

    /// Whether a launcher, or a command one left behind, may still type this message.
    func typing(_ id: UUID) -> Bool {
        do {
            return try FileLock.take(typed(id), make: false) == nil
        } catch {
            return (error as? POSIXError)?.code != .ENOENT
        }
    }

    func load() -> Loaded {
        var loaded = Loaded()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            return loaded
        } catch {
            loaded.failure = Self.reason(error)
            return loaded
        }
        for name in names {
            let url = folder.appendingPathComponent(name)
            if name.hasPrefix(".") {
                // Left by a launcher that ended between two steps of a save. The message's own file is whole.
                let made = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let made, made < Date().addingTimeInterval(-86_400) { sweep(url) }
                continue
            }
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), url.pathExtension == "json" else {
                loaded.unread.append(name)
                continue
            }
            do {
                if let one = try read(id) { loaded.messages.append(one) }
            } catch {
                loaded.unread.append(name)
            }
        }
        return loaded
    }

    /// Removes an old leftover. A lock somebody has stays, and so does the `.typing` of a message that's still here.
    private func sweep(_ url: URL) {
        guard ["lock", "typing"].contains(url.pathExtension) else { return _ = unlink(url.path) }
        let id = url.deletingPathExtension().lastPathComponent.dropFirst()
        if url.pathExtension == "typing", access(folder.appendingPathComponent(id + ".json").path, F_OK) == 0 || errno != ENOENT { return }
        guard let held = try? FileLock.take(url, make: false) else { return }
        unlink(url.path)
        withExtendedLifetime(held) {}
    }

    /// nil when it's gone.
    func read(_ id: UUID) throws -> KeptMessage? {
        do {
            let one = try Self.decoder.decode(KeptMessage.self, from: Data(contentsOf: file(id)))
            guard one.id == id else { throw CocoaError(.fileReadCorruptFile) }
            return one
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Throws `POSIXError.EEXIST` when there's one already. The whole file appears at once.
    func create(_ one: KeptMessage) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try put(one, RENAME_EXCL)
    }

    /// Edits what the file says now. Swapping needs the file to be there, so one deleted meanwhile stays deleted.
    func change(_ id: UUID, _ edit: (inout KeptMessage) throws -> Bool) throws -> Change {
        do {
            return try alone(id) {
                guard var one = try read(id) else { return .gone }
                guard try edit(&one) else { return .left(one) }
                try put(one, RENAME_SWAP)
                return .made(one)
            }
        } catch let error as POSIXError where error.code == .ENOENT {
            return .gone
        }
    }

    /// Deletes it when `test` passes on what the file says now. False when it didn't.
    @discardableResult
    func delete(_ id: UUID, where test: ((KeptMessage) -> Bool)? = nil) throws -> Bool {
        do {
            return try alone(id) {
                if let test {
                    guard let one = try read(id) else { return true }
                    guard test(one) else { return false }
                }
                guard unlink(file(id).path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                unlink(typed(id).path)  // nobody can take up a message that's gone
                return true
            }
        } catch let error as POSIXError where error.code == .ENOENT {
            return true
        }
    }

    private func put(_ one: KeptMessage, _ how: Int32) throws {
        let new = folder.appendingPathComponent(".\(one.id.uuidString).\(UUID().uuidString)")
        defer { unlink(new.path) }  // after a swap, this is the old one
        try write(Self.encoder.encode(one), new)
        guard renamex_np(new.path, file(one.id).path, UInt32(how)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// On the disk before it returns, and only you can read it.
    static func flush(_ data: Data, _ url: URL) throws {
        let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    static func reason(_ error: any Error) -> String {
        if (error as? POSIXError)?.code == .EBUSY { return "another copy of the launcher is changing it" }
        if let error = error as? POSIXError { return String(cString: strerror(error.code.rawValue)) }
        let error = error as NSError
        if let under = error.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(under.code)))
        }
        return error.localizedDescription
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}
