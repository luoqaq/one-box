import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ScreenCapture

@MainActor
struct ScreenshotExportTests {
    @Test func clipboardOffersJPEGFirstAndPreservesRetinaPixels() throws {
        let context = try #require(CGContext(
            data: nil, width: 80, height: 60,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let png = try ScreenCaptureService.pngData(of: image)
        let captured = CapturedImage(
            image: image, pngData: png,
            pointSize: CGSize(width: 40, height: 30),
            pixelSize: CGSize(width: 80, height: 60)
        )
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        #expect(captured.copyToPasteboard(pasteboard))
        let item = try #require(pasteboard.pasteboardItems?.first)
        let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        #expect(item.types.first == jpegType)
        #expect(!item.types.contains(.tiff))
        #expect(item.data(forType: .png) == png)
        let jpeg = try #require(item.data(forType: jpegType))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 80)
        #expect(decoded.height == 60)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        #expect(properties?[kCGImagePropertyDPIWidth as String] as? Double == 144)
        #expect(NSImage(pasteboard: pasteboard) != nil)
    }
}
