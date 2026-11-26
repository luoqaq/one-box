import SwiftUI
import AppKit
import ToolLauncherUI
import ScreenCapture
import ClipboardHistory

// MARK: - 最近截图 · 压缩导出 popover

/// 三档预设 + 实时体积对比 + 复制/保存/拖出压缩文件。
struct CompressionExportPopover: View {
    /// 异步解析原始截图文件 URL（CaptureStore 为 actor）。
    let resolveURL: () async -> URL?
    /// 截图像素/点比，用于准确降 1x。
    let sourceScale: CGFloat
    let saveDirectory: String
    let onToast: (String) -> Void

    @State private var preset: ImageCompressionPreset = .balanced
    @State private var sourceURL: URL?
    @State private var result: CompressedImageResult?
    @State private var computing = false
    @State private var generation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("压缩导出")
                .font(.system(size: 13, weight: .semibold))

            Picker("预设", selection: $preset) {
                ForEach(ImageCompressionPreset.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(preset.subtitle)
                .font(.system(size: 11))
                .foregroundColor(OB.ink3)

            HStack(spacing: 6) {
                if let sourceURL, let original = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? Int {
                    Text("原 \(OBFormat.bytes(original))")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink3)
                        .strikethrough(result != nil, color: OB.ink3)
                }
                Spacer()
                if computing {
                    ProgressView()
                        .controlSize(.small)
                    Text("压缩中…")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink3)
                } else if let result {
                    Text("→ \(OBFormat.bytes(result.compressedBytes)) · 省 \(result.reductionPercent)%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundColor(.green)
                }
            }

            HStack(spacing: 6) {
                OBButton(title: "复制压缩文件", style: .primary) { copyResult() }
                    .disabled(result == nil)
                OBButton(title: "保存到目录", style: .secondary) { saveResult() }
                    .disabled(result == nil)
                Spacer()
                if let fileURL = result?.fileURL {
                    Text("⠿ 拖出")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(OB.ink2)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(OB.surfaceSubtle)
                        )
                        .onDrag { NSItemProvider(contentsOf: fileURL) ?? NSItemProvider() }
                }
            }
        }
        .padding(12)
        .frame(width: 300)
        .task { await prepare() }
        .onChange(of: preset) { _, _ in recompute() }
    }

    private func prepare() async {
        sourceURL = await resolveURL()
        recompute()
    }

    private func recompute() {
        generation += 1
        let current = generation
        result = nil
        guard let sourceURL else { return }
        computing = true
        let scale = sourceScale
        let selected = preset
        Task {
            let ext = selected == .sharp1x ? "png" : "jpg"
            let uniqueName = "\(sourceURL.deletingPathExtension().lastPathComponent)-\(selected.rawValue)-\(UUID().uuidString.prefix(6)).\(ext)"
            let computed = await Task.detached(priority: .userInitiated) {
                try? ImageCompressor.compressFile(
                    at: sourceURL,
                    sourceScale: scale,
                    preset: selected,
                    outputDirectory: FileManager.default.temporaryDirectory
                        .appendingPathComponent("OneBox-Compressed", isDirectory: true),
                    fileName: uniqueName
                )
            }.value
            guard current == generation else { return }
            result = computed
            computing = false
        }
    }

    private func copyResult() {
        guard let fileURL = result?.fileURL else { return }
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let item = NSPasteboardItem()
        item.setString(fileURL.absoluteString, forType: .fileURL)
        item.setString("1", forType: marker)
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        if pb.writeObjects([item]) {
            onToast("已复制压缩文件到剪贴板")
        } else {
            onToast("复制失败")
        }
    }

    private func saveResult() {
        guard let result else { return }
        let dir = URL(fileURLWithPath: saveDirectory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let url = dir.appendingPathComponent("OneBox-压缩-\(df.string(from: Date())).\(result.fileExtension)")
            try result.data.write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            onToast("已保存到 \(saveDirectory.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
        } catch {
            onToast("保存失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 最近录屏 · 转 GIF popover

/// 帧率/宽度预设 + 实时进度与取消 + 复制/访达/拖出 GIF。
struct GIFExportPopover: View {
    let fileURL: URL
    let onToast: (String) -> Void

    @State private var fps = 10
    @State private var widthLimit = 720 // 0 = 原宽
    @State private var exporting = false
    @State private var progress: Double = 0
    @State private var result: GIFExportResult?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("转 GIF")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 10) {
                Picker("帧率", selection: $fps) {
                    Text("10 fps").tag(10)
                    Text("15 fps").tag(15)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(exporting)

                Picker("宽度", selection: $widthLimit) {
                    Text("720px").tag(720)
                    Text("960px").tag(960)
                    Text("原宽").tag(0)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(exporting)
            }

            if exporting {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .frame(maxWidth: .infinity)
                    Text("\(Int(progress * 100))%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(OB.ink2)
                    OBButton(title: "取消", style: .ghost) { cancel() }
                }
            } else if let result {
                Text("✓ \(OBFormat.bytes(result.byteCount)) · \(result.pixelWidth)×\(result.pixelHeight) · \(fps) fps")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(.green)
                HStack(spacing: 6) {
                    OBButton(title: "复制 GIF 文件", style: .primary) { copyResult(result) }
                    OBButton(title: "访达显示", style: .secondary) {
                        NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
                    }
                    Spacer()
                    Text("⠿ 拖出")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(OB.ink2)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(OB.surfaceSubtle)
                        )
                        .onDrag { NSItemProvider(contentsOf: result.fileURL) ?? NSItemProvider() }
                }
                OBButton(title: "按当前参数重新生成", style: .ghost) { start() }
            } else {
                OBButton(title: "生成 GIF", style: .primary) { start() }
            }
        }
        .padding(12)
        .frame(width: 320)
        .onChange(of: fps) { _, _ in result = nil }
        .onChange(of: widthLimit) { _, _ in result = nil }
        .onDisappear { cancel() }
    }

    private func start() {
        task?.cancel()
        exporting = true
        progress = 0
        result = nil
        let options = GIFExportOptions(fps: fps, maxWidth: widthLimit == 0 ? nil : widthLimit)
        let widthTag = widthLimit == 0 ? "orig" : "\(widthLimit)w"
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneBox-GIF-Export", isDirectory: true)
            .appendingPathComponent("\(fileURL.deletingPathExtension().lastPathComponent)-\(fps)fps-\(widthTag)-\(UUID().uuidString.prefix(6)).gif")
        task = Task {
            do {
                let exported = try await VideoToGIFExporter.export(
                    inputURL: fileURL, outputURL: output, options: options
                ) { value in
                    Task { @MainActor in
                        if exporting, Int(value * 100) != Int(progress * 100) {
                            progress = value
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                result = exported
                exporting = false
                onToast("GIF 已生成")
            } catch is CancellationError {
                exporting = false
            } catch {
                exporting = false
                if !Task.isCancelled {
                    onToast("GIF 导出失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        exporting = false
        progress = 0
    }

    private func copyResult(_ result: GIFExportResult) {
        let marker = NSPasteboard.PasteboardType(OneBoxPasteboardMarker.type)
        let item = NSPasteboardItem()
        item.setString(result.fileURL.absoluteString, forType: .fileURL)
        item.setString("1", forType: marker)
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        if pb.writeObjects([item]) {
            onToast("已复制 GIF 文件到剪贴板")
        } else {
            onToast("复制失败")
        }
    }
}