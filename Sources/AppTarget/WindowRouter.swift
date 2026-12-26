import AppKit
import SwiftUI
import Combine
import ImageIO
import ToolRegistry
import ToolLauncherUI
import OneBoxUI
import ClipboardHistory
import ClipboardStore
import CaptureStore
import ScreenCapture
import Annotation
import ColorPicker
import LiveCaptions

// MARK: - 窗口路由：管理工具箱面板、工作台窗口、设置与标注窗口

@MainActor
final class WindowRouter {
    let model: AppModel
    let captions = CaptionPanelController()
    private var menuBarPanel: NSPanel?
    private var launcherPanel: NSPanel?
    private var clipboardWindow: NSWindow?
    private var screenshotsWindow: NSWindow?
    private var selectionClose: AnyCancellable?
    private var selectionWindow: NSWindow?
    private var computerManagerWindow: NSWindow?
    private let screenshotShelf = ScreenshotShelf()
    private let pinManager = PinWindowManager()
    private let recordingHUD = RecordingHUDController()
    private let recordingShelf = RecordingDeliveryShelf()
    private var captureInProgress = false
    /// 录制会话进行中（含 starting/finishing），供菜单栏点击直接停止。
    private(set) var isRecording = false
    /// 菜单栏联动：录制中每秒回调计时文案，结束回调 nil。
    var onRecordingStatus: (String?) -> Void = { _ in }
    /// 工作台可见性变化：用于在打开工具窗时切到 `.regular` 离开全屏浮层，关闭后按偏好回落。
    var onWorkbenchVisibilityChanged: (Bool) -> Void = { _ in }

    var hasVisibleWorkbenchWindow: Bool {
        [clipboardWindow, screenshotsWindow, computerManagerWindow, selectionWindow].contains { $0?.isVisible == true }
    }

    var onToggleToolEnabled: (String) -> Void = { _ in }

    init(model: AppModel) {
        self.model = model
        recordingHUD.onStop = { [weak self] in
            Task { @MainActor [weak self] in await self?.finishRecording(discard: false) }
        }
        recordingHUD.onDiscard = { [weak self] in
            Task { @MainActor [weak self] in await self?.finishRecording(discard: true) }
        }
        recordingHUD.onTick = { [weak self] text in
            self?.onRecordingStatus(text)
        }
        screenshotShelf.onSaveStitched = { [weak self] pngData in
            self?.saveStitchedToRecentCaptures(pngData)
        }
    }

    private func saveStitchedToRecentCaptures(_ pngData: Data) {
        model.registry.registerUse("screenshots")
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await model.captureStore.insert(png: pngData)
            _ = try? await model.captureStore.enforceRetention(
                limit: model.settings.captureMaxRecords, days: 30)
            model.reloadCaptures()
            model.showToast("已存入最近截图")
        }
    }

    func screenshotToolDisabled() {
        screenshotShelf.clear()
        pinManager.closeAll()
        recordingShelf.clear()
        if isRecording {
            Task { @MainActor [weak self] in await self?.finishRecording(discard: true) }
        }
    }

    func applyAppearance(_ appearance: NSAppearance?) {
        for window in [menuBarPanel, launcherPanel, clipboardWindow, screenshotsWindow, computerManagerWindow, selectionWindow].compactMap({ $0 }) {
            window.appearance = appearance
            window.contentView?.needsDisplay = true
        }
    }

    private func currentAppearance() -> NSAppearance? {
        switch model.settings.themeMode {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    // MARK: 菜单栏快捷浮窗

    func toggleMenuBarPopover() {
        if let panel = menuBarPanel, panel.isVisible {
            panel.orderOut(nil)
        } else {
            showMenuBarPopover()
        }
    }

    func hideMenuBarPopover() {
        menuBarPanel?.orderOut(nil)
    }

    private func showMenuBarPopover() {
        hideLauncher()
        let panel = menuBarPanel ?? makeMenuBarPanel()
        let view = MenuBarPopoverView(
            registry: model.registry,
            hotkeyLabel: { [weak self] tool in
                self?.hotkeyDisplay(for: tool)
            },
            launcherHotkey: model.settings.hotkeyLauncher.display,
            onOpenTool: { [weak self] dest in
                self?.hideMenuBarPopover()
                self?.open(dest)
            },
            onQuickAction: { [weak self] dest in
                self?.hideMenuBarPopover()
                self?.open(dest)
            },
            onOpenLauncher: { [weak self] in
                self?.hideMenuBarPopover()
                self?.showLauncher()
            },
            onOpenSettings: { [weak self] in
                self?.hideMenuBarPopover()
                self?.showSettings()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.safeAreaRegions = []
        let size = hosting.fittingSize
        panel.contentView = hosting
        panel.setContentSize(NSSize(width: 296, height: max(120, size.height)))
        positionPanelBelowStatusItem(panel, width: 296, height: max(120, size.height))
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func makeMenuBarPanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 296, height: 260),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = "OneBox"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.appearance = currentAppearance()
        menuBarPanel = panel
        return panel
    }

    private func positionPanelBelowStatusItem(_ panel: NSPanel, width: CGFloat, height: CGFloat) {
        if let button = AppDelegate.statusItemButton,
           let buttonWin = button.window {
            let screen = buttonWin.screen ?? NSScreen.main
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let rect = buttonWin.convertToScreen(button.convert(button.bounds, to: nil))
            let rawX = rect.midX - width / 2
            let x = max(visible.minX + 8, min(rawX, visible.maxX - width - 8))
            let y = rect.minY - height - 6
            panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 8, y)))
        } else {
            center(panel)
        }
    }

    // MARK: 工具箱面板

    func toggleLauncher() {
        if let panel = launcherPanel, panel.isVisible {
            panel.orderOut(nil)
        } else {
            showLauncher()
        }
    }

    func hideLauncher() {
        launcherPanel?.orderOut(nil)
    }

    /// Dock / reopen 路径专用：只负责显示，不做 toggle。
    func presentLauncher() {
        showLauncher()
    }

    private func showLauncher() {
        hideMenuBarPopover()
        let panel = launcherPanel ?? makeLauncherPanel()
        // 每次打开刷新 root，确保设置里改过的热键文案是最新的；也用于从设置同窗返回。
        panel.contentView = NSHostingView(rootView: makeLauncherView())
        presentLauncherPanel(panel)
    }

    /// 将设置/百宝袋内容呈现在同一块 600×540 面板上，避免另开工作台窗造成尺寸跳变。
    private func presentLauncherPanel(_ panel: NSPanel) {
        if !panel.isVisible {
            if let button = AppDelegate.statusItemButton {
                let frame = button.window?.convertToScreen(button.bounds.offsetBy(dx: 0, dy: button.bounds.height)) ?? .zero
                let x = frame.minX - 300 + frame.width / 2
                panel.setFrameOrigin(NSPoint(x: max(8, min(x, NSScreen.main!.frame.maxX - 608)),
                                             y: frame.minY + 8))
            } else {
                center(panel)
            }
        }
        // 先激活再 orderFront：Dock reopen 时若反过来，hidesOnDeactivate 会在激活落稳前把面板藏掉。
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func makeLauncherPanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 540),
            styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = "OneBox"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        // 无标题栏：靠面板背景拖动；固定尺寸，不做缩放。
        panel.isMovableByWindowBackground = true
        panel.appearance = currentAppearance()
        panel.contentView = NSHostingView(rootView: makeLauncherView())
        launcherPanel = panel
        return panel
    }

    private func makeLauncherView() -> LauncherView {
        LauncherView(
            registry: model.registry,
            hotkeyLabel: { [weak self] tool in
                self?.hotkeyDisplay(for: tool)
            },
            onOpen: { [weak self] dest in
                self?.hideLauncher()
                self?.open(dest)
            },
            onOpenConfig: { [weak self] dest in
                self?.hideLauncher()
                switch dest {
                case .clipboard:
                    self?.showClipboardWindow(initialSubView: .config)
                case .screenshots:
                    self?.showScreenshotsWindow(initialSubView: .config)
                default:
                    self?.open(dest)
                }
            },
            onQuickAction: { [weak self] dest in
                self?.hideLauncher()
                self?.open(dest)
            },
            onOpenSettings: { [weak self] target in
                // 同窗覆盖：不 hide，直接把面板内容换成设置。
                self?.showSettings(initialPanel: Self.settingsPanel(from: target))
            },
            onToggleEnabled: { [weak self] id in
                self?.onToggleToolEnabled(id)
            },
            onClose: { [weak self] in self?.hideLauncher() }
        )
    }

    private static func settingsPanel(from target: LauncherSettingsTarget) -> SettingsWindowView.Panel {
        switch target {
        case .plugins: return .plugins
        case .hotkeys: return .hotkeys
        case .general: return .general
        case .storage: return .storage
        }
    }

    /// 工具外侧展示用：优先读设置里的实际热键，否则退回描述里的默认文案。
    private func hotkeyDisplay(for tool: ToolDescriptor) -> String? {
        if let id = tool.hotkeyID {
            return model.settings.hotkey(for: id).display
        }
        guard let shortcut = tool.defaultShortcut, shortcut != "—" else { return nil }
        return shortcut
    }

    // MARK: 目标分发

    func open(_ destination: ToolDestination) {
        switch destination {
        case .clipboard:
            showClipboardWindow(initialSubView: .main)
        case .screenshots:
            showScreenshotsWindow(initialSubView: .main)
        case .capture:
            startSelectionCapture()
        case .colorPicker:
            startColorPick()
        case .computerManager:
            showComputerManagerWindow()
        case .selectionAssistant:
            guard model.registry.isEnabled("selection") else { return }
            let window = selectionWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 446),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            if selectionWindow == nil {
                window.title = "划词助手"
                window.isReleasedWhenClosed = false
                window.appearance = currentAppearance()
                window.center()
                selectionWindow = window
                selectionClose = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
                    .receive(on: RunLoop.main).sink { [weak self] _ in
                        guard let self else { return }
                        self.onWorkbenchVisibilityChanged(self.hasVisibleWorkbenchWindow)
                    }
            }
            window.contentView = NSHostingView(rootView: SelectionSettings())
            show(window)
        case .captions:
            guard model.registry.isEnabled("captions") else { return }
            hideLauncher()
            hideMenuBarPopover()
            captions.show()
        case .settings:
            showSettings()
        }
    }

    // MARK: 剪贴板工作台

    func showClipboardWindow(initialSubView: ClipboardWorkbenchView.SubView) {
        let window = clipboardWindow ?? makeWorkbenchWindow()
        let shouldReset = window.contentView == nil
        if shouldReset || clipboardNeedsRebuild {
            window.contentView = NSHostingView(rootView:
                ClipboardWorkbenchView(
                    model: model,
                    onBack: { [weak self] in
                        window.orderOut(nil)
                        self?.showLauncher()
                    },
                    onClose: { [weak self, weak window] in self?.closeWorkbenchWindow(window) },
                    onOpenCapture: { [weak self] in
                        self?.startSelectionCapture()
                    },
                    onPinToScreen: { [weak self] record in
                        self?.pinClipboardRecord(record)
                    },
                    initialSubView: initialSubView
                )
            )
        } else if initialSubView == .config, let hosting = window.contentView as? NSHostingView<ClipboardWorkbenchView> {
            hosting.rootView = ClipboardWorkbenchView(
                model: model,
                onBack: { [weak self] in
                    window.orderOut(nil)
                    self?.showLauncher()
                },
                onClose: { [weak self, weak window] in self?.closeWorkbenchWindow(window) },
                onOpenCapture: { [weak self] in
                    self?.startSelectionCapture()
                },
                onPinToScreen: { [weak self] record in
                    self?.pinClipboardRecord(record)
                },
                initialSubView: .config
            )
        }
        clipboardWindow = window
        show(window)
        model.reloadClipboardRecords()
    }

    private var clipboardNeedsRebuild = true

    // MARK: 截图工作台

    func showScreenshotsWindow(initialSubView: ScreenshotsWorkbenchView.SubView) {
        let window = screenshotsWindow ?? makeWorkbenchWindow()
        window.contentView = NSHostingView(rootView:
            ScreenshotsWorkbenchView(
                model: model,
                onBack: { [weak self] in
                    window.orderOut(nil)
                    self?.showLauncher()
                },
                onClose: { [weak self, weak window] in self?.closeWorkbenchWindow(window) },
                onStartCapture: { [weak self] in
                    self?.startSelectionCapture()
                },
                onAnnotate: { [weak self] record in
                    self?.annotateCaptureRecord(record)
                },
                onPinToScreen: { [weak self] record in
                    self?.pinCaptureRecord(record)
                },
                initialSubView: initialSubView
            )
        )
        screenshotsWindow = window
        show(window)
        model.reloadCaptures()
    }

    private func showComputerManagerWindow() {
        let window = computerManagerWindow ?? makeWorkbenchWindow()
        if computerManagerWindow == nil {
            window.styleMask.insert(.resizable)
            window.minSize = NSSize(width: 920, height: 600)
            window.setContentSize(NSSize(width: 1100, height: 720))
            window.center()
            window.contentView = NSHostingView(rootView: ComputerManagerWorkbenchView(
                onBack: { [weak self, weak window] in window?.orderOut(nil); self?.showLauncher() },
                onClose: { [weak self, weak window] in self?.closeWorkbenchWindow(window) }
            ))
        }
        computerManagerWindow = window
        model.registry.registerUse("computer-manager")
        show(window)
    }

    // MARK: 设置（与百宝袋同面板，失焦关闭）

    func showSettings(initialPanel: SettingsWindowView.Panel = .general) {
        let panel = launcherPanel ?? makeLauncherPanel()
        panel.contentView = NSHostingView(rootView:
            SettingsWindowView(
                model: model,
                initialPanel: initialPanel,
                onBack: { [weak self] in self?.showLauncher() },
                onClose: { [weak self] in self?.hideLauncher() }
            )
        )
        presentLauncherPanel(panel)
    }

    /// 从最近截图记录进入贴图标注。
    func annotateCaptureRecord(_ record: CaptureRecord) {
        guard !captureInProgress else { return }
        guard !isRecording else {
            model.showToast("正在录屏中，请先停止当前录制")
            return
        }
        captureInProgress = true
        Task { @MainActor in
            defer { captureInProgress = false }
            let url = await model.captureStore.fileURL(of: record)
            guard let data = try? Data(contentsOf: url), let captured = CapturedImage(pngData: data) else {
                model.showToast("读取截图文件失败")
                return
            }
            hideLauncher()
            screenshotsWindow?.orderOut(nil)
            screenshotShelf.hide()
            let outcome = await model.captureService.requestAnnotate(
                captured: captured,
                saveDirectory: captureSaveDirectory
            )
            handleCaptureOutcome(outcome)
            if model.registry.isEnabled("screenshots") { screenshotShelf.restore() }
        }
    }

    // MARK: 屏幕取色

    func startColorPick() {
        guard model.registry.isEnabled("color-picker") else {
            model.showToast("取色工具未启用")
            return
        }
        hideLauncher()
        Task { @MainActor in
            if !model.captureService.authorizationStatus() {
                guard await model.captureService.requestAccess() else {
                    model.showToast("需要屏幕录制权限：系统设置 > 隐私与安全性 > 屏幕录制")
                    showSettings()
                    return
                }
                model.showToast("屏幕录制权限已开启，若仍无法取色请重启 OneBox")
            }
            let outcome = await model.colorPickService.requestPick()
            switch outcome {
            case .canceled:
                break
            case let .picked(color, format):
                let text = color.string(format: format)
                writeTextToPasteboard(text)
                model.registry.registerUse("color-picker")
                model.showToast("已复制 \(text)")
            }
        }
    }

    // MARK: 区域截图流程

    func startSelectionCapture() {
        guard model.registry.isEnabled("screenshots") else {
            model.showToast("截图工具未启用")
            return
        }
        guard !captureInProgress else { return }
        guard !isRecording else {
            model.showToast("正在录屏中，请先停止当前录制")
            return
        }
        captureInProgress = true
        hideLauncher()
        screenshotsWindow?.orderOut(nil)
        // 排除暂存条与录屏交付浮条；屏幕贴图故意保留在画面内，方便把贴图与底层内容一起截入。
        let excludedWindowIDs = screenshotShelf.windowIDs + recordingShelf.windowIDs
        screenshotShelf.hide()
        Task { @MainActor in
            defer {
                captureInProgress = false
                if model.registry.isEnabled("screenshots") { screenshotShelf.restore() }
            }
            do {
                // 未授权时先触发系统原生授权弹窗（点「打开系统设置」可直达且 OneBox 已在列表中）。
                // 用户拒绝或未完成授权时，落到配置页横幅引导；授权后需重启应用生效。
                if !model.captureService.authorizationStatus() {
                    guard await model.captureService.requestAccess() else {
                        model.showToast("需要屏幕录制权限：系统设置 > 隐私与安全性 > 屏幕录制")
                        showScreenshotsWindow(initialSubView: .config)
                        return
                    }
                    model.showToast("屏幕录制权限已开启，若仍无法截图请重启 OneBox")
                }
                let outcome = try await model.captureService.requestSelectionCapture(
                    excludingWindowIDs: excludedWindowIDs,
                    audioDefaults: RecordingAudioOptions(
                        captureSystemAudio: model.settings.recordingCaptureSystemAudio,
                        captureMicrophone: model.settings.recordingCaptureMicrophone
                    ),
                    saveDirectory: captureSaveDirectory
                )
                handleCaptureOutcome(outcome)
            } catch let error as ScreenCaptureError {
                if case .notAuthorized = error {
                    model.showToast("需要屏幕录制权限：系统设置 > 隐私与安全性 > 屏幕录制")
                    showScreenshotsWindow(initialSubView: .config)
                } else {
                    model.showToast("截图失败：\(error.localizedDescription)")
                }
            } catch {
                model.showToast("截图失败：\(error.localizedDescription)")
            }
        }
    }

    private var captureSaveDirectory: URL {
        URL(fileURLWithPath: model.settings.captureSaveDirectory, isDirectory: true)
    }

    private func handleCaptureOutcome(_ outcome: SelectionOutcome) {
        switch outcome {
        case .canceled: break
        case .selected(let captured): handleConfirmedCapture(captured)
        case .saved(let captured):
            model.showToast("已保存 JPG 文件")
            recordCapture(captured)
        case .record(let request):
            startRecording(request)
        case .pinned(let captured, let globalRect):
            // 贴图一步完成：同步复制 + 最近截图入库，再原地弹出贴图
            handleConfirmedCapture(captured)
            pinManager.pin(captured: captured, at: globalRect)
        case .staged(let captured):
            guard model.registry.isEnabled("screenshots") else { return }
            do {
                try screenshotShelf.add(captured)
                model.registry.registerUse("screenshots")
            } catch {
                screenshotShelf.reportFailure("暂存失败，请重新截图", detail: error.localizedDescription)
            }
        case .failed(let reason):
            guard model.registry.isEnabled("screenshots") else { return }
            screenshotShelf.reportFailure("截图处理失败，请重新截图", detail: reason)
        }
    }

    /// 贴图标注确认：复制到剪贴板，并按设置写入最近截图。
    private func handleConfirmedCapture(_ captured: CapturedImage) {
        model.showToast(captured.copyToPasteboard() ? "已复制到剪贴板" : "复制截图失败")
        recordCapture(captured)
    }

    private func recordCapture(_ captured: CapturedImage) {
        model.registry.registerUse("screenshots")
        if model.settings.captureKeepRecords {
            Task { @MainActor in
                _ = try? await model.captureStore.insert(png: captured.pngData)
                _ = try? await model.captureStore.enforceRetention(
                    limit: model.settings.captureMaxRecords, days: 30)
                model.reloadCaptures()
            }
        }
    }

    // MARK: 短录屏流程

    /// 选区确认录屏：先亮红框与控制条（拿到排除用 windowID），再启动录制引擎。
    private func startRecording(_ request: RecordingRequest) {
        guard !isRecording else {
            model.showToast("已有录制进行中")
            return
        }
        // 记住上次音频选择
        model.settings.recordingCaptureSystemAudio = request.captureSystemAudio
        model.settings.recordingCaptureMicrophone = request.captureMicrophone

        let screens = NSScreen.screens.map {
            RecordingScreen(frame: $0.frame, scale: $0.backingScaleFactor)
        }
        guard let plan = RecordingPlanner.plan(request: request, screens: screens) else {
            model.showToast("录屏区域无效，请重新框选")
            return
        }
        let screen = screens[plan.screenIndex]
        let region = request.selectionRect.intersection(screen.frame)
        let effectiveMic = request.captureMicrophone && MicrophonePermission.isAuthorized
        let audioLabels = RecordingPlanner.audioLabels(
            system: request.captureSystemAudio,
            microphone: effectiveMic
        )

        isRecording = true
        let windowIDs = recordingHUD.show(region: region, scope: request.scope, audioLabels: audioLabels)
        if plan.clampedToSingleScreen {
            model.showToast("跨屏选区已按主选区所在屏录制")
        }
        Task { @MainActor in
            do {
                _ = try await model.recordingService.start(request: request, excludingWindowIDs: windowIDs)
                model.registry.registerUse("screenshots")
            } catch {
                isRecording = false
                onRecordingStatus(nil)
                recordingHUD.teardown()
                model.showToast("录屏启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 菜单栏红色胶囊点击 = 停止并保存。
    func stopRecordingFromMenuBar() {
        guard isRecording else { return }
        Task { @MainActor [weak self] in await self?.finishRecording(discard: false) }
    }

    /// 停止/放弃录制：只有落盘完成回调后才入库并弹交付条；放弃直接删临时文件。
    private func finishRecording(discard: Bool) async {
        guard isRecording else { return }
        isRecording = false
        onRecordingStatus(nil)
        recordingHUD.teardown()
        if discard {
            await model.recordingService.discard()
            model.showToast("已放弃本次录制")
            return
        }
        do {
            let result = try await model.recordingService.stop()
            let record = try await model.recordingStore.insert(
                tempFile: result.fileURL,
                durationSeconds: result.durationSeconds,
                width: result.width,
                height: result.height,
                hasSystemAudio: result.hasSystemAudio,
                hasMicrophone: result.hasMicrophone
            )
            _ = try? await model.recordingStore.enforceRetention(limit: 30, days: 14)
            model.reloadRecordings()
            let fileURL = await model.recordingStore.fileURL(of: record)
            let thumbnailURL = await model.recordingStore.thumbnailURL(of: record)
            recordingShelf.show(record: record, fileURL: fileURL, thumbnailURL: thumbnailURL)
        } catch {
            model.showToast("录屏保存失败：\(error.localizedDescription)")
        }
    }

    /// 退出 App 前优雅收尾：停止会话并删除半成品临时文件（最多等 2 秒，不阻塞退出）。
    func shutdownRecording() {
        recordingShelf.clear()
        recordingHUD.teardown()
        guard isRecording || model.recordingService.state != .idle else { return }
        isRecording = false
        onRecordingStatus(nil)
        let service = model.recordingService
        var done = false
        Task { @MainActor in
            await service.discard()
            done = true
        }
        let deadline = Date().addingTimeInterval(2)
        while !done, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }


    // MARK: 贴到屏幕（工作台入口）

    private func pinCaptureRecord(_ record: CaptureRecord) {
        Task { @MainActor in
            let url = await model.captureStore.fileURL(of: record)
            guard let data = try? Data(contentsOf: url),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                model.showToast("读取截图文件失败")
                return
            }
            pinImage(image, pngData: data)
        }
    }

    private func pinClipboardRecord(_ record: ClipboardRecord) {
        guard record.kind == .image else {
            model.showToast("仅图片记录支持贴到屏幕")
            return
        }
        Task { @MainActor in
            guard let url = await model.clipboardStore.imageURL(of: record),
                  let data = try? Data(contentsOf: url),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                model.showToast("读取图片失败")
                return
            }
            pinImage(image, pngData: data)
        }
    }

    /// 以主屏 backingScale 折算 point 尺寸，贴图按 Retina 清晰度显示；居中弹出（复用级联）。
    private func pinImage(_ image: CGImage, pngData: Data) {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let captured = CapturedImage(
            image: image,
            pngData: pngData,
            pointSize: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale),
            pixelSize: CGSize(width: image.width, height: image.height)
        )
        pinManager.pin(captured: captured, at: .zero)
        model.showToast("已贴到屏幕")
    }

    private func writeTextToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setString("1", forType: NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type))
    }

    // MARK: 窗口工厂

    private func makeWorkbenchWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        // 标准桌面窗口层级：失焦时保持打开并自然退到其他窗口后面，不压在全屏应用上。
        // （仅百宝袋首页等瞬态面板才用 .fullScreenAuxiliary + hidesOnDeactivate。）
        window.level = .normal
        window.collectionBehavior = []
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.appearance = currentAppearance()
        window.center()
        return window
    }

    /// 关闭工作台窗口仅隐藏（orderOut），保留后台扫描等任务与状态，不触发销毁。
    private func closeWorkbenchWindow(_ window: NSWindow?) {
        window?.orderOut(nil)
        onWorkbenchVisibilityChanged(hasVisibleWorkbenchWindow)
    }

    private func show(_ window: NSWindow) {
        let wasRegular = NSApp.activationPolicy() == .regular
        onWorkbenchVisibilityChanged(true)
        if wasRegular {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            // .accessory -> .regular 切换需要与 WindowServer 完成一次策略同步，
            // 稍等 60ms 再激活前台，确保系统自动切到标准桌面空间而非贴在全屏应用上。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func center(_ window: NSWindow) {
        if let screen = NSScreen.main {
            let f = window.frame
            let origin = NSPoint(
                x: screen.visibleFrame.midX - f.width / 2,
                y: screen.visibleFrame.midY - f.height / 2
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
    }
}
