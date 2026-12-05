import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 磁盘总览（原型 diskView：容量条 + 矩形树图 + APFS 核算面板）

struct DiskOverviewTab: View {
    @ObservedObject var model: DiskCleanupModel

    @State private var measure: DiskCleanupModel.OverviewMeasure = .allocated
    @State private var drillPath: [String] = []
    @State private var selectedPath: String?
    @State private var largeOnly = false
    @State private var showSnapshots = false

    var body: some View {
        if let summary = model.activeSummary {
            VStack(alignment: .leading, spacing: 14) {
                rootsBar
                capacityStrip(summary)
                cleanupSummaryCard
                split(summary)
            }
            .sheet(isPresented: $showSnapshots) {
                if let volume = summary.volume {
                    SnapshotSheet(volume: volume)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                rootsBar
                if model.scanning {
                    DiskScanningStageView(live: model.scanLive) { model.cancelScan() }
                } else {
                    DiskEmptyState(icon: "internaldrive",
                                   title: "尚未梳理磁盘",
                                   message: "点击右上角「一键梳理」开始只读扫描；不会移动任何文件。")
                }
            }
        }
    }

    // MARK: 扫描目录管理

    private var rootsBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 12))
                .foregroundColor(OB.ink3)
            ForEach(model.roots, id: \.path) { root in
                HStack(spacing: 4) {
                    Text(root.lastPathComponent)
                        .font(.system(size: 11, weight: .medium))
                    Button { model.removeRoot(root) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(OB.ink3)
                    }
                    .buttonStyle(.plain)
                    .help("移除该扫描目录")
                }
                .foregroundColor(OB.ink2)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.surfaceSubtle))
                .help(root.path)
            }
            Button { model.addRoot() } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                    Text("添加目录").font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(OB.accentInk)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.accentSoft))
            }
            .buttonStyle(.plain)
            Spacer()
            if let summary = model.activeSummary, summary.cancelled, model.lastCompleteSummary != nil {
                Button { model.showLastComplete.toggle() } label: {
                    Text(model.showLastComplete ? "查看本次部分结果" : "查看上次完整结果")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: 0x3455a2))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 容量条（原型 .capacity）

    private func capacityStrip(_ summary: DiskOverviewSummary) -> some View {
        let volume = summary.volume
        let total = volume?.totalBytes ?? 0
        let available = volume?.availableBytes ?? 0
        let scanned = summary.scannedAllocatedBytes
        let trashed = model.trashedAllocatedBytes
        let accounted = available.addingReportingOverflow(scanned).overflow ? total : (available + scanned)
        let rawUnscanned = total > accounted ? total - accounted : 0
        let unscanned = rawUnscanned > trashed ? rawUnscanned - trashed : 0
        let segments: [(String, UInt64, Color)] = [
            ("已扫描实占", scanned, Color(hex: 0x5775cf)),
            ("未计入扫描", unscanned, Color(hex: 0xa4b5db)),
            ("本次移入废纸篓", trashed, Color(hex: 0xe8bf57)),
            ("可用", available, Color(hex: 0xdce4ef))
        ].filter { $0.1 > 0 }
        return HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text("磁盘可用空间")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(gigabytes(available))
                        .font(.system(size: 22, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("/ \(gigabytes(total))")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink3)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 7) {
                GeometryReader { geometry in
                    let sum = max(1, segments.reduce(UInt64(0)) { $0 &+ $1.1 })
                    let spacingTotal = CGFloat(max(0, segments.count - 1)) * 2
                    let usableWidth = max(0, geometry.size.width - spacingTotal)
                    HStack(spacing: 2) {
                        ForEach(segments.indices, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(segments[index].2)
                                .frame(width: max(2, usableWidth * CGFloat(segments[index].1) / CGFloat(sum)))
                        }
                    }
                }
                .frame(height: 12)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                HStack(spacing: 14) {
                    ForEach(segments.indices, id: \.self) { index in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(segments[index].2).frame(width: 8, height: 8)
                            Text(segments[index].0).foregroundColor(OB.ink3)
                            Text(obBytes(segments[index].1)).fontWeight(.semibold).foregroundColor(OB.ink)
                        }
                        .font(.system(size: 10.5))
                    }
                }
                HStack(spacing: 14) {
                    HStack(spacing: 4) {
                        Text("预计可释放").foregroundColor(OB.ink3)
                        Text(obBytes(summary.verifiedReclaimableBytes))
                            .fontWeight(.semibold).foregroundColor(OB.green)
                        Text("· 已核实独占").foregroundColor(OB.ink3)
                    }
                    HStack(spacing: 4) {
                        Text("共享 / 未知块").foregroundColor(OB.ink3)
                        Text(obBytes(summary.sharedOrUnknownBytes)).fontWeight(.semibold).foregroundColor(OB.ink)
                    }
                }
                .font(.system(size: 10.5))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(OB.surfaceSubtle))
    }

    private func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    // MARK: 待清理建议卡片（总览直达勾选 + 确认）

    @ViewBuilder
    private var cleanupSummaryCard: some View {
        let eligible = model.eligibleCandidates
        if !eligible.isEmpty {
            let preview = Array(eligible.prefix(4))
            let selectedCount = model.selectedCandidates.count
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "checklist")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(OB.brandYellow)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text("待清理建议")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(OB.ink)
                            OBBadge(text: "\(eligible.count) 项可清理", tone: .warn)
                            if selectedCount > 0 {
                                Text("已选 \(selectedCount) 项 · 预计可释放 \(obBytes(model.selectedEstimatedBytes))")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundColor(OB.green)
                            } else {
                                Text("勾选下方条目后即可确认清理")
                                    .font(.system(size: 11))
                                    .foregroundColor(OB.ink3)
                            }
                        }
                        Text("所有勾选仅移入废纸篓并记入清理账本，可按项核对后再确认执行。")
                            .font(.system(size: 10.5))
                            .foregroundColor(OB.ink3)
                    }
                    Spacer(minLength: 8)
                    Button { model.page = .development } label: {
                        HStack(spacing: 3) {
                            Text("全部产物（\(model.candidates.count)）")
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(OB.ink2)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.contentBg))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    if selectedCount > 0 {
                        OBButton(title: "确认清理（\(selectedCount)）", style: .primary, icon: .trash) {
                            model.showReview = true
                        }
                    }
                }

                VStack(spacing: 0) {
                    ForEach(Array(preview.enumerated()), id: \.element.id) { idx, candidate in
                        quickCandidateRow(candidate, isLast: idx == preview.count - 1)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(OB.contentBg))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))

                if eligible.count > preview.count {
                    HStack {
                        Button { model.showReview = true } label: {
                            Text("还有 \(eligible.count - preview.count) 项待清理内容 · 打开完整清单勾选 ›")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(OB.accentInk)
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button { model.page = .development } label: {
                            Text("按 Git 仓库查看证据链 ›")
                                .font(.system(size: 11))
                                .foregroundColor(OB.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(OB.surfaceSubtle))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
        } else if !model.scanning {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 13))
                    .foregroundColor(OB.green)
                Text(model.candidates.isEmpty
                     ? "当前扫描范围内未发现可安全清理的开发产物（如 node_modules / DerivedData / .build / target / Homebrew 缓存）。"
                     : "已识别 \(model.candidates.count) 项产物，均处于受保护或工具自管理状态，暂不建议直接移入废纸篓。")
                    .font(.system(size: 11.5))
                    .foregroundColor(OB.ink2)
                Spacer()
                if !model.candidates.isEmpty {
                    Button { model.page = .development } label: {
                        Text("查看受保护原因 ›")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(OB.accentInk)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(OB.surfaceSubtle))
        }
    }

    private func quickCandidateRow(_ candidate: CleanupCandidate, isLast: Bool) -> some View {
        let checked = model.selection.contains(candidate.id)
        let shortPath = candidate.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return HStack(spacing: 10) {
            DiskCheckButton(checked: checked, enabled: true) {
                model.toggleSelection(candidate.id)
            }
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(candidateDisplayName(candidate))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(OB.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(candidate.ecosystem.label) · \(candidate.worktreeLabel ?? "工具缓存")")
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(shortPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(OB.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            OBBadge(text: candidate.disposal.badgeText, tone: candidate.disposal.badgeTone)
            OBBadge(text: candidate.rebuildCost.label,
                    tone: candidate.rebuildCost == .localRebuildable ? .good : .warn)
            Text(obBytes(candidate.reclaimablePrivateBytes ?? candidate.allocatedBytes))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor((candidate.reclaimablePrivateBytes ?? 0) > 0 ? OB.green : OB.ink)
                .frame(minWidth: 72, alignment: .trailing)
            Button { obRevealInFinder(candidate.url) } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11.5))
                    .foregroundColor(OB.ink3)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("在访达中显示：\(shortPath)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            if !isLast { Rectangle().fill(OB.hairline).frame(height: 0.5) }
        }
    }

    // MARK: 主区 + 侧栏

    private func split(_ summary: DiskOverviewSummary) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("目录占用").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    measureSwitcher
                }
                mapTools(summary)
                treemapArea(summary)
                HStack(spacing: 4) {
                    Image(systemName: "info.circle").font(.system(size: 10))
                    Text("矩形面积随口径切换 · 点类别下钻 · 点项目查看核算依据")
                        .font(.system(size: 10.5))
                }
                .foregroundColor(OB.ink3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DiskSidePanel {
                sidebar(summary)
            }
        }
    }

    private var measureSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(DiskCleanupModel.OverviewMeasure.allCases, id: \.self) { mode in
                Button { measure = mode } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 10.5, weight: measure == mode ? .semibold : .regular))
                        .foregroundColor(measure == mode ? OB.ink : OB.ink2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(measure == mode ? OB.segActiveSurface : Color.clear)
                                .shadow(color: measure == mode ? .black.opacity(0.08) : .clear, radius: 1.5, x: 0, y: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(OB.surfaceHover))
    }

    private func mapTools(_ summary: DiskOverviewSummary) -> some View {
        HStack(spacing: 5) {
            Button { drillPath = []; selectedPath = nil } label: {
                Text("扫描范围")
                    .font(.system(size: 11, weight: drillPath.isEmpty ? .semibold : .regular))
                    .foregroundColor(drillPath.isEmpty ? OB.ink : Color(hex: 0x3455a2))
            }
            .buttonStyle(.plain)
            .disabled(drillPath.isEmpty)
            ForEach(drillPath.indices, id: \.self) { index in
                Text("›").font(.system(size: 10)).foregroundColor(OB.ink3)
                Button {
                    drillPath = Array(drillPath.prefix(index + 1))
                    selectedPath = nil
                } label: {
                    Text(URL(fileURLWithPath: drillPath[index]).lastPathComponent)
                        .font(.system(size: 11, weight: index == drillPath.count - 1 ? .semibold : .regular))
                        .foregroundColor(index == drillPath.count - 1 ? OB.ink : Color(hex: 0x3455a2))
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .disabled(index == drillPath.count - 1)
            }
            Spacer()
            Button {
                largeOnly.toggle()
                selectedPath = nil
                if largeOnly { drillPath = [] }
            } label: {
                Text(largeOnly ? "显示全部" : "筛选大文件")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color(hex: 0x3455a2))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func treemapArea(_ summary: DiskOverviewSummary) -> some View {
        ZStack {
            TreemapView(groups: treemapGroups(summary),
                        selectedID: selectedPath,
                        onSelectGroup: { id in
                            if largeOnly {
                                selectedPath = id
                            } else {
                                drillPath.append(id)
                                selectedPath = nil
                            }
                        },
                        onSelectTile: { id in selectedPath = id })
                .frame(height: 300)
            if model.scanning {
                DiskScanningStageView(live: model.scanLive, compact: true) { model.cancelScan() }
                    .background(OB.contentBg.opacity(0.94))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    // MARK: 树图数据（直接使用模型缓存索引，O(1) 查表，避免交互重绘卡顿）

    private func value(of node: OverviewNode) -> UInt64 {
        switch measure {
        case .allocated: return node.allocatedBytes
        case .reclaimable: return node.exclusiveBytes
        case .shared: return node.sharedOrUnknownBytes
        }
    }

    private func value(of file: LargeFile) -> UInt64 {
        switch measure {
        case .allocated: return file.allocatedBytes
        case .reclaimable: return file.exclusiveBytes
        case .shared: return file.allocatedBytes > file.exclusiveBytes ? file.allocatedBytes - file.exclusiveBytes : 0
        }
    }

    private func treemapGroups(_ summary: DiskOverviewSummary) -> [TreemapGroup] {
        let index = model.overviewNodeIndex
        if largeOnly {
            return summary.largeFiles.prefix(24).compactMap { file in
                let v = value(of: file)
                guard v > 0 else { return nil }
                return TreemapGroup(id: file.id, name: file.url.lastPathComponent, total: v, tiles: [])
            }
        }
        let level: [OverviewNode]
        if let current = drillPath.last.flatMap({ index[$0] }) {
            level = current.sortedChildren
        } else {
            level = summary.rootNodes.sorted { $0.allocatedBytes > $1.allocatedBytes }
        }
        return level.prefix(12).map { node in
            TreemapGroup(id: node.path, name: node.name, total: value(of: node),
                         tiles: node.sortedChildren.prefix(8).enumerated().map { offset, child in
                             TreemapTile(id: child.path, name: child.name, value: value(of: child), scheme: offset)
                         })
        }
    }

    // MARK: 侧栏

    @ViewBuilder
    private func sidebar(_ summary: DiskOverviewSummary) -> some View {
        if let path = selectedPath, let node = model.overviewNodeIndex[path] {
            selectedDetail(node, summary: summary)
        } else if let path = selectedPath, let file = summary.largeFiles.first(where: { $0.id == path }) {
            let shared = file.allocatedBytes > file.exclusiveBytes ? file.allocatedBytes - file.exclusiveBytes : 0
            selectedDetail(
                OverviewNode(id: file.id, name: file.url.lastPathComponent, path: file.url.path, isDirectory: false,
                             allocatedBytes: file.allocatedBytes, exclusiveBytes: file.exclusiveBytes,
                             sharedOrUnknownBytes: shared, children: []),
                summary: summary
            )
        } else if largeOnly {
            VStack(alignment: .leading, spacing: 6) {
                Text("大文件排行").font(.system(size: 15, weight: .semibold))
                Text("\(summary.largeFiles.count) 项 · \(obBytes(OverviewBuilder.largeFileThreshold)) 及以上")
                    .font(.system(size: 11)).foregroundColor(OB.ink3)
                ForEach(summary.largeFiles.prefix(12)) { file in
                    Button { selectedPath = file.id } label: {
                        HStack {
                            Text(file.url.lastPathComponent)
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(obBytes(file.allocatedBytes))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(OB.ink2)
                            Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(OB.ink3)
                        }
                        .padding(.vertical, 5)
                        .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            apfsPanel(summary)
        }
    }

    private func selectedDetail(_ node: OverviewNode, summary: DiskOverviewSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(node.name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Spacer()
                Button("返回") { selectedPath = nil }
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundColor(Color(hex: 0x3455a2))
            }
            DiskPathText(path: node.path)
            VStack(spacing: 0) {
                MetricRow(label: "磁盘实占", value: obBytes(node.allocatedBytes))
                MetricRow(label: "预计可释放 · 已核实独占", value: obBytes(node.exclusiveBytes), good: node.exclusiveBytes > 0)
                MetricRow(label: "共享 / 未知块", value: obBytes(node.sharedOrUnknownBytes))
            }
            DiskPanel {
                HStack {
                    Text("核算依据").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    OBBadge(text: node.isDirectory ? "目录聚合" : "单文件", tone: .blue)
                }
                Text(node.isDirectory
                     ? "目录值为后代文件合计；独占与共享/未知分列，不重复计入硬链接。"
                     : "已核实独占 \(obBytes(node.exclusiveBytes))；其余为共享或未知块。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                OBButton(title: "在访达中显示", style: .secondary, icon: .folder) {
                    obRevealInFinder(URL(fileURLWithPath: node.path))
                }
                if node.isDirectory && !node.children.isEmpty {
                    OBButton(title: "下钻", style: .secondary, icon: .chevronRight) {
                        if !drillPath.contains(node.path) { drillPath.append(node.path) }
                        selectedPath = nil
                        largeOnly = false
                    }
                }
            }
        }
    }

    private func apfsPanel(_ summary: DiskOverviewSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary.volume?.isAPFS == true ? "APFS 核算" : "卷核算")
                .font(.system(size: 15, weight: .semibold))
            VStack(spacing: 0) {
                MetricRow(label: "已扫描实占", value: obBytes(summary.scannedAllocatedBytes))
                MetricRow(label: "预计可释放 · 已核实独占", value: obBytes(summary.verifiedReclaimableBytes), good: summary.verifiedReclaimableBytes > 0)
                MetricRow(label: "共享 / 未知块", value: obBytes(summary.sharedOrUnknownBytes))
            }
            Text("预计释放按已核实独占字节计，需清空废纸篓。共享块与未知占用单列。")
                .font(.system(size: 11))
                .foregroundColor(OB.ink3)
                .fixedSize(horizontal: false, vertical: true)
            if !summary.complete && !summary.cancelled {
                OBBadge(text: "\(summary.issues.count) 项范围受限", tone: .warn)
            }
            let samples = model.overviewTopSamples
            if !samples.isEmpty {
                DiskPanel {
                    Text("占用样例").font(.system(size: 12.5, weight: .semibold))
                    ForEach(samples) { node in
                        Button { selectedPath = node.path } label: {
                            HStack {
                                Text(node.name)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(obBytes(node.allocatedBytes))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(OB.ink2)
                                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(OB.ink3)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if summary.volume?.isAPFS == true {
                HStack(spacing: 6) {
                    OBButton(title: "APFS 本地快照", style: .secondary, icon: .storage) {
                        showSnapshots = true
                    }
                    Text("只读 · 系统更新快照保留")
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink3)
                }
            }
        }
    }
}

// MARK: - APFS 快照只读诊断（原型 showSnapshots）

struct SnapshotSheet: View {
    let volume: VolumeInfo
    @Environment(\.dismiss) private var dismiss
    @State private var diagnostic: SnapshotDiagnostic?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("APFS 本地快照").font(.system(size: 17, weight: .semibold))
            Text("只读诊断 · \(volume.name) 卷")
                .font(.system(size: 12)).foregroundColor(OB.ink2)
            if let diagnostic {
                if diagnostic.entries.isEmpty {
                    DiskPanel {
                        Text(diagnostic.status)
                            .font(.system(size: 12))
                            .foregroundColor(OB.ink2)
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(diagnostic.entries, id: \.name) { entry in
                            HStack {
                                Text(entry.name)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                OBBadge(text: entry.kind,
                                        tone: entry.kind == "系统更新" ? .warn : (entry.kind == "Time Machine" ? .blue : .neutral))
                            }
                            .padding(.vertical, 6)
                            .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
                        }
                    }
                    Text(diagnostic.status)
                        .font(.system(size: 11)).foregroundColor(OB.ink3)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在查询快照…").font(.system(size: 12)).foregroundColor(OB.ink2)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 20)
            }
            DiskPanel {
                Text("容量口径").font(.system(size: 12.5, weight: .semibold))
                Text("快照可能继续引用已删除文件的块。快照大小与系统可清除空间均保持独立口径。")
                    .font(.system(size: 11)).foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                OBButton(title: "关闭", style: .ghost) {
                    dismiss()
                }
                Spacer()
                OBButton(title: "打开磁盘工具", style: .secondary) {
                    obOpenApp(atPath: "/System/Applications/Utilities/Disk Utility.app")
                }
                OBButton(title: "打开 Time Machine", style: .primary) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            let volumeURL = volume.url
            let result = await Task.detached(priority: .utility) {
                SnapshotDiagnostic.inspect(volume: volumeURL)
            }.value
            diagnostic = result
        }
    }
}
