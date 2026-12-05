import SwiftUI
import DiskCleanup
import ToolLauncherUI

// MARK: - 开发产物（原型 devView：仓库聚合 + 产物表 + 证据链侧栏）

struct DevProductsTab: View {
    @ObservedObject var model: DiskCleanupModel

    enum Filter: Hashable {
        case all
        case repository(String)
        case toolCache
    }

    @State private var filter: Filter = .all
    @State private var selectedID: UUID?
    @State private var recoveryRequest: RecoveryCommandRequest?

    private var cacheCandidates: [CleanupCandidate] {
        model.candidates.filter { $0.repositoryGroup == nil }
    }

    private var filtered: [CleanupCandidate] {
        switch filter {
        case .all: return model.candidates
        case .repository(let id): return model.candidates.filter { $0.repositoryGroup == id }
        case .toolCache: return cacheCandidates
        }
    }

    var body: some View {
        if model.candidates.isEmpty {
            if model.scanning {
                DiskScanningStageView(live: model.scanLive) { model.cancelScan() }
            } else {
                DiskEmptyState(icon: "arrow.triangle.branch",
                               title: "暂无开发产物建议",
                               message: "先执行「一键梳理」，会按 Git 仓库聚合主目录与 worktree 的构建产物。")
            }
        } else {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    header
                    repoStrip
                    productTable
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                DiskSidePanel {
                    sidebar
                }
            }
            .sheet(item: $recoveryRequest) { request in
                RecoveryCommandSheet(request: request) { recoveryRequest = nil }
            }
        }
    }

    private var header: some View {
        let selectedCount = model.selectedCandidates.count
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("开发产物")
                    .font(.system(size: 15, weight: .semibold))
                Text("\(model.repositories.count) 个仓库 · \(model.candidates.count) 项产物 · 重建成本已标注")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
            }
            Spacer()
            if filter != .all {
                Button { filter = .all } label: {
                    Text("展示全部产物")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: 0x3455a2))
                }
                .buttonStyle(.plain)
            }
            if selectedCount > 0 {
                HStack(spacing: 8) {
                    Text("已选 \(selectedCount) 项 · 预计 \(obBytes(model.selectedEstimatedBytes))")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(OB.green)
                    Button("清空") { model.clearSelection() }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(OB.ink2)
                        .buttonStyle(.plain)
                    OBButton(title: "确认清理（\(selectedCount)）", style: .primary, icon: .trash) {
                        model.showReview = true
                    }
                }
            }
        }
    }

    // MARK: 仓库筛选条（原型 .repo-strip）

    private var repoStrip: some View {
        HStack(spacing: 0) {
            stripButton(title: "全部", note: "\(model.candidates.count) 项", active: filter == .all) {
                filter = .all
            }
            ForEach(model.repositories) { repo in
                stripButton(title: repo.name,
                            note: repoNote(repo),
                            active: filter == .repository(repo.id),
                            locked: model.protectedRepositories.contains(repo.id)) {
                    filter = .repository(repo.id)
                    selectedID = nil
                }
            }
            if !cacheCandidates.isEmpty {
                stripButton(title: "工具缓存", note: "\(cacheCandidates.count) 项", active: filter == .toolCache) {
                    filter = .toolCache
                    selectedID = nil
                }
            }
            Spacer(minLength: 0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
    }

    private func repoNote(_ repo: RepositoryGroup) -> String {
        let trees = repo.worktrees.count
        return trees > 1 ? "主目录 + \(trees - 1) 个 worktree" : "主目录"
    }

    private func stripButton(title: String, note: String, active: Bool, locked: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8))
                            .foregroundColor(OB.ink3)
                    }
                }
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.ink3)
                    .lineLimit(1)
            }
            .foregroundColor(active ? OB.accentInk : OB.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? OB.accentSoft : OB.surfaceSubtle)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 产物表

    private static let columns: [(String, CGFloat, Alignment)] = [
        ("产物 / 生态", 0, .leading),
        ("归属", 96, .leading),
        ("磁盘实占", 74, .trailing),
        ("预计可释放", 80, .trailing),
        ("处置 · 重建成本", 118, .leading)
    ]

    private var productTable: some View {
        VStack(spacing: 0) {
            DiskTableHeader(columns: Self.columns)
            if filtered.isEmpty {
                Text("这个范围没有待处理的产物。")
                    .font(.system(size: 12))
                    .foregroundColor(OB.ink3)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ForEach(filtered) { candidate in
                    productRow(candidate)
                }
            }
        }
    }

    private func productRow(_ candidate: CleanupCandidate) -> some View {
        let eligible = model.eligibleCandidateIDs.contains(candidate.id)
        let selected = model.selection.contains(candidate.id)
        return HStack(spacing: 10) {
            DiskCheckButton(checked: selected, enabled: eligible) {
                model.toggleSelection(candidate.id)
            }
            Button { selectedID = candidate.id } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidateDisplayName(candidate))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(candidate.ecosystem.label)
                            .font(.system(size: 10.5))
                            .foregroundColor(OB.ink3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(candidate.worktreeLabel ?? "工具缓存")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink2)
                        .lineLimit(1)
                        .frame(width: 96, alignment: .leading)
                    Text(obBytes(candidate.allocatedBytes))
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(width: 74, alignment: .trailing)
                    Text(obBytes(candidate.reclaimablePrivateBytes))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor((candidate.reclaimablePrivateBytes ?? 0) > 0 ? OB.green : OB.ink2)
                        .frame(width: 80, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 2) {
                        OBBadge(text: model.isRepositoryProtected(candidate) ? "已保护" : candidate.disposal.badgeText,
                                tone: model.isRepositoryProtected(candidate) ? .neutral : candidate.disposal.badgeTone)
                        Text(candidate.rebuildCost.label)
                            .font(.system(size: 10))
                            .foregroundColor(OB.ink3)
                    }
                    .frame(width: 118, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(selectedID == candidate.id ? OB.accentSoft : Color.clear)
        .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
    }

    // MARK: 侧栏

    @ViewBuilder
    private var sidebar: some View {
        if let id = selectedID, let candidate = model.candidates.first(where: { $0.id == id }) {
            candidateDetail(candidate)
        } else {
            comparisonPanel
        }
    }

    private func candidateDetail(_ candidate: CleanupCandidate) -> some View {
        let eligible = model.eligibleCandidateIDs.contains(candidate.id)
        let picked = model.selection.contains(candidate.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(candidate.url.lastPathComponent)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                Spacer()
                Button("返回") { selectedID = nil }
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundColor(Color(hex: 0x3455a2))
            }
            DiskPathText(path: candidate.url.path)
            VStack(spacing: 0) {
                MetricRow(label: "磁盘实占", value: obBytes(candidate.allocatedBytes))
                MetricRow(label: "预计可释放 · 已核实独占", value: obBytes(candidate.reclaimablePrivateBytes),
                          good: (candidate.reclaimablePrivateBytes ?? 0) > 0)
                MetricRow(label: "共享 / 未知块", value: obBytes(candidate.sharedOrUnknownBytes))
                MetricRow(label: "重建成本", value: candidate.rebuildCost.label)
            }
            DiskPanel {
                HStack {
                    Text("规则证据链").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    OBBadge(text: model.isRepositoryProtected(candidate) ? "已保护" : candidate.disposal.badgeText,
                            tone: model.isRepositoryProtected(candidate) ? .neutral : candidate.disposal.badgeTone)
                }
                ForEach(candidate.reasons, id: \.self) { reason in
                    HStack(alignment: .top, spacing: 5) {
                        Text("·").foregroundColor(OB.ink3)
                        Text(reason)
                            .font(.system(size: 11))
                            .foregroundColor(reason.hasPrefix("保护：") ? Color(hex: 0x785813) : OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("规则 \(candidate.ruleID) · v\(candidate.ruleVersion)")
                    .font(.system(size: 10))
                    .foregroundColor(OB.ink3)
            }
            VStack(spacing: 6) {
                if eligible {
                    OBButton(title: picked ? "移出清理清单" : "加入清理清单",
                             style: picked ? .secondary : .primary,
                             icon: picked ? .minus : .plus) {
                        if picked { model.selection.remove(candidate.id) } else { model.selection.insert(candidate.id) }
                    }
                }
                HStack(spacing: 6) {
                    OBButton(title: "在访达中显示", style: .secondary, icon: .folder) {
                        obRevealInFinder(candidate.url)
                    }
                    if let command = candidate.recoveryCommand {
                        OBButton(title: "恢复命令", style: .secondary, icon: .copy) {
                            recoveryRequest = RecoveryCommandRequest(title: "\(candidate.ecosystem.label) · \(candidate.url.lastPathComponent)",
                                                                     command: command)
                        }
                    }
                }
            }
        }
    }

    private var comparisonPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("同名目录对照").font(.system(size: 15, weight: .semibold))
            Text("工作树各自核对占用、Git 状态和运行状态。")
                .font(.system(size: 11)).foregroundColor(OB.ink3)
            if model.repositories.isEmpty {
                Text("本次梳理未发现 Git 仓库产物。")
                    .font(.system(size: 11.5)).foregroundColor(OB.ink3)
            }
            ForEach(model.repositories) { repo in
                DiskPanel {
                    HStack {
                        Text(repo.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Spacer()
                        protectionToggle(repo)
                    }
                    ForEach(repo.worktrees) { tree in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(tree.label)
                                    .font(.system(size: 11.5, weight: .semibold))
                                if tree.isMain { OBBadge(text: "主目录", tone: .blue) }
                                if tree.locked { OBBadge(text: "已锁定", tone: .warn) }
                                if !tree.inScope { OBBadge(text: "范围外", tone: .neutral) }
                                Spacer()
                                switch tree.clean {
                                case .some(true): OBBadge(text: "干净", tone: .good)
                                case .some(false): OBBadge(text: "有改动", tone: .warn)
                                case .none: OBBadge(text: "未知", tone: .neutral)
                                }
                            }
                            Text(tree.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundColor(OB.ink3)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.vertical, 4)
                        .overlay(alignment: .bottom) { Divider().overlay(OB.hairline) }
                    }
                }
            }
            if !model.ruleIssues.isEmpty {
                DiskPanel {
                    Text("梳理提示").font(.system(size: 12.5, weight: .semibold))
                    ForEach(model.ruleIssues.prefix(4), id: \.self) { issue in
                        Text(issue)
                            .font(.system(size: 10.5))
                            .foregroundColor(OB.ink3)
                            .lineLimit(2)
                    }
                }
            }
            DiskPanel {
                Text("保护范围").font(.system(size: 12.5, weight: .semibold))
                Text("Git 跟踪文件、发布归档、运行中任务与仍被引用的依赖由清理规则保护。项目保护开关可整体排除某个仓库。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func protectionToggle(_ repo: RepositoryGroup) -> some View {
        let on = model.protectedRepositories.contains(repo.id)
        return Button { model.toggleRepositoryProtection(repo.id) } label: {
            HStack(spacing: 4) {
                Image(systemName: on ? "lock.fill" : "lock.open")
                    .font(.system(size: 9))
                Text(on ? "已保护" : "保护项目")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(on ? Color(hex: 0x6d510e) : OB.ink2)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(on ? Color(hex: 0xfff2ca) : OB.surfaceHover))
        }
        .buttonStyle(.plain)
        .help(on ? "取消保护后，该仓库产物可重新进入清理清单" : "保护后该仓库产物不进入清理清单")
    }
}
