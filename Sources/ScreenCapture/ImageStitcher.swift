import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 多图拼接方向。
public enum StitchDirection: String, CaseIterable, Sendable {
    case vertical
    case horizontal
}

/// 拼接画布底色。
public enum StitchBackground: String, CaseIterable, Sendable {
    case white
    case dark
    case transparent

    /// 填充色（transparent 返回 nil 表示不填充）。
    var fillColor: CGColor? {
        switch self {
        case .white:
            return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        case .dark:
            return CGColor(srgbRed: 24 / 255, green: 26 / 255, blue: 32 / 255, alpha: 1)
        case .transparent:
            return nil
        }
    }
}

/// 拼接参数：方向 + 间距（像素，支持 0/8/16）+ 底色。
public struct StitchOptions: Sendable {
    public var direction: StitchDirection
    public var gap: Int
    public var background: StitchBackground

    public init(direction: StitchDirection = .vertical, gap: Int = 8, background: StitchBackground = .white) {
        self.direction = direction
        self.gap = max(0, gap)
        self.background = background
    }
}

/// 拼接产物：最终图像 + 标准 sRGB PNG 数据。
public struct StitchedImageResult: Sendable {
    public let cgImage: CGImage
    public let pngData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteCount: Int

    public init(cgImage: CGImage, pngData: Data, pixelWidth: Int, pixelHeight: Int) {
        self.cgImage = cgImage
        self.pngData = pngData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = pngData.count
    }
}

public enum ImageStitcherError: Error, LocalizedError {
    /// 少于 2 张图无法拼接。
    case tooFewImages
    /// 画布超出安全上限（单边或总像素），继续会 OOM。
    case canvasTooLarge(width: Int, height: Int)

    public var errorDescription: String? {
        switch self {
        case .tooFewImages:
            return "至少需要 2 张截图才能拼接。"
        case .canvasTooLarge(let width, let height):
            return "拼接结果 \(width) × \(height) 超出安全上限，请减少张数或先压缩。"
        }
    }
}

/// 多图一键拼接：纯 CoreGraphics，无第三方依赖。
///
/// 排版规则：纵向画布宽 = 最大图宽、高 = 各图高之和 + 间距；横向反之。
/// 每张图保持 1:1 原始像素不缩放，在交叉轴上居中。
public enum ImageStitcher {

    /// 画布单边像素上限。
    public static let maximumCanvasSide = 16384
    /// 画布总像素上限（约 268 MP，保证 8K 级长图可拼但不至于 OOM）。
    public static let maximumCanvasPixels = 16384 * 16384

    public static func stitch(_ images: [CGImage], options: StitchOptions) throws -> StitchedImageResult {
        guard images.count >= 2 else { throw ImageStitcherError.tooFewImages }

        let gap = options.gap
        let totalGap = gap * (images.count - 1)
        let canvasWidth: Int
        let canvasHeight: Int
        switch options.direction {
        case .vertical:
            canvasWidth = images.map(\.width).max() ?? 0
            canvasHeight = images.map(\.height).reduce(0, +) + totalGap
        case .horizontal:
            canvasWidth = images.map(\.width).reduce(0, +) + totalGap
            canvasHeight = images.map(\.height).max() ?? 0
        }
        guard canvasWidth <= maximumCanvasSide, canvasHeight <= maximumCanvasSide,
              canvasWidth * canvasHeight <= maximumCanvasPixels else {
            throw ImageStitcherError.canvasTooLarge(width: canvasWidth, height: canvasHeight)
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ImageStitcherError.canvasTooLarge(width: canvasWidth, height: canvasHeight)
        }
        let canvas = CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        if let fill = options.background.fillColor {
            context.setFillColor(fill)
            context.fill(canvas)
        } else {
            context.clear(canvas)
        }

        // CGContext y 轴向上：从顶部开始依次向下（或向右）摆放，交叉轴居中。
        var cursor = 0
        for image in images {
            let rect: CGRect
            switch options.direction {
            case .vertical:
                let x = (canvasWidth - image.width) / 2
                let y = canvasHeight - cursor - image.height
                rect = CGRect(x: x, y: y, width: image.width, height: image.height)
                cursor += image.height + gap
            case .horizontal:
                let y = (canvasHeight - image.height) / 2
                rect = CGRect(x: cursor, y: y, width: image.width, height: image.height)
                cursor += image.width + gap
            }
            context.draw(image, in: rect)
        }

        guard let cgImage = context.makeImage() else {
            throw ImageStitcherError.canvasTooLarge(width: canvasWidth, height: canvasHeight)
        }
        let pngData = try encodePNG(cgImage)
        return StitchedImageResult(cgImage: cgImage, pngData: pngData, pixelWidth: canvasWidth, pixelHeight: canvasHeight)
    }

    /// 从文件解码后拼接；任一文件解码失败即抛出。
    public static func stitch(files: [URL], options: StitchOptions) throws -> StitchedImageResult {
        let images = try files.map { url -> CGImage in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return image
        }
        return try stitch(images, options: options)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }
}
