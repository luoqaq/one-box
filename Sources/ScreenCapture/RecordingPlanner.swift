import Foundation
import CoreGraphics

/// 一块显示器的录制相关信息（AppKit 全局 frame + backing 缩放）。
public struct RecordingScreen: Equatable, Sendable {
    public var frame: CGRect
    public var scale: CGFloat

    public init(frame: CGRect, scale: CGFloat) {
        self.frame = frame
        self.scale = scale
    }
}

/// 录制计划：目标显示器 + SCStreamConfiguration 所需的源矩形与输出像素尺寸。
public struct RecordingPlan: Equatable, Sendable {
    /// 目标显示器在传入 screens 数组中的索引（选区中心所在屏）。
    public var screenIndex: Int
    /// 显示器本地逻辑坐标（原点在显示器左上、y 轴向下），即 SCStreamConfiguration.sourceRect。
    public var sourceRect: CGRect
    /// 输出像素宽（H.264 要求偶数，已对齐且不超过屏幕实际像素）。
    public var outputWidth: Int
    /// 输出像素高（同宽）。
    public var outputHeight: Int
    /// 跨屏选区被裁剪到中心所在屏时为 true（上层据此给出轻提示）。
    public var clampedToSingleScreen: Bool

    public init(
        screenIndex: Int,
        sourceRect: CGRect,
        outputWidth: Int,
        outputHeight: Int,
        clampedToSingleScreen: Bool
    ) {
        self.screenIndex = screenIndex
        self.sourceRect = sourceRect
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.clampedToSingleScreen = clampedToSingleScreen
    }
}

/// 短录屏纯逻辑规划：坐标翻转、偶数像素对齐、跨屏裁剪。无副作用，供单测覆盖。
public enum RecordingPlanner {

    /// 把任意 point 长度换算为 >= 2 的偶数像素（H.264 编码器要求偶数宽高）。
    public static func evenPixelLength(_ points: CGFloat, scale: CGFloat) -> Int {
        let raw = max(0, (points * max(scale, 1)).rounded(.down))
        let even = Int(raw) & ~1
        return max(2, even)
    }

    /// 由录制请求计算录制计划；无屏幕或选区无效时返回 nil。
    ///
    /// - 目标屏：选区中心所在显示器（全屏录屏时选区即整屏 frame，自然命中）。
    /// - 跨屏：选区被裁剪到目标屏内，clampedToSingleScreen 置 true。
    /// - 坐标：AppKit 全局（主屏左下原点、y 向上）→ 显示器本地（左上原点、y 向下）。
    public static func plan(request: RecordingRequest, screens: [RecordingScreen]) -> RecordingPlan? {
        guard !screens.isEmpty else { return nil }
        let raw = request.selectionRect
        let rect = CGRect(
            x: raw.minX.rounded(.down),
            y: raw.minY.rounded(.down),
            width: raw.width.rounded(.down),
            height: raw.height.rounded(.down)
        )
        guard rect.width >= 1, rect.height >= 1 else { return nil }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        let screenIndex = screens.firstIndex { $0.frame.contains(center) } ?? 0
        let screen = screens[screenIndex]

        let clamped = rect.intersection(screen.frame)
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        let wasClamped = clamped != rect

        // y 轴翻转：本地 y(向下) = 屏高 - 全局 maxY(向上)
        let sourceRect = CGRect(
            x: clamped.minX - screen.frame.minX,
            y: screen.frame.height - (clamped.maxY - screen.frame.minY),
            width: clamped.width,
            height: clamped.height
        )

        let screenPixelW = evenPixelLength(screen.frame.width, scale: screen.scale)
        let screenPixelH = evenPixelLength(screen.frame.height, scale: screen.scale)
        let outputWidth = min(evenPixelLength(sourceRect.width, scale: screen.scale), screenPixelW)
        let outputHeight = min(evenPixelLength(sourceRect.height, scale: screen.scale), screenPixelH)

        return RecordingPlan(
            screenIndex: screenIndex,
            sourceRect: sourceRect,
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            clampedToSingleScreen: wasClamped
        )
    }

    /// 双路音频的展示标签：都关时为「静音」。
    public static func audioLabels(system: Bool, microphone: Bool) -> [String] {
        var labels: [String] = []
        if system { labels.append("系统声") }
        if microphone { labels.append("麦克风") }
        return labels.isEmpty ? ["静音"] : labels
    }
}
