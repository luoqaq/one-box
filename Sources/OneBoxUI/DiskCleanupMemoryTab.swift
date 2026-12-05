import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 内存（原型：进程矩形图 + 右侧快照面板）

struct MemoryTab: View {
    @ObservedObject var model: DiskCleanupModel
    @State private var selectedProcess: Int?

    private var topProcesses: [MemoryProcess] {
        Array((model.memory?.processes ?? []).sorted { $0.residentBytes > $1.residentBytes }.prefix(12))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("进程内存占用").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("进程合计 \(obBytes(topProcesses.reduce(0) { $0 &+ $1.residentBytes }))")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                }
                if topProcesses.isEmpty {
                    DiskEmptyState(icon: "memorychip", title: "无法读取进程列表",
                                   message: "进程列表与系统总量独立；读不到的进程不虚构。")
                } else {
                    TreemapView(groups: [TreemapGroup(id: "processes", name: "进程", total: topProcesses.reduce(0) { $0 &+ $1.residentBytes },
                                                      tiles: topProcesses.map {
                                                          let shortName = URL(fileURLWithPath: $0.name).lastPathComponent
                                                          return TreemapTile(id: String($0.pid), name: shortName.isEmpty ? $0.name : shortName, value: $0.residentBytes, scheme: 0)
                                                      })],
                                selectedID: selectedProcess.map(String.init),
                                onSelectGroup: { _ in },
                                onSelectTile: { id in selectedProcess = Int(id) })
                        .frame(minHeight: 260)
                        .frame(maxHeight: 340)
                    Label("面积代表进程常驻内存 · 点击图块查看进程", systemImage: "info.circle")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            sidePanel
                .frame(width: 300)
        }
        .onAppear {
            if model.memory == nil { model.refreshDiagnostics() }
        }
    }

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("内存快照").font(.system(size: 14, weight: .semibold))
                Spacer()
                if let sampled = model.memory?.sampledAt {
                    Text(sampled.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 10))
                        .foregroundColor(OB.ink3)
                }
            }
            if let memory = model.memory {
                HStack(spacing: 6) {
                    OBBadge(text: memory.pressure ?? "压力未知", tone: memory.pressure == nil ? .neutral : .good)
                    Text("交换用量 \(memory.swapUsedBytes.map(obBytes) ?? "未知")")
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink2)
                }
                Text(obBytes(memory.usedBytes))
                    .font(.system(size: 26, weight: .semibold))
                Text("已用内存 / \(obBytes(memory.totalBytes))")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                let approxFree = memory.totalBytes > memory.usedBytes ? memory.totalBytes - memory.usedBytes : 0
                MetricRow(label: "已用内存", value: obBytes(memory.usedBytes))
                MetricRow(label: "可用（近似）", value: obBytes(approxFree))
                MetricRow(label: "交换用量", value: memory.swapUsedBytes.map(obBytes) ?? "未知")
                MetricRow(label: "可读取进程", value: memory.processesAvailable ? "\(memory.processes.count) 个" : "不可用")
                if let selectedProcess, let process = memory.processes.first(where: { $0.pid == selectedProcess }) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(process.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            Spacer()
                            Text(obBytes(process.residentBytes)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        }
                        Text("PID \(process.pid)")
                            .font(.system(size: 10))
                            .foregroundColor(OB.ink3)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
                }
            } else {
                Text("无法获取内存采样").font(.system(size: 12)).foregroundColor(OB.ink2)
            }
            OBButton(title: "打开活动监视器", style: .secondary, icon: .storage) {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }
            OBButton(title: "刷新采样", style: .secondary, icon: .refresh) { model.refreshDiagnostics() }
            Text("进程内存为常驻集采样，与系统总量口径独立。")
                .font(.system(size: 10))
                .foregroundColor(OB.ink3)
        }
    }
}
