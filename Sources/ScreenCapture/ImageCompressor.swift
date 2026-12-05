import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 图片压缩预设。
public enum ImageCompressionPreset: String, CaseIterable, Sendable {
    /// 均衡发群：JPEG 80%，Retina 降 1x；1x 超宽图限宽 1920。
    case balanced
    /// 极限瘦身：JPEG 60%，限宽 1440（不放大）。
    case tiny
    /// 清晰 1x：PNG 无损，仅去 Retina 2x 冗余。
    case sharp1x

    public var title: String {
        switch self {
        case .balanced: return "均衡发群"
        case .tiny: return "极限瘦身"
        case .sharp1x: return "清晰 1x"
        }
    }

    public var subtitle: String {
        switch self {
        case .balanced: return "JPEG 80% · 1x"
        case .tiny: return "JPEG 60% · 限宽 1440"
        case .sharp1x: return "PNG 无损 · 1x"
        }
    }

    /// JPEG 质量；nil 表示输出 PNG。
    var jpegQuality: Double? {
        switch self {
        case .balanced: return 0.80
        case .tiny: return 0.60
        case .sharp1x: return nil
        }
    }

    /// JPEG 限宽（像素）；仅 tiny 使用。
    var maxWidth: Int? {
        switch self {
        case .tiny: return 1440
        case .balanced: return 1920
        case .sharp1x: return nil
        }
    }
}

/// 压缩产物；`fileURL` 仅在落盘（compressFile）后非空。
public struct CompressedImageResult: Sendable {
    public let data: Data
    public let fileExtension: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let originalBytes: Int
    public let compressedBytes: Int
    public var fileURL: URL?

    /// 体积降幅（%）；未变小或原始体积为 0 时返回 0。
    public var reductionPercent: Int {
        guard originalBytes > 0, compressedBytes < originalBytes else { return 0 }
        return Int((1 - Double(compressedBytes) / Double(originalBytes)) * 100)
    }

    public init(data: Data, fileExtension: String, pixelWidth: Int, pixelHeight: Int, originalBytes: Int) {
        self.data = data
        self.fileExtension = fileExtension
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.originalBytes = originalBytes
        self.compressedBytes = data.count
        self.fileURL = nil
    }
}

public enum ImageCompressorError: Error, LocalizedError {
    case undecodable

    public var errorDescription: String? {
        switch self {
        case .undecodable: return "图片无法解码，可能已损坏。"
        }
    }
}

/// 原生图片压缩：CoreGraphics 重采样 + ImageIO 编码，无第三方依赖。
public enum ImageCompressor {

    /// 压缩内存中的图片数据。`sourceScale` 为截图像素/点比（Retina 2x 传 2.0），用于准确降 1x。
    public static func compress(imageData: Data, sourceScale: CGFloat, preset: ImageCompressionPreset) throws -> CompressedImageResult {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageCompressorError.undecodable
        }
        let target = targetSize(for: image, sourceScale: sourceScale, preset: preset)
        let scaled = try resize(image, to: target)
        let data: Data
        let ext: String
        if let quality = preset.jpegQuality {
            data = try jpegData(of: scaled, quality: quality)
            ext = "jpg"
        } else {
            data = try encode(scaled, type: UTType.png, quality: nil)
            ext = "png"
        }
        return CompressedImageResult(
            data: data,
            fileExtension: ext,
            pixelWidth: scaled.width,
            pixelHeight: scaled.height,
            originalBytes: imageData.count
        )
    }

    /// 压缩文件并写入输出目录，返回带 `fileURL` 的结果。
    public static func compressFile(
        at url: URL,
        sourceScale: CGFloat,
        preset: ImageCompressionPreset,
        outputDirectory: URL,
        fileName: String? = nil
    ) throws -> CompressedImageResult {
        let input = try Data(contentsOf: url)
        var result = try compress(imageData: input, sourceScale: sourceScale, preset: preset)
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = fileName ?? "\(url.deletingPathExtension().lastPathComponent)-压缩.\(result.fileExtension)"
        let outputURL = outputDirectory.appendingPathComponent(name)
        try result.data.write(to: outputURL, options: .atomic)
        result.fileURL = outputURL
        return result
    }

    /// 目标像素尺寸：Retina 降 1x 不放大；JPEG 预设再按限宽收敛。
    static func targetSize(for image: CGImage, sourceScale: CGFloat, preset: ImageCompressionPreset) -> CGSize {
        var width = CGFloat(image.width)
        var height = CGFloat(image.height)
        if sourceScale > 1 {
            width /= sourceScale
            height /= sourceScale
        }
        if let maxWidth = preset.maxWidth {
            // 限宽只对「降 1x 后仍超宽」的图生效；sourceScale<=1 的 balanced 也走这里。
            if width > CGFloat(maxWidth) {
                let ratio = CGFloat(maxWidth) / width
                width = CGFloat(maxWidth)
                height *= ratio
            }
        }
        return CGSize(width: max(1, width.rounded()), height: max(1, height.rounded()))
    }

    private static func resize(_ image: CGImage, to size: CGSize) throws -> CGImage {
        let width = Int(size.width)
        let height = Int(size.height)
        guard width > 0, height > 0 else { throw ImageCompressorError.undecodable }
        if width == image.width, height == image.height { return image }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ImageCompressorError.undecodable
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { throw ImageCompressorError.undecodable }
        return scaled
    }

    static func jpegData(of image: CGImage, quality: Double, dpi: CGSize? = nil) throws -> Data {
        // JPEG 无透明通道：先合成白底，避免透明区域发黑。
        try encode(flattenOnWhite(image), type: .jpeg, quality: quality, dpi: dpi)
    }

    /// 透明图合成到白底（JPEG 输出前置步骤）。
    static func flattenOnWhite(_ image: CGImage) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ImageCompressorError.undecodable
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        guard let flattened = context.makeImage() else { throw ImageCompressorError.undecodable }
        return flattened
    }

    private static func encode(_ image: CGImage, type: UTType, quality: Double?, dpi: CGSize? = nil) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if let dpi {
            properties[kCGImagePropertyDPIWidth] = dpi.width
            properties[kCGImagePropertyDPIHeight] = dpi.height
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }
}
