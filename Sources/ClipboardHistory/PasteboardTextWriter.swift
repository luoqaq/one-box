import AppKit
import Foundation

/// Single text + anti-echo marker writer shared by UI features and controller services.
public enum PasteboardTextWriter {
    public static func write(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        write(text, clear: { pasteboard.clearContents() }, set: { pasteboard.setString($0, forType: $1) })
    }

    public static func write(_ text: String, clear: () -> Void, set: (String, NSPasteboard.PasteboardType) -> Bool) -> Bool {
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        clear()
        guard set(text, .string), set("1", marker) else {
            clear() // Never leave unmarked or partially written text behind on failure.
            return false
        }
        return true
    }
}
