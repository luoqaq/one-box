import Foundation
import CoreFoundation

public enum CaptionInk: String, CaseIterable {
    case white, mist, mint, sky, gold, peach, lavender

    public var rgb: Int {
        switch self {
        case .white: return 0xFFFFFF
        case .mist: return 0xD3DAE6
        case .mint: return 0x8EE5CB
        case .sky: return 0x91CAFF
        case .gold: return 0xFFE08A
        case .peach: return 0xFFB4A7
        case .lavender: return 0xCDBAFF
        }
    }
}

public struct CaptionAppearance: Equatable {
    public static let englishRange = 12...26
    public static let chineseRange = 16...34
    public var backgroundOpacity = 97
    public var englishSize = 16
    public var chineseSize = 22
    public var englishInk = CaptionInk.mist
    public var chineseInk = CaptionInk.white

    public init() {}
    public init(defaults: UserDefaults) {
        guard let values = defaults.dictionary(forKey: "captions.appearance") else { return }
        if let number = values["backgroundOpacity"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(), let value = number as? Int, (0...100).contains(value) {
            backgroundOpacity = value
        }
        if let value = values["englishSize"] as? Int, Self.englishRange.contains(value) { englishSize = value }
        if let value = values["chineseSize"] as? Int, Self.chineseRange.contains(value) { chineseSize = value }
        if let value = values["englishInk"] as? String { englishInk = CaptionInk(rawValue: value) ?? englishInk }
        if let value = values["chineseInk"] as? String { chineseInk = CaptionInk(rawValue: value) ?? chineseInk }
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(["backgroundOpacity": backgroundOpacity, "englishSize": englishSize, "chineseSize": chineseSize,
                      "englishInk": englishInk.rawValue, "chineseInk": chineseInk.rawValue], forKey: "captions.appearance")
    }
}

// Only time actually spent on screen counts toward the reading interval.
public struct CaptionHighlight {
    // Leave two display frames for layout and presentation of the first glyphs.
    static let readingTime: TimeInterval = 1.24
    private var text = ""
    private var shownAt: TimeInterval?
    private var elapsed: TimeInterval = 0
    public init() {}

    public mutating func show(_ translation: String, at now: TimeInterval) {
        if text != translation {
            text = translation
            elapsed = 0
            shownAt = nil
        }
        if !text.isEmpty && shownAt == nil { shownAt = now }
    }

    public mutating func hide(at now: TimeInterval) {
        if let shownAt { elapsed += max(0, now - shownAt) }
        shownAt = nil
    }

    public func needsReading(_ translation: String, at now: TimeInterval) -> Bool {
        !translation.isEmpty && (text != translation || duration(at: now) < Self.readingTime)
    }

    public func alpha(at now: TimeInterval, reduceMotion: Bool) -> Double {
        guard !text.isEmpty else { return 0.38 }
        let age = duration(at: now) - Self.readingTime
        if age < 0 { return 1 }
        return reduceMotion ? 0.38 : max(0.38, 1 - 0.62 * age / 0.24)
    }

    private func duration(at now: TimeInterval) -> TimeInterval {
        elapsed + (shownAt.map { max(0, now - $0) } ?? 0)
    }
}

// The history ID changes only when a new group takes focus. Word updates and
// final revisions stay on the same baseline. There is at most one active transition.
public struct CaptionMotion {
    public private(set) var previousID: Int?
    private var began: TimeInterval?
    public init() {}

    public mutating func update(previousID: Int?, animated: Bool, now: TimeInterval) {
        if !animated || previousID == nil { began = nil }
        else if previousID != self.previousID { began = now }
        self.previousID = previousID
    }

    public func progress(at now: TimeInterval) -> Double {
        guard let began else { return 1 }
        let fraction = min(1, max(0, (now - began) / 0.24))
        return 1 - pow(1 - fraction, 3)
    }
}
