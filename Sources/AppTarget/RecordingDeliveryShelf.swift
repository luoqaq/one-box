import AppKit
import AVKit
import ClipboardHistory
import CaptureStore

/// 录完即交付浮条：首帧缩略图（可拖出/可预览）+ 文件信息 + 拖出/复制/访达。
/// 收起仅关闭浮条，文件保留在「最近录屏」。
@MainActor
final class RecordingDeliveryShelf {
    private var panel: NSPanel?
    private var playerPanel: NSPanel?
    private var player: AVPlayer?
    private var record: RecordingRecord?
    private var fileURL: URL?
    private var copyButton: NSButton?

    func show(record: RecordingRecord, fileURL: URL, thumbnailURL: URL?) {
        self.record = record
        self.fileURL = fileURL
        closePlayer()

        let panel = self.panel ?? makePanel()
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 10, left: 11, bottom: 10, right: 11)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 20 / 255, green: 22 / 255, blue: 27 / 255, alpha: 0.96).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        // 头部
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 6
        let title = NSTextField(labelWithString: "OneBox · 录屏已就绪")
        title.font = .systemFont(ofSize: 11.5, weight: .bold)
        title.textColor = .white
        let badgeLabel = NSTextField(labelWithString: "MP4")
        badgeLabel.font = .systemFont(ofSize: 10, weight: .bold)
        badgeLabel.textColor = NSColor(srgbRed: 134 / 255, green: 239 / 255, blue: 172 / 255, alpha: 1)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor(srgbRed: 34 / 255, green: 197 / 255, blue: 94 / 255, alpha: 0.22).cgColor
        badge.layer?.cornerRadius = 6
        badge.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badge.topAnchor, constant: 1.5),
            badgeLabel.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -1.5),
            badgeLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -6),
        ])
        let collapse = NSButton(title: "", target: self, action: #selector(collapseTapped))
        collapse.isBordered = false
        collapse.attributedTitle = Self.buttonTitle("收起（已存入最近录屏）", size: 11, weight: .regular, color: NSColor.white.withAlphaComponent(0.68))
        header.addArrangedSubview(title)
        header.addArrangedSubview(badge)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(collapse)
        root.addArrangedSubview(header)

        // 主体：缩略图 + 元信息
        let main = NSStackView()
        main.orientation = .horizontal
        main.spacing = 10

        let thumbnail = NSImage(contentsOf: thumbnailURL ?? fileURL)
        let thumbView = RecordingDragView(
            url: fileURL,
            image: thumbnail,
            durationText: Self.durationText(record.durationSeconds),
            onPlay: { [weak self] in self?.togglePlayer() }
        )
        thumbView.widthAnchor.constraint(equalToConstant: 92).isActive = true
        thumbView.heightAnchor.constraint(equalToConstant: 58).isActive = true
        main.addArrangedSubview(thumbView)

        let meta = NSStackView()
        meta.orientation = .vertical
        meta.alignment = .leading
        meta.spacing = 3
        let name = NSTextField(labelWithString: fileURL.lastPathComponent)
        name.font = .systemFont(ofSize: 12, weight: .semibold)
        name.textColor = .white
        name.lineBreakMode = .byTruncatingMiddle
        let specs = NSTextField(labelWithString: "\(record.width)×\(record.height) · \(Self.byteText(record.byteCount)) · H.264")
        specs.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        specs.textColor = NSColor.white.withAlphaComponent(0.62)
        let audioLabels: [String] = {
            var labels: [String] = []
            if record.hasSystemAudio { labels.append("系统声") }
            if record.hasMicrophone { labels.append("麦克风") }
            return labels.isEmpty ? ["静音"] : labels
        }()
        let audio = NSTextField(labelWithString: audioLabels.joined(separator: " + "))
        audio.font = .systemFont(ofSize: 10, weight: .semibold)
        audio.textColor = audioLabels == ["静音"] ? NSColor.white.withAlphaComponent(0.72) : NSColor(srgbRed: 187 / 255, green: 247 / 255, blue: 208 / 255, alpha: 1)
        meta.addArrangedSubview(name)
        meta.addArrangedSubview(specs)
        meta.addArrangedSubview(audio)
        main.addArrangedSubview(meta)
        root.addArrangedSubview(main)

        // 操作行
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        let dragPill = RecordingDragView(url: fileURL, image: nil, durationText: nil, onPlay: nil)
        dragPill.pillTitle = "⠿ 拖出 MP4 文件"
        dragPill.widthAnchor.constraint(equalToConstant: 150).isActive = true
        dragPill.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let copy = NSButton(title: "", target: self, action: #selector(copyTapped(_:)))
        copy.isBordered = false
        copy.attributedTitle = Self.buttonTitle("复制文件", size: 11.5, weight: .semibold, color: .white)
        copy.wantsLayer = true
        copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        copy.layer?.cornerRadius = 7
        copy.heightAnchor.constraint(equalToConstant: 30).isActive = true
        copy.widthAnchor.constraint(equalToConstant: 78).isActive = true
        copyButton = copy
        let reveal = NSButton(title: "", target: self, action: #selector(revealTapped))
        reveal.isBordered = false
        reveal.attributedTitle = Self.buttonTitle("访达", size: 11.5, weight: .semibold, color: .white)
        reveal.wantsLayer = true
        reveal.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        reveal.layer?.cornerRadius = 7
        reveal.heightAnchor.constraint(equalToConstant: 30).isActive = true
        reveal.widthAnchor.constraint(equalToConstant: 52).isActive = true
        actions.addArrangedSubview(dragPill)
        actions.addArrangedSubview(copy)
        actions.addArrangedSubview(reveal)
        root.addArrangedSubview(actions)

        panel.contentView = root
        let size = root.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        panel.setFrame(
            NSRect(x: visible.maxX - size.width - 16, y: visible.minY + 16, width: size.width, height: size.height),
            display: true
        )
        panel.orderFrontRegardless()
    }

    /// 收起浮条与预览（文件保留在最近录屏）。
    func clear() {
        closePlayer()
        panel?.orderOut(nil)
        panel?.contentView = nil
        record = nil
        fileURL = nil
        copyButton = nil
    }

    // MARK: - 轻量回放预览

    private func togglePlayer() {
        if playerPanel != nil {
            closePlayer()
            return
        }
        guard let fileURL, let panel else { return }
        let player = AVPlayer(url: fileURL)
        let playerView = AVPlayerView()
        playerView.player = player
        playerView.controlsStyle = .inline
        playerView.videoGravity = .resizeAspect

        let container = NSView(frame: NSRect(x: 0, y: 0, width: panel.frame.width, height: 240))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(srgbRed: 20 / 255, green: 23 / 255, blue: 31 / 255, alpha: 1).cgColor
        container.layer?.cornerRadius = 12
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        container.layer?.masksToBounds = true
        playerView.frame = container.bounds.insetBy(dx: 1, dy: 1)
        playerView.autoresizingMask = [.width, .height]
        container.addSubview(playerView)

        let playerPanel = NSPanel(
            contentRect: NSRect(
                x: panel.frame.minX,
                y: panel.frame.maxY + 10,
                width: container.frame.width,
                height: container.frame.height
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        playerPanel.level = .floating
        playerPanel.isOpaque = false
        playerPanel.backgroundColor = .clear
        playerPanel.hasShadow = true
        playerPanel.hidesOnDeactivate = false
        playerPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        playerPanel.isReleasedWhenClosed = false
        playerPanel.contentView = container
        playerPanel.orderFrontRegardless()
        self.playerPanel = playerPanel
        self.player = player
        player.play()
    }

    private func closePlayer() {
        player?.pause()
        player = nil
        playerPanel?.orderOut(nil)
        playerPanel?.close()
        playerPanel = nil
    }

    // MARK: - 动作

    @objc private func collapseTapped() { clear() }

    @objc private func revealTapped() {
        guard let fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    @objc private func copyTapped(_ sender: NSButton) {
        guard let fileURL else { return }
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let item = NSPasteboardItem()
        item.setString(fileURL.absoluteString, forType: .fileURL)
        item.setString("1", forType: marker)
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.writeObjects([item]) else { return }
        let okColor = NSColor(srgbRed: 134 / 255, green: 239 / 255, blue: 172 / 255, alpha: 1)
        sender.attributedTitle = Self.buttonTitle("已复制 ✓", size: 11.5, weight: .semibold, color: okColor)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak sender] in
            sender?.attributedTitle = Self.buttonTitle("复制文件", size: 11.5, weight: .semibold, color: .white)
        }
    }

    private static func buttonTitle(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ])
    }

    // MARK: - 面板

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        self.panel = panel
        return panel
    }

    static func durationText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func byteText(_ count: Int) -> String {
        guard count > 0 else { return "0 KB" }
        let kb = Double(count) / 1024
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024)
    }
}

/// 可拖出真实 MP4 文件 URL 的视图；带时长角标与居中播放按钮时作为缩略图使用。
private final class RecordingDragView: NSView, NSDraggingSource {
    let url: URL
    let image: NSImage?
    let durationText: String?
    let onPlay: (() -> Void)?
    var pillTitle: String?

    init(url: URL, image: NSImage?, durationText: String?, onPlay: (() -> Void)?) {
        self.url = url
        self.image = image
        self.durationText = durationText
        self.onPlay = onPlay
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let image {
            image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if let pillTitle {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: NSColor(srgbRed: 24 / 255, green: 24 / 255, blue: 27 / 255, alpha: 1),
            ]
            layer?.backgroundColor = NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 1).cgColor
            let size = (pillTitle as NSString).size(withAttributes: attrs)
            (pillTitle as NSString).draw(
                at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                withAttributes: attrs
            )
        }
        if let durationText {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let textSize = (durationText as NSString).size(withAttributes: attrs)
            let tagRect = CGRect(
                x: bounds.maxX - textSize.width - 10,
                y: 4,
                width: textSize.width + 8,
                height: textSize.height + 3
            )
            NSColor.black.withAlphaComponent(0.76).setFill()
            NSBezierPath(roundedRect: tagRect, xRadius: 4, yRadius: 4).fill()
            (durationText as NSString).draw(
                at: NSPoint(x: tagRect.minX + 4, y: tagRect.minY + 1.5),
                withAttributes: attrs
            )
        }
        if onPlay != nil {
            let d: CGFloat = 26
            let circle = CGRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
            NSColor(srgbRed: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.78).setFill()
            NSBezierPath(ovalIn: circle).fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let glyph = "▶"
            let size = (glyph as NSString).size(withAttributes: attrs)
            (glyph as NSString).draw(
                at: NSPoint(x: circle.midX - size.width / 2 + 1, y: circle.midY - size.height / 2),
                withAttributes: attrs
            )
        }
    }

    private var dragStarted = false

    override func mouseUp(with event: NSEvent) {
        // 短按（未构成拖拽）且带播放回调时视为点击播放。
        defer { dragStarted = false }
        if onPlay != nil, !dragStarted {
            onPlay?()
            return
        }
        super.mouseUp(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        dragStarted = true
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: image ?? NSImage(systemSymbolName: "film", accessibilityDescription: nil))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
