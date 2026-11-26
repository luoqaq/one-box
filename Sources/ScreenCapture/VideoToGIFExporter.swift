import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// GIF 导出参数。
public struct GIFExportOptions: Sendable {
    /// 抽帧帧率（10 或 15）。
    public var fps: Int
    /// 输出宽度上限；nil 表示按原宽（原视频更窄时不放大）。
    public var maxWidth: Int?
    /// 循环次数；0 = 无限循环。
    public var loopCount: Int
    /// 源视频截断保护：超过此时长只导前段，避免内存爆炸。
    public var maxDurationSeconds: Double

    public init(fps: Int = 10, maxWidth: Int? = 720, loopCount: Int = 0, maxDurationSeconds: Double = 60) {
        self.fps = max(1, fps)
        self.maxWidth = maxWidth
        self.loopCount = loopCount
        self.maxDurationSeconds = maxDurationSeconds
    }
}

/// GIF 导出产物。
public struct GIFExportResult: Sendable {
    public let fileURL: URL
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let frameCount: Int
    public let byteCount: Int
    public let durationSeconds: Double

    public init(fileURL: URL, pixelWidth: Int, pixelHeight: Int, frameCount: Int, byteCount: Int, durationSeconds: Double) {
        self.fileURL = fileURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.frameCount = frameCount
        self.byteCount = byteCount
        self.durationSeconds = durationSeconds
    }
}

public enum VideoToGIFExporterError: Error, LocalizedError {
    case noVideoTrack
    case cannotCreateDestination
    case frameEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "录屏文件中没有视频轨，无法转 GIF。"
        case .cannotCreateDestination: return "无法创建 GIF 输出文件。"
        case .frameEncodingFailed: return "GIF 编码失败。"
        }
    }
}

/// 录屏转循环 GIF：AVAssetImageGenerator 抽帧 + ImageIO 写 GIF，纯原生零依赖。
public enum VideoToGIFExporter {

    /// 异步导出；取消或失败时自动清理半成品 outputURL。进度回调在后台线程触发。
    @discardableResult
    public static func export(
        inputURL: URL,
        outputURL: URL,
        options: GIFExportOptions,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> GIFExportResult {
        do {
            return try await performExport(inputURL: inputURL, outputURL: outputURL, options: options, onProgress: onProgress)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private static func performExport(
        inputURL: URL,
        outputURL: URL,
        options: GIFExportOptions,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> GIFExportResult {
        let asset = AVURLAsset(url: inputURL)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw VideoToGIFExporterError.noVideoTrack }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoToGIFExporterError.noVideoTrack
        }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displaySize = naturalSize.applying(transform)
        let displayWidth = abs(displaySize.width)
        let displayHeight = abs(displaySize.height)
        guard displayWidth > 0, displayHeight > 0 else { throw VideoToGIFExporterError.noVideoTrack }

        let exportDuration = min(duration, options.maxDurationSeconds)
        let frameCount = max(1, Int((exportDuration * Double(options.fps)).rounded(.down)))

        // 目标尺寸：maxWidth 限宽不放大。
        var targetWidth = Int(displayWidth.rounded())
        var targetHeight = Int(displayHeight.rounded())
        if let maxWidth = options.maxWidth, targetWidth > maxWidth {
            let ratio = Double(maxWidth) / Double(targetWidth)
            targetWidth = maxWidth
            targetHeight = max(1, Int((Double(targetHeight) * ratio).rounded()))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.03, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.03, preferredTimescale: 600)
        // maximumSize 约束较长边；等比缩放由 generator 保持。
        generator.maximumSize = CGSize(width: targetWidth, height: targetHeight)

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL, UTType.gif.identifier as CFString, frameCount, nil
        ) else {
            throw VideoToGIFExporterError.cannotCreateDestination
        }
        let gifProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: options.loopCount],
        ]
        CGImageDestinationSetProperties(destination, gifProperties as CFDictionary)
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: 1.0 / Double(options.fps),
                kCGImagePropertyGIFDelayTime: 1.0 / Double(options.fps),
            ],
        ]

        var actualWidth = targetWidth
        var actualHeight = targetHeight
        for index in 0..<frameCount {
            try Task.checkCancellation()
            let time = CMTime(seconds: Double(index) / Double(options.fps), preferredTimescale: 600)
            let cgImage = try await generator.image(at: time).image
            actualWidth = cgImage.width
            actualHeight = cgImage.height
            CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
            onProgress?(Double(index + 1) / Double(frameCount))
        }
        guard CGImageDestinationFinalize(destination) else {
            throw VideoToGIFExporterError.frameEncodingFailed
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
        let bytes = attributes?[.size] as? Int ?? 0
        return GIFExportResult(
            fileURL: outputURL,
            pixelWidth: actualWidth,
            pixelHeight: actualHeight,
            frameCount: frameCount,
            byteCount: bytes,
            durationSeconds: exportDuration
        )
    }
}
