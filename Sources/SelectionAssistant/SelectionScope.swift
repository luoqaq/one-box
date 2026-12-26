import Foundation

/// Store only explicit exclusions, not an inventory of installed or used apps.
public struct SelectionScope {
    private let defaults: UserDefaults
    private let key = "selection.excludedApps"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var excluded: [String: String] {
        if let saved = defaults.dictionary(forKey: key) as? [String: String] { return saved }
        // Import the old switches until the first edit, including an explicitly empty list.
        var legacy = [String: String]()
        if defaults.object(forKey: "selection.safari") as? Bool == false { legacy["com.apple.Safari"] = "Safari" }
        if defaults.object(forKey: "selection.chrome") as? Bool == false { legacy["com.google.Chrome"] = "Google Chrome" }
        return legacy
    }

    public func allows(_ id: String) -> Bool {
        !id.isEmpty && id != "com.onebox.app" && id != Bundle.main.bundleIdentifier && excluded[id] == nil
    }

    public func exclude(_ id: String, name: String) {
        var apps = excluded
        apps[id] = name
        defaults.set(apps, forKey: key)
    }

    public func restore(_ id: String) {
        var apps = excluded
        apps.removeValue(forKey: id)
        defaults.set(apps, forKey: key)
    }
}
