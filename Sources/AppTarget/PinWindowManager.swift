import AppKit
import ScreenCapture
import ClipboardHistory

// MARK: - 屏幕贴图：原地浮窗、四边四角等比缩放、置顶切换

/// 贴图窗口管理器：支持多张贴图并存；截图工具停用时统一清空。
/// 贴图窗口故意不加入截图排除列表，再次 ⌃⌥⇧4 时可把贴图一起截入。
@MainActor
final class PinWindowManager: NSObject {
    private var pins: [PinPanelController] = []
    private var keyMonitor: Any?
    private var cascadeCount = 0

    override init() {
        super.init()
        // 「激活时 Esc 关闭当前贴图」：贴图面板为 key 时吞掉 Esc。
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53,
                  let keyWindow = NSApp.keyWindow,
                  let pin = self.pins.first(where: { $0.panel === keyWindow }) else { return event }
            pin.close()
            return nil
        }
    }

    /// 在全局坐标处弹出贴图；globalRect 为空/过小则按鼠标所在屏幕居中并级联偏移。
    func pin(captured: CapturedImage, at globalRect: CGRect) {
        let controller = PinPanelController(captured: captured, manager: self)
        pins.append(controller)
        controller.present(initialRect: normalizedInitialRect(for: captured, requested: globalRect))
    }

    func closeAll() {
        for pin in pins { pin.close() }
    }

    var count: Int { pins.count }

    fileprivate func remove(_ controller: PinPanelController) {
        pins.removeAll { $0 === controller }
    }

    private func normalizedInitialRect(for captured: CapturedImage, requested: CGRect) -> CGRect {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let maxW = min(PinGeometry.maximumWidth, visible.width - 40)
        var size = requested.size
        if size.width < PinGeometry.minimumWidth || size.height < 40 {
            // 工作台入口：按 point 尺寸居中弹出，过大则收进屏幕
            size = captured.pointSize
            let scale = min(1, min(maxW / max(size.width, 1), (visible.height - 120) / max(size.height, 1)))
            size = CGSize(width: size.width * scale, height: size.height * scale)
            size.width = max(size.width, min(PinGeometry.minimumWidth, maxW))
            size.height = size.width * (captured.pointSize.height / max(captured.pointSize.width, 1))
            cascadeCount = (cascadeCount + 1) % 6
            let offset = CGFloat(cascadeCount) * 28
            return CGRect(
                x: visible.midX - size.width / 2 + offset,
                y: visible.midY - size.height / 2 - offset,
                width: size.width,
                height: size.height
            )
        }
        if size.width > maxW {
            let scale = maxW / size.width
            size = CGSize(width: maxW, height: size.height * scale)
        }
        if size.width < PinGeometry.minimumWidth {
            let scale = PinGeometry.minimumWidth / size.width
            size = CGSize(width: PinGeometry.minimumWidth, height: size.height * scale)
        }
        var origin = requested.origin
        origin.x = min(max(origin.x, visible.minX + 6), visible.maxX - size.width - 6)
        origin.y = min(max(origin.y, visible.minY + 6), visible.maxY - size.height - 6)
        return CGRect(origin: origin, size: size)
    }
}

// MARK: - 单个贴图

@MainActor
final class PinPanelController: NSObject {
    let captured: CapturedImage
    private weak var manager: PinWindowManager?
    private(set) var panel: PinPanel!
    private var imageView: PinImageView!
    private var hudPanel: NSPanel?
    private var hudView: PinHUDView?
    private var pillPanel: NSPanel?
    private var pillLabel: NSTextField?
    private var chromeHideWork: DispatchWorkItem?
    private var isInteracting = false

    private(set) var alwaysOnTop = true {
        didSet { applyLevel() }
    }
    private var opacitySteps: [CGFloat] = [1, 0.85, 0.65]
    private var opacityIndex = 0

    private var aspect: CGFloat {
        max(captured.pointSize.width, 1) / max(captured.pointSize.height, 1)
    }

    init(captured: CapturedImage, manager: PinWindowManager) {
        self.captured = captured
        self.manager = manager
        super.init()
    }

    func present(initialRect: CGRect) {
        let panel = PinPanel(contentRect: initialRect)
        panel.delegate = self
        let view = PinImageView(controller: self, captured: captured)
        panel.contentView = view
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
        self.imageView = view
        applyLevel()
        updateBorder()
        makeChrome()
        panel.orderFrontRegardless()
    }

    func close() {
        chromeHideWork?.cancel()
        hudPanel?.orderOut(nil)
        hudPanel?.close()
        pillPanel?.orderOut(nil)
        pillPanel?.close()
        panel?.orderOut(nil)
        panel?.close()
        manager?.remove(self)
    }

    // MARK: 动作（HUD / 右键菜单共用）

    func toggleAlwaysOnTop() {
        alwaysOnTop = !alwaysOnTop
        updateBorder()
        hudView?.update(topLabel: alwaysOnTop ? "已置顶" : "未置顶", topOn: alwaysOnTop)
    }

    func copyImage() {
        guard let rep = NSBitmapImageRep(data: captured.pngData) else { return }
        rep.size = captured.pointSize
        let image = NSImage(size: captured.pointSize)
        image.addRepresentation(rep)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([image])
        pb.setString("1", forType: NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type))
    }

    func resetSize() {
        guard let panel else { return }
        var size = captured.pointSize
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let scale = min(1, min((visible.width - 40) / max(size.width, 1), (visible.height - 120) / max(size.height, 1)))
        size = CGSize(width: size.width * scale, height: size.height * scale)
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        panel.setFrame(CGRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height
        ), display: true)
        repositionChrome()
        updatePill()
    }

    func cycleOpacity() {
        opacityIndex = (opacityIndex + 1) % opacitySteps.count
        panel.alphaValue = opacitySteps[opacityIndex]
    }

    var opacityLabel: String { "不透明度：\(Int(opacitySteps[opacityIndex] * 100))%" }

    func frameDidChange() {
        repositionChrome()
        updatePill()
    }

    // MARK: 层级与描边

    private func applyLevel() {
        let level: NSWindow.Level = alwaysOnTop ? .floating : .normal
        panel?.level = level
        hudPanel?.level = NSWindow.Level(rawValue: level.rawValue + 1)
        pillPanel?.level = NSWindow.Level(rawValue: level.rawValue + 1)
        if alwaysOnTop {
            panel?.orderFrontRegardless()
        }
    }

    /// 零遮挡：不往画面内盖常驻徽标，仅靠极细外边框颜色区分置顶状态。
    private func updateBorder() {
        imageView?.layer?.borderColor = alwaysOnTop
            ? NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 0.75).cgColor
            : NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 0.72).cgColor
    }

    // MARK: 外置 chrome（悬停控制条 + 缩放 pill）

    private func makeChrome() {
        let hud = PinHUDView(controller: self, topLabel: alwaysOnTop ? "已置顶" : "未置顶", topOn: alwaysOnTop)
        let hudPanel = makeAuxPanel(content: hud)
        hudView = hud
        hudPanel.setContentSize(hud.fittingSize)
        self.hudPanel = hudPanel

        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.94)
        let pillContent = PinPillView(label: label)
        let pillPanel = makeAuxPanel(content: pillContent)
        pillLabel = label
        self.pillPanel = pillPanel

        updatePill()
        repositionChrome()
    }

    private func makeAuxPanel(content: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = content
        return panel
    }

    func showChrome() {
        chromeHideWork?.cancel()
        chromeHideWork = nil
        repositionChrome()
        hudPanel?.orderFrontRegardless()
        pillPanel?.orderFrontRegardless()
    }

    func scheduleHideChrome() {
        guard !isInteracting else { return }
        chromeHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isInteracting else { return }
            self.hudPanel?.orderOut(nil)
            self.pillPanel?.orderOut(nil)
        }
        chromeHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// HUD 在贴图外侧正上方，空间不足放外侧下方；pill 在外侧下方右对齐，出屏则翻到上方。
    private func repositionChrome() {
        guard let panel, let hudPanel else { return }
        let screen = panel.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let hudSize = hudPanel.frame.size
        var hudOrigin = CGPoint(x: panel.frame.minX, y: panel.frame.maxY + 8)
        if hudOrigin.y + hudSize.height > visible.maxY {
            hudOrigin.y = panel.frame.minY - 8 - hudSize.height
        }
        hudOrigin.x = min(max(hudOrigin.x, visible.minX + 4), visible.maxX - hudSize.width - 4)
        hudPanel.setFrameOrigin(hudOrigin)

        if let pillPanel {
            let pillSize = pillPanel.frame.size
            var pillOrigin = CGPoint(x: panel.frame.maxX - pillSize.width, y: panel.frame.minY - 7 - pillSize.height)
            if pillOrigin.y < visible.minY {
                pillOrigin.y = panel.frame.maxY + 7
            }
            pillPanel.setFrameOrigin(pillOrigin)
        }
    }

    private func updatePill() {
        guard let panel, let pillPanel, let pillLabel else { return }
        let percent = Int((panel.frame.width / max(captured.pointSize.width, 1) * 100).rounded())
        pillLabel.stringValue = "\(percent)% · \(Int(panel.frame.width.rounded()))×\(Int(panel.frame.height.rounded()))"
        pillPanel.setContentSize(pillPanel.contentView?.fittingSize ?? pillPanel.frame.size)
        repositionChrome()
    }

    // MARK: 右键菜单

    func showContextMenu(with event: NSEvent) {
        let menu = NSMenu()
        let top = NSMenuItem(title: alwaysOnTop ? "取消窗口置顶" : "设为永远置顶", action: #selector(menuToggleTop), keyEquivalent: "")
        top.target = self
        let copy = NSMenuItem(title: "复制图片", action: #selector(menuCopy), keyEquivalent: "c")
        copy.target = self
        let reset = NSMenuItem(title: "还原 1:1 尺寸", action: #selector(menuReset), keyEquivalent: "")
        reset.target = self
        let opacity = NSMenuItem(title: opacityLabel, action: #selector(menuOpacity), keyEquivalent: "")
        opacity.target = self
        let closeItem = NSMenuItem(title: "关闭此贴图", action: #selector(menuClose), keyEquivalent: "")
        closeItem.target = self
        let closeAll = NSMenuItem(title: "关闭全部贴图", action: #selector(menuCloseAll), keyEquivalent: "")
        closeAll.target = self
        menu.addItem(top)
        menu.addItem(copy)
        menu.addItem(reset)
        menu.addItem(opacity)
        menu.addItem(.separator())
        menu.addItem(closeItem)
        menu.addItem(closeAll)
        if let view = panel.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    @objc private func menuToggleTop() { toggleAlwaysOnTop() }
    @objc private func menuCopy() { copyImage() }
    @objc private func menuReset() { resetSize() }
    @objc private func menuOpacity() { cycleOpacity() }
    @objc private func menuClose() { close() }
    @objc private func menuCloseAll() { manager?.closeAll() }

    // MARK: 交互状态（PinImageView 回调）

    func interactionBegan() {
        isInteracting = true
        showChrome()
    }

    func interactionEnded() {
        isInteracting = false
        scheduleHideChrome()
    }
}

extension PinPanelController: NSWindowDelegate {
    nonisolated func windowDidMove(_ notification: Notification) {
        MainActor.assumeIsolated { frameDidChange() }
    }
}

// MARK: - 贴图面板与内容视图

final class PinPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init(contentRect: CGRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hasShadow = true
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
}

private final class PinImageView: NSView {
    private weak var controller: PinPanelController?
    private let captured: CapturedImage
    private var trackingArea: NSTrackingArea?

    private enum DragMode {
        case move(startMouse: CGPoint, original: CGRect)
        case resize(handle: PinResizeHandle, startMouse: CGPoint, original: CGRect)
    }
    private var dragMode: DragMode?

    init(controller: PinPanelController, captured: CapturedImage) {
        self.controller = controller
        self.captured = captured
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.masksToBounds = true
        layer?.borderWidth = 1.5
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PinImageView 只在代码里创建")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.interpolationQuality = .high
        cg.draw(captured.image, in: bounds)
        cg.restoreGState()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        // 光标完全由 hit-test 驱动，避免 AppKit 默认 arrow 干扰缩放光标。
    }

    override func cursorUpdate(with event: NSEvent) {
        applyCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        controller?.showChrome()
        applyCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if dragMode == nil {
            NSCursor.arrow.set()
        }
        controller?.scheduleHideChrome()
    }

    override func mouseMoved(with event: NSEvent) {
        guard dragMode == nil else { return }
        applyCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, let controller else { return }
        // 非置顶（普通窗口层级）被其他应用压住时，点露出部分需主动前置。
        window.orderFrontRegardless()
        window.makeKey()
        controller.interactionBegan()
        let local = convert(event.locationInWindow, from: nil)
        let global = NSEvent.mouseLocation
        if let handle = PinGeometry.handle(at: local, in: bounds) {
            dragMode = .resize(handle: handle, startMouse: global, original: window.frame)
            Self.cursorForHandle(handle).set()
        } else {
            dragMode = .move(startMouse: global, original: window.frame)
            NSCursor.closedHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragMode else { return }
        let mouse = NSEvent.mouseLocation
        switch dragMode {
        case .move(let start, let original):
            let proposed = CGRect(
                x: original.minX + mouse.x - start.x,
                y: original.minY + mouse.y - start.y,
                width: original.width,
                height: original.height
            )
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let origin = PinGeometry.clampedOrigin(for: proposed, in: visible)
            window.setFrameOrigin(origin)
            NSCursor.closedHand.set()
        case .resize(let handle, let start, let original):
            let translation = CGVector(dx: mouse.x - start.x, dy: mouse.y - start.y)
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let maxWidth = min(PinGeometry.maximumWidth, max(visible.width - 40, PinGeometry.minimumWidth))
            let newFrame = PinGeometry.resize(
                frame: original,
                aspect: original.width / max(original.height, 1),
                handle: handle,
                translation: translation,
                maxWidth: maxWidth
            )
            window.setFrame(newFrame, display: true)
            Self.cursorForHandle(handle).set()
        }
        controller?.frameDidChange()
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = nil
        controller?.interactionEnded()
        applyCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.showContextMenu(with: event)
    }

    private func applyCursor(at local: CGPoint) {
        if let handle = PinGeometry.handle(at: local, in: bounds) {
            Self.cursorForHandle(handle).set()
        } else {
            NSCursor.openHand.set()
        }
    }

    /// 上下/左右用系统缩放光标；对角复用 ScreenCapture 提供的自绘双头斜箭头。
    static func cursorForHandle(_ handle: PinResizeHandle) -> NSCursor {
        switch handle {
        case .n, .s:
            return .resizeUpDown
        case .e, .w:
            return .resizeLeftRight
        case .nw, .se:
            return DiagonalResizeCursor.northWestSouthEast
        case .ne, .sw:
            return DiagonalResizeCursor.northEastSouthWest
        }
    }
}

// MARK: - 悬停控制条与缩放 pill

private final class PinHUDView: NSView {
    private weak var controller: PinPanelController?
    private var topButton: PinHUDButton!
    private var copyButton: PinHUDButton!
    private var trackingArea: NSTrackingArea?

    init(controller: PinPanelController, topLabel: String, topOn: Bool) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 22 / 255, green: 24 / 255, blue: 31 / 255, alpha: 0.96).cgColor
        layer?.cornerRadius = 9
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.42
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 5, bottom: 4, right: 5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let top = PinHUDButton(
            style: .pinToggle(on: topOn),
            symbol: topOn ? "pin.fill" : "pin",
            title: topLabel,
            width: 72,
            toolTip: "切换窗口置顶（永远在最前 / 普通窗口）",
            target: self,
            action: #selector(topTapped)
        )
        topButton = top
        stack.addArrangedSubview(top)
        stack.addArrangedSubview(Self.makeSeparator())

        let reset = PinHUDButton(
            style: .normal,
            symbol: nil,
            title: "1:1",
            width: 34,
            toolTip: "还原 1:1 原始尺寸",
            target: self,
            action: #selector(resetTapped)
        )
        stack.addArrangedSubview(reset)

        let copy = PinHUDButton(
            style: .normal,
            symbol: nil,
            title: "复制",
            width: 44,
            toolTip: "复制贴图到剪贴板",
            target: self,
            action: #selector(copyTapped)
        )
        copyButton = copy
        stack.addArrangedSubview(copy)
        stack.addArrangedSubview(Self.makeSeparator())

        let close = PinHUDButton(
            style: .dangerClose,
            symbol: "xmark",
            title: nil,
            width: 24,
            toolTip: "关闭贴图 Esc",
            target: self,
            action: #selector(closeTapped)
        )
        stack.addArrangedSubview(close)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PinHUDView 只在代码里创建")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        controller?.showChrome()
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseExited(with event: NSEvent) {
        controller?.scheduleHideChrome()
    }

    func update(topLabel: String, topOn: Bool) {
        topButton.style = .pinToggle(on: topOn)
        topButton.symbol = topOn ? "pin.fill" : "pin"
        topButton.titleText = topLabel
    }

    private static func makeSeparator() -> NSView {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 14).isActive = true
        return sep
    }

    @objc private func topTapped() { controller?.toggleAlwaysOnTop() }
    @objc private func resetTapped() { controller?.resetSize() }
    @objc private func copyTapped() {
        controller?.copyImage()
        copyButton.titleText = "已复制"
        copyButton.accentText = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.titleText = "复制"
            self?.copyButton.accentText = false
        }
    }
    @objc private func closeTapped() { controller?.close() }
}

/// 贴图悬浮条自绘按钮：精确图标+文字垂直居中、清晰悬停态、全程锁定箭头光标。
private final class PinHUDButton: NSControl {
    enum Style {
        case pinToggle(on: Bool)
        case normal
        case dangerClose
    }

    var style: Style { didSet { needsDisplay = true } }
    var symbol: String? { didSet { needsDisplay = true } }
    var titleText: String? { didSet { needsDisplay = true } }
    var accentText = false { didSet { needsDisplay = true } }

    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    init(
        style: Style,
        symbol: String?,
        title: String?,
        width: CGFloat,
        toolTip: String,
        target: AnyObject?,
        action: Selector?
    ) {
        self.style = style
        self.symbol = symbol
        self.titleText = title
        super.init(frame: .zero)
        self.toolTip = toolTip
        self.target = target
        self.action = action
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        hovered = true
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.arrow.set()
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        guard wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        sendAction(action, to: target)
    }

    override func draw(_ dirtyRect: NSRect) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }

        let brandYellow = NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 1)
        let darkInk = NSColor(srgbRed: 24 / 255, green: 24 / 255, blue: 27 / 255, alpha: 1)

        let bg: NSColor? = {
            switch style {
            case .pinToggle(let on):
                if on {
                    return pressed ? NSColor(srgbRed: 234 / 255, green: 179 / 255, blue: 8 / 255, alpha: 1)
                        : (hovered ? NSColor(srgbRed: 253 / 255, green: 224 / 255, blue: 71 / 255, alpha: 1) : brandYellow)
                }
                return pressed ? NSColor.white.withAlphaComponent(0.20)
                    : (hovered ? NSColor.white.withAlphaComponent(0.15) : NSColor.white.withAlphaComponent(0.08))
            case .normal:
                if pressed { return NSColor.white.withAlphaComponent(0.20) }
                if hovered { return NSColor.white.withAlphaComponent(0.14) }
                return nil
            case .dangerClose:
                if pressed { return NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 0.42) }
                if hovered { return NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 0.28) }
                return nil
            }
        }()
        if let bg {
            bg.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }

        let fg: NSColor = {
            if accentText { return NSColor(srgbRed: 134 / 255, green: 239 / 255, blue: 172 / 255, alpha: 1) }
            switch style {
            case .pinToggle(let on):
                return on ? darkInk : NSColor.white.withAlphaComponent(0.92)
            case .normal:
                return NSColor.white.withAlphaComponent(hovered ? 1.0 : 0.88)
            case .dangerClose:
                return hovered
                    ? NSColor(srgbRed: 254 / 255, green: 202 / 255, blue: 202 / 255, alpha: 1)
                    : NSColor.white.withAlphaComponent(0.76)
            }
        }()

        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let textSize = titleText.map { ($0 as NSString).size(withAttributes: attrs) } ?? .zero

        let symbolImage: NSImage? = symbol.flatMap { name in
            let pt: CGFloat = titleText == nil ? 10.5 : 10
            let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold, scale: .medium)
                .applying(.init(paletteColors: [fg]))
            return NSImage(systemSymbolName: name, accessibilityDescription: titleText)?.withSymbolConfiguration(cfg)
        }

        let gap: CGFloat = (symbolImage != nil && titleText != nil) ? 4 : 0
        let totalW = (symbolImage?.size.width ?? 0) + gap + textSize.width
        var x = snap(bounds.midX - totalW / 2)

        if let img = symbolImage {
            let r = CGRect(
                x: x,
                y: snap(bounds.midY - img.size.height / 2),
                width: img.size.width,
                height: img.size.height
            )
            img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
            x += img.size.width + gap
        }
        if let titleText {
            (titleText as NSString).draw(
                at: CGPoint(x: snap(x), y: snap(bounds.midY - textSize.height / 2)),
                withAttributes: attrs
            )
        }
    }
}

private final class PinPillView: NSView {
    init(label: NSTextField) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 22 / 255, green: 24 / 255, blue: 31 / 255, alpha: 0.94).cgColor
        layer?.cornerRadius = 6
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PinPillView 只在代码里创建")
    }
}
