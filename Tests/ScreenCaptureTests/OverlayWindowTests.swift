import AppKit
import Testing
@testable import ScreenCapture

/// 截屏遮罩窗口必须能盖在其他 App 的全屏 Space 上（双屏时尤其关键）。
/// Apple DTS：用 NSPanel + nonactivatingPanel，并配 canJoinAllSpaces / fullScreenAuxiliary；
/// 普通 NSWindow 即便设了同样 flag，也会被钉在桌面 Space，或 activate 时把全屏 Space 切走。
@Suite
@MainActor
struct OverlayWindowTests {

    @Test func windowTargetUsesAppKitCoordinatesOnSecondaryDisplay() {
        let quartz = CGRect(x: -900, y: -420, width: 600, height: 320)
        let frame = WindowCaptureTarget.appKitFrame(from: quartz, primaryTop: 1_000)
        #expect(frame == CGRect(x: -900, y: 1_100, width: 600, height: 320))
    }

    @Test func windowClickAllowsMouseJitterWithoutTurningShortDragsIntoClicks() {
        let start = CGPoint(x: 100, y: 100)
        #expect(WindowCaptureTarget.isClick(from: start, to: CGPoint(x: 102, y: 103)))
        #expect(!WindowCaptureTarget.isClick(from: start, to: CGPoint(x: 100, y: 110)))
    }

    @Test func onlyVisibleToolbarRisesAboveDockAndStaysBelowMenus() {
        let panel = OverlayWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 720))
        #expect(!panel.isVisible)
        #expect(panel.level == .floating)
        panel.updateToolbarLevel(visible: true)
        #expect(panel.level.rawValue > Int(CGWindowLevelForKey(.dockWindow)))
        #expect(panel.level.rawValue < Int(CGWindowLevelForKey(.mainMenuWindow)))
        #expect(!panel.ignoresMouseEvents)
        panel.updateToolbarLevel(visible: false)
        #expect(panel.level == .floating)
    }

    @Test func toolbarFitsVisibleScreenForBottomLeftRightAndAutoHiddenDock() throws {
        let screen = CGRect(x: -1512, y: 180, width: 1512, height: 982)
        let bounds = screen.divided(atDistance: 33, from: .maxYEdge).remainder
        let panel = OverlayWindow(contentRect: screen)
        let host = try #require(panel.contentView)
        let controller = SelectionOverlayController()
        let toolbar = AnnotateToolDock(target: controller, selectedToolTag: 2, selectedColorIndex: 0,
                                       selectedStrokeTag: 1, recordingEnabled: true)
        host.addSubview(toolbar)
        panel.updateToolbarLevel(visible: true)
        toolbar.setOCR(active: true, status: nil, canCopy: true)
        let size = toolbar.fittingSize
        let button = try #require(toolbar.arrangedSubviews.first { $0 is OCRCopyButton })
        #expect(!panel.isVisible)
        for visible in [bounds.divided(atDistance: 90, from: .minYEdge).remainder,
                        bounds.divided(atDistance: 92, from: .minXEdge).remainder,
                        bounds.divided(atDistance: 92, from: .maxXEdge).remainder, bounds] {
            for fullscreen in [true, false] {
                for selection in [screen, CGRect(x: screen.minX, y: screen.minY, width: 140, height: 100),
                                  CGRect(x: -150, y: screen.minY + 60, width: 150, height: 200)] {
                    let bar = DockPopoverLayout.toolbarFrame(selection: selection, size: size,
                                                              visible: visible, fullscreen: fullscreen)
                    #expect(visible.insetBy(dx: 6, dy: 6).contains(bar))
                    #expect(bar.size == size)
                    toolbar.frame = bar.offsetBy(dx: -screen.minX, dy: -screen.minY)
                    toolbar.layoutSubtreeIfNeeded()
                    let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
                    #expect(host.hitTest(point) === button)
                    let popup = DockPopoverLayout.popoverFrame(anchor: bar, size: CGSize(width: 240, height: 156), screen: visible)
                    #expect(visible.contains(popup))
                }
            }
        }
    }

    @Test func overlayWindowIsNonactivatingPanelForFullscreenSpaces() {
        let window = OverlayWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        defer { window.close() }

        // 静态类型即 NSPanel；再断言运行时关键能力，防止回退成 NSWindow。
        let panel: NSPanel = window
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.hidesOnDeactivate == false)
    }
}
