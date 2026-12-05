import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 本地模型（原型 modelView：Ollama / Hugging Face 清单 + 详情卡）

struct ModelsTab: View {
    @ObservedObject var model: DiskCleanupModel

    enum Selection: Hashable {
        case ollama(String)
        case huggingFace(String)
        case incomplete(String)
    }

    @State private var selection: Selection?
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let inventory = model.inventory {
                    ollamaSection(inventory.ollama)
                    huggingFaceSection(inventory.huggingFace)
                } else {
                    DiskEmptyState(icon: "cube",
                                   title: "正在读取模型清单",
                                   message: "只读查询 Ollama 回环接口与 Hugging Face 缓存目录，不启动任何服务。")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DiskSidePanel {
                sidebar
            }
        }
        .onAppear {
            if model.inventory == nil { model.refreshDiagnostics() }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("本机模型清单")
                    .font(.system(size: 15, weight: .semibold))
                Text("按工具统计 · 一键清理不处理模型，仅诊断与原生入口")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
            }
            Spacer()
            OBBadge(text: "原生工具管理", tone: .blue)
            OBButton(title: "刷新", style: .secondary, icon: .refresh) {
                model.refreshDiagnostics()
            }
        }
    }

    // MARK: Ollama

    private func ollamaSection(_ ollama: OllamaInventory) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "cube").font(.system(size: 12)).foregroundColor(OB.ink2)
                Text("Ollama").font(.system(size: 13, weight: .semibold))
                Text(ollama.downloadedAvailable
                     ? "\(ollama.downloaded.count) 个已下载 · \(ollama.loaded.count) 个当前已加载"
                     : ollama.status)
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
            }
            if ollama.downloadedAvailable {
                if ollama.downloaded.isEmpty {
                    Text("没有已下载的模型。")
                        .font(.system(size: 11.5)).foregroundColor(OB.ink3)
                        .padding(.vertical, 6)
                } else {
                    ForEach(ollama.downloaded, id: \.name) { item in
                        let loaded = ollama.loaded.contains { $0.name == item.name }
                        modelRow(id: .ollama(item.name),
                                 name: item.name,
                                 sub: ollamaVersion(item),
                                 size: item.size.map { obBytes(UInt64(max(0, $0))) } ?? "未知",
                                 badge: loaded ? "当前已加载" : "已下载 · 未加载",
                                 tone: loaded ? .warn : .blue,
                                 protectedNote: loaded ? "运行中受保护" : nil)
                    }
                }
            } else {
                DiskPanel {
                    Text("Ollama \(ollama.status)。已加载状态未知，不按已下载处理。")
                        .font(.system(size: 11.5)).foregroundColor(OB.ink2)
                }
            }
        }
    }

    private func ollamaVersion(_ item: OllamaModel) -> String {
        var parts: [String] = []
        if let quant = item.details?.quantization_level { parts.append(quant) }
        if let digest = item.digest, !digest.isEmpty {
            let short = digest.replacingOccurrences(of: "sha256:", with: "")
            parts.append("sha256:\(short.prefix(4))…\(short.suffix(4))")
        }
        return parts.isEmpty ? "版本信息未提供" : parts.joined(separator: " · ")
    }

    // MARK: Hugging Face

    private func huggingFaceSection(_ hf: HuggingFaceInventory) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "cube").font(.system(size: 12)).foregroundColor(OB.ink2)
                Text("Hugging Face").font(.system(size: 13, weight: .semibold))
                Text("\(hf.repositories.count) 个仓库 · \(hf.incompleteFiles.count) 个中断下载")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
            }
            if hf.repositories.isEmpty && hf.incompleteFiles.isEmpty {
                DiskPanel {
                    Text(hf.issues.first ?? "标准缓存目录不存在或为空。")
                        .font(.system(size: 11.5)).foregroundColor(OB.ink2)
                }
            }
            ForEach(hf.repositories, id: \.name) { repo in
                modelRow(id: .huggingFace(repo.name),
                         name: prettyHFName(repo.name),
                         sub: "\(repo.versions.count) 个版本" + (repo.sharedBlobs > 0 ? " · \(repo.sharedBlobs) 个共享 blob" : ""),
                         size: obBytes(UInt64(max(0, repo.blobBytes))),
                         badge: "缓存", tone: .neutral, protectedNote: nil)
            }
            ForEach(hf.incompleteFiles, id: \.path) { file in
                modelRow(id: .incomplete(file.path),
                         name: file.lastPathComponent,
                         sub: "未完成的权重分片",
                         size: fileSize(file),
                         badge: "中断下载", tone: .warn, protectedNote: nil)
            }
            if !hf.issues.isEmpty {
                Text("受限：\(hf.issues.prefix(2).joined(separator: "；"))")
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.ink3)
                    .lineLimit(2)
            }
        }
    }

    private func prettyHFName(_ raw: String) -> String {
        var name = raw
        if name.hasPrefix("models--") { name = String(name.dropFirst("models--".count)) }
        return name.replacingOccurrences(of: "--", with: " / ")
    }

    private func fileSize(_ url: URL) -> String {
        guard let entry = DiskScanner.measureFile(at: url) else { return "未知" }
        return obBytes(entry.allocatedBytes)
    }

    // MARK: 行

    private func modelRow(id: Selection, name: String, sub: String, size: String,
                          badge: String, tone: OBBadge.Tone, protectedNote: String?) -> some View {
        Button { selection = id; copied = false } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(sub)
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(size)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(width: 76, alignment: .trailing)
                VStack(alignment: .trailing, spacing: 2) {
                    OBBadge(text: badge, tone: tone)
                    if let protectedNote {
                        Text(protectedNote).font(.system(size: 9.5)).foregroundColor(OB.ink3)
                    }
                }
                .frame(width: 110, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(selection == id ? OB.accentSoft : Color.clear)
            .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 侧栏

    @ViewBuilder
    private var sidebar: some View {
        if let inventory = model.inventory, let selection {
            switch selection {
            case .ollama(let name):
                if let item = inventory.ollama.downloaded.first(where: { $0.name == name }) {
                    ollamaDetail(item, loaded: inventory.ollama.loaded.contains { $0.name == name })
                }
            case .huggingFace(let name):
                if let repo = inventory.huggingFace.repositories.first(where: { $0.name == name }) {
                    huggingFaceDetail(repo)
                }
            case .incomplete(let path):
                incompleteDetail(URL(fileURLWithPath: path))
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("模型占用诊断").font(.system(size: 15, weight: .semibold))
                Text("点击左侧模型查看实占、共享 blob 与原生管理入口。模型由所属工具管理，不进入通用清理清单。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                DiskPanel {
                    Text("口径说明").font(.system(size: 12.5, weight: .semibold))
                    Text("Ollama API 报告体积独立于磁盘实占；Hugging Face 按 blob 文件身份去重，共享 blob 单列。")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func ollamaDetail(_ item: OllamaModel, loaded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Spacer()
                OBBadge(text: loaded ? "当前已加载" : "已下载 · 未加载", tone: loaded ? .warn : .blue)
            }
            Text(ollamaVersion(item))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(OB.ink3)
            VStack(spacing: 0) {
                MetricRow(label: "API 报告体积", value: item.size.map { obBytes(UInt64(max(0, $0))) } ?? "未知")
                MetricRow(label: "状态", value: loaded ? "运行中受保护" : "未加载")
            }
            DiskPanel {
                Text("影响与恢复").font(.system(size: 12.5, weight: .semibold))
                Text(loaded
                     ? "模型正在运行。卸载前需先停止并重新核对引用与运行状态。"
                     : "由 Ollama 管理。标签可以变化，重新拉取后需与记录的摘要比较。")
                    .font(.system(size: 11)).foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            commandPanel(title: "只读预览", command: "ollama show \(item.name)")
            if !loaded {
                commandPanel(title: "恢复命令", command: "ollama pull \(item.name)")
            }
            HStack(spacing: 6) {
                OBButton(title: "在访达中显示", style: .secondary, icon: .folder) {
                    obRevealInFinder(FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".ollama/models"))
                }
                OBButton(title: copied ? "已复制" : "复制预览命令", style: .secondary, icon: .copy) {
                    obCopyToPasteboard("ollama show \(item.name)")
                    copied = true
                }
            }
        }
    }

    private func huggingFaceDetail(_ repo: HFRepository) -> some View {
        let repoDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/\(repo.name)")
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(prettyHFName(repo.name)).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Spacer()
                OBBadge(text: "缓存", tone: .neutral)
            }
            VStack(spacing: 0) {
                MetricRow(label: "blob 实占（去重）", value: obBytes(UInt64(max(0, repo.blobBytes))))
                MetricRow(label: "缓存版本", value: "\(repo.versions.count) 个")
                MetricRow(label: "共享 blob", value: repo.sharedBlobs > 0 ? "\(repo.sharedBlobs) 个被多版本引用" : "无")
            }
            if !repo.versions.isEmpty {
                DiskPanel {
                    Text("版本").font(.system(size: 12.5, weight: .semibold))
                    ForEach(repo.versions.prefix(5), id: \.name) { version in
                        HStack {
                            Text(version.name)
                                .font(.system(size: 10.5, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if !version.quantizations.isEmpty {
                                OBBadge(text: version.quantizations.joined(separator: " "), tone: .blue)
                            }
                            Text("\(version.blobs.count) blob")
                                .font(.system(size: 10)).foregroundColor(OB.ink3)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            let previewCmd = "hf cache ls --repo \(prettyHFName(repo.name).replacingOccurrences(of: " / ", with: "/"))"
            commandPanel(title: "只读预览", command: previewCmd)
            HStack(spacing: 6) {
                OBButton(title: "在访达中显示", style: .secondary, icon: .folder) {
                    obRevealInFinder(repoDir)
                }
                OBButton(title: copied ? "已复制" : "复制预览命令", style: .secondary, icon: .copy) {
                    obCopyToPasteboard(previewCmd)
                    copied = true
                }
            }
        }
    }

    private func incompleteDetail(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(file.lastPathComponent).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Spacer()
                OBBadge(text: "中断下载", tone: .warn)
            }
            DiskPathText(path: file.path)
            VStack(spacing: 0) {
                MetricRow(label: "磁盘实占", value: fileSize(file))
            }
            DiskPanel {
                Text("影响与恢复").font(.system(size: 12.5, weight: .semibold))
                Text("先核对下载已停止、缓存锁已释放，再用原生工具复核可处理项；不进入通用清理清单。")
                    .font(.system(size: 11)).foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            commandPanel(title: "只读预览", command: "hf cache prune --dry-run")
            HStack(spacing: 6) {
                OBButton(title: "在访达中显示", style: .secondary, icon: .folder) {
                    obRevealInFinder(file)
                }
                OBButton(title: copied ? "已复制" : "复制预览命令", style: .secondary, icon: .copy) {
                    obCopyToPasteboard("hf cache prune --dry-run")
                    copied = true
                }
            }
        }
    }

    private func commandPanel(title: String, command: String) -> some View {
        DiskPanel {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            Text(command)
                .font(.system(size: 10.5, design: .monospaced))
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.surfaceHover))
                .textSelection(.enabled)
        }
    }
}
