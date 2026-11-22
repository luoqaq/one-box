import AppKit
import ScreenCapture

/// 文件在会话结束后保留至少一天，供异步接收方读取；后续启动时清理已退出的旧会话。
@MainActor
final class ScreenshotShelf {
    private struct Item {
        let url: URL
        let image: NSImage
    }
    private var items: [Item] = []
    private var panel: NSPanel?
    private var screen: NSScreen?
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("OneBox-ScreenshotShelf", isDirectory: true)
    private lazy var session = root.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    init() { cleanOldSessions() }

    func add(_ capture: CapturedImage) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: session, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = session.appendingPathComponent("截图-\(UUID().uuidString).png")
        try capture.pngData.write(to: url, options: .atomic)
        items.append(Item(url: url, image: NSImage(cgImage: capture.image, size: capture.pointSize)))
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        refresh()
    }

    var windowIDs: [CGWindowID] { panel.map { [CGWindowID($0.windowNumber)] } ?? [] }
    func hide() { panel?.orderOut(nil) }
    func clear() { clearItems() }
    func restore() { if !items.isEmpty { refresh() } }

    private func refresh() {
        guard !items.isEmpty else { panel?.orderOut(nil); return }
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
        let clear = NSButton(title: "清空", target: self, action: #selector(clearItems))
        clear.isBordered = false
        clear.contentTintColor = .lightGray
        header.addArrangedSubview(title)
        header.addArrangedSubview(clear)
        rootView.addArrangedSubview(header)

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        // 窗口保持紧凑；全部项仍可通过横向滚动访问。
        for item in items {
            let thumb = ShelfDragView(urls: [item.url], image: item.image, title: nil)
            thumb.widthAnchor.constraint(equalToConstant: 48).isActive = true
            thumb.heightAnchor.constraint(equalToConstant: 42).isActive = true
            row.addArrangedSubview(thumb)
        }
        let all = ShelfDragView(urls: items.map(\.url), image: nil, title: "拖出全部  \(items.count)")
        all.widthAnchor.constraint(equalToConstant: 90).isActive = true
        all.heightAnchor.constraint(equalToConstant: 42).isActive = true
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = row
        row.frame = NSRect(x: 0, y: 0, width: CGFloat(items.count) * 54, height: 42)
        let content = NSStackView(views: [scroll, all])
        content.orientation = .horizontal
        content.spacing = 6
        scroll.widthAnchor.constraint(equalToConstant: min(CGFloat(items.count) * 54, 216)).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 42).isActive = true
        rootView.addArrangedSubview(content)
        panel.contentView = rootView
        let size = rootView.fittingSize
        let visible = (screen.flatMap { NSScreen.screens.contains($0) ? $0 : nil } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.minY + 12, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    @objc private func clearItems() {
        items.removeAll()
        panel?.orderOut(nil)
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
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        for dir in dirs {
            guard let date = try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(date) > 86400,
                  let pid = Int32(dir.lastPathComponent.split(separator: "-").first ?? ""),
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
    init(urls: [URL], image: NSImage?, title: String?) {
        self.urls = urls; self.image = image; self.title = title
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
        let dragItems = urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: image ?? NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil))
            return item
        }
        beginDraggingSession(with: dragItems, event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}
