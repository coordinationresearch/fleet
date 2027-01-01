import CoreAudio
import Foundation

/// Whether the user is dictating with Wispr Flow or FluidVoice. Each holds the microphone for exactly as long as they
/// talk. Holding its key makes one key event and then none, so to the idle time alone they look gone.
///
/// The audio service can stop answering, so a read runs off the main thread, one at a time, and an answer
/// counts for `keeps` only. After that, or when the read failed, it's unknown.
nonisolated public struct Dictation: Sendable {
    public static let keeps: TimeInterval = 2

    /// What a read said, and when it was asked.
    public struct Answer: Equatable, Sendable {
        public var dictating: Bool
        public var asked: Date

        public init(_ dictating: Bool, asked: Date) {
            self.dictating = dictating
            self.asked = asked
        }
    }

    private var last: Answer?
    private var reading = false

    public init() {}

    /// Whether to start a read now: not while one is still out.
    public mutating func startsRead() -> Bool {
        guard !reading else { return false }
        reading = true
        return true
    }

    /// The read that began at `asked` ended: nil when it failed.
    public mutating func ended(_ dictating: Bool?, asked: Date) {
        reading = false
        last = dictating.map { Answer($0, asked: asked) }
    }

    /// Nil when unknown.
    public func answer(at now: Date) -> Answer? {
        guard let last, now.timeIntervalSince(last.asked) <= Self.keeps else { return nil }
        return last
    }

    /// Flow records in one of its helpers, whose bundle ids all start with the app's. FluidVoice records in the app.
    public static func isDictation(_ bundleID: String) -> Bool {
        bundleID == "com.FluidApp.app" || bundleID == "com.electron.wispr-flow" || bundleID.hasPrefix("com.electron.wispr-flow.")
    }

    /// Asks CoreAudio whether either is recording, nil when it gives no answer. Takes 10 to 250 ms on a busy Mac, and
    /// forever when the audio service is stuck.
    public static func read() -> Bool? {
        processes().flatMap { dictating($0.lazy.map { process in (bundleID(process), { recording(process) }) }) }
    }

    /// One property of one process.
    public enum Reading<Value: Equatable & Sendable>: Equatable, Sendable {
        case value(Value)
        /// The process quit since the list was read.
        case gone
        case failed
    }

    /// Whether one of `processes` is one of them recording. Nil when none is known to be and one might: a process of theirs whose
    /// recording couldn't be read, or one that isn't known to be another app and may be recording. Another app is never asked
    /// whether it records, so a slow answer there holds nothing up.
    public static func dictating(_ processes: some Sequence<(id: Reading<String>, recording: () -> Reading<Bool>)>) -> Bool? {
        var unread = false
        for (id, recording) in processes {
            if case .value(let id) = id, !isDictation(id) { continue }
            switch recording() {
            case .value(false), .gone: continue
            case .value(true):
                if case .value = id { return true }
                if id != .gone { unread = true }
            case .failed:
                if id != .gone { unread = true }
            }
        }
        return unread ? nil : false
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func processes() -> [AudioObjectID]? {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject), one = MemoryLayout<AudioObjectID>.size
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / one)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / one))
    }

    private static func reading<Value>(_ status: OSStatus, _ value: @autoclosure () -> Value) -> Reading<Value> {
        switch status {
        case noErr: .value(value())
        case kAudioHardwareBadObjectError: .gone
        default: .failed
        }
    }

    /// Empty for a process with no bundle.
    private static func bundleID(_ process: AudioObjectID) -> Reading<String> {
        var address = address(kAudioProcessPropertyBundleID)
        var id: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &id)
        return reading(status, id?.takeRetainedValue() as String? ?? "")
    }

    private static func recording(_ process: AudioObjectID) -> Reading<Bool> {
        var address = address(kAudioProcessPropertyIsRunningInput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running)
        return reading(status, running != 0)
    }
}
