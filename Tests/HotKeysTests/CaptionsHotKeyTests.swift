import Testing
import HotKeys

@Test func captionHotkeyOverlap() {
    let key = HotKeySpec.captionsDefault
    let left = ModifierKey(kind: .control, side: .left)
    let right = ModifierKey(kind: .control, side: .right)
    let opt = ModifierKey(kind: .option, side: .left)
    let a = HotKeySpec.chord(modifiers: [left, opt], keyCode: 37)
    let b = HotKeySpec.chord(modifiers: [opt, right], keyCode: 37)
    #expect(key.display == "⌃⌥L")
    #expect(key.overlaps(a) && b.overlaps(key) && !a.overlaps(b))
    #expect(key.overlaps(.modifiersOnly(modifiers: [left, opt])))
    #expect(!key.overlaps(.clipboardDefault))
    #expect(!key.overlaps(.launcherDefault))
    #expect(!key.overlaps(.captureDefault))
    #expect(!key.overlaps(.colorPickerDefault))
    #expect(key.overlaps(.chord(modifiers: [left], keyCode: 37)))
}
