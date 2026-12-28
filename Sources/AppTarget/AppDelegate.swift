import AppKit
import LiveCaptions
import Combine
import ToolRegistry
import OneBoxUI
import ClipboardHistory
import ScreenCapture
import DiskCleanup

// MARK: - 应用委托：菜单栏外壳 + 依赖组装 + 热键注册

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) weak var instance: AppDelegate?
    static private(set) var statusItemButton: NSStatusBarButton?

    private var model: AppModel!
    private var router: WindowRouter!
    private var hotKeys: HotKeyCenter!
    private var toolEngine: ToolEngine!
    private var statusItem: NSStatusItem!
    private var recordingTitle: String?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.instance = self

        do {
            let registry = ToolRegistry()
            let settings = AppSettings()
            let appModel = try AppModel(registry: registry, settings: settings)
            model = appModel
        } catch {
            // 存储初始化失败也要能起来：给用户可见错误并退出。
            let alert = NSAlert()
            alert.messageText = "OneBox 本地存储初始化失败"
            alert.informativeText = "\(error.localizedDescription)\n\n请检查磁盘权限后重试。"
            alert.runModal()
            NSApp.terminate(self)
            return
        }

        router = WindowRouter(model: model)
        router.onToggleToolEnabled = { [weak self] id in
            self?.model.registry.toggleEnabled(id)
        }
        router.onRecordingStatus = { [weak self] text in
            self?.applyRecordingStatus(text)
        }
        router.onWorkbenchVisibilityChanged = { [weak self] hasVisible in
            self?.syncActivationPolicy(workbenchVisible: hasVisible)
        }

        toolEngine = ToolEngine(model: model) { [weak self] event in
            self?.router.open(event)
        }
        toolEngine.start()

        hotKeys = HotKeyCenter()
        hotKeys.onTrigger = { [weak self] id in
            self?.handleHotKey(id)
        }
        hotKeys.onAccessibilityRequired = { [weak self] in
            self?.model.showToast("全局快捷键需要辅助功能权限：系统设置 › 隐私与安全性 › 辅助功能")
        }
        syncHotkeys()

        setupStatusItem()
        router.captions.onActivity = { [weak self] _ in
            guard let self else { return }
            self.applyRecordingStatus(self.recordingTitle)
        }
        applyDockVisibility()
        applyThemeMode(model.settings.themeMode)

        // 偏好 / 工具启用变化时重注册热键。
        model.settings.$hotkeyLauncher.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncHotkeys() }.store(in: &cancellables)
        model.settings.$hotkeyClipboard.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncHotkeys() }.store(in: &cancellables)
        model.settings.$hotkeyCapture.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncHotkeys() }.store(in: &cancellables)
        model.settings.$hotkeyColorPicker.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncHotkeys() }.store(in: &cancellables)
        model.settings.$hotkeyCaptions.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncHotkeys() }.store(in: &cancellables)
        model.registry.$states.dropFirst().receive(on: RunLoop.main).sink { [weak self] states in
            guard let self else { return }
            self.syncHotkeys()
            if states["captions"]?.enabled == false { self.router.captions.close() }
            if states["screenshots"]?.enabled == false {
                self.router.screenshotToolDisabled()
            }
        }.store(in: &cancellables)
        model.settings.$showInDock.dropFirst().sink { [weak self] _ in
            self?.applyDockVisibility()
        }.store(in: &cancellables)
        model.settings.$themeMode.dropFirst().sink { [weak self] mode in
            self?.applyThemeMode(mode)
        }.store(in: &cancellables)

        model.reloadClipboardRecords()
        model.reloadCaptures()
        model.reloadRecordings()
    }

    /// 按偏好与工作台可见状态切换 Dock / 窗口策略：
    /// 工作台打开期间临时提升为 `.regular`，确保窗口进入标准桌面空间且不压在全屏应用上；
    /// 工作台全部关闭且用户未开启「显示 Dock 图标」时回落为 `.accessory`。
    private func applyDockVisibility() {
        syncActivationPolicy(workbenchVisible: router?.hasVisibleWorkbenchWindow ?? false)
    }

    private func syncActivationPolicy(workbenchVisible: Bool) {
        let desired: NSApplication.ActivationPolicy = (model.settings.showInDock || workbenchVisible) ? .regular : .accessory
        if NSApp.activationPolicy() != desired {
            _ = NSApp.setActivationPolicy(desired)
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard model != nil, router != nil else { return }
        if !model.settings.showInDock, !router.hasVisibleWorkbenchWindow {
            syncActivationPolicy(workbenchVisible: false)
        }
    }

    /// 同步全局与已创建窗口的外观模式。
    private func applyThemeMode(_ mode: AppThemeMode) {
        let appearance: NSAppearance?
        switch mode {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = appearance
        router.applyAppearance(appearance)
    }

    // MARK: 菜单栏

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = Self.menuBarIcon()
            button.image?.isTemplate = true
            Self.statusItemButton = button
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    /// 叮当口袋菜单栏图标：采用原生纯矢量 DrawingHandler，在任意屏幕（Retina @2x、@3x、1x）上以物理像素级极度锐利绘制，彻底杜绝位图模糊与拉伸。
    private static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            // 外轮廓口袋 (占满 18x18，大号饱满半圆大肚兜)
            let pocket = NSBezierPath()
            pocket.move(to: NSPoint(x: 4.2, y: 15.2))
            pocket.line(to: NSPoint(x: 13.8, y: 15.2))
            pocket.curve(to: NSPoint(x: 16.6, y: 9.0), controlPoint1: NSPoint(x: 15.8, y: 15.2), controlPoint2: NSPoint(x: 16.6, y: 13.4))
            // 半圆弧从右侧 0° 顺时针扫到底部 (9.0, 1.4) 并到达左侧 (1.4, 9.0) 180°
            pocket.appendArc(withCenter: NSPoint(x: 9.0, y: 9.0), radius: 7.6, startAngle: 0, endAngle: 180, clockwise: true)
            pocket.curve(to: NSPoint(x: 4.2, y: 15.2), controlPoint1: NSPoint(x: 1.4, y: 13.4), controlPoint2: NSPoint(x: 2.2, y: 15.2))
            pocket.close()

            // 翻盖下凹弧线缝线
            let seam = NSBezierPath()
            seam.move(to: NSPoint(x: 2.2, y: 10.8))
            seam.curve(to: NSPoint(x: 7.2, y: 8.6), controlPoint1: NSPoint(x: 4.2, y: 9.4), controlPoint2: NSPoint(x: 5.7, y: 8.6))
            seam.move(to: NSPoint(x: 10.8, y: 8.6))
            seam.curve(to: NSPoint(x: 15.8, y: 10.8), controlPoint1: NSPoint(x: 12.3, y: 8.6), controlPoint2: NSPoint(x: 13.8, y: 9.4))

            // 铃铛圆扣 (直径 3.2pt，居中清晰醒目)
            let bell = NSBezierPath(ovalIn: NSRect(x: 7.4, y: 7.0, width: 3.2, height: 3.2))

            NSColor.black.setStroke()
            pocket.lineWidth = 1.6
            pocket.lineJoinStyle = .round
            pocket.lineCapStyle = .round
            pocket.stroke()

            seam.lineWidth = 1.5
            seam.lineCapStyle = .round
            seam.stroke()

            bell.lineWidth = 1.3
            bell.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            statusItem.menu = makeMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            // 录制中点击菜单栏 = 停止并保存。
            if router.isRecording {
                router.stopRecordingFromMenuBar()
                return
            }
            // 设置了「点击菜单栏默认打开」剪贴板历史时直达；默认弹出快捷浮窗。
            if model.settings.defaultOpenLauncher {
                router.toggleMenuBarPopover()
            } else if model.registry.isEnabled("clipboard") {
                router.hideMenuBarPopover()
                router.hideLauncher()
                router.showClipboardWindow(initialSubView: .main)
            } else {
                router.toggleMenuBarPopover()
            }
        }
    }

    // MARK: 录制中菜单栏联动

    /// 录制开始：状态项切换为红点 + 等宽计时；结束（nil）恢复叮当口袋图标。
    private func applyRecordingStatus(_ text: String?) {
        recordingTitle = text
        guard let button = statusItem?.button else { return }
        if let text {
            statusItem.length = NSStatusItem.variableLength
            button.image = Self.recordingDotIcon()
            button.image?.isTemplate = false
            button.attributedTitle = NSAttributedString(
                string: " \(text)" + (router.captions.active ? " CC" : ""),
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                    .foregroundColor: NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1),
                ]
            )
            button.toolTip = "OneBox 正在录屏，点击停止并保存"
        } else if router.captions.active {
            statusItem.length = NSStatusItem.variableLength
            button.image = Self.menuBarIcon()
            button.attributedTitle = NSAttributedString(string: " CC")
            button.toolTip = "实时字幕使用中，右键可停止"
        } else {
            statusItem.length = NSStatusItem.squareLength
            button.image = Self.menuBarIcon()
            button.image?.isTemplate = true
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.contentTintColor = nil
            button.toolTip = nil
        }
    }

    /// 菜单栏录制红点（非模板，保持正红）。
    private static func recordingDotIcon() -> NSImage {
        let size = NSSize(width: 12, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 1, y: 4, width: 10, height: 10)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()

        let launcherItem = NSMenuItem(title: "打开百宝袋", action: #selector(menuOpenLauncher), keyEquivalent: "")
        launcherItem.target = self
        menu.addItem(launcherItem)

        if router.captions.active {
            let pause = NSMenuItem(title: router.captions.activeAction, action: #selector(pauseCaptions), keyEquivalent: "")
            pause.target = self
            menu.addItem(pause)
        }

        let clipboardItem = NSMenuItem(title: "剪贴板历史", action: #selector(menuOpenClipboard), keyEquivalent: "")
        clipboardItem.target = self
        menu.addItem(clipboardItem)

        let captureItem = NSMenuItem(title: "开始区域截图", action: #selector(menuStartCapture), keyEquivalent: "")
        captureItem.target = self
        menu.addItem(captureItem)

        let managerItem = NSMenuItem(title: "电脑管家", action: #selector(menuOpenComputerManager), keyEquivalent: "")
        managerItem.target = self
        menu.addItem(managerItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(menuOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 OneBox", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }

    @objc private func pauseCaptions() { router.captions.pauseOrCancel() }

    @objc private func menuOpenLauncher() {
        router.hideLauncher()
        router.toggleLauncher()
    }

    @objc private func menuOpenClipboard() {
        router.hideLauncher()
        router.showClipboardWindow(initialSubView: .main)
    }

    @objc private func menuStartCapture() {
        router.startSelectionCapture()
    }

    @objc private func menuOpenComputerManager() {
        router.hideMenuBarPopover()
        router.hideLauncher()
        router.open(.computerManager)
    }

    @objc private func menuOpenSettings() {
        router.hideLauncher()
        router.showSettings()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    // MARK: 热键

    private func syncHotkeys() {
        let s = model.settings
        hotKeys.register(id: "launcher", spec: s.hotkeyLauncher)

        // 工具专属热键只在启用时注册，停用即注销。
        if model.registry.isEnabled("clipboard") {
            hotKeys.register(id: "clipboard", spec: s.hotkeyClipboard)
        } else {
            hotKeys.unregister(id: "clipboard")
        }

        if model.registry.isEnabled("screenshots") {
            hotKeys.register(id: "capture", spec: s.hotkeyCapture)
        } else {
            hotKeys.unregister(id: "capture")
        }

        if model.registry.isEnabled("color-picker") {
            hotKeys.register(id: "colorPicker", spec: s.hotkeyColorPicker)
        } else {
            hotKeys.unregister(id: "colorPicker")
        }

        // A previously customized shortcut takes precedence over the newly introduced default.
        if model.registry.isEnabled("captions"), s.conflict(s.hotkeyCaptions, for: "captions") == nil {
            hotKeys.register(id: "captions", spec: s.hotkeyCaptions)
        } else {
            hotKeys.unregister(id: "captions")
        }
        _ = hotKeys.refreshAccessibility()
    }

    private func handleHotKey(_ id: String) {
        switch id {
        case "launcher":
            router.toggleLauncher()
        case "clipboard":
            if model.registry.isEnabled("clipboard") {
                router.hideLauncher()
                router.showClipboardWindow(initialSubView: .main)
            }
        case "capture":
            if model.registry.isEnabled("screenshots") {
                router.startSelectionCapture()
            }
        case "captions":
            router.open(.captions)
        case "colorPicker":
            if model.registry.isEnabled("color-picker") {
                router.startColorPick()
            }
        default:
            break
        }
    }

    // Dock 图标点击 / Cmd-Tab 切回时：没有可见窗口就打开工具箱。
    // 当前形态是菜单栏优先，默认不会自动弹出主窗口；若不处理 reopen，用户只会看到 Dock 亮起。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model != nil, router != nil else { return true }
        if !flag {
            // 延后到下一个 runloop：等 Dock 激活落稳后再弹，
            // 否则 hidesOnDeactivate 面板会「闪一下立刻消失」。
            DispatchQueue.main.async { [weak self] in
                self?.openDefaultSurfaceFromReopen()
            }
        }
        return true
    }

    private func openDefaultSurfaceFromReopen() {
        guard model != nil, router != nil else { return }
        if model.settings.defaultOpenLauncher {
            router.presentLauncher()
        } else if model.registry.isEnabled("clipboard") {
            router.showClipboardWindow(initialSubView: .main)
        } else {
            router.presentLauncher()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        router?.captions.close()
        LocalTranslation.shutdown()
        router?.shutdownRecording()
        model.clipboardService.stop()
        // 防休眠断言随 App 会话结束兜底释放。
        try? KeepAwakeController.shared.setEnabled(false)
    }
}
