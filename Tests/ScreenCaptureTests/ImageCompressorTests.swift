import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ScreenCapture

/// 图片压缩：预设格式、Retina 降 1x、限宽、透明转白底与体积统计。
@Suite
struct ImageCompressorTests {

    private func makePNG(width: Int, height: Int, alpha: Bool = false) -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: info.rawValue
        )!
        // 带渐变的画面，保证 JPEG 真的比 PNG 小；alpha 模式上半区完全透明，验证 JPEG 白底合成。
        if alpha {
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let fillLimit = alpha ? height / 2 : height
        for y in stride(from: 0, to: fillLimit, by: 4) {
            let t = CGFloat(y) / CGFloat(height)
            context.setFillColor(CGColor(srgbRed: t, green: 1 - t, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: y, width: width, height: 4))
        }
        let image = context.makeImage()!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    private func decode(_ data: Data) -> CGImage {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCreateImageAtIndex(source, 0, nil)!
    }

    private func uti(_ data: Data) -> String? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceGetType($0) as String? }
    }

    @Test func balancedOutputsJPEGAndDownscalesRetina() throws {
        let png = makePNG(width: 2560, height: 1600)
        let result = try ImageCompressor.compress(imageData: png, sourceScale: 2, preset: .balanced)
        #expect(result.fileExtension == "jpg")
        #expect(uti(result.data) == UTType.jpeg.identifier)
        #expect(result.pixelWidth == 1280)
        #expect(result.pixelHeight == 800)
        #expect(result.originalBytes == png.count)
        #expect(result.compressedBytes == result.data.count)
    }

    @Test func sharp1xOutputsLosslessPNGDownscaled() throws {
        let png = makePNG(width: 2000, height: 1000)
        let result = try ImageCompressor.compress(imageData: png, sourceScale: 2, preset: .sharp1x)
        #expect(result.fileExtension == "png")
        #expect(uti(result.data) == UTType.png.identifier)
        #expect(result.pixelWidth == 1000)
        #expect(result.pixelHeight == 500)
    }

    @Test func tinyLimitsWidthTo1440AndNeverUpscales() throws {
        let wide = makePNG(width: 2880, height: 1800)
        let result = try ImageCompressor.compress(imageData: wide, sourceScale: 1, preset: .tiny)
        #expect(result.pixelWidth == 1440)
        #expect(result.pixelHeight == 900)

        let small = makePNG(width: 800, height: 600)
        let kept = try ImageCompressor.compress(imageData: small, sourceScale: 1, preset: .tiny)
        #expect(kept.pixelWidth == 800) // 不放大
        #expect(kept.pixelHeight == 600)
    }

    @Test func sourceScaleBelowOneDoesNotUpscale() throws {
        let png = makePNG(width: 1200, height: 800)
        let result = try ImageCompressor.compress(imageData: png, sourceScale: 0.5, preset: .sharp1x)
        #expect(result.pixelWidth == 1200)
        #expect(result.pixelHeight == 800)
    }

    @Test func transparentImageFlattensToWhiteInJPEG() throws {
        // 构造纯透明区域，确认转 JPEG 时合成到白底（接近 255）而非黑底（0）。
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: 100, height: 100,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.clear(CGRect(x: 0, y: 0, width: 100, height: 100))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 25, y: 25, width: 50, height: 50))
        let cgImage = context.makeImage()!
        let pngData = NSMutableData()
        let dest = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)

        let result = try ImageCompressor.compress(imageData: pngData as Data, sourceScale: 1, preset: .balanced)
        let image = decode(result.data)
        let data = image.dataProvider!.data! as Data
        let bytesPerRow = image.bytesPerRow
        let bpp = image.bitsPerPixel / 8
        let offset = 4 * bytesPerRow + 4 * bpp
        let r = data[offset], g = data[offset + 1], b = data[offset + 2]
        #expect(r > 240 && g > 240 && b > 240)
    }

    @Test func reductionPercentHandlesEdges() throws {
        let png = makePNG(width: 1600, height: 1200)
        let result = try ImageCompressor.compress(imageData: png, sourceScale: 2, preset: .tiny)
        #expect(result.reductionPercent >= 0)
        #expect(result.reductionPercent < 100)

        let zero = CompressedImageResult(data: Data(), fileExtension: "png", pixelWidth: 1, pixelHeight: 1, originalBytes: 0)
        #expect(zero.reductionPercent == 0)
        // 变大（如小图转 PNG）不报负溢出，返回 0。
        let grew = CompressedImageResult(data: Data(count: 200), fileExtension: "png", pixelWidth: 1, pixelHeight: 1, originalBytes: 100)
        #expect(grew.reductionPercent == 0)
    }

    @Test func compressFileWritesOutput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("原图.png")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try makePNG(width: 400, height: 300).write(to: input)

        let result = try ImageCompressor.compressFile(at: input, sourceScale: 2, preset: .balanced, outputDirectory: dir.appendingPathComponent("out"))
        let fileURL = try #require(result.fileURL)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(fileURL.pathExtension == "jpg")
        #expect(result.pixelWidth == 200)
    }

    @Test func undecodableDataThrows() {
        #expect(throws: ImageCompressorError.self) {
            try ImageCompressor.compress(imageData: Data([0x00, 0x01]), sourceScale: 2, preset: .balanced)
        }
    }
}
