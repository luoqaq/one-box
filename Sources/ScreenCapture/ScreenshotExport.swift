import AppKit
import ClipboardHistory
import ImageIO
import UniformTypeIdentifiers

extension CapturedImage {
    public init?(pngData: Data) {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        self.init(image: image, pngData: pngData, pointSize: size, pixelSize: size)
    }

    func jpegData() throws -> Data {
        let dpi: CGSize? = if pointSize.width > 0, pointSize.height > 0 {
            CGSize(width: 72 * CGFloat(image.width) / pointSize.width,
                   height: 72 * CGFloat(image.height) / pointSize.height)
        } else {
            nil
        }
        return try ImageCompressor.jpegData(of: image, quality: 0.95, dpi: dpi)
    }

    @MainActor
    public func copyToPasteboard(_ pasteboard: NSPasteboard = .general, markAsInternal: Bool = false) -> Bool {
        let item = NSPasteboardItem()
        if let jpeg = try? jpegData() {
            item.setData(jpeg, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        }
        item.setData(pngData, forType: .png)
        if markAsInternal {
            item.setString("1", forType: NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type))
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}
