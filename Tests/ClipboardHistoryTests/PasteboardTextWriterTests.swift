import AppKit
import ClipboardHistory
import Testing

@Test func textWriterWritesStringAndMarkerOnNamedPasteboard() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    #expect(PasteboardTextWriter.write("译文内容", to: board))
    #expect(board.string(forType: .string) == "译文内容")
    #expect(board.string(forType: NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)) == "1")
}

@Test func textWriterMarkerFailureReturnsFalseAndClearsPartialText() {
    let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
    var values: [NSPasteboard.PasteboardType: String] = [:]
    var clears = 0
    let ok = PasteboardTextWriter.write("secret", clear: {
        clears += 1
        values.removeAll()
    }, set: { value, type in
        if type == marker { return false }
        values[type] = value
        return true
    })
    #expect(!ok)
    #expect(clears == 2, "failed marker write must clear partial text from pasteboard")
    #expect(values.isEmpty)

    var markerTried = false
    let textFail = PasteboardTextWriter.write("secret", clear: {}, set: { _, type in
        if type == marker { markerTried = true }
        return false
    })
    #expect(!textFail && !markerTried)
}
