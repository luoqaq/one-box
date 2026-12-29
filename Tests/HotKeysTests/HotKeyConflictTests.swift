import Foundation
import HotKeys
import ToolRegistry
import Testing

private let allIDs: Set<String> = ["launcher", "clipboard", "capture", "colorPicker", "captions"]

@Test func disabledColorPickerDoesNotHoldOldCaptionHotkey() {
    let specs: [String: HotKeySpec] = [
        "launcher": .launcherDefault,
        "clipboard": .clipboardDefault,
        "capture": .captureDefault,
        "colorPicker": .captionsDefault, // user previously moved picker onto ⌃⌥L
        "captions": .captionsDefault,
    ]
    var enabled: Set<String> = ["launcher", "clipboard", "capture", "captions"]

    #expect(HotKeyConflictResolver.conflictingID(spec: specs["captions"]!, for: "captions", specs: specs, enabledIDs: enabled) == nil)
    var plan = HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabled)
    #expect(plan["captions"] == .captionsDefault)
    #expect(plan["colorPicker"] == nil)

    // Re-enabling picker with the conflicting binding must occupy it and unregister captions.
    enabled.insert("colorPicker")
    #expect(HotKeyConflictResolver.conflictingID(spec: specs["captions"]!, for: "captions", specs: specs, enabledIDs: enabled) == "colorPicker")
    plan = HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabled)
    #expect(plan["colorPicker"] == .captionsDefault)
    #expect(plan["captions"] == nil)

    // Disabling captions too leaves no ghost registration, and enabled non-conflicting tools stay intact.
    enabled.remove("captions")
    plan = HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabled)
    #expect(plan["captions"] == nil)
    #expect(plan["clipboard"] == .clipboardDefault)
    #expect(plan["capture"] == .captureDefault)
}

@Test func enabledConflictsAreNotAccidentallyAllowedAndLauncherKeepsPriority() {
    let specs: [String: HotKeySpec] = [
        "launcher": .launcherDefault,
        "clipboard": .launcherDefault,
        "capture": .captureDefault,
        "colorPicker": .colorPickerDefault,
        "captions": .captionsDefault,
    ]
    let enabled = allIDs
    #expect(HotKeyConflictResolver.conflictingID(spec: .launcherDefault, for: "clipboard", specs: specs, enabledIDs: enabled) == "launcher")
    let plan = HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabled)
    #expect(plan["launcher"] == .launcherDefault)
    #expect(plan["clipboard"] == nil)

    // A disabled conflicting third party must not block either participant.
    var disabledSpecs = specs
    disabledSpecs["clipboard"] = .chord(modifiers: [
        ModifierKey(kind: .control, side: .either), ModifierKey(kind: .option, side: .either),
    ], keyCode: 37)
    let withoutClipboard: Set<String> = ["launcher", "capture", "colorPicker", "captions"]
    #expect(HotKeyConflictResolver.conflictingID(spec: .captionsDefault, for: "captions", specs: disabledSpecs, enabledIDs: withoutClipboard) == nil)
}

@MainActor
@Test func realRegistryEnableDisableTogglesHotkeyOccupancyAndPlan() throws {
    let suite = "HotKeyConflictTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let registry = ToolRegistry(defaults: defaults)
    func enabledIDs() -> Set<String> {
        var ids: Set<String> = ["launcher"]
        for (hotkeyID, toolID) in HotKeyConflictResolver.toolIDs where registry.isEnabled(toolID) { ids.insert(hotkeyID) }
        return ids
    }
    let specs: [String: HotKeySpec] = [
        "launcher": .launcherDefault, "clipboard": .clipboardDefault, "capture": .captureDefault,
        "colorPicker": .captionsDefault, "captions": .captionsDefault,
    ]
    // Color picker is disabled by default, so its saved ⌃⌥L does not block captions.
    #expect(!registry.isEnabled("color-picker"))
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["captions"] == .captionsDefault)

    registry.setEnabled("color-picker", true)
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["captions"] == nil)
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["colorPicker"] == .captionsDefault)

    registry.setEnabled("color-picker", false)
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["captions"] == .captionsDefault)

    registry.setEnabled("captions", false)
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["captions"] == nil)
    registry.setEnabled("captions", true)
    #expect(HotKeyConflictResolver.registrations(specs: specs, enabledIDs: enabledIDs())["captions"] == .captionsDefault)
}
