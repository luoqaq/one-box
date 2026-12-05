import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 系统动作（复制 / 访达定位 / 打开系统入口）

func obCopyToPasteboard(_ text: String) {
    let board = NSPasteboard.general
    board.clearContents()
    board.setString(text, forType: .string)
}

func obRevealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}

func obOpenApp(atPath path: String) {
    NSWorkspace.shared.open(URL(fileURLWithPath: path))
}

/// 带符号的容量差（观测值，可为负）。
func obSignedBytes(_ delta: Int64) -> String {
    if delta == 0 { return "0" }
    let text = ByteCountFormatter.string(fromByteCount: abs(delta), countStyle: .file)
    return (delta > 0 ? "+" : "-") + text
}

// MARK: - 侧栏容器（原型 .side：左分隔线 + 固定宽）

struct DiskSidePanel<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .frame(width: 292, alignment: .leading)
            .padding(.leading, 16)
            .overlay(alignment: .leading) { Divider().overlay(OB.hairline) }
    }
}

// MARK: - 面板卡片（原型 .panel）

struct DiskPanel<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) { content() }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(OB.surfaceSubtle))
    }
}

// MARK: - 等宽路径文本

struct DiskPathText: View {
    let path: String

    var body: some View {
        Text(path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundColor(OB.ink3)
            .lineLimit(2)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

// MARK: - 表头 / 表格行骨架

struct DiskTableHeader: View {
    let columns: [(String, CGFloat, Alignment)]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(columns.indices, id: \.self) { index in
                let column = columns[index]
                Text(column.0)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(OB.ink3)
                    .frame(width: column.1 == 0 ? nil : column.1, alignment: column.2)
                    .frame(maxWidth: column.1 == 0 ? .infinity : nil, alignment: column.2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(OB.surfaceSubtle))
    }
}

// MARK: - 恢复命令弹窗（原型 recovery dialog：只复制不执行）

struct RecoveryCommandRequest: Identifiable {
    let id = UUID()
    let title: String
    let command: RecoveryCommand
}

struct RecoveryCommandSheet: View {
    let request: RecoveryCommandRequest
    let onClose: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("恢复命令")
                .font(.system(size: 17, weight: .semibold))
            Text(request.title)
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
            DiskPanel {
                Text("工作目录").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(request.command.workingDirectory.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
            }
            DiskPanel {
                Text("前提").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(request.command.precondition)
                    .font(.system(size: 11.5))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DiskPanel {
                Text("执行步骤").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(request.command.shellText)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(copied ? "已复制到剪贴板" : "命令只复制不执行，请在对应项目与工具版本下运行。")
                    .font(.system(size: 11))
                    .foregroundColor(copied ? OB.green : OB.ink3)
                Spacer()
                OBButton(title: "关闭", style: .secondary, action: onClose)
                OBButton(title: "复制命令", style: .primary, icon: .copy) {
                    obCopyToPasteboard(request.command.shellText)
                    copied = true
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: - 通用勾选项（圆形 checkbox）

struct DiskCheckButton: View {
    let checked: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(checked ? OB.accent : (enabled ? OB.ink3 : OB.ink3.opacity(0.4)))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
