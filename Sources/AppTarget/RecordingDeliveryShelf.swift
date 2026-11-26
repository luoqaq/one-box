import AppKit
import AVKit
import ClipboardHistory
import CaptureStore
import ScreenCapture

/// 录完即交付浮条：首帧缩略图（可拖出/可预览）+ 文件信息 + 拖出/转 GIF/复制/访达。
/// 收起仅关闭浮条，文件保留在「最近录屏」。
@MainActor
final class RecordingDeliveryShelf {
    private static let gifGracePeriod: TimeInterval = 24 * 60 * 60
    private static let gifRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("OneBox-GIF-Export", isDirectory: true)

    private var panel: NSPanel?
    private var playerPanel: NSPanel?
    private var player: AVPlayer?
    private var record: RecordingRecord?
    private var fileURL: URL?
    private var copyButton: NSButton?
    private var gifButton: NSButton?

    // GIF 导出浮层状态
    private var gifPanel: NSPanel?
    private var gifTask: Task<Void, Never>?
    private var gifFPS = 10
    private var gifMaxWidth: Int? = 720
    private var gifResult: GIFExportResult?
    private var gifProgress: Double = 0
    private var gifExporting = false
    private var gifError: String?
    private var gifProgressLabel: NSTextField?
    private var gifProgressBar: GIFProgressBar?
    private lazy var gifSession = Self.gifRoot
        .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    init() {
        cleanOldGIFSessions()
    }

    /// 交付浮条及打开中的预览/GIF 浮层窗口 ID，供二次截图时排除。
    var windowIDs: [CGWindowID] {
        [panel, playerPanel, gifPanel].compactMap { candidate in
            guard let candidate, candidate.isVisible,
                  let id = CGWindowID(exactly: candidate.windowNumber), id != 0 else { return nil }
            return id
        }
    }

    func show(record: RecordingRecord, fileURL: URL, thumbnailURL: URL?) {
        self.record = record
        self.fileURL = fileURL
        closePlayer()
        resetGIF()

        let panel = self.panel ?? makePanel()
        let root = CursorLockedStackView()
        root.orientation = .vertical
        root.alignment = .width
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
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let collapse = NSButton(title: "", target: self, action: #selector(collapseTapped))
        collapse.isBordered = false
        collapse.attributedTitle = Self.buttonTitle("收起（已存入最近录屏）", size: 11, weight: .regular, color: NSColor.white.withAlphaComponent(0.68))
        header.addArrangedSubview(title)
        header.addArrangedSubview(badge)
        header.addArrangedSubview(headerSpacer)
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
        let mainSpacer = NSView()
        mainSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        main.addArrangedSubview(mainSpacer)
        root.addArrangedSubview(main)

        // 操作行
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        let dragPill = RecordingDragView(url: fileURL, image: nil, durationText: nil, onPlay: nil)
        dragPill.pillTitle = "⠿ 拖出 MP4"
        dragPill.heightAnchor.constraint(equalToConstant: 30).isActive = true
        dragPill.setContentHuggingPriority(.init(1), for: .horizontal)

        let gif = NSButton(title: "", target: self, action: #selector(gifTapped))
        gif.isBordered = false
        gif.wantsLayer = true
        gif.layer?.cornerRadius = 7
        gif.heightAnchor.constraint(equalToConstant: 30).isActive = true
        gif.widthAnchor.constraint(equalToConstant: 66).isActive = true
        gifButton = gif
        updateGIFButtonAppearance()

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
        actions.addArrangedSubview(gif)
        actions.addArrangedSubview(copy)
        actions.addArrangedSubview(reveal)
        root.addArrangedSubview(actions)

        // 固定交付条宽度为 362pt（与上方 GIF 浮层齐平），避免 nested NSStackView 挤出左边距。
        root.widthAnchor.constraint(equalToConstant: 362).isActive = true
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
        resetGIF()
        panel?.orderOut(nil)
        panel?.contentView = nil
        record = nil
        fileURL = nil
        copyButton = nil
        gifButton = nil
    }

    // MARK: - GIF 导出浮层

    @objc private func gifTapped() {
        if gifPanel?.isVisible == true {
            closeGIFPanel()
        } else {
            openGIFPanel()
        }
    }

    private func openGIFPanel() {
        guard panel != nil, fileURL != nil else { return }
        closePlayer()
        let sub = gifPanel ?? makeSubPanel()
        gifPanel = sub
        rebuildGIFPanelContent()
        sub.orderFrontRegardless()
        layoutGIFPanel()
        updateGIFButtonAppearance()
    }

    private func closeGIFPanel() {
        if gifExporting {
            gifTask?.cancel()
            gifTask = nil
            gifExporting = false
            gifProgress = 0
        }
        gifPanel?.orderOut(nil)
        gifProgressLabel = nil
        gifProgressBar = nil
        updateGIFButtonAppearance()
    }

    /// 关闭 GIF 浮层并重置状态（切换录屏或收起主浮条时调用）。
    private func resetGIF() {
        gifTask?.cancel()
        gifTask = nil
        gifExporting = false
        gifProgress = 0
        gifResult = nil
        gifError = nil
        gifProgressLabel = nil
        gifProgressBar = nil
        gifPanel?.orderOut(nil)
        updateGIFButtonAppearance()
    }

    private func updateGIFButtonAppearance() {
        guard let gif = gifButton else { return }
        let gifOpen = gifPanel?.isVisible == true
        gif.attributedTitle = Self.buttonTitle(
            "转 GIF", size: 11.5, weight: gifOpen ? .bold : .semibold,
            color: gifOpen ? NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1) : NSColor(srgbRed: 253/255, green: 224/255, blue: 71/255, alpha: 1)
        )
        gif.layer?.backgroundColor = gifOpen
            ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
            : NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 0.20).cgColor
    }

    private func rebuildGIFPanelContent() {
        guard let gifPanel else { return }
        let panelWidth: CGFloat = max(panel?.frame.width ?? 360, 356)
        let innerWidth = panelWidth - 24

        let root = CursorLockedStackView()
        root.orientation = .vertical
        root.alignment = .width
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 20 / 255, green: 22 / 255, blue: 27 / 255, alpha: 0.96).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        // 头部
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 6
        let title = NSTextField(labelWithString: "录屏转 GIF")
        title.font = .systemFont(ofSize: 11.5, weight: .bold)
        title.textColor = .white
        let badgeLabel = NSTextField(labelWithString: "循环动图")
        badgeLabel.font = .systemFont(ofSize: 10, weight: .bold)
        badgeLabel.textColor = NSColor(srgbRed: 253 / 255, green: 224 / 255, blue: 71 / 255, alpha: 1)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 0.20).cgColor
        badge.layer?.cornerRadius = 6
        badge.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badge.topAnchor, constant: 1.5),
            badgeLabel.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -1.5),
            badgeLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -6),
        ])
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let close = NSButton(title: "", target: self, action: #selector(closeGIFTapped))
        close.isBordered = false
        close.attributedTitle = Self.buttonTitle("收起", size: 11, weight: .regular, color: NSColor.white.withAlphaComponent(0.68))
        header.addArrangedSubview(title)
        header.addArrangedSubview(badge)
        header.addArrangedSubview(spacer)
        header.addArrangedSubview(close)
        root.addArrangedSubview(header)

        // 参数行：帧率 + 宽度
        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.addArrangedSubview(makeGIFSegment(
            options: [(10, "10 fps"), (15, "15 fps")],
            selected: gifFPS,
            enabled: !gifExporting
        ) { [weak self] fps in
            guard let self, self.gifFPS != fps else { return }
            self.gifFPS = fps
            self.gifResult = nil
            self.gifError = nil
            self.rebuildGIFPanelContent()
            self.layoutGIFPanel()
        })
        controls.addArrangedSubview(makeGIFSegment(
            options: [(Optional(720), "720px"), (Optional(960), "960px"), (Optional<Int>.none, "原宽")],
            selected: gifMaxWidth,
            enabled: !gifExporting
        ) { [weak self] width in
            guard let self, self.gifMaxWidth != width else { return }
            self.gifMaxWidth = width
            self.gifResult = nil
            self.gifError = nil
            self.rebuildGIFPanelContent()
            self.layoutGIFPanel()
        })
        let controlsSpacer = NSView()
        controlsSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        controls.addArrangedSubview(controlsSpacer)
        root.addArrangedSubview(controls)

        // 状态区
        let statusBox = NSView()
        statusBox.wantsLayer = true
        statusBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        statusBox.layer?.cornerRadius = 9
        statusBox.layer?.borderWidth = 1
        statusBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        statusBox.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        gifProgressLabel = nil
        gifProgressBar = nil

        if gifExporting {
            let pct = Int((gifProgress * 100).rounded())
            let label = NSTextField(labelWithString: "正在原生抽帧编码 GIF… \(pct)%")
            label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
            label.textColor = .white
            let bar = GIFProgressBar()
            bar.progress = CGFloat(gifProgress)
            gifProgressLabel = label
            gifProgressBar = bar
            for v in [label, bar] {
                v.translatesAutoresizingMaskIntoConstraints = false
                statusBox.addSubview(v)
            }
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: statusBox.topAnchor, constant: 9),
                label.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
                bar.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                bar.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                bar.heightAnchor.constraint(equalToConstant: 7),
                bar.bottomAnchor.constraint(equalTo: statusBox.bottomAnchor, constant: -9),
            ])
        } else if let res = gifResult {
            let headline = NSTextField(labelWithString: "GIF 已生成 · \(Self.byteText(res.byteCount))")
            headline.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
            headline.textColor = NSColor(srgbRed: 134 / 255, green: 239 / 255, blue: 172 / 255, alpha: 1)
            let detail = NSTextField(labelWithString: "\(res.pixelWidth)×\(res.pixelHeight) · \(res.frameCount) 帧 · \(gifFPS) fps · 无限循环")
            detail.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            detail.textColor = NSColor.white.withAlphaComponent(0.64)
            for v in [headline, detail] {
                v.translatesAutoresizingMaskIntoConstraints = false
                statusBox.addSubview(v)
            }
            NSLayoutConstraint.activate([
                headline.topAnchor.constraint(equalTo: statusBox.topAnchor, constant: 9),
                headline.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                headline.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                detail.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 3),
                detail.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                detail.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                detail.bottomAnchor.constraint(equalTo: statusBox.bottomAnchor, constant: -9),
            ])
        } else {
            let widthText = gifMaxWidth.map { "\($0)px" } ?? "原始宽度"
            let headline = NSTextField(labelWithString: gifError ?? "目标规格：\(gifFPS) fps · \(widthText) · 无限循环")
            headline.font = .systemFont(ofSize: 11.5, weight: .semibold)
            headline.textColor = gifError != nil ? .systemYellow : .white
            headline.maximumNumberOfLines = 2
            let detail = NSTextField(labelWithString: "纯原生 ImageIO 导出，支持直接拖入微信 / 飞书 / GitHub")
            detail.font = .systemFont(ofSize: 10.5, weight: .regular)
            detail.textColor = NSColor.white.withAlphaComponent(0.58)
            for v in [headline, detail] {
                v.translatesAutoresizingMaskIntoConstraints = false
                statusBox.addSubview(v)
            }
            NSLayoutConstraint.activate([
                headline.topAnchor.constraint(equalTo: statusBox.topAnchor, constant: 9),
                headline.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                headline.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                detail.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 3),
                detail.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
                detail.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
                detail.bottomAnchor.constraint(equalTo: statusBox.bottomAnchor, constant: -9),
            ])
        }
        root.addArrangedSubview(statusBox)

        // 操作行
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        if gifExporting {
            let cancel = NSButton(title: "", target: self, action: #selector(cancelGIFTapped))
            cancel.isBordered = false
            cancel.attributedTitle = Self.buttonTitle("取消导出", size: 11.5, weight: .semibold, color: .white)
            cancel.wantsLayer = true
            cancel.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            cancel.layer?.cornerRadius = 7
            cancel.heightAnchor.constraint(equalToConstant: 30).isActive = true
            cancel.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            actions.addArrangedSubview(cancel)
        } else if let res = gifResult {
            let drag = RecordingDragView(url: res.fileURL, image: nil, durationText: nil, onPlay: nil)
            drag.pillTitle = "⠿ 拖出 GIF"
            drag.heightAnchor.constraint(equalToConstant: 30).isActive = true
            drag.setContentHuggingPriority(.init(1), for: .horizontal)

            let copy = NSButton(title: "", target: self, action: #selector(copyGIFTapped(_:)))
            copy.isBordered = false
            copy.attributedTitle = Self.buttonTitle("复制 GIF", size: 11.5, weight: .semibold, color: .white)
            copy.wantsLayer = true
            copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            copy.layer?.cornerRadius = 7
            copy.heightAnchor.constraint(equalToConstant: 30).isActive = true
            copy.widthAnchor.constraint(equalToConstant: 78).isActive = true

            let reveal = NSButton(title: "", target: self, action: #selector(revealGIFTapped))
            reveal.isBordered = false
            reveal.attributedTitle = Self.buttonTitle("访达", size: 11.5, weight: .semibold, color: .white)
            reveal.wantsLayer = true
            reveal.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            reveal.layer?.cornerRadius = 7
            reveal.heightAnchor.constraint(equalToConstant: 30).isActive = true
            reveal.widthAnchor.constraint(equalToConstant: 52).isActive = true

            actions.addArrangedSubview(drag)
            actions.addArrangedSubview(copy)
            actions.addArrangedSubview(reveal)
        } else {
            let start = NSButton(title: "", target: self, action: #selector(startGIFTapped))
            start.isBordered = false
            start.attributedTitle = Self.buttonTitle("生成 GIF", size: 12, weight: .bold, color: NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1))
            start.wantsLayer = true
            start.layer?.backgroundColor = NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
            start.layer?.cornerRadius = 7
            start.heightAnchor.constraint(equalToConstant: 30).isActive = true
            start.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            actions.addArrangedSubview(start)
        }
        root.addArrangedSubview(actions)

        gifPanel.contentView = root
    }

    private func layoutGIFPanel() {
        guard let panel, let gifPanel, gifPanel.isVisible else { return }
        let size = gifPanel.contentView?.fittingSize ?? gifPanel.frame.size
        let screen = NSScreen.screens.first { $0.frame.intersects(panel.frame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        var origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY + 10)
        origin.x = min(max(origin.x, visible.minX + 6), max(visible.minX + 6, visible.maxX - size.width - 6))
        if origin.y + size.height > visible.maxY - 6 {
            origin.y = max(visible.minY + 6, visible.maxY - size.height - 6)
        }
        gifPanel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    @objc private func closeGIFTapped() { closeGIFPanel() }

    @objc private func cancelGIFTapped() {
        gifTask?.cancel()
        gifTask = nil
        gifExporting = false
        gifProgress = 0
        rebuildGIFPanelContent()
        layoutGIFPanel()
    }

    @objc private func startGIFTapped() {
        guard let inputURL = fileURL, !gifExporting else { return }
        gifTask?.cancel()
        gifExporting = true
        gifProgress = 0
        gifResult = nil
        gifError = nil
        rebuildGIFPanelContent()
        layoutGIFPanel()

        let baseName = inputURL.deletingPathExtension().lastPathComponent
        let widthTag = gifMaxWidth.map { "\($0)w" } ?? "orig"
        let outputURL = gifSession.appendingPathComponent("\(baseName)-\(gifFPS)fps-\(widthTag)-\(UUID().uuidString.prefix(6)).gif")
        let options = GIFExportOptions(fps: gifFPS, maxWidth: gifMaxWidth)

        gifTask = Task { [weak self] in
            let onProgress: @Sendable (Double) -> Void = { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.gifExporting else { return }
                    self.gifProgress = progress
                    self.gifProgressLabel?.stringValue = "正在原生抽帧编码 GIF… \(Int((progress * 100).rounded()))%"
                    self.gifProgressBar?.progress = CGFloat(progress)
                }
            }
            do {
                let result = try await VideoToGIFExporter.export(
                    inputURL: inputURL,
                    outputURL: outputURL,
                    options: options,
                    onProgress: onProgress
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.gifExporting = false
                    self.gifProgress = 1
                    self.gifResult = result
                    self.gifTask = nil
                    self.touchGIFSession()
                    self.rebuildGIFPanelContent()
                    self.layoutGIFPanel()
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.gifExporting = false
                    self.gifProgress = 0
                    self.gifTask = nil
                    self.rebuildGIFPanelContent()
                    self.layoutGIFPanel()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.gifExporting = false
                    self.gifProgress = 0
                    self.gifTask = nil
                    self.gifError = "导出失败：\(error.localizedDescription)"
                    self.rebuildGIFPanelContent()
                    self.layoutGIFPanel()
                }
            }
        }
    }

    @objc private func copyGIFTapped(_ sender: NSButton) {
        guard let url = gifResult?.fileURL else { return }
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString("1", forType: marker)
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.writeObjects([item]) else { return }
        touchGIFSession()
        let okColor = NSColor(srgbRed: 134 / 255, green: 239 / 255, blue: 172 / 255, alpha: 1)
        sender.attributedTitle = Self.buttonTitle("已复制 ✓", size: 11.5, weight: .semibold, color: okColor)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak sender] in
            sender?.attributedTitle = Self.buttonTitle("复制 GIF", size: 11.5, weight: .semibold, color: .white)
        }
    }

    @objc private func revealGIFTapped() {
        guard let url = gifResult?.fileURL else { return }
        touchGIFSession()
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func touchGIFSession() {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: gifSession.path)
    }

    private func cleanOldGIFSessions() {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey]
        guard let dirs = try? fm.contentsOfDirectory(at: Self.gifRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        for dir in dirs {
            let parts = dir.lastPathComponent.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil,
                  let pid = Int32(parts[0]), pid > 0,
                  let values = try? dir.resourceValues(forKeys: keys),
                  values.isDirectory == true, let date = values.contentModificationDate,
                  Date().timeIntervalSince(date) > Self.gifGracePeriod,
                  kill(pid, 0) == -1, errno == ESRCH else { continue }
            try? fm.removeItem(at: dir)
        }
    }

    private func makeGIFSegment<T: Equatable>(
        options: [(T, String)],
        selected: T,
        enabled: Bool,
        onSelect: @escaping (T) -> Void
    ) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        box.layer?.cornerRadius = 7
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        for (value, title) in options {
            let isSelected = value == selected
            let button = GIFSegmentButton(value: value, onSelect: onSelect)
            button.isBordered = false
            button.isEnabled = enabled
            button.attributedTitle = Self.buttonTitle(
                title, size: 11, weight: isSelected ? .bold : .semibold,
                color: isSelected ? NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1) : NSColor.white.withAlphaComponent(0.78)
            )
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.layer?.backgroundColor = isSelected
                ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
                : NSColor.clear.cgColor
            button.alphaValue = enabled ? 1 : 0.55
            button.heightAnchor.constraint(equalToConstant: 21).isActive = true
            stack.addArrangedSubview(button)
        }
        box.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }

    // MARK: - 轻量回放预览

    private func togglePlayer() {
        if playerPanel != nil {
            closePlayer()
            return
        }
        guard let fileURL, let panel else { return }
        closeGIFPanel()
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
        let panel = makeSubPanel()
        self.panel = panel
        return panel
    }

    private func makeSubPanel() -> NSPanel {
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

private final class GIFSegmentButton<T: Equatable>: NSButton {
    let value: T
    let onSelect: (T) -> Void

    init(value: T, onSelect: @escaping (T) -> Void) {
        self.value = value
        self.onSelect = onSelect
        super.init(frame: .zero)
        target = self
        action = #selector(tapped)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 12, height: max(21, base.height))
    }

    @objc private func tapped() { onSelect(value) }
}

private final class GIFProgressBar: NSView {
    var progress: CGFloat = 0 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let clamped = min(1, max(0.02, progress))
        let track = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor.white.withAlphaComponent(0.12).setFill()
        track.fill()
        let fillRect = CGRect(x: 0, y: 0, width: bounds.width * clamped, height: bounds.height)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor(srgbRed: 250 / 255, green: 204 / 255, blue: 21 / 255, alpha: 1).setFill()
        fill.fill()
    }
}

/// 可拖出真实 MP4 / GIF 文件 URL 的视图；带时长角标与居中播放按钮时作为缩略图使用。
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

    override var intrinsicContentSize: NSSize {
        if let pillTitle {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .bold)]
            let size = (pillTitle as NSString).size(withAttributes: attrs)
            return NSSize(width: max(110, ceil(size.width) + 22), height: 30)
        }
        return NSSize(width: 92, height: 58)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: pillTitle != nil ? .openHand : .arrow)
    }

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
