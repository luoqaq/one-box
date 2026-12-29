import Foundation

/// Shared hotkey conflict policy. Only enabled tools occupy shortcuts.
public enum HotKeyConflictResolver {
    public static let priority = ["launcher", "clipboard", "capture", "colorPicker", "captions"]
    public static let toolIDs = [
        "clipboard": "clipboard", "capture": "screenshots", "colorPicker": "color-picker", "captions": "captions",
    ]

    public static func registrations(specs: [String: HotKeySpec], enabledIDs: Set<String>) -> [String: HotKeySpec] {
        var accepted: [(String, HotKeySpec)] = []
        for id in priority where enabledIDs.contains(id) {
            guard let spec = specs[id], !accepted.contains(where: { $0.1.overlaps(spec) }) else { continue }
            accepted.append((id, spec))
        }
        return Dictionary(uniqueKeysWithValues: accepted)
    }

    public static func conflictingID(spec: HotKeySpec, for id: String, specs: [String: HotKeySpec], enabledIDs: Set<String>) -> String? {
        for other in priority where other != id && enabledIDs.contains(other) {
            if specs[other]?.overlaps(spec) == true { return other }
        }
        return nil
    }
}
