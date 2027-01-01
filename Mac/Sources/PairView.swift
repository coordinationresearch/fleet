// "Pair an iPhone": the button in each popover's footer and the window it opens. See PhonePairing.swift.
#if os(macOS)
#if DEBUG || FLEET_PUBLIC
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// In a popover's footer, after this version.
struct PairPhoneButton: View {
    /// Whether the footer has words before it, which a dot sets apart.
    var follows = true

    var body: some View {
        if PhonePairing.shared.allowed {
            Button { PairPhoneWindow.shared.show() } label: {
                HStack(spacing: 4) {
                    if follows { Text("·").foregroundStyle(.tertiary) }
                    Text("Pair an iPhone").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.caption2)
            .fixedSize()
            .accessibilityLabel("Pair an iPhone")
        }
    }
}

/// The code an iPhone scans, `pixels` wide with the quiet border a camera needs, clear where it's light. Each square is a
/// whole number of pixels, so its edges are sharp.
enum PairCode {
    static func image(_ text: String, pixels: Int) -> CGImage? {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(text.utf8)
        qr.correctionLevel = "M"
        guard let made = qr.outputImage else { return nil }
        // macOS draws one light square around the code, and a camera wants four.
        let squares = Int(made.extent.width), square = max(1, pixels / (squares + 6)), edge = (pixels - squares * square) / 2
        let large = made.samplingNearest().transformed(by: CGAffineTransform(scaleX: CGFloat(square), y: CGFloat(square)))
        return CIContext().createCGImage(large, from: CGRect(x: -edge, y: -edge, width: pixels, height: pixels))
    }
}

/// The code on a light plate, whatever the window's color.
struct PairCodeView: View {
    let text: String
    static let side: CGFloat = 236

    var body: some View {
        if let image = PairCode.image(text, pixels: Int(Self.side) * 2) {
            Image(decorative: image, scale: 2)
                .frame(width: Self.side, height: Self.side)
                .background(Theme.onFill, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement().accessibilityLabel("Pairing code")
        }
    }
}

struct PairPhonePage: View {
    var pairing: PhonePairing
    /// The iPhone whose Remove was pressed.
    @State var removing: PhoneID?
    /// Off for pictures, which draw the page whole.
    var scrolls = true
    @State private var height: CGFloat = 480

    /// As tall as what's in it, and scrolled once that's taller than the screen.
    var body: some View {
        if scrolls {
            ScrollView {
                page.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
            .frame(width: 380, height: min(height, Platform.popoverMaxHeight))
        } else {
            page
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: SectionTitle.gap) {
            VStack(spacing: 14) {
                top.frame(maxWidth: .infinity).frame(height: scans ? PairCodeView.side : nil).padding(.top, scans ? 0 : 20)
                under
            }
            VStack(alignment: .leading, spacing: 6) {
                if scans {
                    // They keep their room while no code shows, so the window doesn't jump.
                    Group {
                        Text("Open Fleet on the iPhone and scan this.")
                        Text("Any Mac works. Pick the one that stays awake.")
                    }
                    .opacity(shows ? 1 : 0).accessibilityHidden(!shows)
                }
                Text("A paired iPhone sees session names, Mac names, loads, battery, merges, and quotas. It can't change anything.")
                    .font(.callout).foregroundStyle(.secondary).padding(.top, scans ? 4 : 0)
                    // As what's above it: the code's lines start at the left, and a message stands in the middle.
                    .multilineTextAlignment(scans ? .leading : .center)
                    .frame(maxWidth: .infinity, alignment: scans ? .leading : .center)
            }
            .fixedSize(horizontal: false, vertical: true)
            if let trouble = pairing.standing { card(trouble) }
            if !pairing.status.phones.isEmpty { phones }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: the code

    /// Whether a code is up or on its way.
    private var scans: Bool {
        switch pairing.step {
        case .making, .showing, .connecting: true
        case .paired, .removed, .ended, .unfinished, .failed: false
        }
    }

    private var shows: Bool { if case .showing = pairing.step { true } else { false } }

    @ViewBuilder private var top: some View {
        switch pairing.step {
        case .making: ProgressView().controlSize(.small)
        case .showing(let text, _): PairCodeView(text: text)
        case .connecting:
            VStack(spacing: 10) { ProgressView().controlSize(.small); Text("Pairing…").foregroundStyle(.secondary) }
        case .paired(let name, _): said("checkmark.circle.fill", Theme.green, "\(name) is paired")
        case .removed: said("iphone", .secondary, "Pair an iPhone")
        case .ended: said("clock", .secondary, "This code ended")
        case .unfinished: said("iphone.slash", Theme.amber, "The iPhone didn't finish pairing", "Keep Fleet open on it and scan a new code.")
        case .failed(let trouble): said("exclamationmark.triangle.fill", Theme.amber, trouble.title, trouble.fix, trouble.detail)
        }
    }

    /// One line below the code, or the button for the next one.
    @ViewBuilder private var under: some View {
        Group {
            switch pairing.step {
            case .making, .connecting: Text(" ")
            case .showing(_, let ends):
                TimelineView(.periodic(from: .now, by: 1)) { now in
                    Text("Ends in \(Self.left(until: ends, now: now.date))").monospacedDigit().foregroundStyle(.secondary)
                }
            case .paired: again("Pair another iPhone")
            case .removed, .ended, .unfinished: again("New code")
            case .failed: again("Try again")
            }
        }
        .frame(height: 24)
    }

    static func left(until ends: Date, now: Date) -> String {
        let s = max(0, Int(ends.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func again(_ title: String) -> some View { Button(title) { pairing.newCode() } }

    private func said(_ symbol: String, _ color: Color, _ title: String, _ fix: String? = nil, _ detail: String? = nil) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(color).padding(.bottom, 4)
            Text(title).font(.headline)
            if let fix { Text(fix).foregroundStyle(.secondary) }
            if let detail { Text("macOS says: \(detail)").font(.caption).foregroundStyle(.tertiary).lineLimit(3) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func card(_ trouble: PhoneTrouble) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(trouble.title, systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(Theme.amber)
            Text(trouble.fix).foregroundStyle(.secondary)
            if let detail = trouble.detail { Text("macOS says: \(detail)").font(.caption).foregroundStyle(.tertiary).lineLimit(3) }
            Button("Try again") { Task { await pairing.listen() } }.controlSize(.small).padding(.top, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: paired iPhones

    private var phones: some View {
        VStack(alignment: .leading, spacing: SectionTitle.below) {
            SectionTitle("Paired iPhones")
            ForEach(pairing.status.phones, id: \.id) { phone in
                if removing == phone.id { question(phone) } else { row(phone) }
            }
        }
    }

    private func row(_ phone: PairedPhone) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(phone.name).lineLimit(1)
                Text("Paired \(phone.paired.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Remove") { removing = phone.id }.controlSize(.small).accessibilityLabel("Remove \(phone.name)")
        }
    }

    private func question(_ phone: PairedPhone) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Remove \(phone.name)?").font(.headline)
            Text("It stops getting readings right away. To use it again, scan a new code.").foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { removing = nil }.keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    removing = nil
                    Task { await pairing.remove(phone) }
                } label: { Text("Remove").foregroundStyle(Theme.red) }
            }
            .controlSize(.small)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A window, as Quotas history is one. A popover closes when someone picks up their iPhone and clicks elsewhere.
@MainActor
final class PairPhoneWindow: NSObject, NSWindowDelegate {
    static let shared = PairPhoneWindow()
    private var window: NSWindow?
    /// Closes the popovers, as for Quotas history.
    var beforeShow: (() -> Void)?

    func show() {
        beforeShow?()
        let window = window ?? make()
        self.window = window
        if window.contentViewController == nil {
            window.contentViewController = NSHostingController(rootView: PairPhonePage(pairing: .shared))
            window.center()
            PhonePairing.shared.opened()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Pair an iPhone"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        PhonePairing.shared.closed()
    }
}
#endif
#endif
