import AppKit
import ApplicationServices
import LauncherCore

/// The workspace on ParaDev's screen, read through Accessibility: the main window's web area has an `AXURL` that ends
/// `#/workspace/<id>`. Reading another app's tree needs the
/// launcher's Accessibility grant. Nil means unknown, or ParaDev isn't in front: either way the urgent card shows and
/// so does an important (⭐) toast.
enum ActiveWorkspace {
    /// The web area that last gave a workspace, kept only while its window is ParaDev's focused one.
    private static var webArea = WindowCache<AXUIElement, AXUIElement>()
    /// Apps asked to build their tree (Electron builds it only for a client that sets AXManualAccessibility).
    private static var askedManual = AskOnce<pid_t>()
    private static var timeoutSet = false

    static var paradevFrontmost: Bool {
        ParadevApp.isParadev(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    static func read() -> String? { look().id }

    /// What ParaDev's window shows, with a read that failed kept apart from a page that has no workspace.
    static func look() -> WorkspaceLook {
        guard let app = NSWorkspace.shared.frontmostApplication, ParadevApp.isParadev(app.bundleIdentifier), AXIsProcessTrusted() else {
            return .unread
        }
        if !timeoutSet {
            // A busy ParaDev mustn't stall the launcher's main thread for the default 6 s.
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)
            timeoutSet = true
        }
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        // The focused window is the one on screen: a web area cached from another window says nothing about it.
        let window = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute)
        if let cached = webArea.value(pid: pid, window: window) {
            if let id = url(cached).flatMap(WorkspaceURL.id) { return .workspace(id) }
            webArea.drop()
        }
        guard let window else { return .unread }
        var sawWebArea = false
        var sawPage = false
        let found: (node: AXUIElement, id: String)? = WindowWalk.first(from: window, children: children) { node in
            guard string(node, kAXRoleAttribute) == "AXWebArea" else { return .goOn }
            sawWebArea = true
            guard let page = url(node) else { return .skip }
            sawPage = true
            return WorkspaceURL.id(page).map { .found((node, $0)) } ?? .skip
        }
        if let found {
            webArea.keep(found.node, pid: pid, window: window)
            return .workspace(found.id)
        }
        if !sawWebArea, askedManual.due(pid, now: .now) {
            let set = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            askedManual.asked(pid, ok: set == .success, now: .now)
            log.notice("ParaDev showed no web area; asked it to build its tree: \(set.rawValue)")
        }
        return sawPage ? .noWorkspace : .unread
    }

    private static func value(_ node: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ node: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(node, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func string(_ node: AXUIElement, _ attribute: String) -> String? {
        value(node, attribute) as? String
    }

    private static func children(_ node: AXUIElement) -> [AXUIElement] {
        guard let list = value(node, kAXChildrenAttribute) as? [AnyObject] else { return [] }
        return list.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private static func url(_ node: AXUIElement) -> String? {
        guard let value = value(node, kAXURLAttribute) else { return nil }
        if CFGetTypeID(value) == CFURLGetTypeID() { return ((value as! CFURL) as URL).absoluteString }
        return value as? String
    }
}
