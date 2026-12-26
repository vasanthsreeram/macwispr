import AppKit
import ApplicationServices

/// Finds where text is about to be typed, for the fly-in effect.
/// Reads positions only, never the contents of the field.
enum CaretLocator {
    /// Caret line or text field in screen points, y down. Nil if the app does not
    /// say. Accessibility calls can block, so call this off the main thread.
    static func locate() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        // Ask the app itself: the system-wide element fails for Chromium browsers.
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let front = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(front, 0.15)
        guard let focused = element(front, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.15)

        let field = frame(of: focused)
        if let caret = caretRect(in: focused) {
            // Some web views report a caret far outside the field; ignore those.
            if let field, !field.insetBy(dx: -8, dy: -8).intersects(caret) {
                return line(in: field)
            }
            let right = field.map { max(caret.minX + 24, $0.maxX - 8) } ?? caret.minX + 240
            return CGRect(x: caret.minX, y: caret.minY,
                          width: min(320, right - caret.minX), height: max(14, caret.height))
        }
        // Without a caret only a real text field will do, not a page or a window.
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &role)
        guard [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role as? String) else { return nil }
        return field.map(line(in:))
    }

    /// No caret available: one line inside the field (its middle if it is short,
    /// its bottom if it is a tall editor or terminal).
    static func line(in field: CGRect) -> CGRect {
        let height = min(20, field.height)
        let y = field.height <= 90 ? field.midY - height / 2 : field.maxY - height - 16
        let width = min(320, max(24, field.width - 24))
        return CGRect(x: field.minX + min(4, field.width / 4), y: y, width: width, height: height)
    }

    private static func caretRect(in element: AXUIElement) -> CGRect? {
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let range, CFGetTypeID(range) == AXValueGetTypeID() else { return nil }
        if let rect = bounds(of: range, in: element) { return rect }
        // Browsers give no box for an empty selection: use the right edge of the
        // letter before it. This asks for its position, not for the letter.
        var selection = CFRange()
        guard AXValueGetValue(range as! AXValue, .cfRange, &selection), selection.location > 0 else { return nil }
        var before = CFRange(location: selection.location - 1, length: 1)
        guard let value = AXValueCreate(.cfRange, &before),
              let letter = bounds(of: value, in: element) else { return nil }
        return CGRect(x: letter.maxX, y: letter.minY, width: 1, height: letter.height)
    }

    private static func bounds(of range: CFTypeRef, in element: AXUIElement) -> CGRect? {
        var bounds: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds
        ) == .success, let rect = rect(from: bounds), rect.height > 2, rect.height < 200 else { return nil }
        return rect
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent),
              extent.width > 4, extent.height > 4 else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private static func rect(from value: CFTypeRef?) -> CGRect? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
    }

    private static func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}

/// Browsers and Electron apps hide their text fields from other apps until asked,
/// then need a few seconds to get ready. Ask only in apps the user dictates in,
/// remember them so the next dictation finds the field at once, and undo on quit.
@MainActor
final class CursorReporting {
    static let shared = CursorReporting()

    private static let key = "cursorReportingApps"
    /// Chromium browsers. Electron apps answer to an attribute of their own.
    private static let browsers: Set<String> = [
        "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "company.thebrowser.Browser", "company.thebrowser.dia",
        "org.chromium.Chromium", "com.openai.atlas", "ai.perplexity.comet",
    ]
    private var enabled: [pid_t: String] = [:]
    private var askedAt: [pid_t: Date] = [:]
    private var observers: [NSObjectProtocol] = []

    /// Call as dictation starts. True if the front app was only just asked, so its
    /// text field may take a few seconds to appear.
    func prepareFrontApp() -> Bool {
        watch()
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        if enable(app), let id = app.bundleIdentifier {
            var known = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
            if !known.contains(id) {
                known.append(id)
                UserDefaults.standard.set(known, forKey: Self.key)
            }
        }
        return askedAt[app.processIdentifier].map { Date().timeIntervalSince($0) < 4 } ?? false
    }

    /// Get apps the user has dictated in ready as they come to the front.
    func watch() {
        guard observers.isEmpty, AXIsProcessTrusted() else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.enableIfKnown(app) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.undo() }
        })
        enableIfKnown(NSWorkspace.shared.frontmostApplication)
    }

    func undo() {
        for (pid, attribute) in enabled where NSRunningApplication(processIdentifier: pid) != nil {
            set(attribute, false, pid)
        }
        enabled = [:]
    }

    private func enableIfKnown(_ app: NSRunningApplication?) {
        guard let app, let id = app.bundleIdentifier,
              (UserDefaults.standard.stringArray(forKey: Self.key) ?? []).contains(id) else { return }
        _ = enable(app)
    }

    private func enable(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        guard enabled[pid] == nil, AXIsProcessTrusted() else { return false }
        if let id = app.bundleIdentifier, Self.browsers.contains(id) {
            // Chromium answers "not implemented" and does it anyway.
            set("AXEnhancedUserInterface", true, pid)
            enabled[pid] = "AXEnhancedUserInterface"
            askedAt[pid] = Date()
            return true
        }
        guard set("AXManualAccessibility", true, pid) == .success else { return false }
        enabled[pid] = "AXManualAccessibility"
        askedAt[pid] = Date()
        return true
    }

    @discardableResult
    private func set(_ attribute: String, _ on: Bool, _ pid: pid_t) -> AXError {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        return AXUIElementSetAttributeValue(app, attribute as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    }
}
