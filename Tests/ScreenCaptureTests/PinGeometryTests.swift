import Testing
import CoreGraphics
@testable import ScreenCapture

/// 贴图等比缩放 / 移动夹取 / 热区命中、录屏范围切换、弹层翻转的纯逻辑测试。
@Suite
struct PinGeometryTests {

    private let frame = CGRect(x: 100, y: 100, width: 400, height: 200) // aspect 2:1

    // MARK: - resize：边

    @Test func resizeEastKeepsLeftEdgeAndVerticalCenter() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .e, translation: CGVector(dx: 100, dy: 0))
        #expect(result.width == 500)
        #expect(result.height == 250)
        #expect(result.minX == frame.minX)                       // 对侧（左边）锚定
        #expect(result.midY == frame.midY)                       // 垂直居中不跳动
    }

    @Test func resizeWestKeepsRightEdge() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .w, translation: CGVector(dx: -100, dy: 0))
        #expect(result.width == 500)
        #expect(result.maxX == frame.maxX)
        #expect(result.midY == frame.midY)
    }

    /// AppKit y 轴向上：拖底边向下（dy 为负）放大，顶边锚定。
    @Test func resizeSouthAnchorsTopEdge() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .s, translation: CGVector(dx: 0, dy: -50))
        #expect(result.height == 250)
        #expect(result.width == 500)
        #expect(result.maxY == frame.maxY)
        #expect(result.midX == frame.midX)
    }

    @Test func resizeNorthAnchorsBottomEdge() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .n, translation: CGVector(dx: 0, dy: 50))
        #expect(result.height == 250)
        #expect(result.minY == frame.minY)
        #expect(result.midX == frame.midX)
    }

    // MARK: - resize：角

    @Test func resizeSouthEastAnchorsTopLeft() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .se, translation: CGVector(dx: 100, dy: -50))
        #expect(result.minX == frame.minX)
        #expect(result.maxY == frame.maxY)
        #expect(abs(result.width / result.height - 2) < 0.001)
    }

    @Test func resizeNorthWestAnchorsBottomRight() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .nw, translation: CGVector(dx: -100, dy: 50))
        #expect(result.maxX == frame.maxX)
        #expect(result.minY == frame.minY)
        #expect(abs(result.width / result.height - 2) < 0.001)
    }

    /// 角拖拽横向/纵向增量冲突时取变化更大者，避免抖动。
    @Test func resizeCornerPrefersDominantAxis() {
        let byWidth = PinGeometry.resize(frame: frame, aspect: 2, handle: .se, translation: CGVector(dx: 200, dy: -10))
        #expect(byWidth.width == 600) // dx 主导：400 + 200
        let byHeight = PinGeometry.resize(frame: frame, aspect: 2, handle: .se, translation: CGVector(dx: 10, dy: -150))
        #expect(byHeight.height == 350) // dy 主导：(200 + 150)
        #expect(byHeight.width == 700)
    }

    // MARK: - resize：夹取

    @Test func resizeClampsToMinimumWidth() {
        let result = PinGeometry.resize(frame: frame, aspect: 2, handle: .e, translation: CGVector(dx: -1000, dy: 0))
        #expect(result.width == PinGeometry.minimumWidth)
        #expect(result.height == PinGeometry.minimumWidth / 2)
    }

    @Test func resizeClampsToMaximumWidth() {
        let result = PinGeometry.resize(
            frame: frame, aspect: 2, handle: .e,
            translation: CGVector(dx: 99999, dy: 0),
            maxWidth: 800
        )
        #expect(result.width == 800)
        #expect(result.minX == frame.minX) // 夹取后锚定关系仍成立
    }

    @Test func resizeKeepsAspectForAllHandles() {
        for handle in PinResizeHandle.allCases {
            let result = PinGeometry.resize(frame: frame, aspect: 2, handle: handle, translation: CGVector(dx: 60, dy: 30))
            #expect(abs(result.width / result.height - 2) < 0.001, "\(handle) 未保持等比")
        }
    }

    // MARK: - handle 命中

    @Test func handleHitTestCornersAndEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 150)
        #expect(PinGeometry.handle(at: CGPoint(x: 2, y: 148), in: bounds) == .nw)
        #expect(PinGeometry.handle(at: CGPoint(x: 298, y: 148), in: bounds) == .ne)
        #expect(PinGeometry.handle(at: CGPoint(x: 2, y: 2), in: bounds) == .sw)
        #expect(PinGeometry.handle(at: CGPoint(x: 298, y: 2), in: bounds) == .se)
        #expect(PinGeometry.handle(at: CGPoint(x: 150, y: 148), in: bounds) == .n)
        #expect(PinGeometry.handle(at: CGPoint(x: 150, y: 2), in: bounds) == .s)
        #expect(PinGeometry.handle(at: CGPoint(x: 2, y: 75), in: bounds) == .w)
        #expect(PinGeometry.handle(at: CGPoint(x: 298, y: 75), in: bounds) == .e)
        #expect(PinGeometry.handle(at: CGPoint(x: 150, y: 75), in: bounds) == nil)
    }

    // MARK: - clampedOrigin

    @Test func clampedOriginKeepsFrameInsideVisible() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let outside = CGRect(x: 950, y: -50, width: 200, height: 100)
        let origin = PinGeometry.clampedOrigin(for: outside, in: visible, margin: 6)
        #expect(origin.x == CGFloat(794)) // 1000 - 200 - 6
        #expect(origin.y == CGFloat(6))
    }

    // MARK: - RecordingScope

    @Test func recordingScopeToggle() {
        var scope = RecordingScope.selection
        scope.toggle()
        #expect(scope == .fullscreen)
        scope.toggle()
        #expect(scope == .selection)
    }

    @Test func recordingScopeKeyMapping() {
        #expect(RecordingScope.keyAction(forKey: "f") == .toggle)
        #expect(RecordingScope.keyAction(forKey: "F") == .toggle)
        #expect(RecordingScope.keyAction(forKey: "r") == .select(.selection))
        #expect(RecordingScope.keyAction(forKey: "x") == nil)
    }

    @Test func fullscreenFramePicksScreenContainingSelectionCenter() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1920, height: 1080),
            CGRect(x: 1920, y: 0, width: 2560, height: 1440),
        ]
        let selection = CGRect(x: 2000, y: 100, width: 400, height: 300)
        #expect(RecordingScope.fullscreenFrame(forSelection: selection, screens: screens) == screens[1])
        #expect(RecordingScope.fullscreenFrame(forSelection: nil, screens: screens) == screens[0])
        #expect(RecordingScope.fullscreenFrame(forSelection: selection, screens: []) == nil)
    }

    // MARK: - DockPopoverLayout

    @Test func popoverOpensBelowAnchorByDefault() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 400, y: 500, width: 30, height: 26)
        let frame = DockPopoverLayout.popoverFrame(anchor: anchor, size: CGSize(width: 200, height: 120), screen: screen)
        #expect(frame.maxY == anchor.minY - 8) // 下方展开
        #expect(frame.minX == anchor.minX)
    }

    /// 选区贴近屏幕底部（dock 也随之靠底）时，弹层自动向上展开且不出屏。
    @Test func popoverFlipsAboveWhenNearScreenBottom() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 400, y: 40, width: 30, height: 26)
        let frame = DockPopoverLayout.popoverFrame(anchor: anchor, size: CGSize(width: 200, height: 120), screen: screen)
        #expect(frame.minY == anchor.maxY + 8)
        #expect(frame.maxY <= screen.maxY - 6)
    }

    @Test func popoverClampsHorizontallyIntoScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 1380, y: 500, width: 30, height: 26)
        let frame = DockPopoverLayout.popoverFrame(anchor: anchor, size: CGSize(width: 200, height: 120), screen: screen)
        #expect(frame.maxX <= screen.maxX - 6)
        #expect(frame.minX >= screen.minX + 6)
    }
}
