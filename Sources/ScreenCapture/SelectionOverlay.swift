import AppKit
import Annotation
import AVFoundation
import VisionKit
import ClipboardHistory
import UniformTypeIdentifiers

/// 选区 / 贴图标注遮罩的内部结果。
enum OverlayCompletion {
    case canceled
    case confirmed(CapturedImage)
    case saved(CapturedImage)
    case staged(CapturedImage)
    case pinned(CapturedImage, CGRect)
    case record(RecordingRequest)
    case failed(String)
}

@MainActor
final class OCRCopyButton: NSButton {
    private var restore: Task<Void, Never>?
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    func copyAll(_ text: String, write: (String) -> Bool) {
        resetFeedback()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, write(text) else { return }
        show("已复制 ✓", color: .systemMint)
        restore = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            self?.resetFeedback()
        }
    }

    func resetFeedback() {
        restore?.cancel()
        restore = nil
        show("复制全部文字", color: .white)
    }

    private func show(_ text: String, color: NSColor) {
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color])
    }
}

/// 全屏选区 + 贴图标注控制器（支持全屏定格后选区调整与标注双套操作并行）。
@MainActor
final class SelectionOverlayController: NSObject, NSTextFieldDelegate {

    nonisolated static let minimumSelectionSize: CGFloat = 24

    private static var current: SelectionOverlayController?

    private enum Mode {
        case live(snapshots: [ScreenSnapshot], crop: @MainActor (CGRect) throws -> CapturedImage)
        case annotateOnly(CapturedImage)
    }

    private enum AnnotateTool: Int, CaseIterable {
        case text = 1
        case rectangle
        case line
        case arrow
        case mosaic

        var title: String {
            switch self {
            case .text: return "文字"
            case .rectangle: return "方框"
            case .line: return "直线"
            case .arrow: return "箭头"
            case .mosaic: return "打码"
            }
        }
    }

    /// 笔触/马赛克粗细档位（视图 point；导出时再按图像密度换算像素）。
    enum StrokePreset: Int, CaseIterable {
        case fine = 1
        case medium
        case thick

        var lineWidth: CGFloat {
            switch self {
            case .fine: return 2.5
            case .medium: return 4
            case .thick: return 6.5
            }
        }

        /// 马赛克块边长（视图 point）。
        var mosaicBlockPoints: CGFloat {
            switch self {
            case .fine: return 6
            case .medium: return 12
            case .thick: return 22
            }
        }

        var tip: String {
            switch self {
            case .fine: return "细"
            case .medium: return "中"
            case .thick: return "粗"
            }
        }
    }

    /// 全局 AppKit point 坐标下的标注，使选区缩放/移动时已画标注保持原地不动。
    private struct OverlayAnnotation {
        var kind: Annotation.Kind
        var globalRect: CGRect
        var startPoint: CGPoint?
        var endPoint: CGPoint?
        var color: AnnotationColor
        var lineWidth: CGFloat
        var text: String?
        var fontSize: CGFloat
    }

    private struct PixelSource {
        let frame: CGRect
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixels: [UInt8]
    }

    private var continuation: CheckedContinuation<OverlayCompletion, Never>?
    private var windows: [OverlayWindow] = []
    private var keyMonitor: Any?
    /// 不全屏 activate 时，Esc 等键仍需在其他 App（含全屏 Space）前台时可用。
    private var globalKeyMonitor: Any?
    private var finished = false
    private var mode: Mode?

    private var isLiveMode: Bool {
        if case .live = mode { return true }
        return false
    }

    private enum SelectionDragKind {
        case create(anchor: CGPoint, windowOnClick: WindowCaptureTarget?)
        case move(startPoint: CGPoint, original: CGRect)
        case resize(handle: SelectionEditing.Handle, original: CGRect)
    }

    private static let handleHitSlop: CGFloat = 11
    /// 边框拖动环带向选区外侧偏置，既方便边缘命中拖动，又把内部留给标注起笔。
    private static let frameHitOutset: CGFloat = 12
    private static let frameHitInset: CGFloat = 5
    private static let selectionBorderWidth: CGFloat = 3

    private var selectionDrag: SelectionDragKind?
    private var dragActive = false
    private var selectionRect: CGRect?
    private var windowTargets: [WindowCaptureTarget] = []
    private var hoveredWindow: WindowCaptureTarget?
    private var windowCaptureTask: Task<Void, Never>?
    private var windowCapture: CapturedImage?
    private var windowPixelSource: PixelSource?
    private var saveDirectory: URL?
    private var savePanel: NSSavePanel?

    private var annotations: [OverlayAnnotation] = []
    private var redoStack: [OverlayAnnotation] = []
    private var activeTool: AnnotateTool?
    private var strokeColor = AnnotationColor.red
    private var strokePreset: StrokePreset = .medium
    private var annotateDragStart: CGPoint?
    private var annotateDragCurrent: CGPoint?
    /// 按屏幕帧或单图延迟生成的像素缓冲，供实时马赛克预览。
    private var pixelSources: [PixelSource] = []

    private var ocrTask: Task<Void, Never>?
    private var ocrActive = false
    private var ocrOverlays: [ImageAnalysisOverlayView] = []
    private var ocrText = ""

    private var toolDock: AnnotateToolDock?
    private var textField: NSTextField?
    private var pendingTextOrigin: CGPoint?
    private var lockedDragCursor: NSCursor?
    private var appliedCursor: NSCursor?

    /// 短录屏范围（仅实时选区模式有意义）；切全屏前的选区用于 R 切回。
    private var recordingScope: RecordingScope = .selection
    private var selectionBeforeFullscreen: CGRect?
    /// 录屏音频开关（用户选择，持久化由上层回写）；麦克风未授权时温和降级。
    private var recordSystemAudio = false
    private var recordMicrophone = false
    private var recordMicDenied = false
    private var activePopover: DockPopover?
    private weak var popoverAnchorView: NSView?

    fileprivate static let palette: [AnnotationColor] = [
        .red, .blue, .yellow, .green, .white,
    ]

    private var strokeWidth: CGFloat { strokePreset.lineWidth }

    // MARK: - 生命周期

    /// 全屏定格后并行框选调整与标注。
    static func run(
        snapshots: [ScreenSnapshot],
        windowTargets: [WindowCaptureTarget],
        audioDefaults: RecordingAudioOptions,
        saveDirectory: URL?,
        crop: @escaping @MainActor (CGRect) throws -> CapturedImage
    ) async -> OverlayCompletion {
        let controller = SelectionOverlayController()
        controller.mode = .live(snapshots: snapshots, crop: crop)
        controller.windowTargets = windowTargets
        controller.saveDirectory = saveDirectory
        controller.recordSystemAudio = audioDefaults.captureSystemAudio
        controller.recordMicrophone = audioDefaults.captureMicrophone
        controller.recordMicDenied = MicrophonePermission.isDenied
        current = controller
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                controller.startLiveSelection(continuation: continuation)
            }
        }
    }

    /// 直接进入贴图标注（历史「继续标注」）。
    static func runAnnotate(captured: CapturedImage, saveDirectory: URL?) async -> OverlayCompletion {
        let controller = SelectionOverlayController()
        controller.mode = .annotateOnly(captured)
        controller.saveDirectory = saveDirectory
        current = controller
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                controller.startAnnotateOnly(captured: captured, continuation: continuation)
            }
        }
    }

    private func startLiveSelection(continuation: CheckedContinuation<OverlayCompletion, Never>) {
        guard openWindows() else {
            continuation.resume(returning: .canceled)
            return
        }
        self.continuation = continuation
        // 框选完成后默认即处于矩形框标注态，选区内直接拖拽即可画框；拖边框移动，拖控制点缩放。
        activeTool = .rectangle
        NSCursor.crosshair.push()
        updateHoverCursor(at: NSEvent.mouseLocation)
    }

    private func startAnnotateOnly(
        captured: CapturedImage,
        continuation: CheckedContinuation<OverlayCompletion, Never>
    ) {
        guard openWindows() else {
            continuation.resume(returning: .canceled)
            return
        }
        self.continuation = continuation
        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let maxW = screenFrame.width * 0.72
        let maxH = screenFrame.height * 0.72
        let srcW = max(captured.pointSize.width, 1)
        let srcH = max(captured.pointSize.height, 1)
        let scale = min(1, min(maxW / srcW, maxH / srcH))
        let displaySize = CGSize(width: srcW * scale, height: srcH * scale)
        selectionRect = CGRect(
            x: screenFrame.midX - displaySize.width / 2,
            y: screenFrame.midY - displaySize.height / 2,
            width: displaySize.width,
            height: displaySize.height
        )
        activeTool = .rectangle
        NSCursor.crosshair.push()
        ensureToolDock()
        toolDock?.selectTool(tag: activeTool?.rawValue)
        toolDock?.selectColor(index: Self.palette.firstIndex(of: strokeColor) ?? 0)
        toolDock?.selectStroke(tag: strokePreset.rawValue)
        toolDock?.updateHistoryEnabled(canUndo: false, canRedo: false)
        layoutChrome()
        refresh()
    }

    private func openWindows() -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            Self.current = nil
            return false
        }
        for screen in screens {
            let window = OverlayWindow(contentRect: screen.frame)
            window.contentView = SelectionOverlayView(controller: self, screenFrame: screen.frame)
            // 不要 NSApp.activate：regular 策略下会把副屏全屏 Space 切回桌面，遮罩盖不到全屏内容。
            window.orderFrontRegardless()
            windows.append(window)
        }
        windows.first?.makeKeyAndOrderFront(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            _ = self?.handleKeyDown(event)
        }
        return true
    }

    private func finish(_ completion: OverlayCompletion) {
        guard !finished else { return }
        finished = true
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        exitOCR()
        NSCursor.pop()
        dismissChrome()
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows = []
        Self.current = nil
        continuation?.resume(returning: completion)
        continuation = nil
    }

    private func dismissChrome() {
        closePopover()
        toolDock?.removeFromSuperview()
        textField?.removeFromSuperview()
        toolDock = nil
        textField = nil
    }

    // MARK: - 键盘

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if savePanel != nil { return event }
        if windowCaptureTask != nil, event.keyCode != 53 { return nil }
        if ocrActive {
            if event.keyCode == 53 { exitOCR(); return nil }
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
                if let text = ocrOverlays.first(where: { $0.hasActiveTextSelection })?.selectedText, !text.isEmpty {
                    if !Self.copyOCRText(text, to: .general) {
                        toolDock?.showTransientStatus("复制失败，请重试")
                    }
                }
                return nil
            }
            return event
        }
        switch event.keyCode {
        case 53: // Esc
            if activePopover != nil {
                closePopover()
                return nil
            }
            if textField != nil {
                cancelTextInput()
                return nil
            }
            finish(.canceled)
            return nil
        case 36, 76: // Return
            if textField != nil {
                commitTextInput()
                return nil
            }
            if selectionRect != nil, !dragActive {
                confirmAndFinish()
                return nil
            }
        case 51, 117: // Delete / Forward Delete
            if textField == nil, !annotations.isEmpty {
                undoAnnotation()
                return nil
            }
        default:
            break
        }
        // ⌘Z / ⇧⌘Z
        if textField == nil,
           event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "z" {
            if event.modifierFlags.contains(.shift) {
                redoAnnotation()
            } else {
                undoAnnotation()
            }
            return nil
        }
        // F / R：录屏范围快捷切换（选区 ⇄ 全屏预览）
        if isLiveMode, textField == nil,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let characters = event.charactersIgnoringModifiers,
           let action = RecordingScope.keyAction(forKey: characters) {
            switch action {
            case .toggle:
                applyRecordingScope(recordingScope == .fullscreen ? .selection : .fullscreen)
            case .select(let scope):
                applyRecordingScope(scope)
            }
            return nil
        }
        return event
    }

    // MARK: - 标注历史与导出

    private func pushAnnotation(_ annotation: OverlayAnnotation) {
        annotations.append(annotation)
        redoStack.removeAll()
        refresh()
        toolDock?.updateHistoryEnabled(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
    }

    private func undoAnnotation() {
        if ocrActive { exitOCR() }
        guard textField == nil, let last = annotations.popLast() else { return }
        redoStack.append(last)
        refresh()
        toolDock?.updateHistoryEnabled(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
    }

    private func redoAnnotation() {
        if ocrActive { exitOCR() }
        guard textField == nil, let next = redoStack.popLast() else { return }
        annotations.append(next)
        refresh()
        toolDock?.updateHistoryEnabled(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
    }

    private static func makePixelBuffer(of image: CGImage, frame: CGRect) -> PixelSource? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return PixelSource(frame: frame, width: width, height: height, bytesPerRow: width * 4, pixels: buffer)
    }

    /// 延迟准备马赛克像素缓冲，避免未用打码时拷贝全屏 RGBA。
    private func pixelSource(containing globalPoint: CGPoint) -> PixelSource? {
        if showingWindowCapture, let windowCapture, let selectionRect {
            if windowPixelSource == nil {
                windowPixelSource = Self.makePixelBuffer(of: windowCapture.image, frame: selectionRect)
            }
            return windowPixelSource
        }
        if let existing = pixelSources.first(where: { $0.frame.contains(globalPoint) }) {
            return existing
        }
        switch mode {
        case .live(let snapshots, _):
            guard let snap = snapshots.first(where: { $0.frame.contains(globalPoint) }),
                  let built = Self.makePixelBuffer(of: snap.image, frame: snap.frame) else { return nil }
            pixelSources.append(built)
            return built
        case .annotateOnly(let captured):
            guard let selection = selectionRect,
                  let built = Self.makePixelBuffer(of: captured.image, frame: selection) else { return nil }
            pixelSources.append(built)
            return built
        case nil:
            return nil
        }
    }

    /// 确认后的交付方式：复制 / 暂存 / 贴图（贴图额外携带选区全局坐标）。
    private enum Delivery {
        case copy
        case stage
        case pin
    }

    private func confirmAndFinish(delivery: Delivery = .copy) {
        do {
            let (result, frame) = try renderSelection()
            switch delivery {
            case .copy:
                finish(.confirmed(result))
            case .stage:
                finish(.staged(result))
            case .pin:
                finish(.pinned(result, frame))
            }
        } catch {
            finish(.failed(error.localizedDescription))
        }
    }

    private func selectionBase() throws -> (CapturedImage, CGRect) {
        guard let selection = selectionRect, let mode else { throw ScreenCaptureError.invalidSelection }
        switch mode {
        case .live(_, let crop):
            if let windowCapture, recordingScope == .selection { return (windowCapture, selection) }
            let rect = CGRect(
                x: selection.minX.rounded(.down),
                y: selection.minY.rounded(.down),
                width: selection.width.rounded(.down),
                height: selection.height.rounded(.down)
            )
            return (try crop(rect), rect)
        case .annotateOnly(let captured):
            return (captured, selection)
        }
    }

    private func renderSelection() throws -> (CapturedImage, CGRect) {
        commitTextInput()
        let (base, frame) = try selectionBase()
        let items = Self.toExportAnnotations(annotations, selection: frame, imageSize: base.pixelSize)
        guard !items.isEmpty else { return (base, frame) }
        let rendered = try AnnotationRenderer.render(base: base.image, annotations: items)
        return (CapturedImage(
            image: rendered,
            pngData: try ScreenCaptureService.pngData(of: rendered),
            pointSize: base.pointSize,
            pixelSize: CGSize(width: rendered.width, height: rendered.height)
        ), frame)
    }

    private func showSavePanel() {
        guard savePanel == nil, let host = toolDock?.window else { return }
        let panel = NSSavePanel()
        panel.title = "保存截图"
        panel.prompt = "保存"
        panel.allowedContentTypes = [.jpeg]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let files = FileManager.default
        panel.directoryURL = files.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if let saveDirectory {
            do {
                try files.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
                panel.directoryURL = saveDirectory
            } catch {
                // 默认目录不可用时，仍允许从系统下载目录选择保存路径。
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "OneBox-\(formatter.string(from: Date())).jpg"
        savePanel = panel
        panel.beginSheetModal(for: host) { [weak self] response in
            guard let self else { return }
            self.savePanel = nil
            guard response == .OK, let url = panel.url else { return }
            do {
                let (result, _) = try self.renderSelection()
                try result.jpegData().write(to: url, options: .atomic)
                self.finish(.saved(result))
            } catch {
                self.toolDock?.showTransientStatus("保存失败，请重试")
            }
        }
    }

    private static func toExportAnnotations(
        _ items: [OverlayAnnotation],
        selection: CGRect,
        imageSize: CGSize
    ) -> [Annotation] {
        guard selection.width > 0, selection.height > 0 else { return [] }
        let densityX = imageSize.width / selection.width
        let densityY = imageSize.height / selection.height
        let density = max(densityX, densityY)

        func toPixel(_ global: CGPoint) -> CGPoint {
            CGPoint(
                x: (global.x - selection.minX) * densityX,
                y: (selection.maxY - global.y) * densityY
            )
        }

        func toPixelRect(_ globalRect: CGRect) -> CGRect {
            CGRect(
                x: (globalRect.minX - selection.minX) * densityX,
                y: (selection.maxY - globalRect.maxY) * densityY,
                width: globalRect.width * densityX,
                height: globalRect.height * densityY
            )
        }

        return items.map { item in
            Annotation(
                kind: item.kind,
                rect: toPixelRect(item.globalRect),
                startPoint: item.startPoint.map(toPixel),
                endPoint: item.endPoint.map(toPixel),
                color: item.color,
                strokeWidth: item.lineWidth * density,
                text: item.text,
                fontSize: item.fontSize * density
            )
        }
    }

    // MARK: - dock 动作

    @objc func toolButtonTapped(_ sender: NSControl) {
        closePopover()
        exitOCR()
        guard let tool = AnnotateTool(rawValue: sender.tag) else { return }
        commitTextInput()
        if isLiveMode, activeTool == tool {
            // 再次点击当前高亮工具可取消选中，回到内部直接拖动选区
            activeTool = nil
        } else {
            activeTool = tool
        }
        toolDock?.selectTool(tag: activeTool?.rawValue)
        if let loc = windows.first?.mouseLocationOutsideOfEventStream {
            let global = CGPoint(x: loc.x + (windows.first?.frame.minX ?? 0), y: loc.y + (windows.first?.frame.minY ?? 0))
            updateHoverCursor(at: global)
        }
    }

    @objc func colorSwatchTapped(_ sender: NSButton) {
        let index = sender.tag
        guard Self.palette.indices.contains(index) else { return }
        commitTextInput()
        strokeColor = Self.palette[index]
        toolDock?.selectColor(index: index)
        activePopover?.refreshStyle(colorIndex: index, strokeTag: strokePreset.rawValue)
    }

    @objc func strokePresetTapped(_ sender: NSControl) {
        guard let preset = StrokePreset(rawValue: sender.tag) else { return }
        commitTextInput()
        strokePreset = preset
        toolDock?.selectStroke(tag: preset.rawValue)
        activePopover?.refreshStyle(
            colorIndex: Self.palette.firstIndex(of: strokeColor) ?? 0,
            strokeTag: preset.rawValue
        )
        if annotateDragStart != nil {
            refresh()
        }
    }

    @objc func historyButtonTapped(_ sender: NSControl) {
        closePopover()
        guard let tag = AnnotateToolDock.HistoryTag(rawValue: sender.tag) else { return }
        switch tag {
        case .undo:
            undoAnnotation()
        case .redo:
            redoAnnotation()
        }
    }

    @objc func confirmButtonTapped(_ sender: NSControl) {
        closePopover()
        guard let tag = AnnotateToolDock.ActionTag(rawValue: sender.tag) else { return }
        switch tag {
        case .confirm:
            confirmAndFinish()
        case .cancel:
            finish(.canceled)
        case .stage:
            confirmAndFinish(delivery: .stage)
        case .save:
            showSavePanel()
        }
    }

    /// 贴图：一步完成——退出选区、渲染成品，由 WindowRouter 原地弹出贴图并同步复制。
    @objc func pinButtonTapped(_ sender: NSControl) {
        closePopover()
        guard selectionRect != nil else { return }
        confirmAndFinish(delivery: .pin)
    }

    // MARK: - 二层下拉弹层

    @objc func shapeCaretTapped(_ sender: NSControl) {
        togglePopover(.shape, anchor: sender)
    }

    @objc func styleCaretTapped(_ sender: NSControl) {
        togglePopover(.style, anchor: sender)
    }

    @objc func recordCaretTapped(_ sender: NSControl) {
        guard isLiveMode else { return }
        togglePopover(.record, anchor: sender)
    }

    @objc func shapeOptionTapped(_ sender: NSControl) {
        guard let tool = AnnotateTool(rawValue: sender.tag) else { return }
        exitOCR()
        commitTextInput()
        activeTool = tool
        toolDock?.selectTool(tag: tool.rawValue)
        closePopover()
        refresh()
    }

    @objc func recordScopeTapped(_ sender: NSControl) {
        applyRecordingScope(sender.tag == 1 ? .fullscreen : .selection)
    }

    /// 音频开关：tag 0 = 系统声音，tag 1 = 麦克风。首次开麦克风时异步请求授权，拒绝时温和降级。
    @objc func recordAudioTapped(_ sender: NSControl) {
        switch sender.tag {
        case 0:
            recordSystemAudio.toggle()
        case 1:
            recordMicrophone.toggle()
            if recordMicrophone {
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized:
                    recordMicDenied = false
                case .notDetermined:
                    recordMicDenied = false
                    Task { @MainActor [weak self] in
                        let granted = await MicrophonePermission.requestAccess()
                        guard let self else { return }
                        self.recordMicDenied = !granted
                        self.refreshRecordPopover()
                    }
                default:
                    recordMicDenied = true
                }
            } else {
                recordMicDenied = false
            }
        default:
            break
        }
        refreshRecordPopover()
    }

    @objc func openMicSettingsTapped(_ sender: NSControl) {
        NSWorkspace.shared.open(MicrophonePermission.settingsURL)
    }

    /// 确认开始录制：锁定范围与音频选择，撤下遮罩后由上层启动录制服务。
    @objc func recordStartTapped(_ sender: NSControl) {
        guard isLiveMode, let selectionRect else { return }
        let request = RecordingRequest(
            scope: recordingScope,
            selectionRect: selectionRect,
            captureSystemAudio: recordSystemAudio,
            captureMicrophone: recordMicrophone
        )
        finish(.record(request))
    }

    /// 当前麦克风实际生效状态（未授权时降级为仅画面/系统声）。
    private var recordEffectiveMicrophone: Bool {
        recordMicrophone && !recordMicDenied
    }

    /// 音频/范围变化后刷新录屏弹层内容与落位（弹层保持打开）。
    private func refreshRecordPopover() {
        guard let popover = activePopover, popover.kind == .record,
              let anchor = popoverAnchorView, let hostWindow = anchor.window else { return }
        popover.updateRecording(
            scope: recordingScope,
            systemAudio: recordSystemAudio,
            microphone: recordEffectiveMicrophone,
            micWanted: recordMicrophone,
            micDenied: recordMicDenied
        )
        let anchorGlobal = hostWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let size = popover.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorGlobal) } ?? NSScreen.main
        let frame = DockPopoverLayout.popoverFrame(
            anchor: anchorGlobal,
            size: size,
            screen: screen?.visibleFrame ?? anchorGlobal
        )
        place(popover, origin: frame.origin, size: frame.size)
    }

    private func applyRecordingScope(_ scope: RecordingScope) {
        guard isLiveMode, scope != recordingScope else { return }
        switch scope {
        case .fullscreen:
            selectionBeforeFullscreen = selectionRect
            let frames = NSScreen.screens.map(\.frame)
            if let frame = RecordingScope.fullscreenFrame(forSelection: selectionRect, screens: frames) {
                selectionRect = frame
            }
        case .selection:
            if let saved = selectionBeforeFullscreen {
                selectionRect = saved
            }
            selectionBeforeFullscreen = nil
        }
        recordingScope = scope
        toolDock?.setRecordingScope(scope)
        refresh()
        refreshRecordPopover()
    }

    private func togglePopover(_ kind: DockPopover.Kind, anchor: NSView) {
        if activePopover?.kind == kind {
            closePopover()
            return
        }
        closePopover()
        guard let hostWindow = anchor.window else { return }
        let popover = DockPopover(
            kind: kind,
            selectedShapeTag: activeTool?.rawValue,
            selectedColorIndex: Self.palette.firstIndex(of: strokeColor) ?? 0,
            selectedStrokeTag: strokePreset.rawValue,
            scope: recordingScope,
            systemAudio: recordSystemAudio,
            microphone: recordEffectiveMicrophone,
            micWanted: recordMicrophone,
            micDenied: recordMicDenied,
            target: self
        )
        let anchorGlobal = hostWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let size = popover.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorGlobal) } ?? NSScreen.main
        let frame = DockPopoverLayout.popoverFrame(
            anchor: anchorGlobal,
            size: size,
            screen: screen?.visibleFrame ?? anchorGlobal
        )
        place(popover, origin: frame.origin, size: frame.size)
        activePopover = popover
        popoverAnchorView = anchor
        (anchor as? DockItemButton)?.isExpanded = true
    }

    private func closePopover() {
        activePopover?.removeFromSuperview()
        activePopover = nil
        (popoverAnchorView as? DockItemButton)?.isExpanded = false
        popoverAnchorView = nil
    }

    private func isPointOverPopover(_ globalPoint: CGPoint) -> Bool {
        guard let popover = activePopover, let hostWindow = popover.window else { return false }
        let global = popover.frame.offsetBy(dx: hostWindow.frame.minX, dy: hostWindow.frame.minY)
        return global.contains(globalPoint)
    }

    @discardableResult
    static func copyOCRText(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        PasteboardTextWriter.write(text, to: pasteboard)
    }

    static func copyOCRText(_ text: String, clear: () -> Void, set: (String, NSPasteboard.PasteboardType) -> Bool) -> Bool {
        PasteboardTextWriter.write(text, clear: clear, set: set)
    }

    private func exitOCR() {
        ocrTask?.cancel()
        ocrTask = nil
        ocrActive = false
        ocrText = ""
        ocrOverlays.forEach { $0.removeFromSuperview() }
        ocrOverlays.removeAll()
        toolDock?.setOCR(active: false, status: nil, canCopy: false)
        layoutChrome()
    }

    @objc func ocrTapped(_ sender: NSControl) {
        closePopover()
        if ocrActive { exitOCR(); return }
        guard let selection = selectionRect else { return }
        commitTextInput()
        guard ImageAnalyzer.isSupported else {
            toolDock?.setOCR(active: false, status: "此 Mac 不支持取字", canCopy: false)
            layoutChrome()
            return
        }
        // 不把打码后的像素交给识别器：像素化文字有时仍可被还原或识别。
        guard !annotations.contains(where: { $0.kind == .mosaic && $0.globalRect.intersects(selection) }) else {
            toolDock?.setOCR(active: false, status: "请先撤销选区内打码", canCopy: false)
            layoutChrome()
            return
        }
        do {
            let (captured, exportSelection) = try selectionBase()
            let items = Self.toExportAnnotations(annotations, selection: exportSelection, imageSize: CGSize(width: captured.image.width, height: captured.image.height))
            let image = try AnnotationRenderer.render(base: captured.image, annotations: items)
            ocrActive = true
            activeTool = nil
            toolDock?.selectTool(tag: nil)
            toolDock?.setOCR(active: true, status: "识别中…", canCopy: false)
            layoutChrome()
            ocrTask = Task { @MainActor [weak self] in
                do {
                    let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init([.text]))
                    guard let self, !Task.isCancelled, self.ocrActive else { return }
                    self.ocrText = analysis.transcript
                    guard !self.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self.toolDock?.setOCR(active: true, status: "没有识别到文字", canCopy: false)
                        self.layoutChrome()
                        return
                    }
                    for window in self.windows {
                        guard let host = window.contentView, window.frame.intersects(exportSelection) else { continue }
                        let overlay = ImageAnalysisOverlayView(frame: exportSelection.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY))
                        overlay.analysis = analysis
                        overlay.preferredInteractionTypes = .textSelection
                        overlay.selectableItemsHighlighted = true
                        host.addSubview(overlay, positioned: .below, relativeTo: self.toolDock?.superview === host ? self.toolDock : nil)
                        self.ocrOverlays.append(overlay)
                    }
                    self.toolDock?.setOCR(active: true, status: nil, canCopy: true)
                    self.layoutChrome()
                } catch {
                    guard let self, !Task.isCancelled, self.ocrActive else { return }
                    self.toolDock?.setOCR(active: true, status: "识别失败", canCopy: false)
                    self.layoutChrome()
                }
            }
        } catch {
            toolDock?.setOCR(active: false, status: "准备图片失败", canCopy: false)
            layoutChrome()
        }
    }

    @objc func copyAllOCRTapped(_ sender: OCRCopyButton) {
        guard ocrActive else { return }
        sender.copyAll(ocrText) { text in
            let ok = Self.copyOCRText(text, to: .general)
            if !ok { self.toolDock?.showTransientStatus("复制失败，请重试") }
            return ok
        }
    }

    // MARK: - 鼠标：选区与标注并行路由

    fileprivate func beginDrag(at globalPoint: CGPoint) {
        guard windowCaptureTask == nil else { return }
        // 弹层打开时：点弹层外关闭弹层并吞掉本次点击，点弹层背景不误触框选。
        if activePopover != nil {
            if !isPointOverPopover(globalPoint) {
                closePopover()
            }
            return
        }
        if ocrActive { exitOCR() }
        if !isLiveMode {
            beginAnnotateDrag(at: globalPoint)
            return
        }
        if let existing = selectionRect, showingWindowCapture {
            if existing.contains(globalPoint) {
                beginAnnotateDrag(at: globalPoint)
                return
            }
        } else if let existing = selectionRect {
            switch SelectionEditing.hitTest(
                point: globalPoint,
                in: existing,
                handleSlop: Self.handleHitSlop,
                edgeOutset: Self.frameHitOutset,
                edgeInset: Self.frameHitInset
            ) {
            case .handle(let handle):
                commitTextInput()
                selectionDrag = .resize(handle: handle, original: existing)
                dragActive = true
                toolDock?.isHidden = true
                let cursor = cursorForHandle(handle)
                lockedDragCursor = cursor
                applyCursor(cursor)
                refresh()
                return
            case .frame:
                commitTextInput()
                selectionDrag = .move(startPoint: globalPoint, original: existing)
                dragActive = true
                toolDock?.isHidden = true
                lockedDragCursor = .closedHand
                applyCursor(.closedHand)
                refresh()
                return
            case .interior:
                if activeTool != nil {
                    beginAnnotateDrag(at: globalPoint)
                } else {
                    selectionDrag = .move(startPoint: globalPoint, original: existing)
                    dragActive = true
                    toolDock?.isHidden = true
                    lockedDragCursor = .closedHand
                    applyCursor(.closedHand)
                    refresh()
                }
                return
            case .none:
                break
            }
        }
        commitTextInput()
        let target = selectionRect == nil ? windowTargets.first { $0.frame.contains(globalPoint) } : nil
        selectionDrag = .create(anchor: globalPoint, windowOnClick: target)
        dragActive = true
        selectionRect = nil
        hoveredWindow = nil
        windowCapture = nil
        windowPixelSource = nil
        toolDock?.isHidden = true
        lockedDragCursor = .crosshair
        applyCursor(.crosshair)
        refresh()
    }

    fileprivate func updateDrag(to globalPoint: CGPoint) {
        if let lockedDragCursor {
            applyCursor(lockedDragCursor)
        }
        if annotateDragStart != nil {
            updateAnnotateDrag(to: globalPoint)
            return
        }
        guard let selectionDrag else { return }
        if case .create(let anchor, .some) = selectionDrag {
            guard !WindowCaptureTarget.isClick(from: anchor, to: globalPoint) else { return }
            self.selectionDrag = .create(anchor: anchor, windowOnClick: nil)
        }
        applySelectionDrag(selectionDrag, to: globalPoint)
        refresh()
    }

    fileprivate func endDrag(at globalPoint: CGPoint) {
        if annotateDragStart != nil {
            endAnnotateDrag(at: globalPoint)
            lockedDragCursor = nil
            updateHoverCursor(at: globalPoint)
            return
        }
        guard let selectionDrag else { return }
        self.selectionDrag = nil
        dragActive = false
        lockedDragCursor = nil
        if case .create(let anchor, let target?) = selectionDrag,
           WindowCaptureTarget.isClick(from: anchor, to: globalPoint) {
            selectWindow(target)
            return
        }
        applySelectionDrag(selectionDrag, to: globalPoint)
        if let rect = selectionRect,
           rect.width < Self.minimumSelectionSize || rect.height < Self.minimumSelectionSize {
            selectionRect = nil
        }
        refresh()
        updateHoverCursor(at: globalPoint)
    }

    private var showingWindowCapture: Bool {
        windowCapture != nil && recordingScope == .selection
    }

    private func selectWindow(_ target: WindowCaptureTarget) {
        hoveredWindow = target
        refresh()
        windowCaptureTask = Task { [weak self] in
            do {
                let capture = try await ScreenCaptureService.captureWindow(target)
                guard let self, !Task.isCancelled else { return }
                self.windowCaptureTask = nil
                self.hoveredWindow = nil
                self.windowCapture = capture
                self.selectionRect = target.frame
                self.refresh()
                self.updateHoverCursor(at: NSEvent.mouseLocation)
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(.failed(error.localizedDescription))
            }
        }
    }

    private func applySelectionDrag(_ kind: SelectionDragKind, to globalPoint: CGPoint) {
        switch kind {
        case .create(let anchor, _):
            selectionRect = Self.rect(from: anchor, to: globalPoint)
        case .move(let startPoint, let original):
            selectionRect = SelectionEditing.move(
                original,
                by: CGVector(dx: globalPoint.x - startPoint.x, dy: globalPoint.y - startPoint.y)
            )
        case .resize(let handle, let original):
            selectionRect = SelectionEditing.resize(
                original,
                handle: handle,
                to: globalPoint,
                minimumSize: Self.minimumSelectionSize
            )
        }
    }

    /// 悬停光标：拖拽期间锁定当前光标；悬停时按手柄/边框/内部态切换。
    fileprivate func updateHoverCursor(at globalPoint: CGPoint) {
        if let lockedDragCursor {
            applyCursor(lockedDragCursor)
            return
        }
        guard !dragActive, windowCaptureTask == nil else { return }
        if isPointOverToolDock(globalPoint) || isPointOverPopover(globalPoint) {
            applyCursor(.arrow)
            return
        }
        if !isLiveMode {
            applyCursor(activeTool == .text ? .iBeam : .crosshair)
            return
        }
        guard let selection = selectionRect else {
            let target = windowTargets.first { $0.frame.contains(globalPoint) }
            if hoveredWindow != target {
                hoveredWindow = target
                refresh()
            }
            applyCursor(target == nil ? .crosshair : .pointingHand)
            return
        }
        if showingWindowCapture {
            applyCursor(selection.contains(globalPoint) && activeTool == .text ? .iBeam : .crosshair)
            return
        }
        switch SelectionEditing.hitTest(
            point: globalPoint,
            in: selection,
            handleSlop: Self.handleHitSlop,
            edgeOutset: Self.frameHitOutset,
            edgeInset: Self.frameHitInset
        ) {
        case .handle(let handle):
            applyCursor(cursorForHandle(handle))
        case .frame:
            applyCursor(.openHand)
        case .interior:
            if let tool = activeTool {
                applyCursor(tool == .text ? .iBeam : .crosshair)
            } else {
                applyCursor(.openHand)
            }
        case .none:
            applyCursor(.crosshair)
        }
    }

    private func cursorForHandle(_ handle: SelectionEditing.Handle) -> NSCursor {
        switch handle {
        case .top, .bottom:
            return .resizeUpDown
        case .left, .right:
            return .resizeLeftRight
        case .topLeft, .bottomRight:
            return DiagonalResizeCursor.northWestSouthEast
        case .topRight, .bottomLeft:
            return DiagonalResizeCursor.northEastSouthWest
        }
    }

    private func isPointOverToolDock(_ globalPoint: CGPoint) -> Bool {
        guard let dock = toolDock, !dock.isHidden, let hostWindow = dock.window else { return false }
        let globalFrame = dock.frame.offsetBy(dx: hostWindow.frame.minX, dy: hostWindow.frame.minY)
        return globalFrame.contains(globalPoint)
    }

    private func applyCursor(_ cursor: NSCursor) {
        if appliedCursor === cursor && NSCursor.current === cursor {
            return
        }
        appliedCursor = cursor
        cursor.set()
    }

    private static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }

    // MARK: - 鼠标：标注

    private func beginAnnotateDrag(at globalPoint: CGPoint) {
        commitTextInput()
        guard let tool = activeTool,
              let selection = selectionRect,
              selection.contains(globalPoint) else { return }
        annotateDragStart = globalPoint
        annotateDragCurrent = globalPoint
        let cursor: NSCursor = tool == .text ? .iBeam : .crosshair
        lockedDragCursor = cursor
        applyCursor(cursor)
        if tool == .text {
            pendingTextOrigin = globalPoint
            return
        }
        refresh()
    }

    private func updateAnnotateDrag(to globalPoint: CGPoint) {
        guard annotateDragStart != nil, activeTool != .text else { return }
        annotateDragCurrent = clampToSelection(globalPoint)
        refresh()
    }

    private func endAnnotateDrag(at globalPoint: CGPoint) {
        defer {
            annotateDragStart = nil
            annotateDragCurrent = nil
        }
        guard let tool = activeTool else { return }
        if tool == .text {
            if let origin = pendingTextOrigin ?? annotateDragStart {
                beginTextInput(at: origin)
            }
            pendingTextOrigin = nil
            return
        }
        guard let start = annotateDragStart else { return }
        let end = clampToSelection(globalPoint)
        guard let annotation = makeDraft(tool: tool, from: start, to: end) else {
            refresh()
            return
        }
        let minSpan: CGFloat = tool == .line || tool == .arrow ? 4 : 6
        if annotation.globalRect.width < minSpan && annotation.globalRect.height < minSpan,
           annotation.kind != .line, annotation.kind != .arrow {
            refresh()
            return
        }
        if let s = annotation.startPoint, let e = annotation.endPoint, s == e {
            refresh()
            return
        }
        pushAnnotation(annotation)
    }

    private func clampToSelection(_ point: CGPoint) -> CGPoint {
        guard let selection = selectionRect else { return point }
        return CGPoint(
            x: min(max(point.x, selection.minX), selection.maxX),
            y: min(max(point.y, selection.minY), selection.maxY)
        )
    }

    private func makeDraft(tool: AnnotateTool, from globalStart: CGPoint, to globalEnd: CGPoint) -> OverlayAnnotation? {
        let p0 = clampToSelection(globalStart)
        let p1 = clampToSelection(globalEnd)
        let rect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: max(abs(p1.x - p0.x), 1),
            height: max(abs(p1.y - p0.y), 1)
        )
        switch tool {
        case .rectangle:
            return OverlayAnnotation(
                kind: .rectangle,
                globalRect: rect,
                color: strokeColor,
                lineWidth: strokePreset.lineWidth,
                fontSize: 16
            )
        case .mosaic:
            return OverlayAnnotation(
                kind: .mosaic,
                globalRect: rect,
                color: strokeColor,
                lineWidth: strokePreset.mosaicBlockPoints,
                fontSize: 16
            )
        case .line:
            return OverlayAnnotation(
                kind: .line,
                globalRect: rect,
                startPoint: p0,
                endPoint: p1,
                color: strokeColor,
                lineWidth: strokePreset.lineWidth,
                fontSize: 16
            )
        case .arrow:
            return OverlayAnnotation(
                kind: .arrow,
                globalRect: rect,
                startPoint: p0,
                endPoint: p1,
                color: strokeColor,
                lineWidth: strokePreset.lineWidth,
                fontSize: 16
            )
        case .text:
            let textRect = CGRect(x: p0.x, y: p0.y - 20, width: 220, height: 32)
            return OverlayAnnotation(
                kind: .text,
                globalRect: textRect,
                color: strokeColor,
                lineWidth: strokePreset.lineWidth,
                text: "",
                fontSize: 16
            )
        }
    }

    // MARK: - 文字输入

    private func beginTextInput(at globalPoint: CGPoint) {
        guard let selection = selectionRect,
              let hostWindow = windows.first(where: { $0.frame.contains(globalPoint) }) ?? windows.first,
              let hostView = hostWindow.contentView else { return }
        cancelTextInput()
        pendingTextOrigin = globalPoint

        let field = NSTextField(frame: .zero)
        field.placeholderString = "输入文字后回车"
        field.font = .systemFont(ofSize: 14, weight: .medium)
        field.textColor = NSColor(srgbRed: strokeColor.r, green: strokeColor.g, blue: strokeColor.b, alpha: 1)
        field.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        field.isBordered = false
        field.focusRingType = .none
        field.delegate = self
        let local = CGPoint(x: globalPoint.x - hostWindow.frame.minX, y: globalPoint.y - hostWindow.frame.minY)
        field.frame = CGRect(x: local.x, y: local.y - 14, width: min(240, selection.maxX - globalPoint.x + 40), height: 28)
        hostView.addSubview(field)
        hostWindow.makeKeyAndOrderFront(nil)
        field.becomeFirstResponder()
        textField = field
    }

    private func commitTextInput() {
        guard let field = textField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = pendingTextOrigin
        field.removeFromSuperview()
        textField = nil
        pendingTextOrigin = nil
        guard !text.isEmpty, let origin,
              var annotation = makeDraft(tool: .text, from: origin, to: origin) else {
            refresh()
            return
        }
        annotation.text = text
        let width = max(120, CGFloat(text.count) * annotation.fontSize * 0.7)
        annotation.globalRect = CGRect(x: origin.x, y: origin.y - 14, width: width, height: 28)
        pushAnnotation(annotation)
    }

    private func cancelTextInput() {
        textField?.removeFromSuperview()
        textField = nil
        pendingTextOrigin = nil
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitTextInput()
    }

    // MARK: - chrome 布局

    private func layoutChrome() {
        if let selection = selectionRect, !dragActive {
            ensureToolDock()
            layoutToolDock(selection: selection)
        } else {
            toolDock?.isHidden = true
        }
        for window in windows {
            window.updateToolbarLevel(visible: toolDock?.window === window && toolDock?.isHidden == false)
        }
    }

    private func ensureToolDock() {
        guard toolDock == nil else { return }
        let dock = AnnotateToolDock(
            target: self,
            selectedToolTag: activeTool?.rawValue,
            selectedColorIndex: Self.palette.firstIndex(of: strokeColor) ?? 0,
            selectedStrokeTag: strokePreset.rawValue,
            recordingEnabled: isLiveMode
        )
        dock.onNeedsLayout = { [weak self] in self?.layoutChrome() }
        dock.updateHistoryEnabled(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
        toolDock = dock
    }

    private func layoutToolDock(selection: CGRect) {
        guard let dock = toolDock else { return }
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.frame.contains(CGPoint(x: selection.midX, y: selection.midY)) })
                ?? screens.first(where: { $0.frame.intersects(selection) }) else { return }
        let frame = DockPopoverLayout.toolbarFrame(selection: selection, size: dock.fittingSize,
                                                    visible: screen.visibleFrame,
                                                    fullscreen: isLiveMode && recordingScope == .fullscreen)
        place(dock, origin: frame.origin, size: frame.size)
    }

    private func place(_ view: NSView, origin: CGPoint, size: CGSize) {
        let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let hostWindow = windows.first { $0.frame.contains(center) } ?? windows.first
        guard let hostView = hostWindow?.contentView as? SelectionOverlayView,
              let hostFrame = hostWindow?.frame else { return }
        if view.superview !== hostView {
            view.removeFromSuperview()
            hostView.addSubview(view)
        }
        view.frame = CGRect(
            x: origin.x - hostFrame.minX,
            y: origin.y - hostFrame.minY,
            width: size.width,
            height: size.height
        )
        view.isHidden = false
    }

    private func refresh() {
        for window in windows {
            window.contentView?.needsDisplay = true
        }
        layoutChrome()
    }

    // MARK: - 绘制

    fileprivate func drawOverlay(in view: NSView, screenFrame: CGRect) {
        let bounds = view.bounds
        let localSelection = selectionRect?.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        let localHighlight = localSelection ?? hoveredWindow?.frame.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)

        // 实时模式：先画定格全屏底图，再盖半透明遮罩（选区内挖空保留原图）
        if case .live(let snapshots, _) = mode,
           let snap = snapshots.first(where: { $0.frame == screenFrame }) {
            drawCapturedImage(snap.image, in: bounds)
        }

        NSColor(srgbRed: 10 / 255, green: 14 / 255, blue: 22 / 255, alpha: 0.48).setFill()
        if let local = localHighlight, isLiveMode {
            let hole = local.intersection(bounds)
            if !hole.isNull, hole.width > 0, hole.height > 0 {
                let path = NSBezierPath()
                path.appendRect(bounds)
                path.appendRect(hole)
                path.windingRule = .evenOdd
                path.fill()
            } else {
                bounds.fill()
            }
        } else {
            bounds.fill()
        }

        if let sel = localSelection {
            if case .annotateOnly(let captured) = mode {
                drawCapturedImage(captured.image, in: sel)
            } else if let windowCapture, showingWindowCapture {
                NSColor.white.setFill()
                sel.fill()
                drawCapturedImage(windowCapture.image, in: sel)
            }
        }
        if isLiveMode {
            drawHintPill(in: bounds, hasSelection: selectionRect != nil && !dragActive)
        }
        guard let sel = localSelection else { return }

        // 标注裁切在选区内绘制：选区缩放或移动时，已画标注锚定在屏幕原位，超出选区部分自动裁掉
        if let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            NSBezierPath(rect: sel).addClip()
            drawAnnotationsOverlay(screenFrame: screenFrame)
            if let start = annotateDragStart, let current = annotateDragCurrent,
               let tool = activeTool, tool != .text {
                drawDraftOverlay(tool: tool, from: start, to: current, screenFrame: screenFrame)
            }
            cg.restoreGState()
        }

        // 加粗选框：全屏录屏预览时改红色，与选区模式区分
        let isFullscreenPreview = isLiveMode && recordingScope == .fullscreen
        let ring = isFullscreenPreview
            ? NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 0.95)
            : NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 0.95)
        ring.setStroke()
        let half = Self.selectionBorderWidth / 2
        let borderPath = NSBezierPath(rect: sel.insetBy(dx: -half, dy: -half))
        borderPath.lineWidth = Self.selectionBorderWidth
        borderPath.stroke()

        // 实时模式下始终展示尺寸 HUD；手柄仅选区模式展示（全屏预览无需再拖手柄）
        if isLiveMode {
            if !isFullscreenPreview, !showingWindowCapture {
                drawHandles(around: sel)
            }
            drawSizeHUD(for: sel, in: bounds)
        }
    }

    /// 合成后的 CGImage 已是正向；遮罩视图的 CTM 与之同向，不再额外翻 Y。
    private func drawCapturedImage(_ image: CGImage, in rect: CGRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.interpolationQuality = .high
        cg.draw(image, in: rect)
        cg.restoreGState()
    }

    private func drawAnnotationsOverlay(screenFrame: CGRect) {
        for annotation in annotations {
            drawAnnotation(annotation, screenFrame: screenFrame)
        }
    }

    private func drawDraftOverlay(tool: AnnotateTool, from start: CGPoint, to end: CGPoint, screenFrame: CGRect) {
        guard let draft = makeDraft(tool: tool, from: start, to: end) else { return }
        drawAnnotation(draft, screenFrame: screenFrame)
    }

    private func drawAnnotation(_ annotation: OverlayAnnotation, screenFrame: CGRect) {
        let color = NSColor(
            srgbRed: annotation.color.r,
            green: annotation.color.g,
            blue: annotation.color.b,
            alpha: annotation.color.a
        )
        func toLocal(_ global: CGPoint) -> CGPoint {
            CGPoint(x: global.x - screenFrame.minX, y: global.y - screenFrame.minY)
        }
        func toLocalRect(_ globalRect: CGRect) -> CGRect {
            globalRect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        }

        switch annotation.kind {
        case .rectangle:
            let rect = toLocalRect(annotation.globalRect)
            color.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = annotation.lineWidth
            path.stroke()
        case .mosaic:
            drawMosaicOverlay(
                globalRect: annotation.globalRect,
                blockPoints: annotation.lineWidth,
                screenFrame: screenFrame
            )
        case .line:
            guard let start = annotation.startPoint, let end = annotation.endPoint else { return }
            color.setStroke()
            let path = NSBezierPath()
            path.move(to: toLocal(start))
            path.line(to: toLocal(end))
            path.lineWidth = annotation.lineWidth
            path.lineCapStyle = .round
            path.stroke()
        case .arrow:
            guard let start = annotation.startPoint, let end = annotation.endPoint else { return }
            drawArrow(from: toLocal(start), to: toLocal(end), color: color, strokeWidth: annotation.lineWidth)
        case .text:
            let localRect = toLocalRect(annotation.globalRect)
            let text = annotation.text ?? ""
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: max(annotation.fontSize, 10), weight: .semibold),
                .foregroundColor: color,
            ]
            (text as NSString).draw(at: localRect.origin, withAttributes: attrs)
        }
    }

    /// 在视图坐标系画真实像素马赛克（采样全屏/单图底图）。
    private func drawMosaicOverlay(globalRect: CGRect, blockPoints: CGFloat, screenFrame: CGRect) {
        let probe = CGPoint(x: screenFrame.midX, y: screenFrame.midY)
        guard let source = pixelSource(containing: probe) else { return }
        let clippedGlobal = globalRect.intersection(source.frame)
        guard !clippedGlobal.isNull, clippedGlobal.width > 0, clippedGlobal.height > 0 else { return }

        let scaleX = CGFloat(source.width) / max(source.frame.width, 1)
        let scaleY = CGFloat(source.height) / max(source.frame.height, 1)
        let density = max(scaleX, scaleY)
        let blockSize = max(4, Int((blockPoints * density).rounded()))
        let block = CGFloat(blockSize)

        let area = CGRect(
            x: (clippedGlobal.minX - source.frame.minX) * scaleX,
            y: (source.frame.maxY - clippedGlobal.maxY) * scaleY,
            width: clippedGlobal.width * scaleX,
            height: clippedGlobal.height * scaleY
        ).intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard area.width > 0, area.height > 0 else { return }

        let startBlockX = Int(floor(area.minX / block)) * blockSize
        let endX = Int(ceil(area.maxX))
        let startBlockY = Int(floor(area.minY / block)) * blockSize
        let endY = Int(ceil(area.maxY))

        func pixelToLocal(_ px: CGPoint) -> CGPoint {
            let gx = source.frame.minX + px.x / scaleX
            let gy = source.frame.maxY - px.y / scaleY
            return CGPoint(x: gx - screenFrame.minX, y: gy - screenFrame.minY)
        }

        var blockX = startBlockX
        while blockX < endX {
            var blockY = startBlockY
            while blockY < endY {
                let blockRect = CGRect(x: CGFloat(blockX), y: CGFloat(blockY), width: block, height: block)
                let region = blockRect.intersection(area)
                if region.width >= 1, region.height >= 1,
                   let avg = Self.averageColor(
                    in: region,
                    source: source.pixels,
                    bytesPerRow: source.bytesPerRow,
                    width: source.width,
                    height: source.height
                   ) {
                    let tl = pixelToLocal(CGPoint(x: region.minX, y: region.minY))
                    let br = pixelToLocal(CGPoint(x: region.maxX, y: region.maxY))
                    let viewRect = Self.rect(from: tl, to: br)
                    NSColor(srgbRed: avg.r, green: avg.g, blue: avg.b, alpha: avg.a).setFill()
                    viewRect.fill()
                }
                blockY += blockSize
            }
            blockX += blockSize
        }
    }

    private static func averageColor(
        in region: CGRect,
        source: [UInt8],
        bytesPerRow: Int,
        width: Int,
        height: Int
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? {
        let x0 = max(0, Int(floor(region.minX)))
        let x1 = min(width - 1, Int(ceil(region.maxX)) - 1)
        let y0 = max(0, Int(floor(region.minY)))
        let y1 = min(height - 1, Int(ceil(region.maxY)) - 1)
        guard x0 <= x1, y0 <= y1 else { return nil }
        var sumR = 0.0, sumG = 0.0, sumB = 0.0, sumA = 0.0, colorCount = 0.0
        let pixelCount = Double((x1 - x0 + 1) * (y1 - y0 + 1))
        for y in y0...y1 {
            for x in x0...x1 {
                let offset = y * bytesPerRow + x * 4
                let alpha = Double(source[offset + 3]) / 255.0
                if alpha > 0 {
                    sumR += Double(source[offset]) / 255.0 / alpha
                    sumG += Double(source[offset + 1]) / 255.0 / alpha
                    sumB += Double(source[offset + 2]) / 255.0 / alpha
                    colorCount += 1
                }
                sumA += alpha
            }
        }
        guard colorCount > 0 else { return nil }
        return (
            CGFloat(sumR / colorCount),
            CGFloat(sumG / colorCount),
            CGFloat(sumB / colorCount),
            CGFloat(sumA / pixelCount)
        )
    }

    private func drawArrow(from: CGPoint, to: CGPoint, color: NSColor, strokeWidth: CGFloat) {
        guard let geo = AnnotationArrowGeometry(from: from, to: to, strokeWidth: strokeWidth) else { return }

        color.setStroke()
        let shaft = NSBezierPath()
        shaft.move(to: from)
        shaft.line(to: geo.shaftEnd)
        shaft.lineWidth = strokeWidth
        shaft.lineCapStyle = .round
        shaft.stroke()

        let head = NSBezierPath()
        head.move(to: geo.tip)
        head.line(to: geo.leftWing)
        head.line(to: geo.neck)
        head.line(to: geo.rightWing)
        head.close()
        color.setFill()
        head.fill()
    }

    private func drawHandles(around sel: CGRect) {
        let radius: CGFloat = 5
        for (_, center) in SelectionEditing.handlePositions(in: sel) {
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let dot = NSBezierPath(ovalIn: rect)
            NSColor.white.setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.35).setStroke()
            let outline = NSBezierPath(ovalIn: rect)
            outline.lineWidth = 1
            outline.stroke()
        }
    }

    private func drawSizeHUD(for sel: CGRect, in bounds: CGRect) {
        let isFullscreenPreview = isLiveMode && recordingScope == .fullscreen
        let text = isFullscreenPreview
            ? "全屏录屏预览 · R 切回选区"
            : "\(Int(sel.width.rounded())) × \(Int(sel.height.rounded()))"
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(0.94),
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let hudWidth = textSize.width + 16
        let hudHeight: CGFloat = 22
        var origin = CGPoint(x: sel.minX, y: sel.maxY + 6)
        if origin.y + hudHeight > bounds.maxY {
            origin.y = sel.maxY - 6 - hudHeight
        }
        let rect = CGRect(x: origin.x, y: origin.y, width: hudWidth, height: hudHeight)
        drawRoundedBackground(
            rect,
            radius: 6,
            fill: NSColor(srgbRed: 18 / 255, green: 20 / 255, blue: 26 / 255, alpha: 0.82),
            border: NSColor.white.withAlphaComponent(0.14)
        )
        (text as NSString).draw(
            at: CGPoint(x: rect.minX + 8, y: rect.midY - textSize.height / 2),
            withAttributes: attributes
        )
    }

    private func drawHintPill(in bounds: CGRect, hasSelection: Bool) {
        struct Segment {
            let text: String
            let isKey: Bool
        }
        let segments: [Segment] = hasSelection
            ? [
                Segment(text: showingWindowCapture ? "窗口内直接标注" : "选区内直接标注 · 拖边框移动 · 拖控制点缩放", isKey: false),
                Segment(text: "⏎", isKey: true),
                Segment(text: "完成", isKey: false),
                Segment(text: "⎋", isKey: true),
                Segment(text: "取消", isKey: false),
            ]
            : [
                Segment(text: "单击截取窗口 · 拖拽框选区域", isKey: false),
                Segment(text: "⎋", isKey: true),
                Segment(text: "取消", isKey: false),
            ]
        let textFont = NSFont.systemFont(ofSize: 12)
        let keyFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let segmentGap: CGFloat = 8
        let chipHorizontalPadding: CGFloat = 5
        let pillHeight: CGFloat = 30
        let chipHeight: CGFloat = 18
        let pillHorizontalPadding: CGFloat = 12

        var totalWidth = pillHorizontalPadding * 2
        var segmentWidths: [CGFloat] = []
        for (index, segment) in segments.enumerated() {
            let font = segment.isKey ? keyFont : textFont
            let width = (segment.text as NSString).size(withAttributes: [.font: font]).width
            let displayWidth = segment.isKey ? width + chipHorizontalPadding * 2 : width
            segmentWidths.append(displayWidth)
            totalWidth += displayWidth
            if index < segments.count - 1 { totalWidth += segmentGap }
        }

        let pillRect = CGRect(
            x: bounds.midX - totalWidth / 2,
            y: bounds.maxY - 18 - pillHeight,
            width: totalWidth,
            height: pillHeight
        )
        drawRoundedBackground(
            pillRect,
            radius: pillHeight / 2,
            fill: NSColor(srgbRed: 18 / 255, green: 20 / 255, blue: 26 / 255, alpha: 0.78),
            border: NSColor.white.withAlphaComponent(0.14)
        )

        var x = pillRect.minX + pillHorizontalPadding
        for (index, segment) in segments.enumerated() {
            let font = segment.isKey ? keyFont : textFont
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(segment.isKey ? 1.0 : 0.88),
            ]
            let textSize = (segment.text as NSString).size(withAttributes: attributes)
            if segment.isKey {
                let chipRect = CGRect(
                    x: x,
                    y: pillRect.midY - chipHeight / 2,
                    width: segmentWidths[index],
                    height: chipHeight
                )
                drawRoundedBackground(
                    chipRect,
                    radius: 4,
                    fill: NSColor.white.withAlphaComponent(0.12),
                    border: NSColor.white.withAlphaComponent(0.16)
                )
                (segment.text as NSString).draw(
                    at: CGPoint(x: chipRect.minX + (chipRect.width - textSize.width) / 2,
                                y: chipRect.midY - textSize.height / 2),
                    withAttributes: attributes
                )
            } else {
                (segment.text as NSString).draw(
                    at: CGPoint(x: x, y: pillRect.midY - textSize.height / 2),
                    withAttributes: attributes
                )
            }
            x += segmentWidths[index] + segmentGap
        }
    }

    private func drawRoundedBackground(_ rect: CGRect, radius: CGFloat, fill: NSColor, border: NSColor) {
        let background = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill()
        background.fill()
        border.setStroke()
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        outline.lineWidth = 0.5
        outline.stroke()
    }
}

// MARK: - Window / View

/// 截屏遮罩必须用 NSPanel + nonactivatingPanel，才能稳定盖在其他 App 的全屏 Space 上。
/// 普通 NSWindow 即使写了 fullScreenAuxiliary，窗口服务器仍常钉在桌面 Space；再配上
/// NSApp.activate 还会把副屏全屏 Space 切走（双屏「全屏那块截不了」的根因）。
final class OverlayWindow: NSPanel {
    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
    }

    // isFloatingPanel sets the level to .floating. Only lift the screen hosting the
    // visible toolbar, above the Dock but below the menu bar and popup windows.
    func updateToolbarLevel(visible: Bool) {
        let aboveDock = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        let desired: NSWindow.Level = visible ? aboveDock : .floating
        if level != desired { level = desired }
    }

    override var canBecomeKey: Bool { true }
}

final class SelectionOverlayView: NSView {
    private let controller: SelectionOverlayController
    private let screenFrame: CGRect
    private var trackingArea: NSTrackingArea?

    init(controller: SelectionOverlayController, screenFrame: CGRect) {
        self.controller = controller
        self.screenFrame = screenFrame
        // 窗口内容区原点为 (0,0)；全局坐标 = 本地 + screenFrame.origin
        super.init(frame: CGRect(origin: .zero, size: screenFrame.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SelectionOverlayView 只在代码里创建，不支持 coder 初始化")
    }

    override var acceptsFirstResponder: Bool { true }

    /// 快捷键从其他 App 拉起遮罩时，第一下点击仍要开始框选，不能只用来激活窗口。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    /// 接管系统光标更新，避免 AppKit 在重绘或跨子视图时偷偷重置回默认箭头。
    override func cursorUpdate(with event: NSEvent) {
        controller.updateHoverCursor(at: globalLocation(of: event))
    }

    override func resetCursorRects() {
        // 不调用 super，防止 AppKit 添加默认 arrow cursor rect。
    }

    override func draw(_ dirtyRect: NSRect) {
        controller.drawOverlay(in: self, screenFrame: screenFrame)
    }

    override func mouseDown(with event: NSEvent) {
        controller.beginDrag(at: globalLocation(of: event))
    }

    override func mouseDragged(with event: NSEvent) {
        controller.updateDrag(to: globalLocation(of: event))
    }

    override func mouseUp(with event: NSEvent) {
        controller.endDrag(at: globalLocation(of: event))
    }

    override func mouseMoved(with event: NSEvent) {
        controller.updateHoverCursor(at: globalLocation(of: event))
    }

    /// 与绘制使用同一套 screenFrame 映射，避免 convertToScreen 与选区坐标系漂移。
    private func globalLocation(of event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x + screenFrame.minX, y: local.y + screenFrame.minY)
    }
}

// MARK: - 精简悬浮工具栏（二层下拉收口：图形▾ / 颜色▾ / 录屏▾）

@MainActor
final class AnnotateToolDock: NSStackView {
    enum HistoryTag: Int {
        case undo = 1
        case redo = 2
    }

    enum ActionTag: Int {
        case cancel = 1
        case confirm = 2
        case stage = 3
        case save = 4
    }

    static let brandYellow = NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 1)
    static let darkInk = NSColor(srgbRed: 24 / 255, green: 24 / 255, blue: 27 / 255, alpha: 1)
    static let recordRed = NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1)
    static let popoverBackground = NSColor(srgbRed: 29 / 255, green: 32 / 255, blue: 41 / 255, alpha: 1)

    /// dock 内容尺寸变化（OCR 展开 / 临时提示）时通知 controller 重新落位。
    var onNeedsLayout: (() -> Void)?

    private var shapeButton: DockItemButton?
    private var textButton: DockItemButton?
    private var mosaicButton: DockItemButton?
    private var styleButton: DockItemButton?
    private var recordButton: DockItemButton?
    private var ocrButton: DockItemButton?
    private var undoButton: DockItemButton?
    private var redoButton: DockItemButton?
    private var copyAllButton: OCRCopyButton?
    private var ocrStatus: NSTextField?
    private var transientStatus: NSTextField?
    private var transientGeneration = 0
    private var lastShapeTag = 2

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    init(
        target: SelectionOverlayController,
        selectedToolTag: Int?,
        selectedColorIndex: Int,
        selectedStrokeTag: Int,
        recordingEnabled: Bool
    ) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 3
        edgeInsets = NSEdgeInsets(top: 5, left: 7, bottom: 5, right: 7)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 22 / 255, green: 24 / 255, blue: 31 / 255, alpha: 0.96).cgColor
        layer?.cornerRadius = 11
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.5
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.4
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        if let selectedToolTag, [2, 3, 4].contains(selectedToolTag) {
            lastShapeTag = selectedToolTag
        }

        // 1. 图形▾（矩形/箭头/直线收口）
        let shape = DockItemButton(
            icon: .symbol(Self.shapeSymbol(forTag: lastShapeTag)),
            toolTip: "图形标注（矩形 / 箭头 / 直线）",
            showsCaret: true,
            target: target,
            action: #selector(SelectionOverlayController.shapeCaretTapped(_:))
        )
        shapeButton = shape
        addArrangedSubview(shape)

        // 2. 文字 / 3. 打码（高频直达）
        let text = DockItemButton(
            icon: .symbol("textformat"),
            toolTip: "文字标注",
            target: target,
            action: #selector(SelectionOverlayController.toolButtonTapped(_:))
        )
        text.tag = 1
        textButton = text
        addArrangedSubview(text)

        let mosaic = DockItemButton(
            icon: .symbol("checkerboard.rectangle"),
            toolTip: "打码遮挡",
            target: target,
            action: #selector(SelectionOverlayController.toolButtonTapped(_:))
        )
        mosaic.tag = 5
        mosaicButton = mosaic
        addArrangedSubview(mosaic)

        // 4. 颜色/粗细▾（当前颜色圆点 + 下拉）
        let color = SelectionOverlayController.palette[
            SelectionOverlayController.palette.indices.contains(selectedColorIndex) ? selectedColorIndex : 0
        ]
        let style = DockItemButton(
            icon: .colorDot(NSColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a)),
            toolTip: "颜色与粗细",
            showsCaret: true,
            target: target,
            action: #selector(SelectionOverlayController.styleCaretTapped(_:))
        )
        styleButton = style
        addArrangedSubview(style)

        appendSeparator()

        // 5. 撤销 / 重做
        let undo = DockItemButton(
            icon: .symbol("arrow.uturn.backward"),
            toolTip: "撤销 ⌘Z",
            target: target,
            action: #selector(SelectionOverlayController.historyButtonTapped(_:))
        )
        undo.tag = HistoryTag.undo.rawValue
        let redo = DockItemButton(
            icon: .symbol("arrow.uturn.forward"),
            toolTip: "重做 ⇧⌘Z",
            target: target,
            action: #selector(SelectionOverlayController.historyButtonTapped(_:))
        )
        redo.tag = HistoryTag.redo.rawValue
        undoButton = undo
        redoButton = redo
        addArrangedSubview(undo)
        addArrangedSubview(redo)

        appendSeparator()

        // 6. 能力区：取字 / 贴图 / 暂存 / 录屏▾
        let ocr = DockItemButton(
            icon: .symbol("text.viewfinder"),
            toolTip: "选区取字 OCR",
            target: target,
            action: #selector(SelectionOverlayController.ocrTapped(_:))
        )
        ocrButton = ocr
        addArrangedSubview(ocr)

        let pin = DockItemButton(
            icon: .symbol("pin"),
            toolTip: "贴图并复制（一步完成，无需再点对号）",
            target: target,
            action: #selector(SelectionOverlayController.pinButtonTapped(_:))
        )
        pin.tintOverride = NSColor(srgbRed: 254 / 255, green: 240 / 255, blue: 138 / 255, alpha: 1)
        addArrangedSubview(pin)

        let stage = DockItemButton(
            icon: .symbol("plus.square"),
            toolTip: "加入暂存条（直接完成）",
            target: target,
            action: #selector(SelectionOverlayController.confirmButtonTapped(_:))
        )
        stage.tag = ActionTag.stage.rawValue
        addArrangedSubview(stage)

        let record = DockItemButton(
            icon: .symbol("record.circle"),
            toolTip: recordingEnabled ? "录屏（选区 / 快捷切全屏 F）" : "录屏（仅截图选区可用）",
            showsCaret: true,
            target: target,
            action: #selector(SelectionOverlayController.recordCaretTapped(_:))
        )
        record.tintOverride = NSColor(srgbRed: 252 / 255, green: 165 / 255, blue: 165 / 255, alpha: 1)
        record.isEnabled = recordingEnabled
        record.alphaValue = recordingEnabled ? 1 : 0.38
        recordButton = record
        addArrangedSubview(record)

        appendSeparator()

        // 7. 下载 / 取消 / 完成复制
        let save = DockItemButton(
            icon: .symbol("arrow.down.to.line"),
            toolTip: "下载截图（保存为 JPG）",
            target: target,
            action: #selector(SelectionOverlayController.confirmButtonTapped(_:))
        )
        save.tag = ActionTag.save.rawValue
        addArrangedSubview(save)

        let cancel = DockItemButton(
            icon: .symbol("xmark"),
            toolTip: "取消 Esc",
            target: target,
            action: #selector(SelectionOverlayController.confirmButtonTapped(_:))
        )
        cancel.tag = ActionTag.cancel.rawValue
        addArrangedSubview(cancel)

        let confirm = DockItemButton(
            icon: .symbol("checkmark"),
            toolTip: "完成并复制 ↩",
            target: target,
            action: #selector(SelectionOverlayController.confirmButtonTapped(_:))
        )
        confirm.tag = ActionTag.confirm.rawValue
        confirm.isPrimary = true
        addArrangedSubview(confirm)

        // 动态区：OCR 状态与「复制全部文字」、临时提示
        let copy = OCRCopyButton(title: "", target: target, action: #selector(SelectionOverlayController.copyAllOCRTapped(_:)))
        copy.isBordered = false
        copy.resetFeedback()
        copy.heightAnchor.constraint(equalToConstant: DockItemButton.height).isActive = true
        copy.widthAnchor.constraint(equalToConstant: ceil(copy.intrinsicContentSize.width) + 14).isActive = true
        copy.isHidden = true
        copyAllButton = copy
        addArrangedSubview(copy)

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .white
        status.isHidden = true
        ocrStatus = status
        addArrangedSubview(status)

        let transient = NSTextField(labelWithString: "")
        transient.font = .systemFont(ofSize: 11, weight: .medium)
        transient.textColor = NSColor(srgbRed: 254 / 255, green: 240 / 255, blue: 138 / 255, alpha: 1)
        transient.isHidden = true
        transientStatus = transient
        addArrangedSubview(transient)

        selectTool(tag: selectedToolTag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AnnotateToolDock 只在代码里创建")
    }

    static func shapeSymbol(forTag tag: Int) -> String {
        switch tag {
        case 3: return "line.diagonal"
        case 4: return "arrow.up.right"
        default: return "rectangle"
        }
    }

    // MARK: 状态更新

    func setOCR(active: Bool, status: String?, canCopy: Bool) {
        ocrButton?.isSelected = active
        copyAllButton?.resetFeedback()
        copyAllButton?.isHidden = !canCopy
        ocrStatus?.stringValue = status ?? ""
        ocrStatus?.isHidden = status == nil
        invalidateIntrinsicContentSize()
        onNeedsLayout?()
    }

    func showTransientStatus(_ text: String) {
        transientGeneration += 1
        let generation = transientGeneration
        transientStatus?.stringValue = text
        transientStatus?.isHidden = false
        invalidateIntrinsicContentSize()
        onNeedsLayout?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.transientGeneration == generation else { return }
            self.transientStatus?.isHidden = true
            self.invalidateIntrinsicContentSize()
            self.onNeedsLayout?()
        }
    }

    func selectTool(tag: Int?) {
        if let tag, [2, 3, 4].contains(tag) {
            lastShapeTag = tag
            shapeButton?.icon = .symbol(Self.shapeSymbol(forTag: tag))
        }
        shapeButton?.isSelected = tag.map { [2, 3, 4].contains($0) } ?? false
        textButton?.isSelected = tag == 1
        mosaicButton?.isSelected = tag == 5
    }

    func selectColor(index: Int) {
        guard SelectionOverlayController.palette.indices.contains(index) else { return }
        let color = SelectionOverlayController.palette[index]
        styleButton?.icon = .colorDot(NSColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a))
    }

    func selectStroke(tag: Int) {
        // 粗细只影响弹层选中态；主栏无独立控件。
    }

    func setRecordingScope(_ scope: RecordingScope) {
        recordButton?.dangerActive = scope == .fullscreen
    }

    func updateHistoryEnabled(canUndo: Bool, canRedo: Bool) {
        undoButton?.isEnabled = canUndo
        redoButton?.isEnabled = canRedo
        undoButton?.alphaValue = canUndo ? 1 : 0.38
        redoButton?.alphaValue = canRedo ? 1 : 0.38
    }

    // MARK: 弹层选项控件工厂（DockPopover 复用）

    /// 对齐零内缩的 NSButton，弹层内选项使用。
    final class DockButton: NSButton {
        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    }

    static func makePopoverTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.56)
        return label
    }

    static func makeShapeOption(
        toolTag: Int,
        title: String,
        selected: Bool,
        target: SelectionOverlayController
    ) -> NSView {
        let option = PopoverShapeOptionButton(
            symbolName: shapeSymbol(forTag: toolTag),
            title: title,
            selected: selected,
            target: target,
            action: #selector(SelectionOverlayController.shapeOptionTapped(_:))
        )
        option.tag = toolTag
        return option
    }

    private final class SwatchFillView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    static func makeSwatchButton(
        color: AnnotationColor,
        index: Int,
        selected: Bool,
        target: SelectionOverlayController
    ) -> NSButton {
        let button = DockButton(title: "", target: target, action: #selector(SelectionOverlayController.colorSwatchTapped(_:)))
        button.tag = index
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 12
        button.layer?.masksToBounds = true
        button.layer?.backgroundColor = NSColor.clear.cgColor
        button.layer?.borderWidth = selected ? 2 : 0
        button.layer?.borderColor = selected ? NSColor.white.cgColor : NSColor.clear.cgColor
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let swatch = SwatchFillView()
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 7.5
        swatch.layer?.masksToBounds = true
        swatch.layer?.backgroundColor = NSColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a).cgColor
        swatch.layer?.borderWidth = 0.75
        swatch.layer?.borderColor = NSColor.black.withAlphaComponent(0.25).cgColor
        swatch.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(swatch)
        NSLayoutConstraint.activate([
            swatch.widthAnchor.constraint(equalToConstant: 15),
            swatch.heightAnchor.constraint(equalToConstant: 15),
            swatch.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            swatch.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        return button
    }

    static func makeStrokeOption(
        preset: SelectionOverlayController.StrokePreset,
        selected: Bool,
        target: SelectionOverlayController
    ) -> PopoverStrokeOptionButton {
        let dotDiameter: CGFloat = {
            switch preset {
            case .fine: return 4
            case .medium: return 6
            case .thick: return 8.5
            }
        }()
        let option = PopoverStrokeOptionButton(
            title: preset.tip,
            dotDiameter: dotDiameter,
            selected: selected,
            target: target,
            action: #selector(SelectionOverlayController.strokePresetTapped(_:))
        )
        option.tag = preset.rawValue
        option.toolTip = "粗细：\(preset.tip)（线条/马赛克块）"
        return option
    }

    static func makeRecordOption(
        scope: RecordingScope,
        selected: Bool,
        target: SelectionOverlayController
    ) -> NSView {
        let title = scope == .selection ? "录制当前选区" : "切换为全屏录屏"
        let keyChip = scope == .selection ? "R" : "F"
        let symbol = scope == .selection ? "rectangle.dashed" : "arrow.up.left.and.arrow.down.right"
        let option = PopoverRecordOptionButton(
            symbolName: symbol,
            title: title,
            keyChip: keyChip,
            selected: selected,
            target: target,
            action: #selector(SelectionOverlayController.recordScopeTapped(_:))
        )
        option.tag = scope == .fullscreen ? 1 : 0
        return option
    }

    static func makeRecordStartButton(scope: RecordingScope, target: SelectionOverlayController) -> NSView {
        let title = scope == .fullscreen ? "开始全屏录屏" : "开始录制当前选区"
        return PopoverRecordStartButton(
            title: title,
            target: target,
            action: #selector(SelectionOverlayController.recordStartTapped(_:))
        )
    }

    /// 弹层内的水平分隔线（与工具栏分隔符同一视觉语言）。
    static func makePopoverDivider() -> NSView {
        let separator = NSView()
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        separator.widthAnchor.constraint(equalToConstant: 206).isActive = true
        return separator
    }

    private func appendSeparator() {
        let separator = NSView()
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 16).isActive = true
        addArrangedSubview(separator)
    }
}

// MARK: - 自绘工具栏按钮（图标 / 颜色圆点 / 小三角同一垂直中轴）

/// 不依赖 NSButton 的 baseline 与 alignmentRectInsets：
/// 1. SF Symbol 使用原生矢量配色（paletteColors）按 1:1 原始点尺寸绘制，不做非整数拉伸，杜绝发虚与大小不一；
/// 2. 首次探测每个符号的真实非透明像素包围盒（ink center），精确修正垂直/水平视觉偏移并吸附像素网格；
/// 3. 颜色圆点、主图标与下拉小三角严格对齐在同一垂直中轴（bounds.midY）。
final class DockItemButton: NSControl {
    enum Icon {
        case symbol(String)
        case colorDot(NSColor)
    }

    var icon: Icon {
        didSet { needsDisplay = true }
    }
    var showsCaret: Bool {
        didSet { needsDisplay = true }
    }
    var isSelected = false {
        didSet { needsDisplay = true }
    }
    var isPrimary = false {
        didSet { needsDisplay = true }
    }
    var isExpanded = false {
        didSet { needsDisplay = true }
    }
    var dangerActive = false {
        didSet { needsDisplay = true }
    }
    var tintOverride: NSColor? {
        didSet { needsDisplay = true }
    }

    private var hovered = false
    private var pressed = false

    static let height: CGFloat = 26
    private static let slot: CGFloat = 15
    private static let caretWidth: CGFloat = 7
    private static let caretGap: CGFloat = 3
    private static let padH: CGFloat = 6

    /// 缓存每个 SF Symbol 的视觉中心偏移（相对 image.size 几何中心），保证所有图标严格垂直/水平视觉居中。
    private static var symbolCenterOffsetCache: [String: CGVector] = [:]

    init(icon: Icon, toolTip: String, showsCaret: Bool = false, target: AnyObject?, action: Selector?) {
        self.icon = icon
        self.showsCaret = showsCaret
        super.init(frame: .zero)
        self.toolTip = toolTip
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        widthAnchor.constraint(equalToConstant: Self.width(showsCaret: showsCaret)).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DockItemButton 只在代码里创建")
    }

    private static func width(showsCaret: Bool) -> CGFloat {
        showsCaret ? (padH * 2 + slot + caretGap + caretWidth) : (padH * 2 + slot)
    }

    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        needsDisplay = true
        guard wasPressed, isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        sendAction(action, to: target)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

        let background: NSColor? = {
            if dangerActive { return AnnotateToolDock.recordRed }
            if isSelected || isPrimary { return AnnotateToolDock.brandYellow }
            if pressed { return NSColor.white.withAlphaComponent(0.20) }
            if hovered { return NSColor.white.withAlphaComponent(0.14) }
            return nil
        }()
        if let background {
            background.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }

        let tint: NSColor = {
            if dangerActive { return .white }
            if isSelected || isPrimary { return AnnotateToolDock.darkInk }
            return tintOverride ?? NSColor.white.withAlphaComponent(0.88)
        }()

        let slotCenterX = showsCaret ? (Self.padH + Self.slot / 2) : bounds.midX
        let centerY = bounds.midY

        switch icon {
        case .symbol(let name):
            let pointSize = Self.opticalPointSize(for: name)
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium, scale: .medium)
                .applying(.init(paletteColors: [tint]))
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let offset = Self.opticalCenterOffset(for: name, pointSize: pointSize, base: image)
                let size = image.size
                // 按 1:1 原始点尺寸绘制并吸附到屏幕物理像素网格，既锐利又不破坏符号统一字重。
                let drawRect = CGRect(
                    x: snap(slotCenterX - size.width / 2 - offset.dx),
                    y: snap(centerY - size.height / 2 - offset.dy),
                    width: size.width,
                    height: size.height
                )
                image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
            }
        case .colorDot(let color):
            let diameter: CGFloat = 13
            let dotRect = CGRect(
                x: snap(slotCenterX - diameter / 2),
                y: snap(centerY - diameter / 2),
                width: diameter,
                height: diameter
            )
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            NSColor.white.withAlphaComponent(0.92).setStroke()
            let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            ring.stroke()
        }

        if showsCaret {
            let caretCenterX = Self.padH + Self.slot + Self.caretGap + Self.caretWidth / 2
            let caretName = isExpanded ? "chevron.up" : "chevron.down"
            let caretPointSize: CGFloat = 7.5
            let caretColor = tint.withAlphaComponent(isExpanded ? 1 : 0.80)
            let caretConfig = NSImage.SymbolConfiguration(pointSize: caretPointSize, weight: .bold, scale: .small)
                .applying(.init(paletteColors: [caretColor]))
            if let caretImage = NSImage(systemSymbolName: caretName, accessibilityDescription: nil)?
                .withSymbolConfiguration(caretConfig) {
                let offset = Self.opticalCenterOffset(for: caretName, pointSize: caretPointSize, base: caretImage)
                // 朝下的 V 形视觉重心偏下，微提 0.5pt 与左侧图标达到视觉等高对齐。
                let opticalBiasY: CGFloat = isExpanded ? -0.25 : 0.5
                let size = caretImage.size
                let caretRect = CGRect(
                    x: snap(caretCenterX - size.width / 2 - offset.dx),
                    y: snap(centerY - size.height / 2 - offset.dy + opticalBiasY),
                    width: size.width,
                    height: size.height
                )
                caretImage.draw(in: caretRect, from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }

    /// 按真实 ink 包围盒校准每个 SF Symbol 的光学字号，让整排图标高度/视觉体量统一落在 ~12–13.5pt。
    private static func opticalPointSize(for symbolName: String) -> CGFloat {
        switch symbolName {
        case "rectangle", "checkerboard.rectangle": return 12.5
        case "textformat": return 13.5
        case "plus.square": return 13.5
        case "pin": return 11.5
        case "record.circle": return 12.5
        case "xmark", "checkmark": return 13
        case "line.diagonal", "arrow.up.right": return 12.5
        default: return 13
        }
    }

    /// 探测 SF Symbol 在离屏位图中的真实可见像素包围盒，返回其中心相对 `image.size` 中心的偏移量（AppKit 坐标系，y 向上）。
    static func opticalCenterOffset(for name: String, pointSize: CGFloat, base: NSImage) -> CGVector {
        let key = "\(name)@\(pointSize)"
        if let cached = symbolCenterOffsetCache[key] { return cached }

        let size = base.size
        let scale: CGFloat = 2
        let w = max(1, Int(ceil(size.width * scale)))
        let h = max(1, Int(ceil(size.height * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = ctx.data else {
            return .zero
        }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        ctx.scaleBy(x: scale, y: scale)
        base.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        let bytes = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                if bytes[(y * w + x) * 4 + 3] > 16 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else {
            symbolCenterOffsetCache[key] = .zero
            return .zero
        }
        // CGBitmapContext 内存行 y=0 是顶部（maxY in AppKit）；转换为 AppKit y 向上坐标。
        let inkMidX = (CGFloat(minX + maxX + 1) / 2) / scale
        let inkMidY = size.height - (CGFloat(minY + maxY + 1) / 2) / scale
        let offset = CGVector(dx: inkMidX - size.width / 2, dy: inkMidY - size.height / 2)
        symbolCenterOffsetCache[key] = offset
        return offset
    }
}

// MARK: - 工具栏二层弹层

/// 图形 / 颜色粗细 / 录屏范围的二层弹层：不透明暗色背景 + 细描边，
/// 落位由 DockPopoverLayout 计算（靠近屏幕底部时自动向上展开）。
final class DockPopover: NSView {
    enum Kind {
        case shape
        case style
        case record
    }

    let kind: Kind

    private var swatchButtons: [NSButton] = []
    private var strokeButtons: [PopoverStrokeOptionButton] = []
    /// 录屏弹层的可刷新控件引用（音频开关变化时保持弹层打开并就地更新）。
    private var scopeButtons: [PopoverRecordOptionButton] = []
    private var audioRows: [PopoverAudioToggleRow] = []
    private var micWarningRow: PopoverMicWarningRow?
    private var audioSummaryRow: PopoverAudioSummaryRow?
    private var recordStartButton: PopoverRecordStartButton?
    private var recordStack: NSStackView?

    init(
        kind: Kind,
        selectedShapeTag: Int?,
        selectedColorIndex: Int,
        selectedStrokeTag: Int,
        scope: RecordingScope,
        systemAudio: Bool = false,
        microphone: Bool = false,
        micWanted: Bool = false,
        micDenied: Bool = false,
        target: SelectionOverlayController
    ) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = AnnotateToolDock.popoverBackground.cgColor
        layer?.cornerRadius = 11
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.borderWidth = 1
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.55
        layer?.shadowRadius = 20
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
        ])

        switch kind {
        case .shape:
            stack.addArrangedSubview(AnnotateToolDock.makePopoverTitle("图形标注"))
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 5
            for tool in [2, 4, 3] { // 矩形 / 箭头 / 直线
                let title = tool == 2 ? "矩形" : tool == 4 ? "箭头" : "直线"
                row.addArrangedSubview(AnnotateToolDock.makeShapeOption(
                    toolTag: tool,
                    title: title,
                    selected: selectedShapeTag == tool,
                    target: target
                ))
            }
            stack.addArrangedSubview(row)

        case .style:
            stack.addArrangedSubview(AnnotateToolDock.makePopoverTitle("颜色"))
            let swatchRow = NSStackView()
            swatchRow.orientation = .horizontal
            swatchRow.spacing = 8
            for (index, color) in SelectionOverlayController.palette.enumerated() {
                let button = AnnotateToolDock.makeSwatchButton(
                    color: color,
                    index: index,
                    selected: index == selectedColorIndex,
                    target: target
                )
                swatchButtons.append(button)
                swatchRow.addArrangedSubview(button)
            }
            stack.addArrangedSubview(swatchRow)
            stack.addArrangedSubview(AnnotateToolDock.makePopoverTitle("线条 / 马赛克粗细"))
            let strokeRow = NSStackView()
            strokeRow.orientation = .horizontal
            strokeRow.spacing = 5
            for preset in SelectionOverlayController.StrokePreset.allCases {
                let button = AnnotateToolDock.makeStrokeOption(
                    preset: preset,
                    selected: preset.rawValue == selectedStrokeTag,
                    target: target
                )
                strokeButtons.append(button)
                strokeRow.addArrangedSubview(button)
            }
            stack.addArrangedSubview(strokeRow)

        case .record:
            recordStack = stack
            stack.addArrangedSubview(AnnotateToolDock.makePopoverTitle("录制范围"))
            let selectionOption = AnnotateToolDock.makeRecordOption(
                scope: .selection,
                selected: scope == .selection,
                target: target
            )
            let fullscreenOption = AnnotateToolDock.makeRecordOption(
                scope: .fullscreen,
                selected: scope == .fullscreen,
                target: target
            )
            scopeButtons = [selectionOption, fullscreenOption].compactMap { $0 as? PopoverRecordOptionButton }
            stack.addArrangedSubview(selectionOption)
            stack.addArrangedSubview(fullscreenOption)
            stack.addArrangedSubview(AnnotateToolDock.makePopoverDivider())

            stack.addArrangedSubview(AnnotateToolDock.makePopoverTitle("音频（记住上次选择）"))
            let sysRow = PopoverAudioToggleRow(
                symbolName: "speaker.wave.2",
                name: "系统声音",
                desc: "应用播放与提示音",
                on: systemAudio,
                tag: 0,
                target: target,
                action: #selector(SelectionOverlayController.recordAudioTapped(_:))
            )
            let micRow = PopoverAudioToggleRow(
                symbolName: "mic",
                name: "麦克风",
                desc: micDenied ? "需在系统设置授予麦克风权限" : "解说语音（默认设备）",
                on: microphone,
                tag: 1,
                target: target,
                action: #selector(SelectionOverlayController.recordAudioTapped(_:))
            )
            audioRows = [sysRow, micRow]
            stack.addArrangedSubview(sysRow)
            stack.addArrangedSubview(micRow)

            let warning = PopoverMicWarningRow(
                target: target,
                action: #selector(SelectionOverlayController.openMicSettingsTapped(_:))
            )
            warning.isHidden = !(micWanted && micDenied)
            micWarningRow = warning
            stack.addArrangedSubview(warning)

            let summary = PopoverAudioSummaryRow(system: systemAudio, microphone: microphone)
            audioSummaryRow = summary
            stack.addArrangedSubview(summary)

            let start = AnnotateToolDock.makeRecordStartButton(scope: scope, target: target)
            recordStartButton = start as? PopoverRecordStartButton
            stack.addArrangedSubview(start)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DockPopover 只在代码里创建")
    }

    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    /// 颜色 / 粗细选择后弹层保持打开，仅刷新选中态。
    func refreshStyle(colorIndex: Int, strokeTag: Int) {
        for (index, button) in swatchButtons.enumerated() {
            button.layer?.borderWidth = index == colorIndex ? 2 : 0
            button.layer?.borderColor = index == colorIndex ? NSColor.white.cgColor : NSColor.clear.cgColor
        }
        for button in strokeButtons {
            button.isSelected = button.tag == strokeTag
        }
    }

    /// 录屏弹层就地刷新：范围选中态、音频开关、权限提示、摘要与开始按钮文案。
    func updateRecording(scope: RecordingScope, systemAudio: Bool, microphone: Bool, micWanted: Bool, micDenied: Bool) {
        for button in scopeButtons {
            button.isSelected = (button.tag == 1) == (scope == .fullscreen)
        }
        for row in audioRows {
            row.isOn = row.tag == 0 ? systemAudio : microphone
            if row.tag == 1 {
                row.descText = micDenied ? "需在系统设置授予麦克风权限" : "解说语音（默认设备）"
            }
        }
        micWarningRow?.isHidden = !(micWanted && micDenied)
        audioSummaryRow?.system = systemAudio
        audioSummaryRow?.microphone = microphone
        recordStartButton?.titleText = scope == .fullscreen ? "开始全屏录屏" : "开始录制当前选区"
        recordStack?.layoutSubtreeIfNeeded()
    }
}

// MARK: - 弹层自绘选项控件（避免无边框 NSButton 忽略 contentTintColor 文字着色与排版偏移）

class PopoverControlBase: NSControl {
    var hovered = false { didSet { needsDisplay = true } }
    var pressed = false { didSet { needsDisplay = true } }

    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { guard isEnabled else { return }; pressed = true }
    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        guard wasPressed, isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        sendAction(action, to: target)
    }

    func snap(_ value: CGFloat) -> CGFloat {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        return (value * scale).rounded() / scale
    }

    func drawSymbol(_ name: String, pointSize: CGFloat, tint: NSColor, center: CGPoint) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium, scale: .medium)
            .applying(.init(paletteColors: [tint]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let offset = DockItemButton.opticalCenterOffset(for: name, pointSize: pointSize, base: image)
        let size = image.size
        let rect = CGRect(
            x: snap(center.x - size.width / 2 - offset.dx),
            y: snap(center.y - size.height / 2 - offset.dy),
            width: size.width,
            height: size.height
        )
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }
}

/// 图形标注选项卡片（上图下文，精准居中 + 悬停/选中态）。
private final class PopoverShapeOptionButton: PopoverControlBase {
    private let symbolName: String
    private let titleText: String
    var isSelected: Bool { didSet { needsDisplay = true } }

    init(symbolName: String, title: String, selected: Bool, target: AnyObject?, action: Selector?) {
        self.symbolName = symbolName
        self.titleText = title
        self.isSelected = selected
        super.init(frame: .zero)
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 48).isActive = true
        widthAnchor.constraint(equalToConstant: 58).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg: NSColor = isSelected
            ? AnnotateToolDock.brandYellow
            : (pressed ? NSColor.white.withAlphaComponent(0.20)
                : (hovered ? NSColor.white.withAlphaComponent(0.15) : NSColor.white.withAlphaComponent(0.07)))
        bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()

        let fg: NSColor = isSelected ? AnnotateToolDock.darkInk : NSColor.white.withAlphaComponent(0.90)
        let pt: CGFloat = symbolName == "rectangle" ? 13 : 12.5
        drawSymbol(symbolName, pointSize: pt, tint: fg, center: CGPoint(x: bounds.midX, y: bounds.maxY - 17))

        let font = NSFont.systemFont(ofSize: 11, weight: isSelected ? .semibold : .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let textSize = (titleText as NSString).size(withAttributes: attrs)
        let textOrigin = CGPoint(x: snap(bounds.midX - textSize.width / 2), y: snap(7))
        (titleText as NSString).draw(at: textOrigin, withAttributes: attrs)
    }
}

/// 线宽选项按钮（左实心粗细圆点 + 右文字，严格水平垂直居中）。
final class PopoverStrokeOptionButton: PopoverControlBase {
    private let titleText: String
    private let dotDiameter: CGFloat
    var isSelected: Bool { didSet { needsDisplay = true } }

    init(title: String, dotDiameter: CGFloat, selected: Bool, target: AnyObject?, action: Selector?) {
        self.titleText = title
        self.dotDiameter = dotDiameter
        self.isSelected = selected
        super.init(frame: .zero)
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        widthAnchor.constraint(equalToConstant: 56).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg: NSColor = isSelected
            ? AnnotateToolDock.brandYellow
            : (pressed ? NSColor.white.withAlphaComponent(0.20)
                : (hovered ? NSColor.white.withAlphaComponent(0.15) : NSColor.white.withAlphaComponent(0.08)))
        bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()

        let fg: NSColor = isSelected ? AnnotateToolDock.darkInk : NSColor.white.withAlphaComponent(0.90)
        let font = NSFont.systemFont(ofSize: 11, weight: isSelected ? .semibold : .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let textSize = (titleText as NSString).size(withAttributes: attrs)
        let gap: CGFloat = 5
        let totalWidth = dotDiameter + gap + textSize.width
        let startX = snap(bounds.midX - totalWidth / 2)

        let dotRect = CGRect(
            x: startX,
            y: snap(bounds.midY - dotDiameter / 2),
            width: dotDiameter,
            height: dotDiameter
        )
        fg.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let textOrigin = CGPoint(
            x: snap(startX + dotDiameter + gap),
            y: snap(bounds.midY - textSize.height / 2)
        )
        (titleText as NSString).draw(at: textOrigin, withAttributes: attrs)
    }
}

/// 录屏范围选项行（左图标+文案，右快捷键徽标）。
private final class PopoverRecordOptionButton: PopoverControlBase {
    private let symbolName: String
    private let titleText: String
    private let keyChip: String
    var isSelected: Bool { didSet { needsDisplay = true } }

    init(symbolName: String, title: String, keyChip: String, selected: Bool, target: AnyObject?, action: Selector?) {
        self.symbolName = symbolName
        self.titleText = title
        self.keyChip = keyChip
        self.isSelected = selected
        super.init(frame: .zero)
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        widthAnchor.constraint(equalToConstant: 206).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg: NSColor = isSelected
            ? NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 0.24)
            : (pressed ? NSColor.white.withAlphaComponent(0.18)
                : (hovered ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.06)))
        bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        if isSelected {
            NSColor(srgbRed: 248 / 255, green: 113 / 255, blue: 113 / 255, alpha: 0.55).setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
            ring.lineWidth = 1
            ring.stroke()
        }

        let fg: NSColor = isSelected
            ? NSColor(srgbRed: 254 / 255, green: 202 / 255, blue: 202 / 255, alpha: 1)
            : NSColor.white.withAlphaComponent(0.92)
        drawSymbol(symbolName, pointSize: 12, tint: fg, center: CGPoint(x: 17, y: bounds.midY))

        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let textSize = (titleText as NSString).size(withAttributes: attrs)
        (titleText as NSString).draw(
            at: CGPoint(x: 31, y: snap(bounds.midY - textSize.height / 2)),
            withAttributes: attrs
        )

        let chipRect = CGRect(x: bounds.maxX - 28, y: snap(bounds.midY - 9), width: 19, height: 18)
        NSColor.white.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4).fill()
        let keyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.84),
        ]
        let keySize = (keyChip as NSString).size(withAttributes: keyAttrs)
        (keyChip as NSString).draw(
            at: CGPoint(x: snap(chipRect.midX - keySize.width / 2), y: snap(chipRect.midY - keySize.height / 2)),
            withAttributes: keyAttrs
        )
    }
}

/// 音频开关行（左图标 + 名称/描述，右自绘 Switch；整行可点）。
private final class PopoverAudioToggleRow: PopoverControlBase {
    private let symbolName: String
    private let nameText: String
    var descText: String { didSet { needsDisplay = true } }
    var isOn: Bool { didSet { needsDisplay = true } }

    init(
        symbolName: String,
        name: String,
        desc: String,
        on: Bool,
        tag: Int,
        target: AnyObject?,
        action: Selector?
    ) {
        self.symbolName = symbolName
        self.nameText = name
        self.descText = desc
        self.isOn = on
        super.init(frame: .zero)
        self.tag = tag
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        widthAnchor.constraint(equalToConstant: 206).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg: NSColor = pressed
            ? NSColor.white.withAlphaComponent(0.16)
            : (hovered ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.05))
        bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        let iconTint = NSColor.white.withAlphaComponent(0.86)
        drawSymbol(symbolName, pointSize: 11.5, tint: iconTint, center: CGPoint(x: 16, y: bounds.midY))

        let nameFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: nameFont, .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        (nameText as NSString).draw(at: CGPoint(x: 30, y: snap(bounds.midY + 1)), withAttributes: nameAttrs)

        let descFont = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        let descAttrs: [NSAttributedString.Key: Any] = [
            .font: descFont, .foregroundColor: NSColor.white.withAlphaComponent(0.56),
        ]
        (descText as NSString).draw(at: CGPoint(x: 30, y: snap(bounds.midY - 11)), withAttributes: descAttrs)

        // 自绘 Switch：32×18 胶囊 + 14 直径圆钮，开为绿色。
        let switchSize = CGSize(width: 32, height: 18)
        let switchRect = CGRect(
            x: bounds.maxX - 8 - switchSize.width,
            y: snap(bounds.midY - switchSize.height / 2),
            width: switchSize.width,
            height: switchSize.height
        )
        let track: NSColor = isOn
            ? NSColor(srgbRed: 34 / 255, green: 197 / 255, blue: 94 / 255, alpha: 1)
            : NSColor.white.withAlphaComponent(0.22)
        track.setFill()
        NSBezierPath(roundedRect: switchRect, xRadius: switchSize.height / 2, yRadius: switchSize.height / 2).fill()

        let knobD: CGFloat = 14
        let knobX = isOn ? switchRect.maxX - 2 - knobD : switchRect.minX + 2
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: knobX, y: switchRect.midY - knobD / 2, width: knobD, height: knobD)).fill()
    }
}

/// 麦克风未授权提示条（温和黄色 + 「去开启」直达系统设置）。
private final class PopoverMicWarningRow: PopoverControlBase {
    init(target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 40).isActive = true
        widthAnchor.constraint(equalToConstant: 206).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let warnYellow = NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 1)
        warnYellow.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        warnYellow.withAlphaComponent(0.38).setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        ring.lineWidth = 1
        ring.stroke()

        let text = "未授予麦克风权限，当前将仅录画面/系统声。"
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(srgbRed: 254 / 255, green: 240 / 255, blue: 138 / 255, alpha: 1),
        ]
        let textRect = CGRect(x: 8, y: 4, width: bounds.width - 66, height: bounds.height - 8)
        (text as NSString).draw(in: textRect, withAttributes: attrs)

        let buttonRect = CGRect(x: bounds.maxX - 52, y: snap(bounds.midY - 11), width: 44, height: 22)
        AnnotateToolDock.brandYellow.setFill()
        NSBezierPath(roundedRect: buttonRect, xRadius: 5, yRadius: 5).fill()
        let buttonTitle = "去开启"
        let buttonAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .bold),
            .foregroundColor: AnnotateToolDock.darkInk,
        ]
        let titleSize = (buttonTitle as NSString).size(withAttributes: buttonAttrs)
        (buttonTitle as NSString).draw(
            at: CGPoint(x: snap(buttonRect.midX - titleSize.width / 2), y: snap(buttonRect.midY - titleSize.height / 2)),
            withAttributes: buttonAttrs
        )
    }
}

/// 输出摘要行：左「输出：H.264 MP4」，右当前音轨摘要。
private final class PopoverAudioSummaryRow: NSView {
    var system: Bool { didSet { needsDisplay = true } }
    var microphone: Bool { didSet { needsDisplay = true } }

    init(system: Bool, microphone: Bool) {
        self.system = system
        self.microphone = microphone
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 16).isActive = true
        widthAnchor.constraint(equalToConstant: 206).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func draw(_ dirtyRect: NSRect) {
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.62),
        ]
        let left = "输出：H.264 MP4"
        (left as NSString).draw(at: CGPoint(x: 2, y: 2), withAttributes: attrs)

        let labels = RecordingPlanner.audioLabels(system: system, microphone: microphone)
        let right = labels == ["静音"] ? "当前静音" : labels.joined(separator: " + ")
        let rightSize = (right as NSString).size(withAttributes: attrs)
        (right as NSString).draw(
            at: CGPoint(x: bounds.maxX - 2 - rightSize.width, y: 2),
            withAttributes: attrs
        )
    }
}

/// 自绘对角缩放光标（macOS 未公开对角 resize 光标），选区四角与贴图四角共用。
public enum DiagonalResizeCursor {
    public static let northWestSouthEast = make(northEast: false)
    public static let northEastSouthWest = make(northEast: true)

    private static func make(northEast: Bool) -> NSCursor {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size, flipped: false) { _ in
            func stroke(_ build: (NSBezierPath) -> Void, width: CGFloat, color: NSColor) {
                let path = NSBezierPath()
                build(path)
                color.setStroke()
                path.lineWidth = width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
            let draw: (NSBezierPath) -> Void = { path in
                if northEast {
                    path.move(to: NSPoint(x: 4.5, y: 4.5))
                    path.line(to: NSPoint(x: 15.5, y: 15.5))
                    path.move(to: NSPoint(x: 15.5, y: 9.5))
                    path.line(to: NSPoint(x: 15.5, y: 15.5))
                    path.line(to: NSPoint(x: 9.5, y: 15.5))
                    path.move(to: NSPoint(x: 4.5, y: 10.5))
                    path.line(to: NSPoint(x: 4.5, y: 4.5))
                    path.line(to: NSPoint(x: 10.5, y: 4.5))
                } else {
                    path.move(to: NSPoint(x: 4.5, y: 15.5))
                    path.line(to: NSPoint(x: 15.5, y: 4.5))
                    path.move(to: NSPoint(x: 9.5, y: 15.5))
                    path.line(to: NSPoint(x: 4.5, y: 15.5))
                    path.line(to: NSPoint(x: 4.5, y: 10.5))
                    path.move(to: NSPoint(x: 15.5, y: 9.5))
                    path.line(to: NSPoint(x: 15.5, y: 4.5))
                    path.line(to: NSPoint(x: 10.5, y: 4.5))
                }
            }
            stroke(draw, width: 3.4, color: NSColor.black.withAlphaComponent(0.85))
            stroke(draw, width: 1.6, color: .white)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 10, y: 10))
    }
}

/// 红色「开始录制」主操作按钮（实底正红 + 纯白文字与圆点）。
private final class PopoverRecordStartButton: PopoverControlBase {
    var titleText: String { didSet { needsDisplay = true } }

    init(title: String, target: AnyObject?, action: Selector?) {
        self.titleText = title
        super.init(frame: .zero)
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        widthAnchor.constraint(equalToConstant: 206).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg = (pressed || hovered)
            ? NSColor(srgbRed: 220 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)
            : AnnotateToolDock.recordRed
        bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()

        let font = NSFont.systemFont(ofSize: 12, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let textSize = (titleText as NSString).size(withAttributes: attrs)
        let dotD: CGFloat = 7
        let gap: CGFloat = 6
        let totalW = dotD + gap + textSize.width
        let startX = snap(bounds.midX - totalW / 2)

        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: startX, y: snap(bounds.midY - dotD / 2), width: dotD, height: dotD)).fill()
        (titleText as NSString).draw(
            at: CGPoint(x: snap(startX + dotD + gap), y: snap(bounds.midY - textSize.height / 2)),
            withAttributes: attrs
        )
    }
}
