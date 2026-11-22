import AppKit
import ClipboardHistory
import ImageIO
import ScreenCapture

/// 已复制或拖出的文件保留给可能异步读取的接收方。
@MainActor
final class ScreenshotShelf {
    private struct Item {
        let url: URL
        let thumbnail: NSImage?
    }
    private static let transferGracePeriod: TimeInterval = 24 * 60 * 60
    private var items: [Item] = []
    private var exportedURLs: Set<URL> = []
    private var panel: NSPanel?
    private var screen: NSScreen?
    private var failure: (message: String, detail: String)?
    private let root: URL
    private lazy var session = root.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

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
        items.append(Item(url: url, thumbnail: thumbnail.map { NSImage(cgImage: $0, size: .zero) }))
        failure = nil
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    var windowIDs: [CGWindowID] {
        guard let panel, panel.isVisible, let id = CGWindowID(exactly: panel.windowNumber), id != 0 else { return [] }
        return [id]
    }

    func reportFailure(_ message: String, detail: String) {
        failure = (message, detail)
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func hide() { panel?.orderOut(nil) }
    func clear() { clearItems() }
    func restore() { refresh() }

    private func refresh() {
        guard !items.isEmpty || failure != nil else { panel?.orderOut(nil); return }
        let panel = self.panel ?? makePanel()
        let rootView = NSStackView()
        rootView.orientation = .vertical
        rootView.alignment = .leading
        rootView.spacing = 8
        rootView.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 20/255, green: 22/255, blue: 27/255, alpha: 0.96).cgColor
        rootView.layer?.cornerRadius = 11

        let header = NSStackView()
        header.orientation = .horizontal
        let title = NSTextField(labelWithString: "OneBox · 截图暂存  \(items.count) 张")
        title.textColor = .white
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        let clear = NSButton(title: items.isEmpty ? "关闭" : "清空", target: self, action: #selector(clearItems))
        clear.isBordered = false
        clear.contentTintColor = .lightGray
        header.addArrangedSubview(title)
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
            rootView.addArrangedSubview(makeFilesRow())
        }
        panel.contentView = rootView
        let size = rootView.fittingSize
        let visible = (screen.flatMap { NSScreen.screens.contains($0) ? $0 : nil } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.minY + 12, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    private func makeFilesRow() -> NSView {
        let markDragged: ([URL]) -> Void = { [weak self] urls in
            self?.markExported(urls)
        }
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        // 窗口保持紧凑；全部项仍可通过横向滚动访问。
        for item in items {
            let thumb = ShelfDragView(urls: [item.url], image: item.thumbnail, title: nil, willDrag: markDragged)
            thumb.widthAnchor.constraint(equalToConstant: 48).isActive = true
            thumb.heightAnchor.constraint(equalToConstant: 42).isActive = true
            row.addArrangedSubview(thumb)
        }
        let all = ShelfDragView(urls: items.map(\.url), image: nil, title: "拖出全部  \(items.count)", willDrag: markDragged)
        all.widthAnchor.constraint(equalToConstant: 90).isActive = true
        all.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let copy = NSButton(title: "复制所有", target: self, action: #selector(copyAllItems(_:)))
        copy.toolTip = "将所有暂存截图作为 PNG 文件复制"
        copy.isBordered = false
        copy.font = .systemFont(ofSize: 11, weight: .semibold)
        copy.contentTintColor = .white
        copy.wantsLayer = true
        copy.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        copy.layer?.cornerRadius = 6
        copy.widthAnchor.constraint(equalToConstant: 68).isActive = true
        copy.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = row
        row.frame = NSRect(x: 0, y: 0, width: CGFloat(items.count) * 54, height: 42)
        let content = NSStackView(views: [scroll, copy, all])
        content.orientation = .horizontal
        content.spacing = 6
        scroll.widthAnchor.constraint(equalToConstant: min(CGFloat(items.count) * 54, 216)).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return content
    }

    @objc private func copyAllItems(_ sender: NSButton) {
        do {
            try copyFiles(to: .general)
            sender.title = "已复制"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak sender] in
                sender?.title = "复制所有"
            }
        } catch {
            reportFailure("复制失败，请检查暂存截图", detail: error.localizedDescription)
            restore()
        }
    }

    private func copyFiles(to pasteboard: NSPasteboard) throws {
        let urls = items.map(\.url)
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
        for item in items where !exportedURLs.contains(item.url) {
            try? fm.removeItem(at: item.url)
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
        items.removeAll()
        failure = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    private func updateLastTransferDate() {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: session.path)
    }

    private func markExported(_ urls: [URL]) {
        exportedURLs.formUnion(urls)
        updateLastTransferDate()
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
        self.panel = panel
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

/// 用真实文件 URL 开始拖拽，系统接收方可以异步读取；无论拖拽结果都保留暂存项。
private final class ShelfDragView: NSView, NSDraggingSource {
    let urls: [URL]
    let image: NSImage?
    let title: String?
    let willDrag: ([URL]) -> Void

    init(urls: [URL], image: NSImage?, title: String?, willDrag: @escaping ([URL]) -> Void) {
        self.urls = urls
        self.image = image
        self.title = title
        self.willDrag = willDrag
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.cornerRadius = 6
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let image { image.draw(in: bounds.insetBy(dx: 3, dy: 3), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        if let title {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white]
            let size = (title as NSString).size(withAttributes: attrs)
            (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width)/2, y: (bounds.height - size.height)/2), withAttributes: attrs)
        }
    }
    override func mouseDown(with event: NSEvent) {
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
