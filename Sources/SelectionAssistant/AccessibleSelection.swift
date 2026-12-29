import ApplicationServices
import Foundation

public enum AccessibleSelectionFailure: Error, Equatable, Sendable {
    case permissionDenied, timeout, invalidElement, queryFailed, cancelled
}

/// Resolve the gesture to a shared document or native text control. Never read AXValue or issue Copy.
public enum AccessibleSelection {
    /// `.success(nil)` means genuinely no usable selection; `.failure` means the AX query failed or was cancelled.
    public typealias ReadResult = Result<String?, AccessibleSelectionFailure>

    struct AXOperations {
        var setTimeout: (AXUIElement, Float32) -> Void
        var copyAttribute: (AXUIElement, String) -> (AXError, CFTypeRef?)
        var elementAtPosition: (AXUIElement, Float, Float) -> (AXError, AXUIElement?)
        var isSettable: (AXUIElement, String) -> (AXError, Bool)
        var stringForMarker: (AXUIElement, String, CFTypeRef) -> (AXError, String?)
        var isEqual: (AXUIElement, AXUIElement) -> Bool
        var asElement: (CFTypeRef) -> AXUIElement?
    }

    public static func readResult(pid: pid_t, start: CGPoint, end: CGPoint, shouldContinue: @escaping @Sendable () -> Bool = { true }) -> ReadResult {
        readResult(pid: pid, start: start, end: end, operations: .live, shouldContinue: shouldContinue)
    }

    static func readResult(pid: pid_t, start: CGPoint, end: CGPoint, operations ops: AXOperations, shouldContinue: @escaping @Sendable () -> Bool = { true }) -> ReadResult {
        func mapError(_ error: AXError) -> AccessibleSelectionFailure {
            switch error {
            case .apiDisabled: return .permissionDenied
            case .cannotComplete: return .timeout
            case .invalidUIElement: return .invalidElement
            default: return .queryFailed
            }
        }
        // Optional AX attributes legitimately return .noValue or .attributeUnsupported on ordinary text.
        // Any communication/permission failure is propagated so callers never treat it as "absent".
        func optionalAttribute(_ node: AXUIElement, _ name: String) -> Result<CFTypeRef?, AccessibleSelectionFailure> {
            guard shouldContinue() else { return .failure(.cancelled) }
            let (error, value) = ops.copyAttribute(node, name)
            if error == .success { return .success(value) }
            if error == .noValue || error == .attributeUnsupported { return .success(nil) }
            return .failure(mapError(error))
        }
        func optionalElement(_ node: AXUIElement, _ name: String) -> Result<AXUIElement?, AccessibleSelectionFailure> {
            optionalAttribute(node, name).flatMap { value in
                guard let value else { return .success(nil) }
                guard let element = ops.asElement(value) else { return .failure(.queryFailed) }
                return .success(element)
            }
        }
        func requiredAttribute(_ node: AXUIElement, _ name: String) -> Result<CFTypeRef, AccessibleSelectionFailure> {
            guard shouldContinue() else { return .failure(.cancelled) }
            let (error, value) = ops.copyAttribute(node, name)
            guard error == .success, let value else { return .failure(error == .success ? .queryFailed : mapError(error)) }
            return .success(value)
        }
        func elementAttribute(_ node: AXUIElement, _ name: String) -> Result<AXUIElement?, AccessibleSelectionFailure> {
            switch requiredAttribute(node, name) {
            case .success(let value): return .success(ops.asElement(value))
            case .failure(let failure): return .failure(failure)
            }
        }
        let app = AXUIElementCreateApplication(pid)
        ops.setTimeout(app, 0.12)
        func hit(_ point: CGPoint) -> Result<AXUIElement?, AccessibleSelectionFailure> {
            guard shouldContinue() else { return .failure(.cancelled) }
            let (error, node) = ops.elementAtPosition(app, Float(point.x), Float(point.y))
            guard error == .success else { return .failure(mapError(error)) }
            return .success(node)
        }

        let editorRoles = ["AXTextField", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXPasswordField"]
        func path(_ initial: AXUIElement) -> Result<[AXUIElement]?, AccessibleSelectionFailure> {
            var node = initial
            var nodes = [AXUIElement]()
            for _ in 0..<24 {
                let roleValue: CFTypeRef
                switch requiredAttribute(node, kAXRoleAttribute) {
                case .success(let value): roleValue = value
                case .failure(let failure): return .failure(failure)
                }
                guard let role = roleValue as? String else { return .success(nil) }
                guard !editorRoles.contains(role) else { return .success(nil) }
                switch optionalAttribute(node, kAXSubroleAttribute) {
                case .success(let value):
                    if let value {
                        guard let subrole = value as? String, !subrole.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.queryFailed) }
                        if subrole == kAXSecureTextFieldSubrole { return .success(nil) }
                    }
                case .failure(let failure): return .failure(failure)
                }
                switch optionalAttribute(node, "AXEditable") {
                case .success(let value):
                    if let value {
                        guard CFGetTypeID(value) == CFBooleanGetTypeID(), let editable = value as? Bool else { return .failure(.queryFailed) }
                        if editable { return .success(nil) }
                    }
                case .failure(let failure): return .failure(failure)
                }
                switch optionalElement(node, "AXHighestEditableAncestor") {
                case .success(let ancestor): if ancestor != nil { return .success(nil) }
                case .failure(let failure): return .failure(failure)
                }
                if role == "AXTextArea" {
                    guard shouldContinue() else { return .failure(.cancelled) }
                    let (error, writable) = ops.isSettable(node, kAXValueAttribute)
                    guard error == .success else { return .failure(mapError(error)) }
                    guard !writable else { return .success(nil) }
                }
                if role == "AXApplication" || role == "AXWindow" { return .success(nodes) }
                nodes.append(node)
                if role == "AXWebArea" { return .success(nodes) }
                switch elementAttribute(node, kAXParentAttribute) {
                case .success(let parent):
                    guard let parent else { return .success(nil) }
                    node = parent
                case .failure(let failure): return .failure(failure)
                }
            }
            return .success(nil)
        }

        guard shouldContinue() else { return .failure(.cancelled) }

        let source: AXUIElement, target: AXUIElement
        switch hit(start) {
        case .success(let node): guard let node else { return .success(nil) }; source = node
        case .failure(let failure): return .failure(failure)
        }
        switch hit(end) {
        case .success(let node): guard let node else { return .success(nil) }; target = node
        case .failure(let failure): return .failure(failure)
        }
        let first: [AXUIElement], last: [AXUIElement]
        switch path(source) {
        case .success(let nodes): guard let nodes else { return .success(nil) }; first = nodes
        case .failure(let failure): return .failure(failure)
        }
        if ops.isEqual(source, target) {
            last = first
        } else {
            switch path(target) {
            case .success(let nodes): guard let nodes else { return .success(nil) }; last = nodes
            case .failure(let failure): return .failure(failure)
            }
        }
        // A focused editor can retain a different selection than the text under the mouse.
        switch optionalElement(app, kAXFocusedUIElementAttribute) {
        case .success(let focus):
            if let focus {
                switch path(focus) {
                case .success(let focusPath): if focusPath == nil { return .success(nil) }
                case .failure(let failure): return .failure(failure)
                }
            }
        case .failure(let failure): return .failure(failure)
        }

        for node in first where last.contains(where: { ops.isEqual($0, node) }) {
            guard shouldContinue() else { return .failure(.cancelled) }
            switch optionalAttribute(node, kAXSelectedTextAttribute) {
            case .success(let value):
                guard shouldContinue() else { return .failure(.cancelled) }
                if let text = value as? String, !text.isEmpty { return .success(text) }
            case .failure(let failure): return .failure(failure)
            }
            // WebKit and Chromium sometimes expose only a text marker range.
            switch optionalAttribute(node, "AXSelectedTextMarkerRange") {
            case .success(let range):
                guard let range else { continue }
                guard shouldContinue() else { return .failure(.cancelled) }
                let (error, text) = ops.stringForMarker(node, "AXStringForTextMarkerRange", range)
                guard shouldContinue() else { return .failure(.cancelled) }
                if error == .success {
                    if let text, !text.isEmpty { return .success(text) }
                } else if error != .noValue && error != .attributeUnsupported {
                    return .failure(mapError(error))
                }
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(nil)
    }
}

extension AccessibleSelection.AXOperations {
    static var live: Self {
        AccessibleSelection.AXOperations(
            setTimeout: { node, timeout in _ = AXUIElementSetMessagingTimeout(node, timeout) },
            copyAttribute: { node, name in
                var value: CFTypeRef?
                let error = AXUIElementCopyAttributeValue(node, name as CFString, &value)
                return (error, value)
            },
            elementAtPosition: { app, x, y in
                var node: AXUIElement?
                let error = AXUIElementCopyElementAtPosition(app, x, y, &node)
                return (error, node)
            },
            isSettable: { node, name in
                var writable = DarwinBoolean(false)
                let error = AXUIElementIsAttributeSettable(node, name as CFString, &writable)
                return (error, writable.boolValue)
            },
            stringForMarker: { node, parameter, range in
                var value: CFTypeRef?
                let error = AXUIElementCopyParameterizedAttributeValue(node, parameter as CFString, range, &value)
                return (error, value as? String)
            },
            isEqual: { CFEqual($0, $1) },
            asElement: { value in
                guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                return (value as! AXUIElement)
            }
        )
    }
}
