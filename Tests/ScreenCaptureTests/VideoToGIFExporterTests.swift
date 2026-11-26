import Testing
import Foundation
import AVFoundation
import CoreVideo
import ImageIO
@testable import ScreenCapture

/// 录屏转 GIF：真实 MP4 → 多帧 GIF、限宽、循环属性与取消清理。
@Suite
struct VideoToGIFExporterTests {

    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gif-exporter-test-\(UUID().uuidString)")
    }

    /// 用 AVAssetWriter 生成一段极短纯色 MP4（默认 1s / 10 帧 / 320×180）。
    private func makeVideo(url: URL, width: Int = 320, height: Int = 180, frameCount: Int = 10, fps: Int32 = 10) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: pixelAttributes)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        for index in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB, pixelAttributes as CFDictionary, &buffer)
            let pixelBuffer = buffer!
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let base = CVPixelBufferGetBaseAddress(pixelBuffer)!.assumingMemoryBound(to: UInt8.self)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            // 逐帧变化颜色，确保是真多帧。
            let value = UInt8(40 + index * 20)
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * 4
                    base[offset] = 255
                    base[offset + 1] = value
                    base[offset + 2] = value
                    base[offset + 3] = 120
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    private func gifFrameCount(_ url: URL) -> Int {
        CGImageSourceCreateWithURL(url as CFURL, nil).map { CGImageSourceGetCount($0) } ?? 0
    }

    private func gifSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    @Test func exportsRealMultiFrameGIF() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appendingPathComponent("in.mp4")
        try await makeVideo(url: input)

        let output = dir.appendingPathComponent("out.gif")
        let result = try await VideoToGIFExporter.export(
            inputURL: input, outputURL: output,
            options: GIFExportOptions(fps: 10, maxWidth: nil)
        )
        #expect(result.frameCount == 10)
        #expect(result.pixelWidth == 320)
        #expect(result.pixelHeight == 180)
        #expect(result.byteCount > 0)
        #expect(gifFrameCount(output) == 10)
        #expect(gifSize(output)?.width == 320)
    }

    @Test func maxWidthDownscalesWithoutUpscaling() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appendingPathComponent("in.mp4")
        try await makeVideo(url: input)

        let limited = try await VideoToGIFExporter.export(
            inputURL: input, outputURL: dir.appendingPathComponent("limited.gif"),
            options: GIFExportOptions(fps: 10, maxWidth: 160)
        )
        #expect(limited.pixelWidth == 160)
        #expect(limited.pixelHeight == 90)

        // 原视频更窄时不放大。
        let natural = try await VideoToGIFExporter.export(
            inputURL: input, outputURL: dir.appendingPathComponent("natural.gif"),
            options: GIFExportOptions(fps: 10, maxWidth: 960)
        )
        #expect(natural.pixelWidth == 320)
        #expect(natural.pixelHeight == 180)
    }

    @Test func loopCountAndFrameDelayWritten() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appendingPathComponent("in.mp4")
        try await makeVideo(url: input)

        let output = dir.appendingPathComponent("loop.gif")
        _ = try await VideoToGIFExporter.export(
            inputURL: input, outputURL: output,
            options: GIFExportOptions(fps: 10, maxWidth: nil, loopCount: 0)
        )
        let source = CGImageSourceCreateWithURL(output as CFURL, nil)!
        let containerProps = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let gifDict = containerProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        #expect((gifDict?[kCGImagePropertyGIFLoopCount] as? Int) == 0)

        let frameProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let frameGIF = frameProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (frameGIF?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? 0
        #expect(abs(delay - 0.1) < 0.01)
    }

    @Test func cancellationCleansUpPartialFile() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appendingPathComponent("in.mp4")
        try await makeVideo(url: input)

        let output = dir.appendingPathComponent("cancelled.gif")
        let task = Task {
            try await VideoToGIFExporter.export(
                inputURL: input, outputURL: output,
                options: GIFExportOptions(fps: 10, maxWidth: nil)
            )
        }
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func invalidInputThrowsAndLeavesNoFile() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bogus = dir.appendingPathComponent("not-a-video.mp4")
        try Data("plain text".utf8).write(to: bogus)

        let output = dir.appendingPathComponent("bogus.gif")
        await #expect(throws: (any Error).self) {
            try await VideoToGIFExporter.export(inputURL: bogus, outputURL: output, options: GIFExportOptions())
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}
