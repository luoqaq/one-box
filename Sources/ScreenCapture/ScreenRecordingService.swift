import Foundation
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// 录制会话状态机：idle → starting → recording → finishing → idle。
public enum RecordingState: String, Equatable, Sendable {
    case idle
    case starting
    case recording
    case finishing

    /// 合法流转：不允许跳态（如 idle 直接 finishing）与逆向回退。
    public func canTransition(to next: RecordingState) -> Bool {
        switch (self, next) {
        case (.idle, .starting),
             (.starting, .recording),
             (.starting, .idle),
             (.recording, .finishing),
             (.finishing, .idle):
            return true
        default:
            return false
        }
    }
}

/// 一次录制完成后的产物（临时文件，入库时由 RecordingStore 原子移走）。
public struct RecordingResult: Sendable {
    public var fileURL: URL
    public var durationSeconds: Double
    public var width: Int
    public var height: Int
    public var hasSystemAudio: Bool
    public var hasMicrophone: Bool

    public init(
        fileURL: URL,
        durationSeconds: Double,
        width: Int,
        height: Int,
        hasSystemAudio: Bool,
        hasMicrophone: Bool
    ) {
        self.fileURL = fileURL
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.hasSystemAudio = hasSystemAudio
        self.hasMicrophone = hasMicrophone
    }
}

/// 麦克风权限辅助（Info.plist 需含 NSMicrophoneUsageDescription，打包脚本已注入）。
public enum MicrophonePermission {
    public static var isAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static var isDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    /// 触发系统授权弹窗；已决定过则直接返回当前状态。
    public static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public static var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
    }
}

/// 短录屏引擎：SCStream + SCRecordingOutput 直出 SDR H.264 MP4。
/// 只有收到 recordingOutputDidFinishRecording 后才确认文件完整可读并交付上层。
@MainActor
public final class ScreenRecordingService: NSObject {
    public private(set) var state: RecordingState = .idle
    public var onStateChange: ((RecordingState) -> Void)?

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var tempURL: URL?
    private var plan: RecordingPlan?
    private var effectiveSystemAudio = false
    private var effectiveMicrophone = false
    private var startedAt: Date?
    /// 跨线程一次性交付录制完成结果（delegate 回调队列不确定）。
    private let finishBox = FinishBox()

    public override init() {}

    // MARK: - 开始录制

    /// 按请求启动录制；返回实际生效的录制计划（含降级后的音频开关）。
    @discardableResult
    public func start(
        request: RecordingRequest,
        excludingWindowIDs: [CGWindowID]
    ) async throws -> RecordingPlan {
        guard state == .idle else {
            throw ScreenCaptureError.captureFailed("已有录制会话进行中")
        }
        let screens = Self.currentRecordingScreens()
        guard let plan = RecordingPlanner.plan(request: request, screens: screens.map(\.screen)) else {
            throw ScreenCaptureError.invalidSelection
        }
        let displayID = screens[plan.screenIndex].displayID

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.captureFailed("找不到目标显示器（可能已断开）")
        }
        let matchedIDs = Set(ScreenCaptureExclusion.resolveWindowIDs(
            requested: excludingWindowIDs,
            available: content.windows.map(\.windowID)
        ))
        let excluded = content.windows.filter { matchedIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)

        // 麦克风只有已授权才真正开启；拒绝/受限时温和降级，不阻塞画面与系统声。
        let microphone = request.captureMicrophone && MicrophonePermission.isAuthorized
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = plan.sourceRect
        configuration.width = plan.outputWidth
        configuration.height = plan.outputHeight
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.showsCursor = true
        configuration.capturesAudio = request.captureSystemAudio
        configuration.captureMicrophone = microphone

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneBox-Recording-\(UUID().uuidString).mp4")
        let outputConfiguration = SCRecordingOutputConfiguration()
        outputConfiguration.outputURL = tempURL
        outputConfiguration.outputFileType = .mp4
        outputConfiguration.videoCodecType = .h264

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        let output = SCRecordingOutput(configuration: outputConfiguration, delegate: self)
        try stream.addRecordingOutput(output)

        self.stream = stream
        self.recordingOutput = output
        self.tempURL = tempURL
        self.plan = plan
        self.effectiveSystemAudio = request.captureSystemAudio
        self.effectiveMicrophone = microphone
        finishBox.reset()

        transition(to: .starting)
        do {
            try await stream.startCapture()
        } catch {
            cleanupSession(deleteFile: true)
            transition(to: .idle)
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }
        startedAt = Date()
        transition(to: .recording)
        return plan
    }

    // MARK: - 停止并交付

    /// 停止录制并等待文件落盘完成；成功后返回可交付的结果。
    public func stop() async throws -> RecordingResult {
        guard state == .recording, let stream else {
            throw ScreenCaptureError.captureFailed("当前没有进行中的录制")
        }
        transition(to: .finishing)
        let duration = await waitForFinish(stream: stream)
        switch duration {
        case .success(let output):
            guard let tempURL, Self.isReadableFile(tempURL) else {
                cleanupSession(deleteFile: true)
                transition(to: .idle)
                throw ScreenCaptureError.captureFailed("录制文件未生成或不可读")
            }
            let seconds = Self.resolvedDuration(output: output, startedAt: startedAt)
            let result = RecordingResult(
                fileURL: tempURL,
                durationSeconds: seconds,
                width: plan?.outputWidth ?? 0,
                height: plan?.outputHeight ?? 0,
                hasSystemAudio: effectiveSystemAudio,
                hasMicrophone: effectiveMicrophone
            )
            cleanupSession(deleteFile: false)
            transition(to: .idle)
            return result
        case .failure(let error):
            cleanupSession(deleteFile: true)
            transition(to: .idle)
            throw error
        }
    }

    /// 放弃录制：停止并删除临时文件，不入库、不交付。
    public func discard() async {
        guard state == .recording || state == .finishing || state == .starting, let stream else {
            cleanupSession(deleteFile: true)
            if state != .idle { transition(to: .idle) }
            return
        }
        if state == .recording { transition(to: .finishing) }
        _ = await waitForFinish(stream: stream)
        cleanupSession(deleteFile: true)
        transition(to: .idle)
    }

    // MARK: - 完成等待（delegate 驱动 + 超时兜底）

    private func waitForFinish(stream: SCStream) async -> Result<SCRecordingOutput, Error> {
        async let stopError: Error? = {
            do {
                try await stream.stopCapture()
                return nil
            } catch {
                return error
            }
        }()
        let outcome = await finishBox.wait(timeout: 15)
        _ = await stopError
        switch outcome {
        case .success:
            guard let output = recordingOutput else {
                return .failure(ScreenCaptureError.captureFailed("录制输出已释放"))
            }
            return .success(output)
        case .failure(let error):
            return .failure(error)
        }
    }

    // MARK: - 清理

    private func cleanupSession(deleteFile: Bool) {
        if deleteFile, let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        stream = nil
        recordingOutput = nil
        tempURL = nil
        plan = nil
        startedAt = nil
        effectiveSystemAudio = false
        effectiveMicrophone = false
    }

    private func transition(to next: RecordingState) {
        guard state != next else { return }
        state = next
        onStateChange?(next)
    }

    private static func isReadableFile(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size > 0
    }

    private static func resolvedDuration(output: SCRecordingOutput, startedAt: Date?) -> Double {
        let recorded = output.recordedDuration.seconds
        if recorded.isFinite, recorded > 0 { return recorded }
        if let startedAt { return max(0, Date().timeIntervalSince(startedAt)) }
        return 0
    }

    private struct ScreenEntry {
        var screen: RecordingScreen
        var displayID: CGDirectDisplayID
    }

    private static func currentRecordingScreens() -> [ScreenEntry] {
        NSScreen.screens.map { screen in
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value ?? 0
            return ScreenEntry(
                screen: RecordingScreen(frame: screen.frame, scale: screen.backingScaleFactor),
                displayID: CGDirectDisplayID(displayID)
            )
        }
    }
}

// MARK: - SCRecordingOutputDelegate / SCStreamDelegate

extension ScreenRecordingService: SCRecordingOutputDelegate {
    nonisolated public func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        finishBox.resume(with: .success(()))
    }

    nonisolated public func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        finishBox.resume(with: .failure(ScreenCaptureError.captureFailed(error.localizedDescription)))
    }
}

extension ScreenRecordingService: SCStreamDelegate {
    nonisolated public func stream(_ stream: SCStream, didStopWithError error: Error) {
        // 显示器断开、权限被收回等：让等待中的 stop/discard 立刻失败返回，不遗留半成品。
        finishBox.resume(with: .failure(ScreenCaptureError.captureFailed(error.localizedDescription)))
    }
}

/// 录制完成信号的一次性传递盒：delegate 回调线程不定，用锁保证只交付一次。
private final class FinishBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<Void, Error>, Never>?
    private var settled: Result<Void, Error>?

    func reset() {
        lock.lock()
        continuation = nil
        settled = nil
        lock.unlock()
    }

    func resume(with result: Result<Void, Error>) {
        lock.lock()
        if settled == nil { settled = result }
        let pending = continuation
        continuation = nil
        let value = settled
        lock.unlock()
        if let pending, let value { pending.resume(returning: value) }
    }

    func wait(timeout: TimeInterval) async -> Result<Void, Error> {
        await withCheckedContinuation { cont in
            lock.lock()
            if let settled {
                lock.unlock()
                cont.resume(returning: settled)
                return
            }
            continuation = cont
            lock.unlock()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.resume(with: .failure(ScreenCaptureError.captureFailed("等待录制完成超时")))
            }
        }
    }
}
