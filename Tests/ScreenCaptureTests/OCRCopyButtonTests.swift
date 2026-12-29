import AppKit
import ClipboardHistory
import Testing
@testable import ScreenCapture

@MainActor
struct OCRCopyButtonTests {
    @Test func successKeepsTextAndMarkerAndRestartsFeedback() async throws {
        let button = OCRCopyButton(frame: .zero)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let text = "  OneBox\n截图取字  "
        button.copyAll(text) { SelectionOverlayController.copyOCRText($0, to: board) }
        #expect(board.string(forType: .string) == text)
        #expect(board.string(forType: .init(OneBoxPasteboardMarker.type)) == "1")
        #expect(button.attributedTitle.string == "已复制 ✓")
        try await Task.sleep(for: .milliseconds(800))
        button.copyAll(text) { $0 == text }
        try await Task.sleep(for: .milliseconds(800))
        #expect(button.attributedTitle.string == "已复制 ✓")
        try await Task.sleep(for: .milliseconds(800))
        #expect(button.attributedTitle.string == "复制全部文字")
    }

    @Test func ocrMarkerFailureReturnsFalseAndNeverShowsSuccess() {
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        var clearCount = 0, stored: [NSPasteboard.PasteboardType: String] = [:]
        let button = OCRCopyButton(frame: .zero)
        button.copyAll("OCR 结果") { text in
            SelectionOverlayController.copyOCRText(text, clear: {
                clearCount += 1
                stored.removeAll()
            }, set: { value, type in
                if type == marker { return false }
                stored[type] = value
                return true
            })
        }
        #expect(clearCount == 2)
        #expect(stored.isEmpty)
        #expect(button.attributedTitle.string == "复制全部文字")

        let ok = SelectionOverlayController.copyOCRText("ok", clear: {}, set: { _, type in type != marker })
        #expect(!ok)
    }

    @Test func failedOrBlankCopyClearsPreviousSuccess() {
        let button = OCRCopyButton(frame: .zero)
        for text in ["", " \n ", "write fails"] {
            button.copyAll("first") { _ in true }
            var attempted = false
            button.copyAll(text) { _ in attempted = true; return false }
            #expect(attempted == (text == "write fails"))
            #expect(button.attributedTitle.string == "复制全部文字")
        }
        button.copyAll("first") { _ in true }
        button.resetFeedback()
        #expect(button.attributedTitle.string == "复制全部文字")
    }
}
