import AppKit
import Combine
import Sparkle
import SwiftUI

/// A version that's newer than this one and ready to install.
struct ReadyVersion: Codable, Equatable, Sendable {
    /// What the row calls it, such as "0.7.0".
    var version: String
    /// The build number Sparkle compares.
    var build: String
}

/// What the row in each popover does as Sparkle reports. Apart from Sparkle and the views, so the tests cover it.
enum UpdateRowState {
    enum Event: Equatable {
        /// A check found this version, whether it's the first or replaces one already in the row.
        case found(ReadyVersion)
        /// The person closed Sparkle's window or chose Remind Me Later.
        case later
        /// The person chose Skip This Version. Sparkle offers the next one.
        case skipped
        /// The feed answered and has nothing newer to offer.
        case none
        /// The feed didn't answer, or its answer couldn't be read.
        case failed
    }

    static func after(_ event: Event, _ ready: ReadyVersion?) -> ReadyVersion? {
        switch event {
        case .found(let version): version
        case .later, .failed: ready
        case .skipped, .none: nil
        }
    }

    /// The version an earlier run found, unless this copy already is it or newer, or checks were turned off since.
    static func restored(_ saved: ReadyVersion?, build: String, checks: Bool) -> ReadyVersion? {
        guard let saved, checks, saved.build.compare(build, options: .numeric) == .orderedDescending else { return nil }
        return saved
    }

    static func words(_ ready: ReadyVersion?) -> String? { ready.map { "Fleet \($0.version) is ready" } }
}

/// Fleet's updates, through Sparkle. It checks once a day, and a new version shows as one row above each popover's
/// footer. Sparkle opens its window only when the person presses Update.
@MainActor @Observable
final class Updates {
    static let shared = Updates()

    /// The version the row offers, or nil for no row.
    private(set) var ready: ReadyVersion?
    @ObservationIgnored private var sparkle: Sparkle?
    /// Closes the popovers before Sparkle's window opens, so closing them can't hand the focus back to another app.
    @ObservationIgnored var beforeShow: (() -> Void)?

    /// A press that came while a check was under way, until Sparkle takes it.
    @ObservationIgnored private var pressed: AnyCancellable?

    nonisolated static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    /// This version's own notes, on the page that has every version's.
    nonisolated static let notes = URL(string: "https://fleet.coordination.inc/notes#\(version)")!
    private nonisolated static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    private nonisolated static let savedKey = "updateReady"

    /// Only a downloaded release updates itself. scripts/dmg.sh writes Sparkle's public key into its Info.plist, and a
    /// build from source has none. A Debug build, a test run and one that only draws pictures never start it either.
    nonisolated static func starts(info: [String: Any], arguments: [String], environment: [String: String], debug: Bool) -> Bool {
        guard !debug, let key = info["SUPublicEDKey"] as? String, !key.isEmpty else { return false }
        guard environment["XCTestConfigurationFilePath"] == nil else { return false }
        return !arguments.contains { $0.hasPrefix("--screenshots") || $0.hasPrefix("--snapshot") }
    }

    func start() {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let process = ProcessInfo.processInfo
        guard sparkle == nil, Self.starts(info: Bundle.main.infoDictionary ?? [:], arguments: process.arguments,
                                          environment: process.environment, debug: debug) else { return }
        let sparkle = Sparkle { [weak self] in self?.apply($0) }
        do { try sparkle.updater.start() } catch {
            NSLog("Fleet: updates are off: %@", error.localizedDescription)
            return
        }
        self.sparkle = sparkle
        let saved = UserDefaults.standard.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode(ReadyVersion.self, from: $0) }
        set(UpdateRowState.restored(saved, build: Self.build, checks: sparkle.updater.automaticallyChecksForUpdates))
    }

    /// Opens Sparkle's window, with what changed and its Install button.
    func update() {
        guard let sparkle else { return }
        pressed = Self.once(sparkle.updater, \.canCheckForUpdates) { [weak self] in
            self?.beforeShow?()
            sparkle.updater.checkForUpdates()
        }
    }

    /// Acts now when Sparkle can take a press. While a daily check is under way it ignores one, so this acts when the
    /// check ends, and the popover stays open until then. A second press replaces the first. Sparkle turns ready for an
    /// instant as a check ends, then plans the next one, so this looks again just before it acts.
    static func once<Checker: NSObject>(_ checker: Checker, _ ready: KeyPath<Checker, Bool>, act: @escaping @MainActor () -> Void) -> AnyCancellable? {
        if checker[keyPath: ready] { act(); return nil }
        return checker.publisher(for: ready).receive(on: DispatchQueue.main).filter { [weak checker] _ in checker?[keyPath: ready] == true }.first()
            .sink { _ in MainActor.assumeIsolated { act() } }
    }

    private func apply(_ event: UpdateRowState.Event) { set(UpdateRowState.after(event, ready)) }

    /// Kept across launches: Sparkle checks a day after its last check, so a relaunch would lose the row until then.
    private func set(_ version: ReadyVersion?) {
        if ready != version { ready = version }
        if let data = version.flatMap({ try? JSONEncoder().encode($0) }) { UserDefaults.standard.set(data, forKey: Self.savedKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.savedKey) }
    }

    #if DEBUG
    /// For drawing the row offscreen (Screenshots.swift). It saves nothing.
    func draw(_ version: ReadyVersion?) { ready = version }
    #endif
}

/// Sparkle's updater with the choices that keep it quiet and private. It tells `Updates` what happened.
@MainActor
private final class Sparkle: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    private let report: (UpdateRowState.Event) -> Void
    private(set) var updater: SPUUpdater!

    init(report: @escaping (UpdateRowState.Event) -> Void) {
        self.report = report
        super.init()
        let driver = UpdateWindows(hostBundle: .main, delegate: self)
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        // The README promises that a check says nothing about the person or the Mac. macOS would add the person's
        // languages to each request, and keep GitHub's cookies between them.
        updater.httpHeaders = ["Accept-Language": "en"]
        HTTPCookieStorage.shared.cookieAcceptPolicy = .never
    }

    private static func version(_ item: SUAppcastItem) -> ReadyVersion {
        ReadyVersion(version: item.displayVersionString, build: item.versionString)
    }

    // MARK: what a check found

    /// A daily check stops here and leaves only the row. Letting it go on would hold Sparkle's session open until the
    /// person acts, and Sparkle checks no further meanwhile, so the row would stay on the first version it found.
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard updateCheck != .updates else { return }
        report(.found(Self.version(item)))
        // Sparkle's own code for "nothing to show", which it neither logs nor shows after a check of its own.
        throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue),
                      userInfo: [NSLocalizedDescriptionKey: "Fleet shows this version in its popovers."])
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { report(.found(Self.version(item))) }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { report(.none) }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        if (error as NSError).code != Int(SUError.noUpdateError.rawValue) { report(.failed) }
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        switch choice {
        case .skip: report(.skipped)
        case .dismiss: report(.later)
        case .install: break
        @unknown default: break
        }
    }

    // MARK: what a check sends

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }

    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    // MARK: no window by itself

    /// An update already downloaded and waiting to install skips `shouldProceedWithUpdate`, and stops here instead.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool { false }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        report(.found(Self.version(update)))
    }
}

/// Sparkle's own windows, with one message reworded. Pressing Update after a version was withdrawn finds nothing, which
/// Sparkle calls "You're up to date!".
private final class UpdateWindows: SPUStandardUserDriver {
    override func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        super.showUpdateNotFoundWithError(UpdateNotFound.reworded(error as NSError, version: Updates.version), acknowledgement: acknowledgement)
    }
}

enum UpdateNotFound {
    /// Sparkle's other reasons, such as a macOS that's too old, already say what's wrong and stay as they are.
    static func reworded(_ error: NSError, version: String) -> NSError {
        let reason = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value ?? 0
        guard [SPUNoUpdateFoundReason.unknown, .onLatestVersion, .onNewerThanLatestVersion].contains(where: { $0.rawValue == reason }) else { return error }
        var info = error.userInfo
        info[NSLocalizedDescriptionKey] = "No newer version is offered right now"
        info[NSLocalizedRecoverySuggestionErrorKey] = "You can keep using Fleet \(version)."
        return NSError(domain: error.domain, code: error.code, userInfo: info)
    }
}

// MARK: views

/// "Fleet 0.7.0 is ready" and its button, above each popover's footer. Nothing while there's no newer version.
struct UpdateRow: View {
    var body: some View {
        if let words = UpdateRowState.words(Updates.shared.ready) {
            HStack(spacing: 8) {
                Text(words).lineLimit(1)
                Spacer(minLength: 4)
                Button("Update") { Updates.shared.update() }.controlSize(.small)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// This version at the end of a popover's footer. A click opens what changed in it.
struct FooterVersion: View {
    /// Whether the footer has words before it, which a dot sets apart.
    var follows = true

    var body: some View {
        Button { Platform.open(Updates.notes) } label: {
            HStack(spacing: 4) {
                if follows { Text("·").foregroundStyle(.tertiary) }
                Text(Updates.version).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption2).monospacedDigit()
        // A long footer wraps, and the version keeps its place at the end.
        .fixedSize()
        .accessibilityLabel("Fleet \(Updates.version), what's new")
    }
}
