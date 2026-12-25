import Foundation
import CoreGraphics

/// 贴图四边/四角缩放的热区方位。坐标系为 AppKit 全局（y 轴向上），n 为 maxY 一侧。
public enum PinResizeHandle: String, CaseIterable, Sendable {
    case n, s, e, w, nw, ne, sw, se

    public var isCorner: Bool {
        switch self {
        case .nw, .ne, .sw, .se: return true
        case .n, .s, .e, .w: return false
        }
    }
}

/// 屏幕贴图的纯几何计算：等比缩放（锚定对边/对角）、移动夹取、热区命中。
/// 全部无副作用，供 AppTarget 贴图浮窗与单测复用。
public enum PinGeometry {

    /// 贴图最小边宽（point）。
    public static let minimumWidth: CGFloat = 120
    /// 贴图默认最大宽度（point）；调用方可再按屏幕可见区收紧。
    public static let maximumWidth: CGFloat = 3200

    /// 以 `aspect = width / height` 等比缩放。
    ///
    /// - 拖 e/w：对侧边锚定，垂直方向居中补偿；
    /// - 拖 n/s：对侧边锚定，水平方向居中补偿；
    /// - 拖角：对角逐点锚定，横向与纵向增量取变化更大者，避免跳动。
    public static func resize(
        frame: CGRect,
        aspect: CGFloat,
        handle: PinResizeHandle,
        translation: CGVector,
        minWidth: CGFloat = minimumWidth,
        maxWidth: CGFloat = maximumWidth
    ) -> CGRect {
        let safeAspect = aspect > 0 ? aspect : 1
        var newWidth = frame.width

        switch handle {
        case .e:
            newWidth = frame.width + translation.dx
        case .w:
            newWidth = frame.width - translation.dx
        case .s:
            newWidth = (frame.height - translation.dy) * safeAspect
        case .n:
            newWidth = (frame.height + translation.dy) * safeAspect
        case .se, .sw:
            let byWidth = handle == .se ? frame.width + translation.dx : frame.width - translation.dx
            let byHeight = (frame.height - translation.dy) * safeAspect
            newWidth = abs(byHeight - frame.width) > abs(byWidth - frame.width) ? byHeight : byWidth
        case .ne, .nw:
            let byWidth = handle == .ne ? frame.width + translation.dx : frame.width - translation.dx
            let byHeight = (frame.height + translation.dy) * safeAspect
            newWidth = abs(byHeight - frame.width) > abs(byWidth - frame.width) ? byHeight : byWidth
        }

        newWidth = min(max(newWidth, minWidth), maxWidth)
        let newHeight = newWidth / safeAspect

        var origin = frame.origin
        switch handle {
        case .e:
            origin.y = frame.midY - newHeight / 2
        case .w:
            origin.x = frame.maxX - newWidth
            origin.y = frame.midY - newHeight / 2
        case .n:
            origin.x = frame.midX - newWidth / 2
        case .s:
            origin.x = frame.midX - newWidth / 2
            origin.y = frame.maxY - newHeight
        case .ne:
            origin.y = frame.minY
        case .nw:
            origin.x = frame.maxX - newWidth
            origin.y = frame.minY
        case .se:
            origin.y = frame.maxY - newHeight
        case .sw:
            origin.x = frame.maxX - newWidth
            origin.y = frame.maxY - newHeight
        }
        return CGRect(origin: origin, size: CGSize(width: newWidth, height: newHeight))
    }

    /// 视图本地坐标命中缩放热区：四角优先于四边，热区向内容内侧取。
    public static func handle(
        at point: CGPoint,
        in bounds: CGRect,
        edge: CGFloat = 6,
        corner: CGFloat = 14
    ) -> PinResizeHandle? {
        guard bounds.insetBy(dx: -corner, dy: -corner).contains(point) else { return nil }
        let nearLeft = point.x <= bounds.minX + corner
        let nearRight = point.x >= bounds.maxX - corner
        let nearTop = point.y >= bounds.maxY - corner
        let nearBottom = point.y <= bounds.minY + corner
        if nearTop, nearLeft { return .nw }
        if nearTop, nearRight { return .ne }
        if nearBottom, nearLeft { return .sw }
        if nearBottom, nearRight { return .se }

        let withinX = point.x >= bounds.minX + corner && point.x <= bounds.maxX - corner
        let withinY = point.y >= bounds.minY + corner && point.y <= bounds.maxY - corner
        if withinX, point.y >= bounds.maxY - edge { return .n }
        if withinX, point.y <= bounds.minY + edge { return .s }
        if withinY, point.x <= bounds.minX + edge { return .w }
        if withinY, point.x >= bounds.maxX - edge { return .e }
        return nil
    }

    /// 拖动移动时把 frame 夹进可见区域，允许贴边但不出屏。
    public static func clampedOrigin(for frame: CGRect, in visible: CGRect, margin: CGFloat = 6) -> CGPoint {
        let maxX = visible.maxX - frame.width - margin
        let maxY = visible.maxY - frame.height - margin
        return CGPoint(
            x: min(max(frame.minX, visible.minX + margin), max(visible.minX + margin, maxX)),
            y: min(max(frame.minY, visible.minY + margin), max(visible.minY + margin, maxY))
        )
    }
}

/// 短录屏范围：当前选区或整屏。录制能力未接入前先收口范围切换与 UI 状态。
public enum RecordingScope: String, CaseIterable, Sendable {
    case selection
    case fullscreen

    public var title: String {
        switch self {
        case .selection: return "当前选区"
        case .fullscreen: return "全屏"
        }
    }

    public mutating func toggle() {
        self = self == .selection ? .fullscreen : .selection
    }

    /// 遮罩内快捷键：F 在选区/全屏间切换，R 回到选区。
    public static func keyAction(forKey characters: String) -> KeyAction? {
        switch characters.lowercased() {
        case "f": return .toggle
        case "r": return .select(.selection)
        default: return nil
        }
    }

    public enum KeyAction: Equatable, Sendable {
        case toggle
        case select(RecordingScope)
    }

    /// 全屏预览选区：取当前选区中心所在显示器的整屏 frame；无选区时退到第一块屏。
    public static func fullscreenFrame(forSelection selection: CGRect?, screens: [CGRect]) -> CGRect? {
        guard !screens.isEmpty else { return nil }
        guard let selection else { return screens[0] }
        let center = CGPoint(x: selection.midX, y: selection.midY)
        return screens.first { $0.contains(center) } ?? screens[0]
    }
}

/// 工具栏及二层弹层在当前显示器的可用区域内落位。
public enum DockPopoverLayout {
    static func toolbarFrame(selection: CGRect, size: CGSize, visible: CGRect, fullscreen: Bool) -> CGRect {
        let safe = visible.insetBy(dx: 6, dy: 6)
        let x = fullscreen ? selection.midX - size.width / 2 : selection.maxX - size.width
        var y = fullscreen ? selection.minY + 16 : selection.minY - 10 - size.height
        if !fullscreen && y < safe.minY {
            let above = selection.maxY + 10
            y = above + size.height <= safe.maxY ? above : selection.minY + 10
        }
        return CGRect(x: max(safe.minX, min(x, safe.maxX - size.width)),
                      y: max(safe.minY, min(y, safe.maxY - size.height)),
                      width: size.width, height: size.height)
    }

    public static func popoverFrame(
        anchor: CGRect,
        size: CGSize,
        screen: CGRect,
        gap: CGFloat = 8,
        margin: CGFloat = 6
    ) -> CGRect {
        var origin = CGPoint(x: anchor.minX, y: anchor.minY - gap - size.height)
        if origin.y < screen.minY + margin {
            let above = anchor.maxY + gap
            if above + size.height <= screen.maxY - margin {
                origin.y = above
            } else {
                origin.y = max(screen.minY + margin, screen.maxY - margin - size.height)
            }
        }
        origin.x = min(max(origin.x, screen.minX + margin), max(screen.minX + margin, screen.maxX - margin - size.width))
        return CGRect(origin: origin, size: size)
    }
}
