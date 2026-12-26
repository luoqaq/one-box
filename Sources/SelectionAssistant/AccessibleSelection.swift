import ApplicationServices
import Foundation

/// Resolve the gesture to a shared document or native text control. Never read AXValue or issue Copy.
public enum AccessibleSelection {
    public static func read(pid: pid_t, start: CGPoint, end: CGPoint) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
            return value
        }
        func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
            guard let value = attribute(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        func hit(_ point: CGPoint) -> AXUIElement? {
            var node: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &node) == .success else { return nil }
            return node
        }
        func path(_ initial: AXUIElement) -> [AXUIElement]? {
            var node = initial
            var nodes = [AXUIElement]()
            for _ in 0..<24 {
                guard let role = attribute(node, kAXRoleAttribute) as? String,
                      !["AXTextField", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXPasswordField"].contains(role),
                      attribute(node, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                      attribute(node, "AXEditable") as? Bool != true,
                      element(node, "AXHighestEditableAncestor") == nil else { return nil }
                if role == "AXTextArea" {
                    var writable = DarwinBoolean(false)
                    guard AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &writable) == .success,
                          !writable.boolValue else { return nil }
                }
                if role == "AXApplication" || role == "AXWindow" { return nodes }
                nodes.append(node)
                if role == "AXWebArea" { return nodes }
                guard let parent = element(node, kAXParentAttribute) else { return nil }
                node = parent
            }
            return nil
        }
        guard let source = hit(start), let target = hit(end),
              let first = path(source), let last = CFEqual(source, target) ? first : path(target) else { return nil }
        // A focused editor can retain a different selection than the text under the mouse.
        if let focus = element(app, kAXFocusedUIElementAttribute), path(focus) == nil { return nil }
        for node in first where last.contains(where: { CFEqual($0, node) }) {
            if let text = attribute(node, kAXSelectedTextAttribute) as? String, !text.isEmpty { return text }
            // WebKit and Chromium sometimes expose only a text marker range.
            guard let range = attribute(node, "AXSelectedTextMarkerRange") else { continue }
            var string: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(node, "AXStringForTextMarkerRange" as CFString, range, &string) == .success,
               let text = string as? String, !text.isEmpty { return text }
        }
        return nil
    }
}
