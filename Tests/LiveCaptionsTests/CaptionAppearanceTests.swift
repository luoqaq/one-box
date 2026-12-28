import Foundation
import Testing
@testable import LiveCaptions

struct CaptionAppearanceTests {
    @Test func independentSizesAndInksRoundTrip() {
        let suite = "captions-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var style = CaptionAppearance(defaults: defaults)
        #expect(style == CaptionAppearance())
        style.englishSize = 13
        style.chineseInk = .gold
        style.save(to: defaults)
        #expect(CaptionAppearance(defaults: defaults) == style)
        #expect(style.chineseSize == 22 && style.englishInk == .mist)
        #expect(defaults.dictionary(forKey: "captions.appearance")?.count == 5)
        defaults.set(["englishSize": 45, "chineseSize": 24, "englishInk": "other", "chineseInk": "sky"], forKey: "captions.appearance")
        let loaded = CaptionAppearance(defaults: defaults)
        #expect(loaded.englishSize == 16 && loaded.chineseSize == 24)
        #expect(loaded.englishInk == .mist && loaded.chineseInk == .sky)
        CaptionAppearance().save(to: defaults)
        #expect(CaptionAppearance(defaults: defaults) == CaptionAppearance())
    }

    @Test func opacityRoundTripAndInvalidDefaults() {
        let suite = "captions-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for value in [0, 50, 100] {
            var appearance = CaptionAppearance()
            appearance.backgroundOpacity = value
            appearance.save(to: defaults)
            #expect(CaptionAppearance(defaults: defaults) == appearance)
        }
        for invalid: Any in [-1, 101, 0.5, true, "0"] as [Any] {
            defaults.set(["backgroundOpacity": invalid], forKey: "captions.appearance")
            #expect(CaptionAppearance(defaults: defaults).backgroundOpacity == 97)
        }
    }

    @Test func onlyVisibleTimeCountsAndFinalEditsRenewBrightness() {
        var highlight = CaptionHighlight()
        highlight.show("", at: 0)
        #expect(highlight.alpha(at: 0.27, reduceMotion: false) == 0.38)
        highlight.show("你好", at: 0.27)
        highlight.show("你好", at: 0.6)
        highlight.hide(at: 0.87)
        highlight.show("你好", at: 5)
        #expect(highlight.alpha(at: 5.59, reduceMotion: true) == 1)
        #expect(highlight.alpha(at: 5.61, reduceMotion: true) == 0.38)
        #expect(highlight.alpha(at: 5.85, reduceMotion: false) == 0.38)
        highlight.show("你好！", at: 6)
        #expect(highlight.alpha(at: 7.19, reduceMotion: false) == 1)
    }

    @Test func paletteHasHighContrastOnPanel() {
        func luminance(_ rgb: Int) -> Double {
            func channel(_ shift: Int) -> Double {
                let x = Double((rgb >> shift) & 255) / 255
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        for ink in CaptionInk.allCases {
            #expect((luminance(ink.rgb) + 0.05) / (luminance(0x212329) + 0.05) > 7)
        }
    }

    @Test func motionIsInterruptibleAndNeverRestartsForWords() {
        var motion = CaptionMotion()
        motion.update(previousID: 1, animated: true, now: 0)
        #expect(motion.progress(at: 0) == 0)
        motion.update(previousID: 1, animated: true, now: 0.12)
        #expect(abs(motion.progress(at: 0.12) - 0.875) < 0.0001)
        motion.update(previousID: 2, animated: true, now: 0.15)
        #expect(motion.progress(at: 0.15) == 0 && motion.previousID == 2)
        #expect(motion.progress(at: 0.4) == 1)
        motion.update(previousID: 3, animated: false, now: 1)
        #expect(motion.progress(at: 1) == 1)
        motion.update(previousID: 4, animated: true, now: 2)
        motion.update(previousID: nil, animated: true, now: 2.02)
        #expect(motion.progress(at: 2.02) == 1 && motion.previousID == nil)
    }
}
