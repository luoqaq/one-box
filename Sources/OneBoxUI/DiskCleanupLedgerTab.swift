import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 清理账本（原型：双总量卡 + 批次条目 + 放回/恢复命令）

struct LedgerTab: View {
    @ObservedObject var model: DiskCleanupModel
    @State private var activeBatch: UUID?
    @State private var selectedEntry: UUID?
    @State private var recoveryEntry: LedgerEntry?

    private var batch: LedgerBatch? {
        if let activeBatch, let found = model.batches.first(where: { $0.id == activeBatch }) { return found }
        return model.batches.last
    }

    var body: some View {
        Group {
            if let batch {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        header(batch)
                        totals(batch)
                        entriesTable(batch)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    sidePanel(batch)
                        .frame(width: 300)
                }
            } else {
                DiskEmptyState(icon: "clock.arrow.circlepath", title: "还没有清理记录",
                               message: "确认一次清理后，会在这里显示占用变化与恢复入口。")
            }
        }
        .sheet(item: $recoveryEntry) { entry in
            if let recovery = entry.recoveryCommand {
                LedgerRecoverySheet(entry: entry, recovery: recovery)
            }
        }
    }

    private func header(_ batch: LedgerBatch) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("清理结果").font(.system(size: 15, weight: .semibold))
                Text("\(batch.entries.count) 项已处理 · \(restoredCount(batch)) 项已放回")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
            }
            Spacer()
            if model.batches.count > 1 {
                Picker("批次", selection: Binding(
                    get: { batch.id },
                    set: { activeBatch = $0; selectedEntry = nil }
                )) {
                    ForEach(model.batches.sorted { $0.timestamp > $1.timestamp }) { item in
                        Text(item.timestamp.formatted(date: .abbreviated, time: .shortened)).tag(item.id)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
            } else {
                OBBadge(text: "同卷移动", tone: .good)
            }
        }
    }

    private func restoredCount(_ batch: LedgerBatch) -> Int {
        batch.entries.filter { if case .restored = $0.status { return true }; return false }.count
    }

    private func totals(_ batch: LedgerBatch) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已移入废纸篓 · 估算实占").font(.system(size: 11)).foregroundColor(OB.ink2)
                Text(obBytes(batch.estimatedAllocatedBytes))
                    .font(.system(size: 24, weight: .semibold))
                Text("仍在废纸篓 \(obBytes(remainingInTrash(batch)))")
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.ink3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider().frame(height: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text("观测到的磁盘可用空间变化").font(.system(size: 11)).foregroundColor(OB.ink2)
                Text(observedDelta(batch))
                    .font(.system(size: 24, weight: .semibold))
                Text("同卷移动只改变文件位置 · 本批次完成时的读数")
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.ink3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14)
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(OB.surfaceSubtle))
    }

    private func remainingInTrash(_ batch: LedgerBatch) -> UInt64 {
        batch.entries.reduce(0) { total, entry in
            if case .trashed = entry.status { return total &+ entry.allocatedBytes }
            return total
        }
    }

    private func observedDelta(_ batch: LedgerBatch) -> String {
        guard let before = batch.freeBytesBefore, let after = batch.freeBytesAfter else { return "未知" }
        if after >= before { return "+\(obBytes(after - before))" }
        return "-\(obBytes(before - after))"
    }

    private func entriesTable(_ batch: LedgerBatch) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("项目 / 原位置").frame(maxWidth: .infinity, alignment: .leading)
                Text("状态").frame(width: 92, alignment: .leading)
                Text("恢复操作").frame(width: 168, alignment: .leading)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(OB.ink2)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(OB.surfaceSubtle)
            ForEach(batch.entries) { entry in
                entryRow(batch, entry)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
    }

    private func entryRow(_ batch: LedgerBatch, _ entry: LedgerEntry) -> some View {
        HStack(spacing: 0) {
            Button { selectedEntry = entry.id } label: {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(URL(fileURLWithPath: entry.originalPath).lastPathComponent)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Text(entry.originalPath)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(OB.ink3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    statusBadge(entry)
                        .frame(width: 92, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(selectedEntry == entry.id ? OB.accentSoft : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: 6) {
                if case .trashed = entry.status {
                    Button("放回原位") { model.restore(batchID: batch.id, entry: entry) }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundColor(OB.accentInk)
                }
                if entry.recoveryCommand != nil {
                    Button("恢复命令") { recoveryEntry = entry }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundColor(Color(hex: 0x3455a2))
                }
            }
            .frame(width: 168, alignment: .leading)
            .padding(.trailing, 8)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
    }

    @ViewBuilder
    private func statusBadge(_ entry: LedgerEntry) -> some View {
        switch entry.status {
        case .trashed:
            VStack(alignment: .leading, spacing: 1) {
                OBBadge(text: "在废纸篓", tone: .neutral)
                Text(obBytes(entry.allocatedBytes)).font(.system(size: 9.5)).foregroundColor(OB.ink3)
            }
        case .restored(let path):
            VStack(alignment: .leading, spacing: 1) {
                OBBadge(text: "已放回", tone: .good)
                Text(path == entry.originalPath ? "已放回原位" : "已恢复为副本")
                    .font(.system(size: 9.5)).foregroundColor(OB.green)
            }
        case .skipped(let reason):
            VStack(alignment: .leading, spacing: 1) {
                OBBadge(text: "已跳过", tone: .warn)
                Text(reason).font(.system(size: 9.5)).foregroundColor(OB.ink3).lineLimit(2)
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 1) {
                OBBadge(text: "失败", tone: .warn)
                Text(reason).font(.system(size: 9.5)).foregroundColor(OB.ink3).lineLimit(2)
            }
        case .needsVerification(let reason):
            VStack(alignment: .leading, spacing: 1) {
                OBBadge(text: "待核对", tone: .warn)
                Text(reason).font(.system(size: 9.5)).foregroundColor(OB.ink3).lineLimit(2)
            }
        case .pendingIntent:
            OBBadge(text: "处理中", tone: .blue)
        }
    }

    @ViewBuilder
    private func sidePanel(_ batch: LedgerBatch) -> some View {
        if let selectedEntry, let entry = batch.entries.first(where: { $0.id == selectedEntry }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(URL(fileURLWithPath: entry.originalPath).lastPathComponent)
                        .font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Spacer()
                    Button("返回") { self.selectedEntry = nil }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundColor(Color(hex: 0x3455a2))
                }
                Text(entry.originalPath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(OB.ink2)
                    .textSelection(.enabled)
                MetricRow(label: "批次时间", value: batch.timestamp.formatted(date: .abbreviated, time: .shortened))
                MetricRow(label: "规则", value: "\(entry.ruleID) v\(entry.ruleVersion)")
                MetricRow(label: "预计可释放", value: obBytes(entry.reclaimablePrivateBytes), good: true)
                if case .restored(let path) = entry.status {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("恢复位置").font(.system(size: 12, weight: .semibold))
                        Text(path).font(.system(size: 10.5, design: .monospaced)).foregroundColor(OB.ink2).textSelection(.enabled)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("批次记录").font(.system(size: 14, weight: .semibold))
                MetricRow(label: "卷", value: batch.volumePath)
                MetricRow(label: "移动前可用", value: obBytes(batch.freeBytesBefore))
                MetricRow(label: "移动后可用", value: obBytes(batch.freeBytesAfter))
                MetricRow(label: "估算可释放", value: obBytes(batch.estimatedReclaimableBytes), good: true)
                Text("同卷移动只改变文件位置。容量差是观测值，已移入废纸篓的文件仍占空间；清空废纸篓后才真正释放。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("放回规则").font(.system(size: 12, weight: .semibold))
                    Text("放回前检查目标路径与文件身份。遇到同名项目，可确认后恢复为副本。")
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink2)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
            }
        }
    }
}

// MARK: - 账本恢复命令弹窗

private struct LedgerRecoverySheet: View {
    let entry: LedgerEntry
    let recovery: RecoveryCommand
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("恢复命令").font(.system(size: 17, weight: .semibold))
            Text(recovery.precondition)
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
            VStack(alignment: .leading, spacing: 4) {
                Text("工作目录").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(recovery.workingDirectory)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
            VStack(alignment: .leading, spacing: 4) {
                Text("执行步骤").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(recovery.shellText)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
            HStack {
                Text(copied ? "已复制到剪贴板" : "仅复制，不会自动执行。")
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.ink3)
                Spacer()
                OBButton(title: "关闭", style: .secondary) { dismiss() }
                OBButton(title: "复制命令", style: .primary, icon: .copy) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(recovery.shellText, forType: .string)
                    copied = true
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: - 清理确认 Sheet（原型 review：预选仅限低成本证据完整项）

struct CleanupReviewSheet: View {
    @ObservedObject var model: DiskCleanupModel
    @Environment(\.dismiss) private var dismiss

    private var items: [CleanupCandidate] {
        model.eligibleCandidates.sorted { lhs, rhs in
            let lp = lhs.disposal == .batchable
            let rp = rhs.disposal == .batchable
            if lp != rp { return lp }
            return (lhs.reclaimablePrivateBytes ?? lhs.allocatedBytes) > (rhs.reclaimablePrivateBytes ?? rhs.allocatedBytes)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("确认清理清单").font(.system(size: 17, weight: .semibold))
                    Text("仅将下方勾选项移入废纸篓，并记入清理账本供随时恢复；默认仅预选低成本项。")
                        .font(.system(size: 12))
                        .foregroundColor(OB.ink2)
                }
                Spacer()
                Text("\(model.selectedCandidates.count) / \(items.count) 项已选")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(OB.ink2)
            }

            // 快捷勾选控制条
            HStack(spacing: 8) {
                quickToggle("仅选低成本项") { model.selectRecommended() }
                quickToggle("全选可清理") { model.selectAllEligible() }
                quickToggle("全不选") { model.clearSelection() }
                Spacer()
                Text("预计可释放 \(obBytes(model.selectedEstimatedBytes))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(model.selectedEstimatedBytes > 0 ? OB.green : OB.ink3)
            }
            .padding(.top, 12)
            .padding(.bottom, 8)

            Rectangle().fill(OB.hairline).frame(height: 0.5)

            if items.isEmpty {
                DiskEmptyState(icon: "checkmark.seal",
                               title: "暂无可清理项",
                               message: "所有受保护或工具自管理产物不会出现在清理清单中。")
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { candidate in
                            reviewRow(candidate)
                        }
                    }
                }
                .frame(minHeight: 220, maxHeight: 400)
            }

            Rectangle().fill(OB.hairline).frame(height: 0.5)
                .padding(.bottom, 12)

            HStack {
                Text("已选 \(model.selectedCandidates.count) 项 · 预计可释放 \(obBytes(model.selectedEstimatedBytes))（移入废纸篓可恢复）")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                Spacer()
                OBButton(title: "取消", style: .secondary) { dismiss() }
                OBButton(title: model.executing ? "正在移入…" : "移入废纸篓（\(model.selectedCandidates.count)）",
                         style: .primary, icon: .trash) {
                    model.executeCleanup()
                }
                .disabled(model.selectedCandidates.isEmpty || model.executing)
            }
        }
        .padding(20)
        .frame(width: 640)
    }

    private func quickToggle(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(OB.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.surfaceSubtle))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    private func reviewRow(_ candidate: CleanupCandidate) -> some View {
        let picked = model.selection.contains(candidate.id)
        let shortPath = candidate.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return HStack(alignment: .top, spacing: 10) {
            DiskCheckButton(checked: picked, enabled: true) {
                model.toggleSelection(candidate.id)
            }
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(candidateDisplayName(candidate))
                        .font(.system(size: 12.5, weight: .semibold))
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
                if let reason = candidate.reasons.first, !reason.isEmpty {
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    Text(obBytes(candidate.reclaimablePrivateBytes ?? candidate.allocatedBytes))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor((candidate.reclaimablePrivateBytes ?? 0) > 0 ? OB.green : OB.ink)
                    Button { obRevealInFinder(candidate.url) } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .foregroundColor(OB.ink3)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("在访达中显示：\(shortPath)")
                }
                HStack(spacing: 4) {
                    OBBadge(text: candidate.disposal.badgeText, tone: candidate.disposal.badgeTone)
                    OBBadge(text: candidate.rebuildCost.label,
                            tone: candidate.rebuildCost == .localRebuildable ? .good : .warn)
                }
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 4)
        .background(picked ? OB.accentSoft.opacity(0.45) : Color.clear)
        .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
    }
}
