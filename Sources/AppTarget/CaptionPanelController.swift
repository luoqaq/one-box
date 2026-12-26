import AppKit
import LiveCaptions

class CaptionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CaptionGrip: NSView {
    var drag: ((CGFloat) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: drag == nil ? .openHand : .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {
        guard let drag else { window?.performDrag(with: event); return }
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type != .leftMouseUp {
            drag(NSEvent.mouseLocation.x)
        }
    }
}

private final class CaptionSurface: NSView {
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { dim(false) }
    override func mouseExited(with event: NSEvent) { dim(true) }
    private func dim(_ away: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            for case let button as CaptionButton in subviews { button.animator().alphaValue = away ? 0.8 : 1 }
        }
    }
}

final class CaptionButton: NSButton {
    var actionBlock: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc func invoke() { actionBlock() }
    func configure(_ label: String, title text: String = "", icon: String? = nil, selected: Bool = false) {
        toolTip = label
        setAccessibilityLabel(label)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.backgroundColor = NSColor(white: 1, alpha: selected ? 0.94 : 0.075).cgColor
        let color = selected ? NSColor.black : NSColor.white
        image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) }
        contentTintColor = color
        attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 12, weight: .medium)])
    }
}

@MainActor
final class CaptionPanelController: NSObject {
    private let session: CaptionSession
    private var panel: CaptionPanel?
    private let status = NSTextField(labelWithString: "")
    private let move = CaptionGrip(), left = CaptionGrip(), right = CaptionGrip()
    private let direction = NSTextField(labelWithString: "当前识别：英语 → 简体中文")
    private let original = CaptionButton(), edit = CaptionButton()
    private let reading = CaptionReadingView()
    private var editor: CaptionEditor?
    private let defaults: UserDefaults
    private var style: CaptionAppearance
    private let play = CaptionButton(), stopButton = CaptionButton(), pin = CaptionButton(), closeButton = CaptionButton()
    private let settings = CaptionButton()
    private let body = NSTextField(wrappingLabelWithString: "")
    private var explained = false, confirming = false, pinned = true
    private var lastActive = false, wasLive = false
    var onActivity: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}
    var active: Bool { session.active }

    init(session: CaptionSession? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.style = CaptionAppearance(defaults: defaults)
        self.session = session ?? CaptionSession()
        super.init()
        self.session.changed = { [weak self] in self?.render() }
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: event, object: nil)
        }
        workspace.addObserver(self, selector: #selector(render), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(suspend), name: .init("com.apple.screenIsLocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(render), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func suspend() { dismissEditor(); session.pause(clear: true) }
    func show() {
        if panel == nil { makePanel() }
        render()
        panel?.orderFrontRegardless()
    }
    func stop() { confirming = false; session.stop() }
    func close() {
        guard let panel else { return }
        dismissEditor()
        reading.reset()
        remember(panel)
        stop()
        panel.close()
        self.panel = nil
        pinned = true
        onClose()
    }

    private func remember(_ panel: NSPanel) {
        defaults.set(NSStringFromRect(panel.frame), forKey: "captions.frame")
    }

    private func makePanel() {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = NSRect(x: visible.midX - 310, y: visible.minY + 88, width: 620, height: 128)
        if let saved = defaults.string(forKey: "captions.frame") {
            let rect = NSRectFromString(saved)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) { frame = rect }
        }
        let panel = CaptionPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        panel.title = "实时字幕"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.appearance = NSAppearance(named: .darkAqua)
        let root = CaptionSurface(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = root
        root.wantsLayer = true
        root.layer?.cornerRadius = 16
        root.layer?.backgroundColor = NSColor(srgbRed: 25/255, green: 27/255, blue: 32/255, alpha: 0.97).cgColor
        direction.font = .systemFont(ofSize: 12, weight: .medium)
        direction.textColor = NSColor(white: 1, alpha: 0.84)
        root.addSubview(direction)
        root.addSubview(status)
        root.addSubview(move)
        root.addSubview(body)
        root.addSubview(reading)
        root.addSubview(left)
        root.addSubview(right)
        body.isSelectable = false
        left.drag = { [weak self] x in self?.resize(x, left: true) }
        right.drag = { [weak self] x in self?.resize(x, left: false) }
        func bind(_ button: CaptionButton, _ action: @escaping (CaptionPanelController) -> Void) {
            button.isBordered = false
            button.target = button
            button.action = #selector(CaptionButton.invoke)
            button.actionBlock = { [weak self] in if let self { action(self) } }
            root.addSubview(button)
        }
        bind(edit) { $0.toggleEditor() }
        bind(original) { $0.session.originals.toggle() }
        bind(play) { $0.toggle() }
        bind(stopButton) { $0.stop() }
        bind(pin) { $0.pinned.toggle(); $0.render() }
        bind(closeButton) { $0.close() }
        bind(settings) { _ in
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    private func resize(_ x: CGFloat, left: Bool) {
        guard let panel else { return }
        var f = panel.frame
        f.size.width = min(960, max(480, left ? f.maxX - x : x - f.minX))
        if left { f.origin.x = panel.frame.maxX - f.width }
        panel.setFrame(f, display: false)
        render()
    }

    private func toggleEditor() {
        guard let panel else { return }
        if editor != nil { dismissEditor(); return }
        let editor = CaptionEditor(style: style, apply: { [weak self] next in
            guard let self else { return }
            style = next
            style.save(to: defaults)
            render()
        }, dismiss: { [weak self] in self?.dismissEditor() })
        self.editor = editor
        render()
        panel.addChildWindow(editor, ordered: .above)
        editor.orderFrontRegardless()
    }

    private func dismissEditor() {
        guard let editor else { return }
        panel?.removeChildWindow(editor)
        editor.close()
        self.editor = nil
        render()
    }

    private func positionEditor(_ editor: NSPanel, panel: NSPanel, visible: NSRect) {
        let f = panel.frame, size = editor.frame.size
        let x = f.minX + edit.frame.maxX - size.width
        let above = f.maxY + 8
        let y = above + size.height <= visible.maxY ? above : f.minY - size.height - 8
        let point = NSPoint(x: max(visible.minX, min(x, visible.maxX - size.width)),
                            y: max(visible.minY, min(y, visible.maxY - size.height)))
        if editor.frame.origin != point { editor.setFrameOrigin(point) }
    }

    private func toggle() {
        if session.active { session.pause(); return }
        if !explained && !confirming { confirming = true; render(); return }
        confirming = false
        explained = true
        session.play()
    }

    @objc private func render() {
        if lastActive != active { lastActive = active; onActivity(active) }
        guard let panel, let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let width = min(visible.width, min(960, max(480, panel.frame.width)))
        let inset: CGFloat = 16
        let contentWidth = width - 2 * inset
        let live = session.phase == .running || session.phase == .paused
        let hasText = live && session.reading.current != nil
        let showSettings = session.phase == .error(.permission) || session.phase == .error(.disconnected) || (session.quiet && !hasText)
        let footer: CGFloat = showSettings ? 34 : 0
        body.preferredMaxLayoutWidth = contentWidth
        body.attributedStringValue = instructions()
        let h = live ? min(visible.height - 68, reading.height(style: style, originals: session.originals, width: contentWidth)) :
            footer + max(42, ceil(body.intrinsicContentSize.height) + 2)
        let height = 68 + h
        let x = max(visible.minX, min(panel.frame.minX, visible.maxX - width))
        let origin = live && wasLive ? panel.frame.maxY - height : panel.frame.minY
        wasLive = live
        let y = max(visible.minY, min(origin, visible.maxY - height))
        let frame = NSRect(x: x, y: y, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        panel.level = pinned ? .floating : .normal
        body.isHidden = hasText
        let messageHeight = min(h - footer, ceil(body.intrinsicContentSize.height) + 2)
        body.frame = NSRect(x: inset, y: inset + h - messageHeight, width: contentWidth, height: messageHeight)
        reading.isHidden = !hasText
        if hasText {
            reading.frame = NSRect(x: inset, y: inset, width: contentWidth, height: h)
            reading.update(session, style: style, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } else { reading.reset() }
        edit.configure("编辑字幕外观", icon: "slider.horizontal.3", selected: editor != nil)
        edit.setAccessibilityValue(editor != nil ? "已开" : "已关")
        settings.isHidden = !showSettings
        settings.configure("打开录屏与系统录音设置", title: "去系统设置 ↗")
        settings.frame = NSRect(x: inset, y: 12, width: 106, height: 26)
        left.frame = NSRect(x: 0, y: 0, width: 8, height: height)
        right.frame = NSRect(x: width - 8, y: 0, width: 8, height: height)
        original.configure(session.originals ? "隐藏原文" : "显示原文", title: "原文", selected: session.originals)
        original.setAccessibilityLabel("显示原文")
        original.setAccessibilityValue(session.originals ? "已开" : "已关")
        let retry: Bool
        if case .error = session.phase { retry = true } else { retry = false }
        let action = confirming ? "继续" : retry ? "重试" : session.phase == .paused ? "恢复" : "开始"
        play.configure(confirming ? "继续并请求系统录音" : active ? "暂停字幕" : retry ? "重试" : "开始字幕",
                       title: active ? "" : "▶ " + action, icon: active ? "pause.fill" : nil)
        play.isEnabled = session.phase != .preparing && session.phase != .authorizing
        stopButton.configure(confirming ? "取消" : "停止字幕", icon: "stop.fill")
        pin.configure(pinned ? "取消置顶" : "置顶", icon: pinned ? "pin.fill" : "pin", selected: pinned)
        pin.setAccessibilityValue(pinned ? "已开" : "已关")
        closeButton.configure("关闭字幕", icon: "xmark")
        var edge = width - inset
        for (button, size) in [(closeButton, 27), (pin, 27), (stopButton, 27), (play, active ? 27 : 52), (original, 62), (edit, 27)] {
            edge -= CGFloat(size)
            button.frame = NSRect(x: edge, y: height - 40, width: CGFloat(size), height: 26)
            edge -= 6
        }
        if let editor { positionEditor(editor, panel: panel, visible: visible) }
        direction.stringValue = width < 530 ? "当前识别：英语" : "当前识别：英语 → 简体中文"
        let directionWidth = ceil(direction.intrinsicContentSize.width)
        direction.frame = NSRect(x: edge - directionWidth, y: height - 36, width: directionWidth, height: 18)
        edge -= directionWidth + 6
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = retry ? .systemOrange : active ? NSColor(srgbRed: 0.54, green: 0.81, blue: 0.73, alpha: 1) : .lightGray
        status.stringValue = "●  " + (confirming ? "请确认" : session.delayed ? "稍有延迟" : session.status)
        status.frame = NSRect(x: inset, y: height - 36, width: edge - inset, height: 18)
        move.frame = NSRect(x: inset, y: height - 46, width: edge - inset, height: 42)
    }

    private func instructions() -> NSAttributedString {
        let block = NSMutableAttributedString()
        func add(_ text: String, size: CGFloat = 15, alpha: CGFloat = 0.76) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 4
            style.lineBreakMode = .byWordWrapping
            block.append(NSAttributedString(string: (block.length > 0 ? "\n" : "") + text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: size > 18 ? .medium : .regular),
                .foregroundColor: NSColor(white: 1, alpha: alpha), .paragraphStyle: style]))
        }
        if confirming {
            let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "OneBox"
            add("请先关闭无关音源。点「▶ 继续」后，如系统询问，请确认申请方为「" + appName + "」，仅需系统录音。点 ■ 取消。")
            return block
        }
        switch session.phase {
        case .idle:
            add("尚未听取声音。点「▶ 开始」并确认后，将听取 Mac 所有应用的声音，可能包含通知和通话。仅本机处理，不保存。")
        case .preparing: add("正在准备本地识别与翻译… 点 ■ 可取消。")
        case .authorizing: add("正在连接系统声音。如系统询问，请确认申请方和仅录音权限。等待 60 秒后将停止，点 ■ 可提前取消。")
        case .stopped: add("已停止。点 ▶ 开始新的字幕。")
        case .paused: if block.length == 0 { add("已暂停。点 ▶ 从现在继续。") }
        case .error(let error): add(error.message)
        case .running:
            if session.delayed { add("字幕稍有延迟", size: 13) }
            if session.quiet { add("暂未听到声音，请播放视频或检查输出设备和系统录音权限。", size: 13) }
            if block.length == 0 { add(session.status + "…") }
        }
        return block
    }
}

@MainActor
final class CaptionPreviewDelegate: NSObject, NSApplicationDelegate {
    private let captions = CaptionPanelController()
    func applicationDidFinishLaunching(_ notification: Notification) {
        captions.onClose = { NSApp.terminate(nil) }
        captions.show()
    }
    func applicationWillTerminate(_ notification: Notification) { captions.stop(); LocalTranslation.shutdown() }
}
