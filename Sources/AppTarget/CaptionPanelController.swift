import AppKit
import LiveCaptions

class CaptionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CaptionGrip: NSView {
    var edge: CaptionGripEdge?
    var resize: ((NSRect, NSPoint) -> Void)?
    var tracking: ((Bool) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var cursor: NSCursor {
        let position: NSCursor.FrameResizePosition
        switch edge {
        case .left: position = .left
        case .right: position = .right
        case .top: position = .top
        case .bottom: position = .bottom
        case .topLeft: position = .topLeft
        case .topRight: position = .topRight
        case .bottomLeft: position = .bottomLeft
        case .bottomRight: position = .bottomRight
        case nil: return .openHand
        }
        return .frameResize(position: position, directions: .all)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        tracking?(true)
        defer { tracking?(false); window.resetCursorRects() }
        let start = window.convertPoint(toScreen: event.locationInWindow)
        let frame = window.frame
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = window.convertPoint(toScreen: next.locationInWindow)
            let delta = NSPoint(x: point.x - start.x, y: point.y - start.y)
            if let resize { resize(frame, delta) }
            else { window.setFrameOrigin(NSPoint(x: frame.minX + delta.x, y: frame.minY + delta.y)) }
            if next.type == .leftMouseUp { break }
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
    private let move = CaptionGrip()
    private let grips = CaptionGripEdge.allCases.map { edge in
        let grip = CaptionGrip()
        grip.edge = edge
        return grip
    }
    private var dragging = false
    private let direction = NSTextField(labelWithString: "当前识别：英语 → 简体中文")
    private let original = CaptionButton(), edit = CaptionButton()
    private let reading = CaptionReadingView()
    private var editor: CaptionEditor?
    private let defaults: UserDefaults
    private var style: CaptionAppearance
    private let play = CaptionButton(), pin = CaptionButton(), closeButton = CaptionButton()
    private let settings = CaptionButton()
    private let body = NSTextField(wrappingLabelWithString: "")
    private var explained = false, confirming = false, pinned = true
    private var menuBarRefresh = CaptionActivityRefresh()
    var onActivity: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}
    var active: Bool { session.active }

    init(session: CaptionSession? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.style = CaptionAppearance(defaults: defaults)
        self.session = session ?? CaptionSession()
        super.init()
    }

    private func observe(_ panel: CaptionPanel) {
        session.hasRead = { [weak self] group in self?.reading.hasRead(group) ?? false }
        session.canClear = { [weak self] in self?.reading.canClear ?? true }
        reading.occluders = { [weak self, weak panel] in
            guard let self, let panel else { return [] }
            var rects = Self.coveringWindowRects(above: panel)
            if let editor = self.editor, editor.isVisible { rects.append(editor.frame) }
            return rects
        }
        NotificationCenter.default.addObserver(self, selector: #selector(render), name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        self.session.changed = { [weak self] in self?.render() }
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: event, object: nil)
        }
        workspace.addObserver(self, selector: #selector(render), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(suspend), name: .init("com.apple.screenIsLocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(constrain), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(constrain), name: NSWindow.didChangeScreenNotification, object: panel)
    }

    @objc private func constrain() {
        guard !dragging, let panel, let screen = panel.screen ?? NSScreen.main else { return }
        let frame = CaptionGeometry.restore(panel.frame, screens: NSScreen.screens.map(\.visibleFrame), fallback: screen.visibleFrame)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        remember(panel)
        render()
    }

    @objc private func suspend() { dismissEditor(); session.pause(clear: true) }
    func show() {
        if panel == nil { makePanel() }
        render()
        panel?.orderFrontRegardless()
    }
    var activeAction: String { session.phase == .running ? "暂停实时字幕" : "取消启动实时字幕" }

    /// Read-only window bounds from CGWindowList; never captures pixels, reads titles or requests permission.
    static func coveringWindowRects(above panel: NSWindow) -> [CGRect] {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? NSScreen.main?.frame.height ?? 0
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(panel.windowNumber)) as? [[String: Any]] else {
            return [panel.frame] // Fail closed if the read-only window list is unavailable.
        }
        return info.compactMap { entry -> CGRect? in
            if let alpha = entry[kCGWindowAlpha as String] as? NSNumber, alpha.doubleValue < 0.1 { return nil }
            guard let value = entry[kCGWindowBounds as String], CFGetTypeID(value as CFTypeRef) == CFDictionaryGetTypeID(),
                  let rect = CGRect(dictionaryRepresentation: value as! CFDictionary), rect.width > 0, rect.height > 0 else { return nil }
            return CaptionVisibility.appKitRect(fromQuartz: rect, primaryHeight: primaryHeight)
        }
    }
    func pauseOrCancel() {
        if session.phase == .running { session.pause() }
        else if active { session.stop() }
    }
    func close() {
        guard let panel else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        dismissEditor()
        confirming = false
        session.stop()
        session.changed = {}
        session.canClear = { true }
        session.hasRead = nil
        reading.occluders = { [] }
        reading.reset()
        remember(panel)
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
        let saved = defaults.string(forKey: "captions.frame").map(NSRectFromString)
        let frame = CaptionGeometry.restore(saved, screens: NSScreen.screens.map(\.visibleFrame), fallback: screen.visibleFrame)
        let panel = CaptionPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        observe(panel)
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
        direction.font = .systemFont(ofSize: 12, weight: .medium)
        direction.textColor = NSColor(white: 1, alpha: 0.84)
        root.addSubview(direction)
        root.addSubview(status)
        root.addSubview(move)
        root.addSubview(body)
        root.addSubview(reading)
        body.isSelectable = false
        for grip in [move] + grips {
            grip.tracking = { [weak self] active in
                self?.dragging = active
                if !active { self?.constrain() }
            }
            guard let edge = grip.edge else { continue }
            grip.resize = { [weak self] frame, delta in
                guard let self, let panel = self.panel, let visible = panel.screen?.visibleFrame else { return }
                panel.setFrame(edge.resize(frame, delta: delta, in: visible), display: true)
                self.render()
            }
            root.addSubview(grip)
        }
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
        bind(pin) { $0.pinned.toggle(); $0.render() }
        bind(closeButton) { $0.close() }
        bind(settings) { _ in
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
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
        if session.active { pauseOrCancel(); return }
        if !explained && !confirming { confirming = true; render(); return }
        confirming = false
        explained = true
        session.play()
    }

    @objc private func render() {
        if menuBarRefresh.shouldNotify(active: active, action: activeAction) { onActivity(active) }
        guard let panel, let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let width = panel.frame.width, height = panel.frame.height
        panel.contentView?.layer?.backgroundColor = style.backgroundColor.cgColor
        let compact = height < 180
        let inset: CGFloat = 16
        let bottom: CGFloat = compact ? 7 : inset
        let toolbar: CGFloat = compact ? 36 : 52
        let contentWidth = width - 2 * inset
        let hasText = session.reading.current != nil
        let showSettings = session.phase == .error(.permission) || session.phase == .error(.disconnected) || (session.quiet && !hasText)
        let footer: CGFloat = showSettings ? 28 : 0
        body.preferredMaxLayoutWidth = contentWidth
        body.attributedStringValue = instructions()
        let h = max(0, height - toolbar - bottom)
        panel.level = pinned ? .floating : .normal
        body.isHidden = hasText
        let messageHeight = min(max(0, h - footer), ceil(body.intrinsicContentSize.height) + 2)
        body.frame = NSRect(x: inset, y: bottom + h - messageHeight, width: contentWidth, height: messageHeight)
        if let editor { positionEditor(editor, panel: panel, visible: visible) }
        reading.isHidden = !hasText
        if hasText {
            reading.frame = NSRect(x: inset, y: bottom, width: contentWidth, height: h)
            reading.update(session, style: style, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } else { reading.reset() }
        edit.configure("编辑字幕外观", icon: "slider.horizontal.3", selected: editor != nil)
        edit.setAccessibilityValue(editor != nil ? "已开" : "已关")
        settings.isHidden = !showSettings
        settings.configure("打开录屏与系统录音设置", title: "去系统设置 ↗")
        settings.frame = NSRect(x: inset, y: bottom, width: 106, height: 26)
        for grip in grips { grip.frame = grip.edge!.region(in: panel.frame.size) }
        original.configure(session.originals ? "隐藏原文" : "显示原文", title: "原文", selected: session.originals)
        original.setAccessibilityLabel("显示原文")
        original.setAccessibilityValue(session.originals ? "已开" : "已关")
        let retry: Bool
        if case .error = session.phase { retry = true } else { retry = false }
        let running = session.phase == .running
        let action = active ? "取消" : confirming || session.phase == .paused ? "继续" : retry ? "重试" : "开始"
        play.configure(confirming ? "继续并请求系统录音" : active ? activeAction : action + "字幕",
                       title: running ? "" : active ? action : "▶ " + action, icon: running ? "pause.fill" : nil)
        pin.configure(pinned ? "取消置顶" : "置顶", icon: pinned ? "pin.fill" : "pin", selected: pinned)
        pin.setAccessibilityValue(pinned ? "已开" : "已关")
        closeButton.configure("关闭字幕", icon: "xmark")
        var edge = width - inset
        for (button, size) in [(closeButton, 27), (pin, 27), (play, running ? 27 : 56), (original, 62), (edit, 27)] {
            edge -= CGFloat(size)
            button.frame = NSRect(x: edge, y: height - (compact ? 33 : 40), width: CGFloat(size), height: 26)
            edge -= 6
        }
        direction.stringValue = width < 530 ? "当前识别：英语" : "当前识别：英语 → 简体中文"
        let directionWidth = ceil(direction.intrinsicContentSize.width)
        direction.isHidden = edge - directionWidth < inset + 90
        let labelY = height - (compact ? 29 : 36)
        direction.frame = NSRect(x: edge - directionWidth, y: labelY, width: directionWidth, height: 18)
        if !direction.isHidden { edge -= directionWidth + 6 }
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = retry ? .systemOrange : active ? NSColor(srgbRed: 0.54, green: 0.81, blue: 0.73, alpha: 1) : .lightGray
        status.stringValue = "●  " + (confirming ? "请确认" : session.delayed ? "稍有延迟" : session.status)
        status.frame = NSRect(x: inset, y: labelY, width: edge - inset, height: 18)
        move.frame = NSRect(x: inset, y: height - toolbar, width: edge - inset, height: toolbar - 7)
    }

    private func instructions() -> NSAttributedString {
        let block = NSMutableAttributedString()
        func add(_ text: String, size: CGFloat = 15, alpha: CGFloat = 0.76) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2
            style.paragraphSpacing = 4
            style.lineBreakMode = .byWordWrapping
            block.append(NSAttributedString(string: (block.length > 0 ? "\n" : "") + text, attributes: [
                .font: NSFont.systemFont(ofSize: (panel?.frame.height ?? 0) < 180 ? min(size, 13) : size, weight: size > 18 ? .medium : .regular),
                .foregroundColor: NSColor(white: 1, alpha: alpha), .paragraphStyle: style]))
        }
        if confirming {
            let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "OneBox"
            add("请先关闭无关音源。点「▶ 继续」后，如系统询问，请确认申请方为「" + appName + "」，仅需系统录音。点 × 取消。")
            return block
        }
        switch session.phase {
        case .idle:
            add("尚未听取声音。点「▶ 开始」并确认后，将听取 Mac 所有应用的声音，可能包含通知和通话。仅本机处理，不保存。")
        case .preparing: add("正在准备本地识别与翻译… 点「取消」可停止。")
        case .authorizing: add("正在连接系统声音。如系统询问，请确认申请方和仅录音权限。等待 60 秒后将停止，可提前取消。")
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
    func applicationWillTerminate(_ notification: Notification) { captions.onClose = {}; captions.close(); LocalTranslation.shutdown() }
}
