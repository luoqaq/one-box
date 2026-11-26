import Foundation
import Testing
import CoreGraphics
@testable import ScreenCapture

/// 录屏规划纯逻辑：坐标翻转、偶数像素对齐、跨屏裁剪与状态机流转。
@Suite
struct RecordingPlannerTests {

    private let mainScreen = RecordingScreen(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)

    private func request(_ rect: CGRect, scope: RecordingScope = .selection) -> RecordingRequest {
        RecordingRequest(scope: scope, selectionRect: rect, captureSystemAudio: false, captureMicrophone: false)
    }

    // MARK: - 坐标翻转（AppKit 全局 y 向上 → 显示器本地左上原点 y 向下）

    @Test("选区转换为显示器本地左上原点坐标")
    func sourceRectYFlip() {
        // 全局 (100, 500, 400, 300)，maxY = 800；本地 y = 900 - 800 = 100
        let plan = RecordingPlanner.plan(request: request(CGRect(x: 100, y: 500, width: 400, height: 300)), screens: [mainScreen])
        #expect(plan != nil)
        #expect(plan!.sourceRect == CGRect(x: 100, y: 100, width: 400, height: 300))
        #expect(plan!.outputWidth == 800)
        #expect(plan!.outputHeight == 600)
        #expect(!plan!.clampedToSingleScreen)
    }

    @Test("副屏在主屏上方（origin.y 偏移）时翻转仍正确")
    func sourceRectSecondaryScreenAbove() {
        let secondary = RecordingScreen(frame: CGRect(x: 0, y: 900, width: 1440, height: 900), scale: 1)
        // 全局 (100, 1000, 200, 100)，maxY = 1100；本地 y = 900 - (1100 - 900) = 700
        let plan = RecordingPlanner.plan(request: request(CGRect(x: 100, y: 1000, width: 200, height: 100)), screens: [mainScreen, secondary])
        #expect(plan != nil)
        #expect(plan!.screenIndex == 1)
        #expect(plan!.sourceRect == CGRect(x: 100, y: 700, width: 200, height: 100))
    }

    @Test("全屏录屏覆盖整块显示器")
    func fullscreenPlan() {
        let plan = RecordingPlanner.plan(
            request: request(mainScreen.frame, scope: .fullscreen),
            screens: [mainScreen]
        )
        #expect(plan != nil)
        #expect(plan!.sourceRect == CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(plan!.outputWidth == 2880)
        #expect(plan!.outputHeight == 1800)
        #expect(!plan!.clampedToSingleScreen)
    }

    // MARK: - 偶数像素对齐（H.264 要求）

    @Test("奇数像素向下对齐为偶数")
    func evenAlignment() {
        // 1x 屏：101 × 51 pt → 101 / 51 px → 100 / 50
        let screen = RecordingScreen(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 1)
        let plan = RecordingPlanner.plan(request: request(CGRect(x: 0, y: 0, width: 101, height: 51)), screens: [screen])
        #expect(plan!.outputWidth == 100)
        #expect(plan!.outputHeight == 50)
    }

    @Test("Retina 下出现半像素时同样取偶")
    func evenAlignmentRetina() {
        // 33.5pt × 2 = 67px → 66
        let plan = RecordingPlanner.plan(request: request(CGRect(x: 0, y: 0, width: 33.5, height: 20)), screens: [mainScreen])
        #expect(plan!.outputWidth == 66)
        #expect(plan!.outputHeight == 40)
    }

    @Test("输出至少 2px 且不超过屏幕实际像素")
    func outputBounds() {
        #expect(RecordingPlanner.evenPixelLength(0.4, scale: 2) == 2)
        let plan = RecordingPlanner.plan(request: request(mainScreen.frame), screens: [mainScreen])
        #expect(plan!.outputWidth <= 2880)
        #expect(plan!.outputHeight <= 1800)
    }

    // MARK: - 跨屏选区

    @Test("跨屏选区裁剪到中心所在屏并标记")
    func crossScreenClamp() {
        let right = RecordingScreen(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), scale: 2)
        // 选区横跨两屏，中心 (1510, 450) 落在右屏
        let plan = RecordingPlanner.plan(
            request: request(CGRect(x: 1340, y: 300, width: 340, height: 300)),
            screens: [mainScreen, right]
        )
        #expect(plan != nil)
        #expect(plan!.screenIndex == 1)
        #expect(plan!.clampedToSingleScreen)
        // 裁剪后：x 1440...1680（右屏本地 0...240），y 全局 300...600 → 本地 y = 1080 - 600 = 480
        #expect(plan!.sourceRect == CGRect(x: 0, y: 480, width: 240, height: 300))
    }

    @Test("中心所在屏判定优先于数组顺序")
    func centerScreenWins() {
        let right = RecordingScreen(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), scale: 2)
        let plan = RecordingPlanner.plan(
            request: request(CGRect(x: 1500, y: 100, width: 200, height: 200)),
            screens: [mainScreen, right]
        )
        #expect(plan!.screenIndex == 1)
    }

    // MARK: - 无效输入

    @Test("无屏幕或空选区返回 nil")
    func invalidInput() {
        #expect(RecordingPlanner.plan(request: request(CGRect(x: 0, y: 0, width: 100, height: 100)), screens: []) == nil)
        #expect(RecordingPlanner.plan(request: request(CGRect(x: 0, y: 0, width: 0, height: 100)), screens: [mainScreen]) == nil)
    }

    // MARK: - 音频标签

    @Test("音频标签组合")
    func audioLabelCombinations() {
        #expect(RecordingPlanner.audioLabels(system: false, microphone: false) == ["静音"])
        #expect(RecordingPlanner.audioLabels(system: true, microphone: false) == ["系统声"])
        #expect(RecordingPlanner.audioLabels(system: false, microphone: true) == ["麦克风"])
        #expect(RecordingPlanner.audioLabels(system: true, microphone: true) == ["系统声", "麦克风"])
    }

    // MARK: - 状态机

    @Test("录制状态机只允许顺序流转")
    func stateMachineTransitions() {
        #expect(RecordingState.idle.canTransition(to: .starting))
        #expect(RecordingState.starting.canTransition(to: .recording))
        #expect(RecordingState.starting.canTransition(to: .idle))
        #expect(RecordingState.recording.canTransition(to: .finishing))
        #expect(RecordingState.finishing.canTransition(to: .idle))

        #expect(!RecordingState.idle.canTransition(to: .recording))
        #expect(!RecordingState.idle.canTransition(to: .finishing))
        #expect(!RecordingState.recording.canTransition(to: .idle))
        #expect(!RecordingState.finishing.canTransition(to: .recording))
        #expect(!RecordingState.recording.canTransition(to: .starting))
    }
}
