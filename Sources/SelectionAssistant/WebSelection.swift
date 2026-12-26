import ApplicationServices
import Foundation

/// Only query the web document under the gesture. Never issue Copy or read AXValue.
public enum WebSelection {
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
        func document(_ initial: AXUIElement) -> AXUIElement? {
            var node = initial
            for _ in 0..<24 {
                guard let role = attribute(node, kAXRoleAttribute) as? String,
                      !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXPasswordField"].contains(role),
                      attribute(node, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                      attribute(node, "AXEditable") as? Bool != true,
                      element(node, "AXHighestEditableAncestor") == nil else { return nil }
                if role == "AXWebArea" { return node }
                guard let parent = element(node, kAXParentAttribute) else { return nil }
                node = parent
            }
            return nil
        }
        func hit(_ point: CGPoint) -> AXUIElement? {
            var node: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &node) == .success else { return nil }
            return node
        }
        guard let focus = element(app, kAXFocusedUIElementAttribute), let web = document(focus),
              let source = hit(start), let sourceWeb = document(source), CFEqual(sourceWeb, web),
              let target = hit(end), let targetWeb = document(target), CFEqual(targetWeb, web) else { return nil }
        if let text = attribute(web, kAXSelectedTextAttribute) as? String, !text.isEmpty { return text }
        // WebKit and Chromium can expose a marker range instead of AXSelectedText.
        guard let range = attribute(web, "AXSelectedTextMarkerRange") else { return nil }
        var string: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(web, "AXStringForTextMarkerRange" as CFString, range, &string) == .success else { return nil }
        return string as? String
    }
}
