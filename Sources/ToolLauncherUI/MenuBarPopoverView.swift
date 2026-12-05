import SwiftUI
import ToolRegistry

/// 菜单栏左键单击弹出的紧凑快捷浮窗：
/// 仅展示已启用工具（支持直达工作台 + 可选即时快捷动作 + 实际热键提示），
/// 底部固定提供「打开工作台首页」「偏好设置」「退出 OneBox」。
public struct MenuBarPopoverView: View {
    @ObservedObject var registry: ToolRegistry
    let hotkeyLabel: (ToolDescriptor) -> String?
    let launcherHotkey: String?
    let onOpenTool: (ToolDestination) -> Void
    let onQuickAction: (ToolDestination) -> Void
    let onOpenLauncher: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public init(
        registry: ToolRegistry,
        hotkeyLabel: @escaping (ToolDescriptor) -> String?,
        launcherHotkey: String?,
        onOpenTool: @escaping (ToolDestination) -> Void,
        onQuickAction: @escaping (ToolDestination) -> Void,
        onOpenLauncher: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self._registry = ObservedObject(wrappedValue: registry)
        self.hotkeyLabel = hotkeyLabel
        self.launcherHotkey = launcherHotkey
        self.onOpenTool = onOpenTool
        self.onQuickAction = onQuickAction
        self.onOpenLauncher = onOpenLauncher
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    private var enabledTools: [ToolDescriptor] {
        registry.filteredTools(filter: .enabled, search: "", sortMode: .pinned, showInactive: false)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(OB.hairline).frame(height: 0.5)
            toolsSection
            Rectangle().fill(OB.hairline).frame(height: 0.5)
            workbenchSection
            Rectangle().fill(OB.hairline).frame(height: 0.5)
            footerSection
        }
        .frame(width: 296)
        .background(GlassPanelBackground())
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(OB.hairline, lineWidth: 0.5)
        )
        .tint(OB.accent)
    }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 6) {
            Text("OneBox")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(OB.ink)
            Text("· 已启用 \(enabledTools.count) 项")
                .font(.system(size: 11))
                .foregroundColor(OB.ink3)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(OB.glassBar1)
    }

    // MARK: 已启用工具列表

    private var toolsSection: some View {
        VStack(spacing: 2) {
            if enabledTools.isEmpty {
                VStack(spacing: 4) {
                    Text("暂无已启用工具")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(OB.ink2)
                    Text("点击下方「打开工作台首页」启用常用工具")
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink3)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                ForEach(enabledTools) { tool in
                    PopoverToolRow(
                        tool: tool,
                        hotkey: hotkeyLabel(tool),
                        onOpen: {
                            registry.registerUse(tool.id)
                            if let dest = tool.destination {
                                onOpenTool(dest)
                            }
                        },
                        onQuickAction: { dest in
                            registry.registerUse(tool.id)
                            onQuickAction(dest)
                        }
                    )
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    // MARK: 打开工作台首页

    private var workbenchSection: some View {
        VStack(spacing: 0) {
            PopoverActionRow(
                icon: .search,
                title: "打开工作台首页",
                subtitle: "搜索、管理全部工具与插件",
                hotkey: launcherHotkey,
                action: onOpenLauncher
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    // MARK: 底部快捷操作

    private var footerSection: some View {
        HStack(spacing: 4) {
            PopoverFooterButton(icon: .gear, title: "偏好设置…", action: onOpenSettings)
            Spacer(minLength: 0)
            PopoverFooterButton(icon: .close, title: "退出", action: onQuit)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(OB.glassFooter)
    }
}

// MARK: - 工具行

private struct PopoverToolRow: View {
    let tool: ToolDescriptor
    let hotkey: String?
    let onOpen: () -> Void
    let onQuickAction: (ToolDestination) -> Void

    @State private var hovering = false

    /// 仅当工具的快捷动作与打开工作台不同（如截图：工作台 vs 立即截图）时展示右侧独立快捷按钮。
    private var distinctQuickAction: ToolQuickAction? {
        guard let quick = tool.quickAction, quick.destination != tool.destination else { return nil }
        return quick
    }

    private var cleanHotkey: String? {
        guard let hotkey, !hotkey.isEmpty, hotkey != "—" else { return nil }
        return hotkey
    }

    var body: some View {
        let fgColor = Color(flexibleHex: tool.fgHex)
        let bgColor = Color(flexibleHex: tool.bgHex)

        HStack(spacing: 9) {
            // 主点击区：打开工具工作台（或纯动作工具直接执行）
            Button(action: onOpen) {
                HStack(spacing: 9) {
                    OBIcon(tool.iconID, size: 14, weight: 1.65)
                        .foregroundColor(fgColor)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(bgColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(fgColor.opacity(0.18), lineWidth: 0.5)
                        )

                    Text(tool.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink)
                        .lineLimit(1)

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(distinctQuickAction == nil ? "打开\(tool.name)" : "打开\(tool.name)工作台")

            if let quick = distinctQuickAction {
                Button {
                    onQuickAction(quick.destination)
                } label: {
                    Text(quick.label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(OB.green)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(OB.greenSoft)
                        )
                }
                .buttonStyle(.plain)
                .help(cleanHotkey.map { "\(quick.label)（\($0)）" } ?? quick.label)
            }

            if let shortcut = cleanHotkey {
                Kbd(text: shortcut)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovering ? OB.surfaceHover : Color.clear)
        )
        .onHover { hovering = $0 }
    }
}

// MARK: - 浮窗操作行与底栏按钮

private struct PopoverActionRow: View {
    let icon: OBIcon.ID
    let title: String
    let subtitle: String
    let hotkey: String?
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                OBIcon(icon, size: 13.5, weight: 1.65)
                    .foregroundColor(OB.ink2)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(OB.surfaceSubtle))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(OB.ink3)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let hotkey, !hotkey.isEmpty, hotkey != "—" {
                    Kbd(text: hotkey)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovering ? OB.surfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PopoverFooterButton: View {
    let icon: OBIcon.ID
    let title: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                OBIcon(icon, size: 12, weight: 1.6)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundColor(hovering ? OB.ink : OB.ink2)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? OB.surfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
