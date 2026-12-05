import Foundation
import CoreGraphics

/// 一次选区截图的产物：同时保留 CGImage、PNG 数据和两种尺寸，
/// 标注与复制流程不需要重复编码。
public struct CapturedImage: Sendable {
    /// 捕获结果（像素图）。
    public let image: CGImage
    /// 与 image 一致的 PNG 编码数据。
    public let pngData: Data
    /// 选区 point 尺寸。
    public let pointSize: CGSize
    /// 输出像素尺寸。
    public let pixelSize: CGSize

    public init(image: CGImage, pngData: Data, pointSize: CGSize, pixelSize: CGSize) {
        self.image = image
        self.pngData = pngData
        self.pointSize = pointSize
        self.pixelSize = pixelSize
    }
}

/// 一次短录屏的请求：范围、选区（AppKit 全局坐标）与双路音频开关。
public struct RecordingRequest: Sendable {
    /// 录制范围（当前选区 / 全屏）。
    public var scope: RecordingScope
    /// 录制区域（AppKit 全局坐标，y 轴向上）；全屏时为整屏 frame。
    public var selectionRect: CGRect
    /// 是否录制系统声音（capturesAudio）。
    public var captureSystemAudio: Bool
    /// 是否录制麦克风（captureMicrophone）；未授权时由录制服务降级为 false。
    public var captureMicrophone: Bool

    public init(
        scope: RecordingScope,
        selectionRect: CGRect,
        captureSystemAudio: Bool,
        captureMicrophone: Bool
    ) {
        self.scope = scope
        self.selectionRect = selectionRect
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
    }
}

/// 录屏音频开关的初始值（由设置持久化传入，确认后回写）。
public struct RecordingAudioOptions: Sendable {
    public var captureSystemAudio: Bool
    public var captureMicrophone: Bool

    public init(captureSystemAudio: Bool = false, captureMicrophone: Bool = false) {
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
    }
}

/// 选区 / 贴图标注交互的最终结果：取消，或返回可直接复制的截图。
public enum SelectionOutcome: Sendable {
    /// 用户按 Esc、点击「取消」或选区无效。
    case canceled
    /// 确认后得到的最终图像（已含标注，若有）。
    case selected(CapturedImage)
    /// 用户将截图保存为本地 JPEG 文件。
    case saved(CapturedImage)
    /// 用户选择暂存已渲染图片。
    case staged(CapturedImage)
    /// 用户选择贴图：最终图像 + 选区全局坐标（AppKit，用于原地弹出贴图；
    /// 贴图标注复用模式下为图片在屏幕上的居中展示区域）。
    case pinned(CapturedImage, CGRect)
    /// 用户确认开始短录屏：遮罩已撤下，由上层启动录制服务。
    case record(RecordingRequest)
    /// 最终图像无法渲染，不能交付未标注原图。
    case failed(String)
}

/// 截图相关错误。notAuthorized 附带系统设置恢复路径文案。
public enum ScreenCaptureError: Error, LocalizedError {
    /// 未获得屏幕录制权限。
    case notAuthorized
    /// 用户主动取消。
    case canceled
    /// 底层捕获失败，携带原因。
    case captureFailed(String)
    /// 选区无效（空矩形或不与任何屏幕相交）。
    case invalidSelection

    public var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "未获得「屏幕录制」权限。请打开 系统设置 > 隐私与安全性 > 屏幕录制，勾选 OneBox 后重启应用，再重新截图。"
        case .canceled:
            return "截图已取消。"
        case .captureFailed(let reason):
            return "截图失败：\(reason)"
        case .invalidSelection:
            return "选区无效，请重新框选。"
        }
    }
}
