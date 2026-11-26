import SwiftUI
import AVKit
import ToolLauncherUI
import ToolRegistry
import CaptureStore
import ClipboardHistory
import ScreenCapture

// MARK: - 截图与标注工作台（合并闭环：最近截图 + 最近录屏 + 工具内配置）

public struct ScreenshotsWorkbenchView: View {
    @ObservedObject var model: AppModel
    let onBack: () -> Void
    let onClose: () -> Void
    let onStartCapture: () -> Void
    let onAnnotate: (CaptureRecord) -> Void
    let onPinToScreen: (CaptureRecord) -> Void
    var initialSubView: SubView = .main

    public enum SubView {
        case main
        case config
    }

    enum WorkbenchTab {
        case shots
        case recordings
    }

    @State private var subView: SubView = .main
    @State private var tab: WorkbenchTab = .shots
    @State private var searchText = ""
    @State private var selectedID: UUID?
    @State private var selectedRecordingID: UUID?
    @State private var compressRecord: CaptureRecord?
    @State private var gifRecord: RecordingRecord?

    public init(
        model: AppModel,
        onBack: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onStartCapture: @escaping () -> Void,
        onAnnotate: @escaping (CaptureRecord) -> Void,
        onPinToScreen: @escaping (CaptureRecord) -> Void = { _ in },
        initialSubView: SubView = .main
    ) {
        self.model = model
        self.onBack = onBack
        self.onClose = onClose
        self.onStartCapture = onStartCapture
        self.onAnnotate = onAnnotate
        self.onPinToScreen = onPinToScreen
        self.initialSubView = initialSubView
    }

    private var captures: [CaptureRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.captures }
        return model.captures.filter { record in
            let title = OBTimeFormat.captureTitle(record.createdAt).lowercased()
            let size = "\(record.width)×\(record.height) \(record.width) x \(record.height)"
            let file = record.file.replacingOccurrences(of: "captures/", with: "").lowercased()
            return title.contains(q) || size.contains(q) || file.contains(q)
        }
    }

    private var selected: CaptureRecord? {
        if let id = selectedID, let r = captures.first(where: { $0.id == id }) { return r }
        return captures.first
    }

    private var recordings: [RecordingRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.recordings }
        return model.recordings.filter { record in
            let title = OBTimeFormat.recordingTitle(record.createdAt).lowercased()
            let size = "\(record.width)×\(record.height) \(record.width) x \(record.height)"
            let file = record.file.replacingOccurrences(of: "recordings/", with: "").lowercased()
            return title.contains(q) || size.contains(q) || file.contains(q)
        }
    }

    private var selectedRecording: RecordingRecord? {
        if let id = selectedRecordingID, let r = recordings.first(where: { $0.id == id }) { return r }
        return recordings.first
    }

    public var body: some View {
        ToolWorkbenchShell {
            VStack(spacing: 0) {
                topbar
                if subView == .main {
                    mainView
                } else {
                    configView
                }
            }
            .overlay(toastOverlay)
        }
        .onAppear {
            subView = initialSubView
            model.reloadCaptures()
            model.reloadRecordings()
        }
    }

    // MARK: 顶栏

    private var topbar: some View {
        ToolTopbar(title: "截图与录屏", onBack: onBack, onClose: onClose) {
            HStack(spacing: 10) {
                if subView == .main {
                    tabSegment
                    InlineSearchField(
                        text: $searchText,
                        placeholder: tab == .shots ? "搜索最近截图记录…" : "搜索最近录屏记录…"
                    )
                    OBButton(
                        title: tab == .shots ? "开始区域截图" : "开始录屏",
                        style: .primary,
                        kbdShortcut: model.settings.hotkeyCapture.display,
                        action: onStartCapture
                    )
                }
                OBIconButton(.gear, isActive: subView == .config, title: "截图工具配置") {
                    subView = subView == .config ? .main : .config
                }
            }
        }
    }

    /// 主视图分段切换：截图 | 最近录屏。
    private var tabSegment: some View {
        HStack(spacing: 2) {
            segmentButton(title: "截图", active: tab == .shots) { tab = .shots }
            segmentButton(title: "最近录屏", active: tab == .recordings) { tab = .recordings }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(OB.surfaceSubtle)
        )
    }

    private func segmentButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(active ? OB.ink : OB.ink3)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? OB.contentBg : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: 主视图

    private var mainView: some View {
        VStack(spacing: 0) {
            if tab == .shots {
                HStack(spacing: 0) {
                    capturesList
                    captureDetail
                }
                footer
            } else {
                HStack(spacing: 0) {
                    recordingsList
                    recordingDetail
                }
                recordingsFooter
            }
        }
    }

    private var capturesList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                if captures.isEmpty {
                    VStack(spacing: 14) {
                        EmptyBoxView(
                            icon: .camera,
                            title: "还没有截图记录",
                            message: "点击「开始区域截图」或按全局快捷键，框选后可直接标注，对号复制到剪贴板。"
                        )
                        OBButton(title: "立即截图", style: .primary, action: onStartCapture)
                    }
                    .padding(.top, 56)
                    .padding(.horizontal, 16)
                } else {
                    ForEach(captures) { record in
                        CaptureRowView(
                            record: record,
                            isSelected: selected?.id == record.id,
                            onSelect: { selectedID = record.id }
                        )
                    }
                }
            }
            .padding(8)
        }
        .frame(width: 296)
        .overlay(alignment: .trailing) { Divider().overlay(OB.hairline) }
    }

    @ViewBuilder
    private var captureDetail: some View {
        VStack(spacing: 0) {
            if let record = selected {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("最近截图 · \(OBTimeFormat.short(record.createdAt))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(OB.ink3)
                        Text(captureName(record))
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.bottom, 12)

                CaptureStage(record: record)
                    .frame(maxHeight: .infinity)

                HStack {
                    Text("\(record.width) × \(record.height) · \(OBFormat.bytes(record.byteCount))")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink3)
                    Spacer()
                    HStack(spacing: 6) {
                        OBButton(title: "删除", style: .ghost) {
                            model.deleteCapture(record.id)
                            model.showToast("已删除截图记录")
                        }
                        OBButton(title: "压缩导出", style: .secondary) { compressRecord = record }
                        OBButton(title: "访达显示", style: .secondary) { revealInFinder(record) }
                        OBButton(title: "贴到屏幕", style: .secondary) { onPinToScreen(record) }
                        OBButton(title: "继续标注", style: .secondary) { onAnnotate(record) }
                        OBButton(title: "重新复制", style: .primary) { recopy(record) }
                    }
                }
                .padding(.top, 12)
                .popover(item: $compressRecord, arrowEdge: .top) { record in
                    CompressionExportPopover(
                        resolveURL: { [captureStore = model.captureStore] in
                            await captureStore.fileURL(of: record)
                        },
                        sourceScale: NSScreen.main?.backingScaleFactor ?? 2,
                        saveDirectory: model.settings.captureSaveDirectory,
                        onToast: { model.showToast($0) }
                    )
                }
            } else {
                EmptyBoxView(icon: .camera, title: "选择一张截图", message: "左侧选择截图查看详情")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 20, bottom: 16, trailing: 20))
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(OB.contentBg)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            PermBadge(model.captureService.authorizationStatus() ? .ok("屏幕录制已授权") : .warn("屏幕录制未授权"))
            Text("· 自动保留 30 天 · 保存目录 \(model.settings.captureSaveDirectory.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                .font(.system(size: 11.5))
                .foregroundColor(OB.ink3)
                .lineLimit(1)
            Spacer()
            OBButton(title: "截图设置", style: .ghost) {
                subView = .config
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(OB.glassFooter)
        .overlay(alignment: .top) { Divider().overlay(OB.hairline) }
    }

    // MARK: 最近录屏

    private var recordingsList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                if recordings.isEmpty {
                    VStack(spacing: 14) {
                        EmptyBoxView(
                            icon: .camera,
                            title: "还没有录屏记录",
                            message: "按全局快捷键框选后，在「录屏▾」里配置音频并开始短录屏，停止后自动保存到这里。"
                        )
                        OBButton(title: "立即录屏", style: .primary, action: onStartCapture)
                    }
                    .padding(.top, 56)
                    .padding(.horizontal, 16)
                } else {
                    ForEach(recordings) { record in
                        RecordingRowView(
                            record: record,
                            isSelected: selectedRecording?.id == record.id,
                            onSelect: { selectedRecordingID = record.id }
                        )
                    }
                }
            }
            .padding(8)
        }
        .frame(width: 296)
        .overlay(alignment: .trailing) { Divider().overlay(OB.hairline) }
    }

    @ViewBuilder
    private var recordingDetail: some View {
        VStack(spacing: 0) {
            if let record = selectedRecording {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("最近录屏 · \(OBTimeFormat.short(record.createdAt))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(OB.ink3)
                        Text(OBTimeFormat.recordingTitle(record.createdAt))
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.bottom, 12)

                if let url = recordingFileURL(record) {
                    RecordingPlayerView(url: url)
                        .id(record.id)
                        .frame(maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(OB.hairline, lineWidth: 0.5)
                        )
                        .onDrag {
                            NSItemProvider(contentsOf: url) ?? NSItemProvider()
                        }
                } else {
                    EmptyBoxView(icon: .camera, title: "文件不可用", message: "录屏文件可能已被移动或删除")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                HStack {
                    Text("\(RecordingDeliveryFormat.duration(record.durationSeconds)) · \(record.width) × \(record.height) · \(OBFormat.bytes(record.byteCount)) · \(recordingAudioText(record))")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink3)
                    Spacer()
                    HStack(spacing: 6) {
                        OBButton(title: "删除", style: .ghost) {
                            model.deleteRecording(record.id)
                            model.showToast("已删除录屏记录")
                        }
                        OBButton(title: "转 GIF", style: .secondary) { gifRecord = record }
                        OBButton(title: "访达显示", style: .secondary) { revealRecordingInFinder(record) }
                        OBButton(title: "复制 MP4 文件", style: .primary) { copyRecording(record) }
                    }
                }
                .padding(.top, 12)
                .popover(item: $gifRecord, arrowEdge: .top) { record in
                    GIFExportPopover(
                        fileURL: model.recordingStore.fileURLSync(of: record),
                        onToast: { model.showToast($0) }
                    )
                }
            } else {
                EmptyBoxView(icon: .camera, title: "选择一段录屏", message: "左侧选择录屏查看与回放")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 20, bottom: 16, trailing: 20))
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(OB.contentBg)
    }

    private var recordingsFooter: some View {
        HStack(spacing: 8) {
            Text("本地目录 ~/Library/Application Support/OneBox/recordings/")
                .font(.system(size: 11.5))
                .foregroundColor(OB.ink3)
                .lineLimit(1)
            Spacer()
            Text("保留最近 30 条 / 14 天 · 共 \(model.recordings.count) 条")
                .font(.system(size: 11.5))
                .foregroundColor(OB.ink3)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(OB.glassFooter)
        .overlay(alignment: .top) { Divider().overlay(OB.hairline) }
    }

    private func recordingAudioText(_ record: RecordingRecord) -> String {
        var labels: [String] = []
        if record.hasSystemAudio { labels.append("系统声") }
        if record.hasMicrophone { labels.append("麦克风") }
        return labels.isEmpty ? "静音" : labels.joined(separator: " + ")
    }

    private func recordingFileURL(_ record: RecordingRecord) -> URL? {
        let url = model.recordingStore.fileURLSync(of: record)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func revealRecordingInFinder(_ record: RecordingRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([model.recordingStore.fileURLSync(of: record)])
    }

    private func copyRecording(_ record: RecordingRecord) {
        let url = model.recordingStore.fileURLSync(of: record)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            model.showToast("读取录屏文件失败")
            return
        }
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString("1", forType: marker)
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        if pb.writeObjects([item]) {
            model.showToast("已复制 MP4 文件到剪贴板")
        } else {
            model.showToast("复制失败")
        }
    }

    // MARK: 工具内配置

    private var configView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("截图与标注 · 工具配置")
                            .font(.system(size: 16, weight: .semibold))
                        Text("与截图流程相关的快捷键、保存路径、上限和权限都集中在这里")
                            .font(.system(size: 12))
                            .foregroundColor(OB.ink3)
                    }
                    Spacer()
                    OBButton(title: "返回截图记录", style: .secondary) {
                        subView = .main
                    }
                }
                .padding(.bottom, 14)

                if !model.captureService.authorizationStatus() {
                    BannerCard(
                        kind: .warn,
                        title: "需要屏幕录制权限",
                        message: "请在系统设置中允许 OneBox 录制屏幕，授权后重启生效。",
                        actionTitle: "去开启",
                        action: { openSystemSettings() }
                    )
                    .padding(.bottom, 12)
                }

                SettingsCard {
                    SettingsRow(title: "区域截图快捷键", desc: "全局任意场景按下立即拉起全屏选区；框选后原地标注，对号复制") {
                        HotkeyButton(spec: model.settings.hotkeyCapture, onRecord: { spec in
                            model.settings.setHotkey(spec, for: "capture")
                            model.showToast("快捷键已更新")
                            if !AccessibilityPermission.isTrusted {
                                _ = AccessibilityPermission.promptIfNeeded()
                                model.showToast("请在系统设置中允许辅助功能后快捷键才会生效")
                            }
                        }, onInvalid: { model.showToast($0) })
                    }
                }


                SettingsCard {
                    SettingsRow(title: "默认保存路径", desc: model.settings.captureSaveDirectory.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                        HStack(spacing: 6) {
                            OBButton(title: "更改…", style: .secondary) {
                                chooseSaveDirectory()
                            }
                            OBButton(title: "打开", style: .secondary) {
                                let url = URL(fileURLWithPath: model.settings.captureSaveDirectory, isDirectory: true)
                                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    SettingsRow(title: "保留最近截图记录", desc: "方便在工具内重新复制、继续标注或定位文件") {
                        OBToggle(isOn: model.settings.captureKeepRecords) {
                            model.settings.captureKeepRecords.toggle()
                        }
                    }
                    SettingsRow(title: "最近截图上限", desc: "超出后自动清理最早记录") {
                        StepperView(value: model.settings.captureMaxRecords, step: 20, range: 20...500, unit: " 张") {
                            model.settings.captureMaxRecords = $0
                        }
                    }
                    SettingsRow(title: "屏幕录制权限", desc: "ScreenCaptureKit 截图所需系统授权") {
                        PermBadge(model.captureService.authorizationStatus() ? .ok("已允许") : .warn("未授权"))
                    }
                }
            }
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
            .padding(EdgeInsets(top: 22, leading: 28, bottom: 28, trailing: 28))
        }
        .background(OB.configScroll)
    }

    // MARK: 动作

    private func captureName(_ record: CaptureRecord) -> String {
        OBTimeFormat.captureTitle(record.createdAt)
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: model.settings.captureSaveDirectory, isDirectory: true)
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.captureSaveDirectory = url.path
            model.showToast("已更新保存路径")
        }
    }

    private func revealInFinder(_ record: CaptureRecord) {
        Task { @MainActor in
            let url = await model.captureStore.fileURL(of: record)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func recopy(_ record: CaptureRecord) {
        Task { @MainActor in
            let url = await model.captureStore.fileURL(of: record)
            if let data = try? Data(contentsOf: url), let image = NSImage(data: data) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([image])
                model.showToast("已重新复制到剪贴板")
            } else {
                model.showToast("读取截图文件失败")
            }
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = model.toast {
            ToastView(text: toast)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 52)
        }
    }
}

// MARK: - 截图预览台（原型 .captures-stage）

struct CaptureStage: View {
    let record: CaptureRecord
    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Canvas { context, size in
                    let dot: CGFloat = 14
                    let r: CGFloat = 0.4
                    var y: CGFloat = r
                    while y < size.height {
                        var x: CGFloat = r
                        while x < size.width {
                            context.fill(
                                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                                with: .color(OB.surfaceHover)
                            )
                            x += dot
                        }
                        y += dot
                    }
                }
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width - 40, height: geo.size.height - 40)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    Text("加载中…")
                        .font(.system(size: 12))
                        .foregroundColor(OB.ink3)
                }
            }
        }
        .background(OB.previewBg)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(OB.hairline, lineWidth: 0.5)
        )
        .task(id: record.id) {
            guard let path = record.thumbnailFile else { return }
            if let url = await AppModelImageLoader.url(for: path), let data = try? Data(contentsOf: url) {
                image = NSImage(data: data)
            }
        }
    }
}

// MARK: - 截图行（原型 .cap-row）

struct CaptureRowView: View {
    let record: CaptureRecord
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            CaptureThumbView(record: record)
            VStack(alignment: .leading, spacing: 2) {
                Text(OBTimeFormat.captureTitle(record.createdAt))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(isSelected ? OB.accentInk : OB.ink)
                    .lineLimit(1)
                Text("\(record.width) × \(record.height) · \(OBFormat.bytes(record.byteCount))")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? OB.accentSoft : (isHovering ? OB.surfaceSubtle : Color.clear))
        )
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(OB.brandYellow)
                    .frame(width: 3, height: 22)
                    .padding(.leading, 3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { isHovering = $0 }
    }
}

struct CaptureThumbView: View {
    let record: CaptureRecord
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                OB.previewBg
            }
        }
        .frame(width: 62, height: 42)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(OB.hairline, lineWidth: 0.5)
        )
        .task(id: record.id) {
            guard let path = record.thumbnailFile else { return }
            if let url = await AppModelImageLoader.url(for: path), let data = try? Data(contentsOf: url) {
                image = NSImage(data: data)
            }
        }
    }
}

// MARK: - 录屏回放（AVPlayerView 内嵌，自带播放/暂停/进度条）

struct RecordingPlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.player = AVPlayer(url: url)
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if (nsView.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            nsView.player?.pause()
            nsView.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

// MARK: - 录屏行（缩略图 + 时长角标 + 音轨标记，可拖出 MP4）

struct RecordingRowView: View {
    let record: RecordingRecord
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovering = false
    @State private var image: NSImage?

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        OB.previewBg
                    }
                }
                .frame(width: 62, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(OB.hairline, lineWidth: 0.5)
                )
                Text(RecordingDeliveryFormat.duration(record.durationSeconds))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.72))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .padding(3)
            }
            .onDrag {
                NSItemProvider(contentsOf: RecordingRowDrag.url(for: record)) ?? NSItemProvider()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(OBTimeFormat.recordingTitle(record.createdAt))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(isSelected ? OB.accentInk : OB.ink)
                    .lineLimit(1)
                Text("\(OBFormat.bytes(record.byteCount)) · \(audioText)")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? OB.accentSoft : (isHovering ? OB.surfaceSubtle : Color.clear))
        )
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(OB.brandYellow)
                    .frame(width: 3, height: 22)
                    .padding(.leading, 3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { isHovering = $0 }
        .task(id: record.id) {
            guard let path = record.thumbnailFile else { return }
            if let url = await AppModelImageLoader.url(for: path), let data = try? Data(contentsOf: url) {
                image = NSImage(data: data)
            }
        }
    }

    private var audioText: String {
        var labels: [String] = []
        if record.hasSystemAudio { labels.append("系统声") }
        if record.hasMicrophone { labels.append("麦克风") }
        return labels.isEmpty ? "静音" : labels.joined(separator: "+")
    }
}

/// 行内拖出文件的 URL 解析（与 RecordingStore 默认目录一致）。
private enum RecordingRowDrag {
    static func url(for record: RecordingRecord) -> URL {
        RecordingStore.defaultDirectory().appendingPathComponent(record.file)
    }
}

/// 录屏展示用的小格式工具。
enum RecordingDeliveryFormat {
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
