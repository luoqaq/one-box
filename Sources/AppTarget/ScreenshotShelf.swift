import AppKit
import ClipboardHistory
import ImageIO
import ScreenCapture

/// 已复制或拖出的文件保留给可能异步读取的接收方。
@MainActor
final class ScreenshotShelf {
    struct Item {
        let id: UUID
        let url: URL
        let thumbnail: NSImage?
        let pixelSize: CGSize
        let pointSize: CGSize
        let byteCount: Int

        /// 截图像素/点比（Retina 2x ≈ 2.0），供压缩准确降 1x。
        var sourceScale: CGFloat {
            pixelSize.width / max(1, pointSize.width)
        }
    }
    private static let transferGracePeriod: TimeInterval = 24 * 60 * 60
    private var items: [Item] = []
    private var exportedURLs: Set<URL> = []
    /// 拼接/压缩等衍生产物，clear 时与原始暂存项同一套保留策略。
    private var derivativeURLs: Set<URL> = []
    private var panel: NSPanel?
    private var stitchPanel: NSPanel?
    private var compressPanel: NSPanel?
    private var screen: NSScreen?
    private var failure: (message: String, detail: String)?
    private let root: URL
    private lazy var session = root.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    /// 拼接/压缩浮层状态。
    private var stitchOptions = StitchOptions()
    private var stitchTask: Task<Void, Never>?
    private var stitchGeneration = 0
    private var stitchOutput: (url: URL, result: StitchedImageResult)?
    private var compressPreset: ImageCompressionPreset = .balanced
    private var compressTask: Task<Void, Never>?
    private var compressGeneration = 0
    private var compressOutputs: [(url: URL, result: CompressedImageResult)] = []

    /// 「存入记录」回调：由 WindowRouter 注入，写入最近截图并刷新工作台。
    var onSaveStitched: ((Data) -> Void)?

    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("OneBox-ScreenshotShelf", isDirectory: true)) {
        self.root = root
        cleanOldSessions()
    }

    func add(_ capture: CapturedImage) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: session, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = session.appendingPathComponent("截图-\(UUID().uuidString).png")
        try capture.pngData.write(to: url, options: .atomic)
        let source = CGImageSourceCreateWithData(capture.pngData as CFData, nil)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 144,
        ]
        let thumbnail = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
        items.append(Item(
            id: UUID(),
            url: url,
            thumbnail: thumbnail.map { NSImage(cgImage: $0, size: .zero) },
            pixelSize: capture.pixelSize,
            pointSize: capture.pointSize,
            byteCount: capture.pngData.count
        ))
        failure = nil
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    /// 主浮条 + 打开中的拼接/压缩子浮层，二次截图时一并排除。
    var windowIDs: [CGWindowID] {
        [panel, stitchPanel, compressPanel].compactMap { candidate in
            guard let candidate, candidate.isVisible,
                  let id = CGWindowID(exactly: candidate.windowNumber), id != 0 else { return nil }
            return id
        }
    }

    func reportFailure(_ message: String, detail: String) {
        failure = (message, detail)
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func hide() {
        closeSubPanels()
        panel?.orderOut(nil)
    }

    func clear() { clearItems() }
    func restore() { refresh() }

    // MARK: - 主浮条

    private func refresh() {
        guard !items.isEmpty || failure != nil else {
            panel?.orderOut(nil)
            return
        }
        let panel = self.panel ?? makePanel()
        let rootView = CursorLockedStackView()
        rootView.orientation = .vertical
        rootView.alignment = .width
        rootView.spacing = 8
        rootView.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 20/255, green: 22/255, blue: 27/255, alpha: 0.96).cgColor
        rootView.layer?.cornerRadius = 12
        rootView.layer?.borderWidth = 1
        rootView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 5
        let title = NSTextField(labelWithString: "OneBox · 截图暂存  \(items.count) 张")
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .white
        header.addArrangedSubview(title)
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        header.addArrangedSubview(headerSpacer)

        let stitch = makeHeaderButton(
            title: "拼接",
            active: stitchPanel?.isVisible == true,
            enabled: items.count >= 2,
            toolTip: items.count >= 2 ? "将暂存截图拼成一张长图" : "至少需要 2 张截图才能拼接",
            action: #selector(toggleStitchPanel)
        )
        let compress = makeHeaderButton(
            title: "压缩",
            active: compressPanel?.isVisible == true,
            enabled: !items.isEmpty,
            toolTip: "压缩暂存截图体积",
            action: #selector(toggleCompressPanel)
        )
        let clear = makeHeaderButton(
            title: items.isEmpty ? "关闭" : "清空",
            active: false,
            enabled: true,
            toolTip: nil,
            action: #selector(clearItems)
        )
        header.addArrangedSubview(stitch)
        header.addArrangedSubview(compress)
        header.addArrangedSubview(clear)
        rootView.addArrangedSubview(header)

        if let failure {
            let label = NSTextField(wrappingLabelWithString: failure.message)
            label.toolTip = failure.detail
            label.font = .systemFont(ofSize: 11)
            label.textColor = .systemYellow
            rootView.addArrangedSubview(label)
        }
        if !items.isEmpty {
            rootView.addArrangedSubview(makeThumbsRow())
            rootView.addArrangedSubview(makeActionRow())
        }
        panel.contentView = rootView
        let size = rootView.fittingSize
        let visible = (screen.flatMap { NSScreen.screens.contains($0) ? $0 : nil } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.minY + 12, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        layoutSubPanels()
    }

    private func makeThumbsRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        for item in items {
            let thumb = ShelfThumbView(
                item: item,
                willDrag: { [weak self] urls in self?.markExported(urls) },
                onRemove: { [weak self] id in self?.removeItem(id) }
            )
            thumb.widthAnchor.constraint(equalToConstant: 48).isActive = true
            thumb.heightAnchor.constraint(equalToConstant: 42).isActive = true
            row.addArrangedSubview(thumb)
        }
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = row
        let contentWidth = CGFloat(items.count) * 54
        row.frame = NSRect(x: 0, y: 0, width: contentWidth, height: 42)
        scroll.widthAnchor.constraint(equalToConstant: min(max(contentWidth, 296), 340)).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return scroll
    }

    private func makeActionRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6

        let copy = NSButton(title: "", target: self, action: #selector(copyAllItems(_:)))
        copy.toolTip = "将所有暂存截图作为 PNG 文件复制"
        copy.attributedTitle = Self.buttonTitle("复制所有原图", size: 11.5, weight: .semibold, color: .white)
        copy.isBordered = false
        copy.wantsLayer = true
        copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        copy.layer?.cornerRadius = 7
        copy.heightAnchor.constraint(equalToConstant: 30).isActive = true
        copy.widthAnchor.constraint(equalToConstant: 92).isActive = true

        let all = ShelfDragView(
            urls: items.map(\.url),
            image: nil,
            title: "⠿ 拖出全部 \(items.count)",
            style: .primary,
            willDrag: { [weak self] urls in self?.markExported(urls) }
        )
        all.heightAnchor.constraint(equalToConstant: 30).isActive = true

        row.addArrangedSubview(copy)
        row.addArrangedSubview(all)
        all.setContentHuggingPriority(.init(1), for: .horizontal)
        return row
    }

    private func makeHeaderButton(title: String, active: Bool, enabled: Bool, toolTip: String?, action: Selector) -> NSButton {
        let button = PaddedPillButton(horizontalPadding: 7)
        button.target = self
        button.action = action
        button.isBordered = false
        button.toolTip = toolTip
        button.isEnabled = enabled
        let color: NSColor = active ? NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1) : NSColor.white.withAlphaComponent(0.88)
        button.attributedTitle = Self.buttonTitle(title, size: 11, weight: active ? .bold : .semibold, color: color)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.backgroundColor = active
            ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
            : NSColor.white.withAlphaComponent(0.09).cgColor
        button.alphaValue = enabled ? 1 : 0.45
        button.heightAnchor.constraint(equalToConstant: 21).isActive = true
        return button
    }

    // MARK: - 单张移除

    private func removeItem(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        if !exportedURLs.contains(item.url) {
            try? FileManager.default.removeItem(at: item.url)
        }
        if items.isEmpty {
            failure = nil
            closeSubPanels()
            panel?.orderOut(nil)
            panel?.contentView = nil
            return
        }
        refresh()
        if stitchPanel?.isVisible == true {
            if items.count < 2 {
                closeStitchPanel()
            } else {
                renderStitch()
            }
        }
        if compressPanel?.isVisible == true {
            renderCompress()
        }
    }

    // MARK: - 复制所有原图

    @objc private func copyAllItems(_ sender: NSButton) {
        do {
            try copyFiles(items.map(\.url), to: .general)
            flash(sender, done: "已复制 ✓", restore: "复制所有原图")
        } catch {
            reportFailure("复制失败，请检查暂存截图", detail: error.localizedDescription)
            restore()
        }
    }

    private func copyFiles(_ urls: [URL], to pasteboard: NSPasteboard) throws {
        guard !urls.isEmpty else { return }
        guard urls.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let files = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setString("1", forType: marker)
            return item
        }
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects(files) else { throw CocoaError(.fileWriteUnknown) }
        markExported(urls)
    }

    @objc private func clearItems() {
        let fm = FileManager.default
        let cleanup = items.map(\.url) + Array(derivativeURLs)
        for url in cleanup where !exportedURLs.contains(url) {
            try? fm.removeItem(at: url)
        }
        let transferred = exportedURLs
        if !transferred.isEmpty {
            updateLastTransferDate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.transferGracePeriod) {
                for url in transferred {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        exportedURLs.removeAll()
        derivativeURLs.removeAll()
        items.removeAll()
        failure = nil
        closeSubPanels()
        panel?.orderOut(nil)
        panel?.contentView = nil
        try? fm.removeItem(at: session)
    }

    private func updateLastTransferDate() {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: session.path)
    }

    private func markExported(_ urls: [URL]) {
        exportedURLs.formUnion(urls)
        updateLastTransferDate()
    }

    // MARK: - 拼接浮层

    @objc private func toggleStitchPanel() {
        if stitchPanel?.isVisible == true {
            closeStitchPanel()
        } else {
            openStitchPanel()
        }
    }

    private func openStitchPanel() {
        closeCompressPanel()
        let panel = stitchPanel ?? makeSubPanel()
        stitchPanel = panel
        panel.orderFrontRegardless()
        refresh() // 刷新主浮条按钮高亮并重排子浮层
        renderStitch()
    }

    private func closeStitchPanel() {
        stitchTask?.cancel()
        stitchTask = nil
        stitchOutput = nil
        stitchPanel?.orderOut(nil)
        if panel?.isVisible == true { refresh() }
    }

    private func renderStitch() {
        guard items.count >= 2, let stitchPanel else { return }
        stitchGeneration += 1
        let generation = stitchGeneration
        stitchTask?.cancel()
        stitchOutput = nil
        stitchPanel.contentView = makeStitchContent(preview: nil, dims: "正在拼接…", size: nil, canAct: false)

        let urls = items.map(\.url)
        let options = stitchOptions
        stitchTask = Task { [weak self] in
            let rendered = await Task.detached(priority: .userInitiated) {
                Result { try ImageStitcher.stitch(files: urls, options: options) }
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, generation == self.stitchGeneration, let stitchPanel = self.stitchPanel else { return }
                switch rendered {
                case .success(let result):
                    do {
                        try FileManager.default.createDirectory(at: self.session, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        let url = self.session.appendingPathComponent("合图-\(result.pixelWidth)x\(result.pixelHeight)-\(UUID().uuidString.prefix(8)).png")
                        try result.pngData.write(to: url, options: .atomic)
                        self.derivativeURLs.insert(url)
                        self.stitchOutput = (url, result)
                        let preview = NSImage(cgImage: result.cgImage, size: NSSize(width: result.pixelWidth, height: result.pixelHeight))
                        stitchPanel.contentView = self.makeStitchContent(
                            preview: preview,
                            dims: "输出：\(result.pixelWidth) × \(result.pixelHeight)",
                            size: "PNG · \(Self.byteText(result.byteCount))",
                            canAct: true
                        )
                    } catch {
                        stitchPanel.contentView = self.makeStitchContent(preview: nil, dims: "写入失败：\(error.localizedDescription)", size: nil, canAct: false)
                    }
                case .failure(let error):
                    stitchPanel.contentView = self.makeStitchContent(preview: nil, dims: error.localizedDescription, size: nil, canAct: false)
                }
                self.layoutSubPanels()
            }
        }
    }

    private func makeStitchContent(preview: NSImage?, dims: String, size: String?, canAct: Bool) -> NSView {
        let root = CursorLockedStackView()
        root.orientation = .vertical
        root.alignment = .width
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 20/255, green: 22/255, blue: 27/255, alpha: 0.96).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        root.addArrangedSubview(makeSubPanelHeader(title: "多图拼接", badge: "\(items.count) 张", close: #selector(closeStitchTapped)))

        // 方向 / 间距 / 底色
        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.addArrangedSubview(makeSegment(
            options: [(StitchDirection.vertical, "纵向长图"), (.horizontal, "横向并排")],
            selected: stitchOptions.direction
        ) { [weak self] in
            self?.stitchOptions.direction = $0
            self?.renderStitch()
        })
        controls.addArrangedSubview(makeSegment(
            options: [(0, "0px"), (8, "8px"), (16, "16px")],
            selected: stitchOptions.gap
        ) { [weak self] in
            self?.stitchOptions.gap = $0
            self?.renderStitch()
        })
        controls.addArrangedSubview(makeSegment(
            options: [(StitchBackground.white, "白底"), (.dark, "深底"), (.transparent, "透明")],
            selected: stitchOptions.background
        ) { [weak self] in
            self?.stitchOptions.background = $0
            self?.renderStitch()
        })
        let controlsSpacer = NSView()
        controlsSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        controls.addArrangedSubview(controlsSpacer)
        root.addArrangedSubview(controls)

        // 预览
        let previewBox = NSView()
        previewBox.wantsLayer = true
        previewBox.layer?.backgroundColor = NSColor(srgbRed: 18/255, green: 21/255, blue: 28/255, alpha: 1).cgColor
        previewBox.layer?.cornerRadius = 9
        previewBox.heightAnchor.constraint(equalToConstant: 150).isActive = true
        previewBox.widthAnchor.constraint(equalToConstant: 396).isActive = true
        if let preview {
            let imageView = NSImageView()
            imageView.image = preview
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.translatesAutoresizingMaskIntoConstraints = false
            previewBox.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 8),
                imageView.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -8),
                imageView.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 8),
                imageView.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -8),
            ])
        } else {
            let label = NSTextField(labelWithString: "生成中…")
            label.font = .systemFont(ofSize: 11)
            label.textColor = NSColor.white.withAlphaComponent(0.55)
            label.translatesAutoresizingMaskIntoConstraints = false
            previewBox.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: previewBox.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),
            ])
        }
        root.addArrangedSubview(previewBox)

        // 元信息
        let meta = NSStackView()
        meta.orientation = .horizontal
        let dimsLabel = NSTextField(labelWithString: dims)
        dimsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        dimsLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        meta.addArrangedSubview(dimsLabel)
        let metaSpacer = NSView()
        metaSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        meta.addArrangedSubview(metaSpacer)
        if let size {
            let sizeLabel = NSTextField(labelWithString: size)
            sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            sizeLabel.textColor = NSColor(srgbRed: 134/255, green: 239/255, blue: 172/255, alpha: 1)
            meta.addArrangedSubview(sizeLabel)
        }
        root.addArrangedSubview(meta)

        // 操作行
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        let drag = ShelfDragView(
            urls: stitchOutput.map { [$0.url] } ?? [],
            image: preview,
            title: "⠿ 拖出长图",
            style: .primary,
            willDrag: { [weak self] urls in self?.markExported(urls) }
        )
        drag.isEnabled = canAct
        drag.heightAnchor.constraint(equalToConstant: 30).isActive = true
        drag.setContentHuggingPriority(.init(1), for: .horizontal)
        let copy = NSButton(title: "", target: self, action: #selector(copyStitched(_:)))
        copy.isBordered = false
        copy.isEnabled = canAct
        copy.attributedTitle = Self.buttonTitle("复制长图", size: 11.5, weight: .semibold, color: .white)
        copy.wantsLayer = true
        copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        copy.layer?.cornerRadius = 7
        copy.heightAnchor.constraint(equalToConstant: 30).isActive = true
        copy.widthAnchor.constraint(equalToConstant: 76).isActive = true
        let save = NSButton(title: "", target: self, action: #selector(saveStitched(_:)))
        save.isBordered = false
        save.isEnabled = canAct
        save.attributedTitle = Self.buttonTitle("存入记录", size: 11.5, weight: .semibold, color: .white)
        save.wantsLayer = true
        save.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        save.layer?.cornerRadius = 7
        save.heightAnchor.constraint(equalToConstant: 30).isActive = true
        save.widthAnchor.constraint(equalToConstant: 76).isActive = true
        actions.addArrangedSubview(drag)
        actions.addArrangedSubview(copy)
        actions.addArrangedSubview(save)
        root.addArrangedSubview(actions)
        return root
    }

    @objc private func closeStitchTapped() { closeStitchPanel() }

    @objc private func copyStitched(_ sender: NSButton) {
        guard let output = stitchOutput else { return }
        do {
            try copyFiles([output.url], to: .general)
            flash(sender, done: "已复制 ✓", restore: "复制长图")
        } catch {
            reportFailure("复制长图失败", detail: error.localizedDescription)
            restore()
        }
    }

    @objc private func saveStitched(_ sender: NSButton) {
        guard let output = stitchOutput else { return }
        onSaveStitched?(output.result.pngData)
        flash(sender, done: "已存入 ✓", restore: "存入记录")
    }

    // MARK: - 压缩浮层

    @objc private func toggleCompressPanel() {
        if compressPanel?.isVisible == true {
            closeCompressPanel()
        } else {
            openCompressPanel()
        }
    }

    private func openCompressPanel() {
        closeStitchPanel()
        let panel = compressPanel ?? makeSubPanel()
        compressPanel = panel
        panel.orderFrontRegardless()
        refresh()
        renderCompress()
    }

    private func closeCompressPanel() {
        compressTask?.cancel()
        compressTask = nil
        compressOutputs = []
        compressPanel?.orderOut(nil)
        if panel?.isVisible == true { refresh() }
    }

    private func renderCompress() {
        guard !items.isEmpty, let compressPanel else { return }
        compressGeneration += 1
        let generation = compressGeneration
        compressTask?.cancel()
        compressOutputs = []
        compressPanel.contentView = makeCompressContent(originalBytes: items.map(\.byteCount).reduce(0, +), compressedBytes: nil)

        let snapshot = items.map { (url: $0.url, scale: $0.sourceScale) }
        let preset = compressPreset
        let batchID = UUID().uuidString.prefix(6)
        let outputDir = session.appendingPathComponent("compressed-\(preset.rawValue)-\(batchID)", isDirectory: true)
        compressTask = Task { [weak self] in
            let computed = await Task.detached(priority: .userInitiated) { () -> [(URL, CompressedImageResult)] in
                snapshot.compactMap { entry in
                    guard let result = try? ImageCompressor.compressFile(
                        at: entry.url, sourceScale: entry.scale, preset: preset, outputDirectory: outputDir
                    ), let url = result.fileURL else { return nil }
                    return (url, result)
                }
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, generation == self.compressGeneration, self.compressPanel != nil else { return }
                self.compressOutputs = computed.map { (url: $0.0, result: $0.1) }
                self.derivativeURLs.formUnion(computed.map(\.0))
                let original = self.items.map(\.byteCount).reduce(0, +)
                let compressed = self.compressOutputs.map(\.result.compressedBytes).reduce(0, +)
                self.compressPanel?.contentView = self.makeCompressContent(originalBytes: original, compressedBytes: compressed)
                self.layoutSubPanels()
            }
        }
    }

    private func makeCompressContent(originalBytes: Int, compressedBytes: Int?) -> NSView {
        let root = CursorLockedStackView()
        root.orientation = .vertical
        root.alignment = .width
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 20/255, green: 22/255, blue: 27/255, alpha: 0.96).cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        root.addArrangedSubview(makeSubPanelHeader(title: "轻量压缩", badge: "\(items.count) 张批量", close: #selector(closeCompressTapped)))

        // 预设
        let grid = NSStackView()
        grid.orientation = .horizontal
        grid.spacing = 6
        grid.distribution = .fillEqually
        for preset in ImageCompressionPreset.allCases {
            let selected = preset == compressPreset
            let button = NSButton(title: "", target: self, action: #selector(selectPreset(_:)))
            button.tag = ImageCompressionPreset.allCases.firstIndex(of: preset) ?? 0
            button.isBordered = false
            button.toolTip = preset.subtitle
            let title = NSMutableAttributedString()
            title.append(NSAttributedString(string: preset.title + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: selected ? NSColor(srgbRed: 254/255, green: 240/255, blue: 138/255, alpha: 1) : NSColor.white.withAlphaComponent(0.90),
            ]))
            title.append(NSAttributedString(string: preset.subtitle, attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.62),
            ]))
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            title.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: title.length))
            button.attributedTitle = title
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.layer?.backgroundColor = selected
                ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 0.18).cgColor
                : NSColor.white.withAlphaComponent(0.05).cgColor
            button.layer?.borderWidth = 1
            button.layer?.borderColor = selected
                ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 0.72).cgColor
                : NSColor.white.withAlphaComponent(0.12).cgColor
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            grid.addArrangedSubview(button)
        }
        grid.widthAnchor.constraint(equalToConstant: 396).isActive = true
        root.addArrangedSubview(grid)

        // 体积对比
        let compare = NSView()
        compare.wantsLayer = true
        compare.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        compare.layer?.cornerRadius = 9
        compare.layer?.borderWidth = 1
        compare.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        compare.widthAnchor.constraint(equalToConstant: 396).isActive = true

        let originalLabel = NSTextField(labelWithString: "原体积 \(Self.byteText(originalBytes))")
        originalLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        originalLabel.textColor = NSColor.white.withAlphaComponent(0.56)
        if compressedBytes != nil {
            originalLabel.attributedStringValue = NSAttributedString(string: "原体积 \(Self.byteText(originalBytes))", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.56),
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            ])
        }
        let afterLabel = NSTextField(labelWithString: "")
        afterLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        afterLabel.textColor = NSColor(srgbRed: 134/255, green: 239/255, blue: 172/255, alpha: 1)
        let bar = FractionBar()
        let fraction: CGFloat
        if let compressedBytes {
            let percent = originalBytes > 0 ? Int((1 - Double(compressedBytes) / Double(originalBytes)) * 100) : 0
            afterLabel.stringValue = compressedBytes > 0 ? "→ \(Self.byteText(compressedBytes)) · 省 \(max(0, percent))%" : "压缩失败"
            fraction = originalBytes > 0 ? CGFloat(compressedBytes) / CGFloat(originalBytes) : 1
        } else {
            afterLabel.stringValue = "压缩中…"
            fraction = 1
        }
        bar.fraction = min(1, max(0.02, fraction))
        for view in [originalLabel, afterLabel, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            compare.addSubview(view)
        }
        NSLayoutConstraint.activate([
            originalLabel.topAnchor.constraint(equalTo: compare.topAnchor, constant: 9),
            originalLabel.leadingAnchor.constraint(equalTo: compare.leadingAnchor, constant: 10),
            afterLabel.centerYAnchor.constraint(equalTo: originalLabel.centerYAnchor),
            afterLabel.trailingAnchor.constraint(equalTo: compare.trailingAnchor, constant: -10),
            bar.topAnchor.constraint(equalTo: originalLabel.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: compare.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: compare.trailingAnchor, constant: -10),
            bar.heightAnchor.constraint(equalToConstant: 7),
            bar.bottomAnchor.constraint(equalTo: compare.bottomAnchor, constant: -9),
        ])
        root.addArrangedSubview(compare)

        // 操作行
        let ready = compressedBytes != nil && !compressOutputs.isEmpty
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        let drag = ShelfDragView(
            urls: compressOutputs.map(\.url),
            image: nil,
            title: "⠿ 拖出压缩文件",
            style: .primary,
            willDrag: { [weak self] urls in self?.markExported(urls) }
        )
        drag.isEnabled = ready
        drag.heightAnchor.constraint(equalToConstant: 30).isActive = true
        drag.setContentHuggingPriority(.init(1), for: .horizontal)
        let copy = NSButton(title: "", target: self, action: #selector(copyCompressed(_:)))
        copy.isBordered = false
        copy.isEnabled = ready
        copy.attributedTitle = Self.buttonTitle("复制文件", size: 11.5, weight: .semibold, color: .white)
        copy.wantsLayer = true
        copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        copy.layer?.cornerRadius = 7
        copy.heightAnchor.constraint(equalToConstant: 30).isActive = true
        copy.widthAnchor.constraint(equalToConstant: 76).isActive = true
        let reveal = NSButton(title: "", target: self, action: #selector(revealCompressed))
        reveal.isBordered = false
        reveal.isEnabled = ready
        reveal.attributedTitle = Self.buttonTitle("访达", size: 11.5, weight: .semibold, color: .white)
        reveal.wantsLayer = true
        reveal.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        reveal.layer?.cornerRadius = 7
        reveal.heightAnchor.constraint(equalToConstant: 30).isActive = true
        reveal.widthAnchor.constraint(equalToConstant: 52).isActive = true
        actions.addArrangedSubview(drag)
        actions.addArrangedSubview(copy)
        actions.addArrangedSubview(reveal)
        root.addArrangedSubview(actions)
        return root
    }

    @objc private func closeCompressTapped() { closeCompressPanel() }

    @objc private func selectPreset(_ sender: NSButton) {
        guard ImageCompressionPreset.allCases.indices.contains(sender.tag) else { return }
        compressPreset = ImageCompressionPreset.allCases[sender.tag]
        renderCompress()
    }

    @objc private func copyCompressed(_ sender: NSButton) {
        do {
            try copyFiles(compressOutputs.map(\.url), to: .general)
            flash(sender, done: "已复制 ✓", restore: "复制文件")
        } catch {
            reportFailure("复制压缩文件失败", detail: error.localizedDescription)
            restore()
        }
    }

    @objc private func revealCompressed() {
        let urls = compressOutputs.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // MARK: - 子浮层通用

    private func makeSubPanelHeader(title: String, badge: String, close: Selector) -> NSView {
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 6
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11.5, weight: .bold)
        label.textColor = .white
        header.addArrangedSubview(label)

        let badgeLabel = NSTextField(labelWithString: badge)
        badgeLabel.font = .systemFont(ofSize: 10, weight: .bold)
        badgeLabel.textColor = NSColor(srgbRed: 253/255, green: 224/255, blue: 71/255, alpha: 1)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        let badgeView = NSView()
        badgeView.wantsLayer = true
        badgeView.layer?.backgroundColor = NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 0.22).cgColor
        badgeView.layer?.cornerRadius = 6
        badgeView.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badgeView.topAnchor, constant: 1.5),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeView.bottomAnchor, constant: -1.5),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeView.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: -6),
        ])
        header.addArrangedSubview(badgeView)
        let subSpacer = NSView()
        subSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        header.addArrangedSubview(subSpacer)

        let collapse = NSButton(title: "", target: self, action: close)
        collapse.isBordered = false
        collapse.attributedTitle = Self.buttonTitle("收起", size: 11, weight: .regular, color: NSColor.white.withAlphaComponent(0.68))
        header.addArrangedSubview(collapse)
        return header
    }

    private func makeSegment<T: Equatable>(options: [(T, String)], selected: T, onSelect: @escaping (T) -> Void) -> NSView {
        let box = SegmentBox()
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        for (value, title) in options {
            let isSelected = value == selected
            let button = SegmentButton(value: value, onSelect: onSelect)
            button.isBordered = false
            button.attributedTitle = Self.buttonTitle(
                title, size: 11, weight: isSelected ? .bold : .semibold,
                color: isSelected ? NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1) : NSColor.white.withAlphaComponent(0.78)
            )
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.layer?.backgroundColor = isSelected
                ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
                : NSColor.clear.cgColor
            button.heightAnchor.constraint(equalToConstant: 20).isActive = true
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

    private func closeSubPanels() {
        stitchTask?.cancel()
        stitchTask = nil
        stitchOutput = nil
        compressTask?.cancel()
        compressTask = nil
        compressOutputs = []
        stitchPanel?.orderOut(nil)
        compressPanel?.orderOut(nil)
    }

    private func layoutSubPanels() {
        guard let panel, panel.isVisible else { return }
        let visible = (screen.flatMap { NSScreen.screens.contains($0) ? $0 : nil } ?? NSScreen.main)?.visibleFrame ?? .zero
        for sub in [stitchPanel, compressPanel].compactMap({ $0 }) where sub.isVisible {
            let size = sub.contentView?.fittingSize ?? sub.frame.size
            var origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY + 10)
            origin.x = min(max(origin.x, visible.minX + 6), max(visible.minX + 6, visible.maxX - size.width - 6))
            if origin.y + size.height > visible.maxY - 6 {
                origin.y = max(visible.minY + 6, visible.maxY - size.height - 6)
            }
            sub.setFrame(NSRect(origin: origin, size: size), display: true)
        }
    }

    private func flash(_ sender: NSButton, done: String, restore title: String) {
        sender.attributedTitle = Self.buttonTitle(done, size: 11.5, weight: .semibold, color: NSColor(srgbRed: 134/255, green: 239/255, blue: 172/255, alpha: 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak sender] in
            sender?.attributedTitle = Self.buttonTitle(title, size: 11.5, weight: .semibold, color: .white)
        }
    }

    static func byteText(_ count: Int) -> String {
        guard count > 0 else { return "0 KB" }
        let kb = Double(count) / 1024
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024)
    }

    private static func buttonTitle(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ])
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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

    private func makeSubPanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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

    private func cleanOldSessions() {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey]
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        for dir in dirs {
            let parts = dir.lastPathComponent.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil,
                  let pid = Int32(parts[0]), pid > 0,
                  let values = try? dir.resourceValues(forKeys: keys),
                  values.isDirectory == true, let date = values.contentModificationDate,
                  Date().timeIntervalSince(date) > Self.transferGracePeriod,
                  kill(pid, 0) == -1, errno == ESRCH else { continue }
            try? fm.removeItem(at: dir)
        }
    }
}

// MARK: - 视图组件

/// 深色浮层根视图：锁定箭头光标，避免残留底层选区的 IBeam/手势光标。
final class CursorLockedStackView: NSStackView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

/// 带水平内边距的无边框胶囊按钮，确保深色/亮黄背景不紧贴文字。
final class PaddedPillButton: NSButton {
    private let horizontalPadding: CGFloat

    init(horizontalPadding: CGFloat = 7) {
        self.horizontalPadding = horizontalPadding
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + horizontalPadding * 2, height: base.height)
    }
}

/// 分段选择容器。
private final class SegmentBox: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        layer?.cornerRadius = 7
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 分段按钮：泛型携带选项值，避免 tag 转换。
private final class SegmentButton<T: Equatable>: NSButton {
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
        return NSSize(width: base.width + 12, height: max(20, base.height))
    }

    @objc private func tapped() { onSelect(value) }
}

/// 体积对比条：绿色填充表示压缩后占比。
private final class FractionBar: NSView {
    var fraction: CGFloat = 1 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor.white.withAlphaComponent(0.12).setFill()
        track.fill()
        let fillRect = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor(srgbRed: 74/255, green: 222/255, blue: 128/255, alpha: 1).setFill()
        fill.fill()
    }
}

/// 暂存缩略图：可拖出，悬停时右上角出现单张移除按钮。
private final class ShelfThumbView: NSView {
    private let item: ScreenshotShelf.Item
    private let onRemove: (UUID) -> Void
    private let dragView: ShelfDragView
    private let removeButton = NSButton()

    init(item: ScreenshotShelf.Item, willDrag: @escaping ([URL]) -> Void, onRemove: @escaping (UUID) -> Void) {
        self.item = item
        self.onRemove = onRemove
        self.dragView = ShelfDragView(urls: [item.url], image: item.thumbnail, title: nil, style: .plain, willDrag: willDrag)
        super.init(frame: .zero)
        addSubview(dragView)
        dragView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dragView.topAnchor.constraint(equalTo: topAnchor),
            dragView.bottomAnchor.constraint(equalTo: bottomAnchor),
            dragView.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        removeButton.isBordered = false
        removeButton.attributedTitle = NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .bold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.9),
        ])
        removeButton.wantsLayer = true
        removeButton.layer?.backgroundColor = NSColor(srgbRed: 15/255, green: 23/255, blue: 42/255, alpha: 0.85).cgColor
        removeButton.layer?.cornerRadius = 8
        removeButton.toolTip = "移出暂存"
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.isHidden = true
        addSubview(removeButton)
        NSLayoutConstraint.activate([
            removeButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            removeButton.widthAnchor.constraint(equalToConstant: 16),
            removeButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { removeButton.isHidden = false }
    override func mouseExited(with event: NSEvent) { removeButton.isHidden = true }

    @objc private func removeTapped() { onRemove(item.id) }
}

/// 用真实文件 URL 开始拖拽，系统接收方可以异步读取；无论拖拽结果都保留暂存项。
private final class ShelfDragView: NSView, NSDraggingSource {
    enum Style {
        case plain    // 缩略图底
        case primary  // 品牌黄主按钮
    }

    let urls: [URL]
    let image: NSImage?
    let title: String?
    let style: Style
    let willDrag: ([URL]) -> Void
    var isEnabled = true {
        didSet { alphaValue = isEnabled ? 1 : 0.45 }
    }

    init(urls: [URL], image: NSImage?, title: String?, style: Style, willDrag: @escaping ([URL]) -> Void) {
        self.urls = urls
        self.image = image
        self.title = title
        self.style = style
        self.willDrag = willDrag
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.backgroundColor = style == .primary
            ? NSColor(srgbRed: 250/255, green: 204/255, blue: 21/255, alpha: 1).cgColor
            : NSColor.white.withAlphaComponent(0.12).cgColor
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        if let title {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .bold)]
            let size = (title as NSString).size(withAttributes: attrs)
            return NSSize(width: max(108, ceil(size.width) + 24), height: 30)
        }
        return NSSize(width: 48, height: 42)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isEnabled ? .openHand : .arrow)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // 有标题时作为文字拖出胶囊使用，只在拖拽预览里用 image，避免图画盖住黄底按钮。
        if title == nil, let image {
            image.draw(in: bounds.insetBy(dx: 3, dy: 3), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if let title {
            let color: NSColor = style == .primary
                ? NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1)
                : .white
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .bold), .foregroundColor: color]
            let size = (title as NSString).size(withAttributes: attrs)
            (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width)/2, y: (bounds.height - size.height)/2), withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !urls.isEmpty else { return }
        willDrag(urls)
        let dragItems = urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: image ?? NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil))
            return item
        }
        beginDraggingSession(with: dragItems, event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}