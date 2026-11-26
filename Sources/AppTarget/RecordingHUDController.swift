import AppKit
import ScreenCapture

/// 录制中的零侵入控制层：透明红框 + 右下角悬浮停止胶囊。
/// 两块面板都穿透或只接收自身点击，且 windowID 会交给录制服务排除，绝不录进成片。
@MainActor
final class RecordingHUDController {
    var onStop: () -> Void = {}
    var onDiscard: () -> Void = {}
    /// 每秒回调一次等宽计时文案（供菜单栏状态项联动）。
    var onTick: (String) -> Void = { _ in }

    private var framePanel: NSPanel?
    private var hudPanel: NSPanel?
    private var timerLabel: NSTextField?
    private var timer: Timer?
    private var startedAt: Date?

    /// 展示红框与控制条；返回需要排除出录制画面的 CGWindowID。
    func show(region: CGRect, scope: RecordingScope, audioLabels: [String]) -> [CGWindowID] {
        teardownPanels()
        let framePanel = makeFramePanel(region: region, scope: scope)
        let hudPanel = makeHUDPanel(region: region, audioLabels: audioLabels)
        framePanel.orderFrontRegardless()
        hudPanel.orderFrontRegardless()
        self.framePanel = framePanel
        self.hudPanel = hudPanel

        startedAt = Date()
        updateTimer()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateTimer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        return [framePanel, hudPanel].compactMap { panel in
            let id = CGWindowID(panel.windowNumber)
            return id == 0 ? nil : id
        }
    }

    func teardown() {
        teardownPanels()
    }

    private func teardownPanels() {
        timer?.invalidate()
        timer = nil
        timerLabel = nil
        framePanel?.orderOut(nil)
        framePanel?.close()
        framePanel = nil
        hudPanel?.orderOut(nil)
        hudPanel?.close()
        hudPanel = nil
    }

    private func updateTimer() {
        let elapsed = max(0, Int(Date().timeIntervalSince(startedAt ?? Date())))
        let text = String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
        timerLabel?.stringValue = text
        onTick(text)
    }

    // MARK: - 红框面板（完全穿透）

    private func makeFramePanel(region: CGRect, scope: RecordingScope) -> NSPanel {
        let panel = NSPanel(
            contentRect: region,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        panel.contentView = RecordingFrameView(
            frame: NSRect(origin: .zero, size: region.size),
            fullscreen: scope == .fullscreen
        )
        return panel
    }

    // MARK: - 悬浮控制胶囊（可拖动）

    private func makeHUDPanel(region: CGRect, audioLabels: [String]) -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true

        let root = NSStackView()
        root.orientation = .horizontal
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 8)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 22 / 255, green: 24 / 255, blue: 31 / 255, alpha: 0.97).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let dot = PulsingDotView()
        dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
        root.addArrangedSubview(dot)

        let timer = NSTextField(labelWithString: "00:00")
        timer.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .bold)
        timer.textColor = .white
        timerLabel = timer
        root.addArrangedSubview(timer)

        let audioLabel = NSTextField(labelWithString: audioLabels.joined(separator: " + "))
        audioLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        audioLabel.textColor = audioLabels == ["静音"] ? NSColor.white.withAlphaComponent(0.76) : NSColor(srgbRed: 187 / 255, green: 247 / 255, blue: 208 / 255, alpha: 1)
        audioLabel.translatesAutoresizingMaskIntoConstraints = false
        let audioBadge = NSView()
        audioBadge.wantsLayer = true
        audioBadge.layer?.backgroundColor = (audioLabels == ["静音"]
            ? NSColor.white.withAlphaComponent(0.09)
            : NSColor(srgbRed: 34 / 255, green: 197 / 255, blue: 94 / 255, alpha: 0.22)).cgColor
        audioBadge.layer?.cornerRadius = 6
        audioBadge.addSubview(audioLabel)
        NSLayoutConstraint.activate([
            audioLabel.topAnchor.constraint(equalTo: audioBadge.topAnchor, constant: 3),
            audioLabel.bottomAnchor.constraint(equalTo: audioBadge.bottomAnchor, constant: -3),
            audioLabel.leadingAnchor.constraint(equalTo: audioBadge.leadingAnchor, constant: 7),
            audioLabel.trailingAnchor.constraint(equalTo: audioBadge.trailingAnchor, constant: -7),
        ])
        root.addArrangedSubview(audioBadge)

        let stop = NSButton(title: "", target: self, action: #selector(stopTapped))
        stop.isBordered = false
        stop.attributedTitle = NSAttributedString(
            string: "■ 停止并保存",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white]
        )
        stop.wantsLayer = true
        stop.layer?.backgroundColor = NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1).cgColor
        stop.layer?.cornerRadius = 7
        stop.heightAnchor.constraint(equalToConstant: 28).isActive = true
        stop.widthAnchor.constraint(equalToConstant: 104).isActive = true
        root.addArrangedSubview(stop)

        let discard = NSButton(title: "", target: self, action: #selector(discardTapped))
        discard.isBordered = false
        discard.attributedTitle = NSAttributedString(
            string: "放弃",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.88)]
        )
        discard.wantsLayer = true
        discard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        discard.layer?.cornerRadius = 7
        discard.heightAnchor.constraint(equalToConstant: 28).isActive = true
        discard.widthAnchor.constraint(equalToConstant: 48).isActive = true
        root.addArrangedSubview(discard)

        panel.contentView = root
        let size = root.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(region) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? region
        panel.setFrame(
            NSRect(x: visible.maxX - size.width - 20, y: visible.minY + 20, width: size.width, height: size.height),
            display: true
        )
        return panel
    }

    @objc private func stopTapped() { onStop() }
    @objc private func discardTapped() { onDiscard() }
}

/// 录制范围指示：选区为虚线红框，全屏为贴边实线红框；完全穿透鼠标事件。
private final class RecordingFrameView: NSView {
    private let fullscreen: Bool

    init(frame: NSRect, fullscreen: Bool) {
        self.fullscreen = fullscreen
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let red = NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 0.92)
        let inset: CGFloat = fullscreen ? 2 : 1.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(rect: rect)
        path.lineWidth = fullscreen ? 2.5 : 2
        if !fullscreen {
            path.setLineDash([6, 4], count: 2, phase: 0)
        }
        red.setStroke()
        path.stroke()
    }
}

/// 呼吸红点（CA 动画，不占定时器）。
private final class PulsingDotView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1).cgColor
        layer?.cornerRadius = 4.5
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, layer?.animation(forKey: "pulse") == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.55
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        layer?.add(pulse, forKey: "pulse")
    }
}
