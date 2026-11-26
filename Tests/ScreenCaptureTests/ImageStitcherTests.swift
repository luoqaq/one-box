import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import ScreenCapture

/// 多图拼接：画布尺寸、间距、底色、居中对齐与输入保护。
@Suite
struct ImageStitcherTests {

    private func makeImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// 读取像素 RGBA（8bit）。CGImage dataProvider 按自顶向下行序存储（y = 0 为顶行）。
    private func pixel(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let data = image.dataProvider!.data! as Data
        let bytesPerRow = image.bytesPerRow
        let offset = y * bytesPerRow + x * 4
        return (data[offset], data[offset + 1], data[offset + 2], data[offset + 3])
    }

    @Test func verticalLayoutSumsHeightsWithGaps() throws {
        let a = makeImage(width: 100, height: 50, red: 1, green: 0, blue: 0)
        let b = makeImage(width: 80, height: 60, red: 0, green: 1, blue: 0)
        let result = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .vertical, gap: 8, background: .white))
        #expect(result.pixelWidth == 100) // 最大图宽
        #expect(result.pixelHeight == 50 + 60 + 8)
        #expect(result.byteCount == result.pngData.count)
        #expect(result.pngData.count > 0)
    }

    @Test func horizontalLayoutSumsWidthsWithGaps() throws {
        let a = makeImage(width: 100, height: 50, red: 1, green: 0, blue: 0)
        let b = makeImage(width: 80, height: 60, red: 0, green: 1, blue: 0)
        let result = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .horizontal, gap: 16, background: .white))
        #expect(result.pixelWidth == 100 + 80 + 16)
        #expect(result.pixelHeight == 60) // 最大图高
    }

    @Test func verticalCentersNarrowImageHorizontally() throws {
        let wide = makeImage(width: 100, height: 40, red: 1, green: 0, blue: 0)
        let narrow = makeImage(width: 60, height: 40, red: 0, green: 0, blue: 1)
        let result = try ImageStitcher.stitch([wide, narrow], options: StitchOptions(direction: .vertical, gap: 0, background: .white))
        // 窄图（60 宽）在 100 宽画布上居中：左右各留 20。
        // dataProvider 自顶向下：wide 在 y=0..<40，narrow 在 y=40..<80。
        let topInside = pixel(result.cgImage, x: 50, y: 20)
        #expect(topInside.r > 200 && topInside.b < 20)
        let inside = pixel(result.cgImage, x: 50, y: 60)
        #expect(inside.b > 200)
        let leftGap = pixel(result.cgImage, x: 5, y: 60)
        #expect(leftGap.r > 200 && leftGap.g > 200 && leftGap.b > 200) // 白底
        let rightGap = pixel(result.cgImage, x: 95, y: 60)
        #expect(rightGap.r > 200 && rightGap.g > 200 && rightGap.b > 200)
    }

    @Test func horizontalCentersShortImageVertically() throws {
        let tall = makeImage(width: 50, height: 100, red: 1, green: 0, blue: 0)
        let short = makeImage(width: 50, height: 60, red: 0, green: 0, blue: 1)
        let result = try ImageStitcher.stitch([tall, short], options: StitchOptions(direction: .horizontal, gap: 0, background: .dark))
        // short 在 100 高画布上垂直居中：上下各留 20（数据 y 向上）。
        let inside = pixel(result.cgImage, x: 75, y: 50)
        #expect(inside.b > 200)
        let bottomGap = pixel(result.cgImage, x: 75, y: 5)
        #expect(bottomGap.r < 60 && bottomGap.g < 60 && bottomGap.b < 70) // 深底 #181A20
    }

    @Test func transparentBackgroundLeavesGapTransparent() throws {
        let a = makeImage(width: 40, height: 40, red: 1, green: 0, blue: 0)
        let b = makeImage(width: 40, height: 40, red: 0, green: 1, blue: 0)
        let result = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .vertical, gap: 16, background: .transparent))
        #expect(result.pixelHeight == 96)
        // 间距区（数据 y 向上，gap 位于中间 y=40..56）alpha 为 0。
        let gapPixel = pixel(result.cgImage, x: 20, y: 48)
        #expect(gapPixel.a == 0)
    }

    @Test func whiteAndDarkBackgroundsFillGaps() throws {
        let a = makeImage(width: 40, height: 40, red: 1, green: 0, blue: 0)
        let b = makeImage(width: 40, height: 40, red: 0, green: 1, blue: 0)
        let white = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .vertical, gap: 16, background: .white))
        let whiteGap = pixel(white.cgImage, x: 20, y: 48)
        #expect(whiteGap.r > 240 && whiteGap.g > 240 && whiteGap.b > 240)

        let dark = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .vertical, gap: 16, background: .dark))
        let darkGap = pixel(dark.cgImage, x: 20, y: 48)
        #expect(darkGap.r < 60 && darkGap.g < 60 && darkGap.b < 70)
        #expect(darkGap.a == 255)
    }

    @Test func fewerThanTwoImagesThrows() {
        let single = makeImage(width: 40, height: 40, red: 1, green: 0, blue: 0)
        #expect(throws: ImageStitcherError.self) {
            try ImageStitcher.stitch([single], options: StitchOptions())
        }
        #expect(throws: ImageStitcherError.self) {
            try ImageStitcher.stitch([], options: StitchOptions())
        }
    }

    @Test func oversizedCanvasThrowsFriendlyError() {
        // 2000 张 40px 高的图，纵向总高 80000 > 16384 上限。
        let image = makeImage(width: 40, height: 40, red: 1, green: 0, blue: 0)
        let images = Array(repeating: image, count: 2000)
        #expect(throws: ImageStitcherError.self) {
            try ImageStitcher.stitch(images, options: StitchOptions(direction: .vertical, gap: 0))
        }
    }

    @Test func outputPNGDecodesToSameSize() throws {
        let a = makeImage(width: 32, height: 32, red: 1, green: 0, blue: 0)
        let b = makeImage(width: 32, height: 32, red: 0, green: 1, blue: 0)
        let result = try ImageStitcher.stitch([a, b], options: StitchOptions(direction: .horizontal, gap: 8))
        let source = CGImageSourceCreateWithData(result.pngData as CFData, nil)!
        let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        #expect(decoded.width == result.pixelWidth)
        #expect(decoded.height == result.pixelHeight)
    }
}
