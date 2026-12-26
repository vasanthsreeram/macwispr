import ApplicationServices
import Foundation

/// Finds where text is about to be typed, for the fly-in effect.
/// Reads positions only, never the contents of the field.
enum CaretLocator {
    /// Caret line or text field in screen points, y down. Nil if the app does not
    /// say. Accessibility calls can block, so call this off the main thread.
    static func locate() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        guard let focused = element(system, kAXFocusedUIElementAttribute) else { return nil }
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
        return field.map(line(in:))
    }

    /// No caret available: one line inside the field (its middle if it is short,
    /// its bottom if it is a tall editor or terminal).
    static func line(in field: CGRect) -> CGRect {
        let height = min(20, field.height)
        let y = field.height <= 90 ? field.midY - height / 2 : field.maxY - height - 16
        let width = min(320, max(24, field.width - 24))
        return CGRect(x: field.minX + min(12, field.width / 4), y: y, width: width, height: height)
    }

    private static func caretRect(in element: AXUIElement) -> CGRect? {
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let range else { return nil }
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
