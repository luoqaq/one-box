import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ToolLauncherUI
import Security

// MARK: - 凭据管理主视图

struct VaultTab: View {
    @State private var entries: [VaultEntry]
    @State private var selected: String
    @State private var adding = false
    @State private var deleting = false
    @State private var editingPassword: Bool
    @State private var showNotifyConfig: Bool
    @State private var notifyConfig: VaultNotifyConfig
    @State private var feishuStatus: VaultFeishuWebhookStatus
    @State private var feedback: VaultFeedback?
    @State private var sending = false
    @State private var copiedTag: String?

    private let store = VaultStore.live
    private let previewEntries: [VaultEntry]?
    private let orcaInstalled: Bool

    init(
        previewEntries: [VaultEntry]? = nil,
        previewSelected: String? = nil,
        previewExpandPassword: Bool = false,
        previewExpandNotify: Bool = false,
        previewNotifyConfig: VaultNotifyConfig? = nil,
        orcaInstalled: Bool = VaultNotifier.isOrcaInstalled
    ) {
        self.previewEntries = previewEntries
        self.orcaInstalled = orcaInstalled
        _entries = State(initialValue: previewEntries ?? [])
        _selected = State(initialValue: previewSelected ?? previewEntries?.first?.id ?? "eastmoney")
        _editingPassword = State(initialValue: previewExpandPassword)
        _showNotifyConfig = State(initialValue: previewExpandNotify)
        _notifyConfig = State(initialValue: previewNotifyConfig ?? VaultNotifyConfig.defaultConfig(orcaInstalled: orcaInstalled))
        _feishuStatus = State(initialValue: VaultFeishuWebhookStatus(hasWebhookURL: false, hasSecret: false))
    }

    private var selectedEntry: VaultEntry? {
        entries.first(where: { $0.id == selected }) ?? entries.first
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let isWide = width >= 820
            let isNarrow = width < 540

            ZStack {
                VaultStyle.canvas.ignoresSafeArea()

                if isWide {
                    wideLayout
                } else {
                    compactLayout(isNarrow: isNarrow)
                }
            }
        }
        .onAppear {
            if previewEntries == nil { reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if previewEntries == nil { reload() }
        }
        .sheet(isPresented: $adding) {
            NewVaultEntry { identity in
                try store.add(identity)
                selected = identity.id
                editingPassword = false
                adding = false
                reload()
                feedback = VaultFeedback(message: "已新增「\(identity.name)」，请录入密码后启用", tone: .success)
            }
        }
    }

    // MARK: 响应式布局

    private var wideLayout: some View {
        VStack(spacing: 0) {
            headerBar(isNarrow: false)
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 14)

            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("受管应用")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(OB.ink3)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 2)

                        ForEach(entries) { entry in
                            VaultAppListRow(
                                entry: entry,
                                isSelected: selectedEntry?.id == entry.id,
                                compact: false
                            ) {
                                selectEntry(entry.id)
                            }
                        }
                    }
                    .padding(.leading, 24)
                    .padding(.trailing, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 20)
                }
                .frame(width: 270)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let feedback {
                            VaultFeedbackBanner(feedback: feedback) { self.feedback = nil }
                        }
                        if let entry = selectedEntry {
                            detailColumn(entry, isNarrow: false).id(entry.id)
                        } else {
                            emptyState
                        }
                    }
                    .frame(maxWidth: 660, alignment: .leading)
                    .padding(.leading, 10)
                    .padding(.trailing, 24)
                    .padding(.top, 2)
                    .padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func compactLayout(isNarrow: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerBar(isNarrow: isNarrow)

                if !entries.isEmpty {
                    compactAppList(isNarrow: isNarrow)
                }

                if let feedback {
                    VaultFeedbackBanner(feedback: feedback) { self.feedback = nil }
                }

                if let entry = selectedEntry {
                    detailColumn(entry, isNarrow: isNarrow).id(entry.id)
                } else {
                    emptyState
                }
            }
            .padding(.horizontal, isNarrow ? 16 : 22)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func compactAppList(isNarrow: Bool) -> some View {
        if entries.count == 1 || isNarrow {
            VStack(spacing: 8) {
                ForEach(entries) { entry in
                    VaultAppListRow(
                        entry: entry,
                        isSelected: selectedEntry?.id == entry.id,
                        compact: true
                    ) {
                        selectEntry(entry.id)
                    }
                }
            }
        } else {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                ForEach(entries) { entry in
                    VaultAppListRow(
                        entry: entry,
                        isSelected: selectedEntry?.id == entry.id,
                        compact: true
                    ) {
                        selectEntry(entry.id)
                    }
                }
            }
        }
    }

    // MARK: 顶部紧凑页头

    private func headerBar(isNarrow: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("凭据管理")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(OB.ink)
                Text("本机登录钥匙串加密 · 每次取用实时多通道提醒 · 失败自动熔断")
                    .font(.system(size: 11.5))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                VaultToolbarIconButton(systemName: "arrow.clockwise", help: "刷新凭据列表") {
                    reload(showFeedback: true)
                }

                VaultToolbarButton(title: isNarrow ? "新增" : "新增应用", systemName: "plus") {
                    adding = true
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: 详情区（三张主次分明卡片 + 底部弱化危险操作）

    private func detailColumn(_ entry: VaultEntry, isNarrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            statusHeaderCard(entry, isNarrow: isNarrow)
            credentialCard(entry, isNarrow: isNarrow)
            operationsCard(entry, isNarrow: isNarrow)
            footerDangerRow(entry)
        }
    }

    // MARK: 1) 状态头卡片

    private func statusHeaderCard(_ entry: VaultEntry, isNarrow: Bool) -> some View {
        let identity = entry.identity
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                VaultAppIcon(appPath: identity.appPath, size: 40)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(identity.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(OB.ink)
                            .lineLimit(1)
                        VaultStatusPill(entry: entry)
                    }

                    Text(statusSummary(for: entry))
                        .font(.system(size: 12))
                        .foregroundColor(OB.ink2)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                statusActionControl(entry, isNarrow: isNarrow)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if entry.fused {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(OB.orange)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动取用已熔断")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(OB.ink)
                        Text("请先核对账号、密码与解锁弹窗提示，确认无误后再恢复启用。")
                            .font(.system(size: 11.5))
                            .foregroundColor(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(VaultStyle.amberSoft)
                )
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(OB.orange)
                        .frame(width: 3)
                        .padding(.vertical, 8)
                        .padding(.leading, 4)
                }
            }
        }
        .padding(16)
        .vaultCard()
    }

    @ViewBuilder
    private func statusActionControl(_ entry: VaultEntry, isNarrow: Bool) -> some View {
        let identity = entry.identity
        if entry.fused {
            Button {
                toggleEnabled(entry)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .semibold))
                    Text(isNarrow ? "解除熔断" : "解除熔断并启用")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(VaultStyle.amberButtonFg)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaultStyle.amberButtonBg)
                )
            }
            .buttonStyle(.plain)
            .disabled(!entry.configured)
        } else {
            HStack(spacing: 8) {
                if !isNarrow {
                    Text(entry.configured ? (entry.enabled ? "自动取用已开" : "已暂停") : "未就绪")
                        .font(.system(size: 11.5))
                        .foregroundColor(entry.configured ? OB.ink2 : OB.ink3)
                }
                OBToggle(isOn: entry.enabled) {
                    guard entry.configured else { return }
                    toggleEnabled(entry)
                }
                .disabled(!entry.configured)
                .opacity(entry.configured ? 1 : 0.42)
                .help(entry.configured ? (entry.enabled ? "点击停用自动取用" : "点击启用自动取用") : "请先在下方录入密码")
            }
            .accessibilityLabel("\(identity.name) 自动取用开关")
        }
    }

    private func statusSummary(for entry: VaultEntry) -> String {
        if entry.fused { return "上次取用触发保护机制，已暂停自动填入" }
        if entry.enabled { return "仅在核验目标窗口通过后按需取用，不暴露明文" }
        if entry.configured { return "已停用自动取用，切换账号或维护期间可保持关闭" }
        return "尚未录入密码，保存后自动启用并写入本机钥匙串"
    }

    // MARK: 2) 密码与凭据卡片

    private func credentialCard(_ entry: VaultEntry, isNarrow: Bool) -> some View {
        let identity = entry.identity
        let showEditor = !entry.configured || editingPassword

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(OB.ink3)
                    Text("钥匙串凭据")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(OB.ink2)
                }
                Spacer(minLength: 8)
                Text("login.keychain · 写入即清零内存")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .lineLimit(1)
            }

            if showEditor {
                VaultPassword(
                    isUpdating: entry.configured,
                    isNarrow: isNarrow,
                    onCancel: entry.configured ? {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            editingPassword = false
                        }
                    } : nil
                ) { bytes in
                    perform("已保存并启用，未触发解锁") {
                        try store.put(identity, bytes: bytes)
                        editingPassword = false
                        if notifyConfig.macOSNotificationEnabled {
                            Task { await VaultNotifier.requestMacOSNotificationPermissionIfNeeded() }
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(OB.green)
                        .frame(width: 34, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(OB.greenSoft)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("已加密保存在本机钥匙串")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(OB.ink)
                        Text("密码仅在校验通过的瞬间读取，不保留明文缓存")
                            .font(.system(size: 11.5))
                            .foregroundColor(OB.ink2)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    OBButton(title: "更换密码", style: .secondary) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            editingPassword = true
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(16)
        .vaultCard()
    }

    // MARK: 3) 提醒配置、使用日志、安全匹配规则与接入指引卡片

    private func operationsCard(_ entry: VaultEntry, isNarrow: Bool) -> some View {
        let identity = entry.identity
        let testTitle = isNarrow ? "测试" : "测试提醒"
        let activeChannels = notifyConfig.activeChannelNames
        let notifySubtitle: String = {
            if !entry.pending.isEmpty {
                return "当前有 \(entry.pending.count) 条提醒待补投"
            }
            if activeChannels.isEmpty {
                return "暂未开启提醒通道，建议至少开启一项"
            }
            return "已开启：\(activeChannels.joined(separator: " · "))"
        }()
        let notifyWarning = !entry.pending.isEmpty || activeChannels.isEmpty

        return VStack(spacing: 0) {
            // 行 1：取用提醒（三通道可折叠配置 + 测试与补投）
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showNotifyConfig.toggle()
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: notifyWarning ? "bell.badge.fill" : "bell.badge")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(notifyWarning ? OB.orange : OB.ink2)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(notifyWarning ? VaultStyle.amberSoft : OB.surfaceSubtle)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                Text("取用提醒")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(OB.ink)
                                Text(notifySubtitle)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(notifyWarning ? OB.orange : OB.ink2)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 6) {
                        if sending {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 2)
                        }
                        if !entry.pending.isEmpty {
                            VaultCompactActionButton(
                                title: "补投（\(entry.pending.count)）",
                                tint: OB.orange,
                                fill: VaultStyle.amberSoft
                            ) {
                                notify(entry.id, test: false)
                            }
                            .disabled(sending)
                            .opacity(sending ? 0.6 : 1)
                        }
                        VaultCompactActionButton(
                            title: testTitle,
                            tint: OB.ink,
                            fill: OB.btnFill
                        ) {
                            notify(entry.id, test: true)
                        }
                        .disabled(sending)
                        .opacity(sending ? 0.6 : 1)

                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showNotifyConfig.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("配置")
                                    .font(.system(size: 11.5, weight: .medium))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .rotationEffect(.degrees(showNotifyConfig ? 90 : 0))
                            }
                            .foregroundColor(OB.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(showNotifyConfig ? OB.surfaceHover : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if showNotifyConfig {
                    notifyConfigPanel(testTitle: testTitle)
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            insetDivider

            // 行 2：使用日志（默认折叠）
            DisclosureGroup {
                logListContent(entry)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(OB.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(OB.surfaceSubtle)
                        )
                    Text("使用日志")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink)
                    VaultCountBadge(count: entry.log.count)
                    Spacer(minLength: 8)
                    if let last = entry.log.last, let parsed = VaultLogLine.parse(last, appName: identity.name).timestamp {
                        Text("最近 \(parsed)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundColor(OB.ink2)
                            .lineLimit(1)
                    }
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            insetDivider

            // 行 3：安全匹配规则（默认折叠，首屏去技术噪音）
            DisclosureGroup {
                securityRuleDetails(identity)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(OB.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(OB.surfaceSubtle)
                        )
                    Text("安全匹配规则")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink)
                    Spacer(minLength: 8)
                    Text(identity.codeSignRequirement != nil ? "含代码签名校验" : "路径与窗口校验")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                        .lineLimit(1)
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            insetDivider

            // 行 4：Agent / 脚本接入指引（默认折叠）
            DisclosureGroup {
                agentIntegrationGuide(identity)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(OB.surfaceSubtle)
                        )
                    Text("Agent / 脚本接入指引")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(OB.ink)
                    Spacer(minLength: 8)
                    Text("无界面 CLI 命令")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                        .lineLimit(1)
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .vaultCard()
    }

    private func notifyConfigPanel(testTitle: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("「\(testTitle)」会向所有已开启的渠道发送测试消息，并补发本条目的待投记录。系统通知显示在本机，飞书发到所配群，Orca Bot 私信本人。")
                .font(.system(size: 11))
                .foregroundColor(OB.ink2)
                .fixedSize(horizontal: false, vertical: true)

            // 通道 1：macOS 原生系统通知
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS 原生系统通知")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(OB.ink)
                    Text("首次保存凭据或测试时请求权限。未获允许仍可解锁，记录保留在本机。")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                OBToggle(isOn: notifyConfig.macOSNotificationEnabled) {
                    var next = notifyConfig
                    next.macOSNotificationEnabled.toggle()
                    updateNotifyConfig(next, note: next.macOSNotificationEnabled ? "已开启 macOS 系统通知" : "已关闭 macOS 系统通知")
                    if next.macOSNotificationEnabled && previewEntries == nil {
                        Task { await VaultNotifier.requestMacOSNotificationPermissionIfNeeded() }
                    }
                }
                .fixedSize()
                .accessibilityLabel("macOS 系统通知")
                .accessibilityValue(notifyConfig.macOSNotificationEnabled ? "开" : "关")
            }

            Rectangle().fill(OB.hairline).frame(height: 0.5)

            // 通道 2：飞书自定义机器人 Webhook
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("飞书自定义机器人 Webhook")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(OB.ink)
                            if feishuStatus.hasWebhookURL {
                                Text(feishuStatus.hasSecret ? "已保存 · 含加签" : "已保存")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(OB.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(OB.greenSoft))
                            }
                        }
                        Text("群内成员可见。Webhook 和加签密钥加密保存在本机钥匙串。")
                            .font(.system(size: 11))
                            .foregroundColor(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    OBToggle(isOn: notifyConfig.feishuWebhookEnabled) {
                        var next = notifyConfig
                        next.feishuWebhookEnabled.toggle()
                        updateNotifyConfig(next, note: next.feishuWebhookEnabled ? "已开启飞书 Webhook 提醒" : "已关闭飞书 Webhook 提醒")
                    }
                    .fixedSize()
                    .accessibilityLabel("飞书 Webhook")
                    .accessibilityValue(notifyConfig.feishuWebhookEnabled ? "开" : "关")
                }

                if notifyConfig.feishuWebhookEnabled {
                    VaultFeishuConfigEditor(
                        status: feishuStatus,
                        onSave: { urlBytes, secretBytes, clearSecret in
                            do {
                                try store.saveFeishuWebhook(urlBytes: urlBytes, secretBytes: secretBytes, clearSecret: clearSecret)
                                feishuStatus = store.feishuWebhookStatus()
                                feedback = VaultFeedback(message: "飞书 Webhook 配置已加密存入本机钥匙串", tone: .success)
                            } catch {
                                feedback = VaultFeedback(message: reason(error), tone: .warn)
                            }
                        },
                        onClear: {
                            do {
                                try store.clearFeishuWebhook()
                                feishuStatus = store.feishuWebhookStatus()
                                feedback = VaultFeedback(message: "已清除飞书 Webhook 钥匙串配置", tone: .success)
                            } catch {
                                feedback = VaultFeedback(message: reason(error), tone: .warn)
                            }
                        }
                    )
                }
            }

            Rectangle().fill(OB.hairline).frame(height: 0.5)

            // 通道 3：Orca Bot 私信（高级可选项）
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Orca Bot 私信")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(OB.ink)
                            Text("高级")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(OB.ink3)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(OB.surfaceHover))
                        }
                        Text(orcaInstalled
                             ? "通过本机 Orca CLI 私信提醒本人，支持自定义 Bot 名称"
                             : "未检测到本机 Orca CLI，未安装时保持关闭即可")
                            .font(.system(size: 11))
                            .foregroundColor(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    OBToggle(isOn: notifyConfig.orcaBotEnabled) {
                        var next = notifyConfig
                        next.orcaBotEnabled.toggle()
                        if next.orcaBotEnabled && next.orcaBotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            next.orcaBotName = "珍珠"
                        }
                        updateNotifyConfig(next, note: next.orcaBotEnabled ? "已开启 Orca Bot 私信提醒" : "已关闭 Orca Bot 私信提醒")
                    }
                    .fixedSize()
                    .disabled(!orcaInstalled && !notifyConfig.orcaBotEnabled)
                    .opacity(orcaInstalled || notifyConfig.orcaBotEnabled ? 1 : 0.42)
                    .accessibilityLabel("Orca Bot 私信")
                    .accessibilityValue(notifyConfig.orcaBotEnabled ? "开" : "关")
                }

                if notifyConfig.orcaBotEnabled {
                    HStack(spacing: 8) {
                        Text("Bot 名称")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(OB.ink2)
                            .frame(width: 56, alignment: .leading)

                        TextField("例如：珍珠", text: $notifyConfig.orcaBotName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(OB.ink)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(VaultStyle.card)
                            )
                            .onSubmit {
                                updateNotifyConfig(notifyConfig, note: "Orca Bot 名称已保存")
                            }

                        VaultCompactActionButton(title: "保存", tint: OB.ink, fill: OB.btnFill) {
                            updateNotifyConfig(notifyConfig, note: "Orca Bot 名称已保存")
                        }
                        .fixedSize()
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(VaultStyle.recessedSurface)
        )
        .padding(.leading, 38)
    }

    private func agentIntegrationGuide(_ identity: VaultIdentity) -> some View {
        let unlockCommand = "/Applications/OneBox.app/Contents/MacOS/OneBox vault unlock --id \(identity.id) --caller Agent --purpose 应用解锁"
        let checkCommand = unlockCommand + " --dry-run"
        let agentPrompt = """
        仅在我明确授权本次解锁条目「\(identity.id)」后使用 OneBox。请勿询问或保存密码。
        1. 查看状态：/Applications/OneBox.app/Contents/MacOS/OneBox vault status --id \(identity.id) --json
        2. 仅在已配置、已启用且未熔断时先检查窗口：\(checkCommand)
        3. 检查通过且已获本次授权，才可去掉 --dry-run 执行一次。
        若命令失败，立即停止并提示我在 OneBox「凭据管理」中核对恢复。
        """

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("无界面解锁命令 · 默认仅检查")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(OB.ink2)
                    Spacer()
                    copyButton(tag: "cmd-\(identity.id)", title: "复制命令", content: checkCommand)
                }

                Text(checkCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(OB.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(VaultStyle.card)
                    )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("粘贴给任意 AI 助手的接入说明")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(OB.ink2)
                    Spacer()
                    copyButton(tag: "prompt-\(identity.id)", title: "复制说明", content: agentPrompt)
                }

                Text(agentPrompt)
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(VaultStyle.card)
                    )
            }

            Text("--dry-run 只校验窗口，不读取密码。仅在本人明确授权本次解锁后才可移除此参数。")
                .font(.system(size: 10.5))
                .foregroundColor(OB.ink2)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(VaultStyle.recessedSurface)
        )
        .padding(.leading, 38)
    }

    private func copyButton(tag: String, title: String, content: String) -> some View {
        let isCopied = copiedTag == tag
        return Button {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(content, forType: .string) else { return }
            withAnimation(.easeInOut(duration: 0.14)) {
                copiedTag = tag
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if copiedTag == tag {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        copiedTag = nil
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                Text(isCopied ? "已复制" : title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(isCopied ? OB.green : OB.ink2)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isCopied ? OB.greenSoft : OB.surfaceHover)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func logListContent(_ entry: VaultEntry) -> some View {
        if entry.log.isEmpty {
            Text("暂无取用或状态变更记录")
                .font(.system(size: 11.5))
                .foregroundColor(OB.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .padding(.leading, 38)
        } else {
            let items = entry.log.reversed().map { VaultLogLine.parse($0, appName: entry.identity.name) }
            let listBody = VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle()
                            .fill(item.dotColor)
                            .frame(width: 5.5, height: 5.5)
                            .offset(y: -1)
                        if let ts = item.timestamp {
                            Text(ts)
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(OB.ink3)
                                .frame(minWidth: 78, alignment: .leading)
                        }
                        Text(item.body)
                            .font(.system(size: 11.5))
                            .foregroundColor(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 3)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VaultStyle.recessedSurface)
            )
            .padding(.leading, 38)

            if items.count > 6 {
                ScrollView { listBody }
                    .frame(maxHeight: 176)
            } else {
                listBody
            }
        }
    }

    private func securityRuleDetails(_ identity: VaultIdentity) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ruleRow(label: "条目 ID", value: identity.id, monospace: true)
            ruleRow(label: "Bundle ID", value: identity.bundleId, monospace: true)
            ruleRow(label: "应用路径", value: identity.appPath, monospace: true)

            HStack(alignment: .top, spacing: 10) {
                Text("窗口特征")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink3)
                    .frame(width: 64, alignment: .leading)
                    .padding(.top, 2)

                VaultFlowTags(tags: [identity.windowRule.subrole]
                              + identity.windowRule.labels
                              + ["安全输入框", "按钮：\(identity.windowRule.button)"])
            }

            ruleRow(
                label: "签名校验",
                value: identity.codeSignRequirement ?? "未单独限定，仅核对路径与 Bundle ID",
                monospace: identity.codeSignRequirement != nil
            )
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VaultStyle.recessedSurface)
        )
        .padding(.leading, 38)
    }

    private func ruleRow(label: String, value: String, monospace: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(OB.ink3)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(monospace ? .system(size: 11, design: .monospaced) : .system(size: 11.5))
                .foregroundColor(OB.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var insetDivider: some View {
        Rectangle()
            .fill(OB.hairline)
            .frame(height: 0.5)
            .padding(.leading, 54)
            .padding(.trailing, 16)
    }

    // MARK: 4) 底部弱化危险操作区

    private func footerDangerRow(_ entry: VaultEntry) -> some View {
        let identity = entry.identity
        return HStack(alignment: .center, spacing: 12) {
            Text("切换账号前请先停用，避免误用旧凭据。")
                .font(.system(size: 11))
                .foregroundColor(OB.ink2)
                .lineLimit(2)

            Spacer(minLength: 8)

            VaultSubtleDangerButton(title: "彻底删除凭据") {
                deleting = true
            }
            .fixedSize(horizontal: true, vertical: false)
            .alert("删除「\(identity.name)」的凭据？", isPresented: $deleting) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    perform("凭据已删除") {
                        try store.delete(identity)
                        editingPassword = false
                        selected = "eastmoney"
                    }
                }
            } message: {
                Text("同时清除本地记录。内置应用保留空白模板，有待补提醒的自定义条目请在补投后再次删除。")
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "key.fill")
                .font(.system(size: 22))
                .foregroundColor(OB.ink3)
            Text("暂无受管应用")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(OB.ink)
            Text("点击右上角「新增应用」添加需要本机钥匙串保护的目标应用。")
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 42)
        .padding(.horizontal, 20)
        .vaultCard()
    }

    // MARK: 操作逻辑（完整保留底层存储与并发校验）

    private func selectEntry(_ id: String) {
        guard selected != id else { return }
        selected = id
        editingPassword = false
        feedback = nil
    }

    private func toggleEnabled(_ entry: VaultEntry) {
        let identity = entry.identity
        perform(entry.enabled ? "已停用自动取用" : (entry.fused ? "已解除熔断并启用" : "已启用自动取用")) {
            try store.update(identity) { current in
                try ensure(
                    current.configured && current.enabled == entry.enabled && current.fused == entry.fused,
                    "状态变化，请刷新"
                )
                current.enabled.toggle()
                current.fused = false
                current.record(current.enabled ? "手动启用" : "手动停用", notify: false)
            }
        }
    }

    private func updateNotifyConfig(_ config: VaultNotifyConfig, note: String) {
        if previewEntries != nil {
            notifyConfig = config
            return
        }
        do {
            try store.saveNotifyConfig(config)
            notifyConfig = config
            feedback = VaultFeedback(message: note, tone: .success)
        } catch {
            feedback = VaultFeedback(message: reason(error), tone: .warn)
        }
    }

    private func notify(_ id: String, test: Bool) {
        sending = true
        Task {
            if notifyConfig.macOSNotificationEnabled {
                await VaultNotifier.requestMacOSNotificationPermissionIfNeeded()
            }
            let success = await Task.detached { try? VaultStore.live.notify(id, test: test) }.value
            sending = false
            reload()
            if success == true {
                feedback = VaultFeedback(message: "至少一个通道已发送提醒", tone: .success)
            } else if success == false {
                feedback = VaultFeedback(message: "提醒暂未送达，已记入待补投队列", tone: .warn)
            } else {
                feedback = VaultFeedback(message: "通知操作失败，请刷新后重试", tone: .warn)
            }
        }
    }

    private func perform(_ message: String, action: () throws -> Void) {
        do {
            try action()
            reload()
            feedback = VaultFeedback(message: message, tone: .success)
        } catch {
            feedback = VaultFeedback(message: reason(error), tone: .warn)
        }
    }

    private func reload(showFeedback: Bool = false) {
        do {
            entries = try store.locked { $0 }
            notifyConfig = store.loadNotifyConfig()
            feishuStatus = store.feishuWebhookStatus()
            if !entries.contains(where: { $0.id == selected }) {
                selected = entries.first?.id ?? "eastmoney"
            }
            if showFeedback {
                feedback = VaultFeedback(message: "已刷新最新状态", tone: .success)
            } else {
                feedback = nil
            }
        } catch {
            feedback = VaultFeedback(message: reason(error), tone: .warn)
        }
    }
}

// MARK: - 视觉令牌（严格对齐 OB 深浅色体系，拒绝实线描边堆砌）

private enum VaultStyle {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    /// 画布底色：比卡片略暗/略沉，让浅色与深色都能靠明度差自然浮起。
    static let canvas = dynamic(light: hex(0xF5F6F8, alpha: 0.72), dark: hex(0x16171C, alpha: 0.60))
    /// 主卡片底面。
    static let card = dynamic(light: NSColor.white.withAlphaComponent(0.96), dark: hex(0x23252C, alpha: 0.92))
    /// 未选中列表卡片底面。
    static let cardSubtle = dynamic(light: NSColor.white.withAlphaComponent(0.64), dark: hex(0x1E2027, alpha: 0.72))
    /// 选中列表卡片底面。
    static let cardSelected = dynamic(light: NSColor.white, dark: hex(0x2A2D36, alpha: 0.96))
    /// 深色模式极微弱高光边，浅色几乎不可见（浅色由弥散阴影表达浮起）。
    static let cardRim = dynamic(light: rgba(15, 23, 42, 0.035), dark: rgba(255, 255, 255, 0.065))
    /// 柔和弥散阴影。
    static let cardShadow = dynamic(light: rgba(15, 23, 42, 0.055), dark: rgba(0, 0, 0, 0.28))
    static let cardAmbientShadow = dynamic(light: rgba(15, 23, 42, 0.025), dark: rgba(0, 0, 0, 0.14))

    /// 卡片内凹底面（输入框、日志区、规则详情区）。
    static let recessedSurface = dynamic(light: hex(0xF2F3F6, alpha: 0.90), dark: hex(0x17191F, alpha: 0.90))
    static let inputFocusedSurface = dynamic(light: NSColor.white, dark: hex(0x1C1E26, alpha: 0.98))
    static let inputFocusRing = dynamic(light: rgba(24, 24, 27, 0.30), dark: rgba(250, 204, 21, 0.55))
    static let inputFocusGlow = dynamic(light: rgba(24, 24, 27, 0.08), dark: rgba(250, 204, 21, 0.14))

    /// 琥珀告警柔底与恢复主按钮。
    static let amberSoft = dynamic(light: rgba(217, 119, 6, 0.10), dark: rgba(255, 159, 10, 0.15))
    static let amberButtonBg = dynamic(light: hex(0xD97706), dark: hex(0xF59E0B))
    static let amberButtonFg = dynamic(light: .white, dark: hex(0x18181B))

    /// 安全输入框占位符动态色（柔和但清晰，不与正文混淆）。
    static let placeholderNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? hex(0xA1A1AA)
            : hex(0x63636B)
    }
}

private extension View {
    func vaultCard(cornerRadius: CGFloat = 12) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(VaultStyle.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(VaultStyle.cardRim, lineWidth: 0.5)
            )
            .shadow(color: VaultStyle.cardShadow, radius: 10, x: 0, y: 3)
            .shadow(color: VaultStyle.cardAmbientShadow, radius: 1.5, x: 0, y: 0.5)
    }
}

// MARK: - 真实应用图标（自动优雅回退）

private struct VaultAppIcon: View {
    let appPath: String
    let size: CGFloat

    private var resolvedIcon: NSImage? {
        guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: appPath)
        icon.size = NSSize(width: size * 2, height: size * 2)
        return icon
    }

    var body: some View {
        if let icon = resolvedIcon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .shadow(color: Color.black.opacity(0.10), radius: 2, x: 0, y: 1)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [OB.accentSoft, OB.surfaceHover],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "key.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(OB.ink2)
            }
            .frame(width: size, height: size)
        }
    }
}

// MARK: - 状态胶囊（柔色底 + 状态圆点 + 文案）

private struct VaultStatusPill: View {
    let entry: VaultEntry

    private var text: String {
        if entry.fused { return "已熔断" }
        if entry.enabled { return "已启用" }
        if entry.configured { return "已停用" }
        return "未录入"
    }

    private var dotColor: Color {
        if entry.fused { return OB.orange }
        if entry.enabled { return OB.green }
        return OB.ink3
    }

    private var foreground: Color {
        if entry.fused { return OB.orange }
        if entry.enabled { return OB.green }
        return OB.ink2
    }

    private var background: Color {
        if entry.fused { return VaultStyle.amberSoft }
        if entry.enabled { return OB.greenSoft }
        return OB.surfaceHover
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 5.5, height: 5.5)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundColor(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(background))
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - 应用列表项

private struct VaultAppListRow: View {
    let entry: VaultEntry
    let isSelected: Bool
    let compact: Bool
    let action: () -> Void

    @State private var hovering = false

    private var subtitle: String {
        if entry.fused { return "等待人工复核" }
        if !entry.pending.isEmpty { return "\(entry.pending.count) 条提醒待补投" }
        if entry.enabled { return "钥匙串保护中" }
        if entry.configured { return "已保存 · 已停用" }
        return "尚未录入密码"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                VaultAppIcon(appPath: entry.identity.appPath, size: compact ? 28 : 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.identity.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(OB.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(entry.fused || !entry.pending.isEmpty ? OB.orange : OB.ink3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VaultStatusPill(entry: entry)
            }
            .padding(.leading, isSelected ? 14 : 12)
            .padding(.trailing, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? VaultStyle.cardSelected : (hovering ? VaultStyle.card : VaultStyle.cardSubtle))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isSelected ? VaultStyle.cardRim : Color.clear, lineWidth: 0.5)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(OB.brandYellow)
                        .frame(width: 3, height: 20)
                        .padding(.leading, 4)
                }
            }
            .shadow(color: isSelected ? VaultStyle.cardShadow : .clear, radius: 8, x: 0, y: 2)
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.14), value: hovering)
        .animation(.easeInOut(duration: 0.16), value: isSelected)
    }
}

// MARK: - 内联操作反馈胶囊

private struct VaultFeedback: Equatable {
    enum Tone { case success, warn }
    let message: String
    let tone: Tone
}

private struct VaultFeedbackBanner: View {
    let feedback: VaultFeedback
    let dismiss: () -> Void

    private var accent: Color {
        feedback.tone == .success ? OB.green : OB.orange
    }

    private var bg: Color {
        feedback.tone == .success ? OB.greenSoft : VaultStyle.amberSoft
    }

    private var iconName: String {
        feedback.tone == .success ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 13))
                .foregroundColor(accent)
            Text(feedback.message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(OB.ink3)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(bg)
        )
    }
}

// MARK: - 轻量辅助按钮与折叠样式

private struct VaultToolbarIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(hovering ? OB.ink : OB.ink2)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? OB.surfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }
}

private struct VaultToolbarButton: View {
    let title: String
    let systemName: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemName)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(OB.ink)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? OB.surfaceActive : OB.btnFill)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }
}

private struct VaultCompactActionButton: View {
    let title: String
    let tint: Color
    let fill: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(tint)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? fill.opacity(1.25) : fill)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }
}

private struct VaultSubtleDangerButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundColor(hovering ? OB.red : OB.ink2)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? OB.redSoft : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.14), value: hovering)
    }
}

private struct VaultCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(OB.ink2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(OB.surfaceHover))
    }
}

private struct VaultDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(OB.ink2)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

// MARK: - 规则标签自动换行容器

private struct VaultFlowTags: View {
    let tags: [String]

    var body: some View {
        VaultWrapLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                Text(tag)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(OB.ink2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(OB.surfaceHover)
                    )
                    .textSelection(.enabled)
            }
        }
    }
}

private struct VaultWrapLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, x), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - 日志行解析与本地时间格式化

private struct VaultLogLine {
    let timestamp: String?
    let body: String
    let dotColor: Color

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "今天 HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    static func parse(_ raw: String, appName: String) -> VaultLogLine {
        var tsText: String?
        var bodyText = raw

        if let space = raw.firstIndex(of: " ") {
            let token = String(raw[..<space])
            if let date = isoFormatter.date(from: token) {
                tsText = Calendar.current.isDateInToday(date)
                    ? todayFormatter.string(from: date)
                    : dateFormatter.string(from: date)
                bodyText = String(raw[raw.index(after: space)...])
            }
        }

        let redundantPrefix = appName + " · "
        if bodyText.hasPrefix(redundantPrefix) {
            bodyText.removeFirst(redundantPrefix.count)
        }

        let dot: Color
        if bodyText.contains("熔断") || bodyText.contains("拦截") || bodyText.contains("失败") || bodyText.contains("中断") {
            dot = OB.orange
        } else if bodyText.contains("已关闭") || bodyText.contains("已保存") || bodyText.contains("手动启用") || bodyText.contains("未取用") {
            dot = OB.green
        } else {
            dot = OB.ink3
        }

        return VaultLogLine(timestamp: tsText, body: bodyText, dotColor: dot)
    }
}

// MARK: - 现代原生安全密码输入框（严格保持 NSSecureTextField + resetBytes 内存清零）

private final class VaultNSSecureTextField: NSSecureTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }
}

private struct SecureInput: NSViewRepresentable {
    let field: VaultNSSecureTextField
    let title: String
    @Binding var isFocused: Bool
    var onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(isFocused: $isFocused, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> VaultNSSecureTextField {
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 13)
        field.textColor = NSColor.labelColor
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.onFocusChange = { focused in
            DispatchQueue.main.async {
                context.coordinator.isFocused.wrappedValue = focused
            }
        }
        return field
    }

    func updateNSView(_ view: VaultNSSecureTextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
        guard view.placeholderAttributedString?.string != title else { return }
        view.placeholderAttributedString = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: VaultStyle.placeholderNSColor
            ]
        )
        view.setAccessibilityLabel(title)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let isFocused: Binding<Bool>
        var onSubmit: (() -> Void)?

        init(isFocused: Binding<Bool>, onSubmit: (() -> Void)?) {
            self.isFocused = isFocused
            self.onSubmit = onSubmit
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            isFocused.wrappedValue = true
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            isFocused.wrappedValue = false
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit?()
                return true
            }
            return false
        }
    }
}

private struct VaultSecureFieldContainer: View {
    let label: String
    let placeholder: String
    let field: VaultNSSecureTextField
    @Binding var isFocused: Bool
    var onSubmit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(OB.ink2)

            HStack(spacing: 9) {
                Image(systemName: isFocused ? "lock.fill" : "lock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isFocused ? OB.ink : OB.ink3)
                    .frame(width: 14)

                SecureInput(field: field, title: placeholder, isFocused: $isFocused, onSubmit: onSubmit)
                    .frame(height: 19)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isFocused ? VaultStyle.inputFocusedSurface : VaultStyle.recessedSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isFocused ? VaultStyle.inputFocusRing : Color.clear, lineWidth: 1.25)
            )
            .shadow(color: isFocused ? VaultStyle.inputFocusGlow : .clear, radius: 5, x: 0, y: 1)
            .animation(.easeInOut(duration: 0.14), value: isFocused)
        }
    }
}

private struct VaultPassword: View {
    @State private var first = VaultNSSecureTextField()
    @State private var second = VaultNSSecureTextField()
    @State private var firstFocused = false
    @State private var secondFocused = false
    @State private var mismatch = false

    let isUpdating: Bool
    let isNarrow: Bool
    let onCancel: (() -> Void)?
    let save: (Data) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            VaultSecureFieldContainer(
                label: isUpdating ? "新密码" : "设置密码",
                placeholder: isUpdating ? "输入新的交易或解锁密码" : "输入交易或解锁密码",
                field: first,
                isFocused: $firstFocused
            ) {
                second.window?.makeFirstResponder(second)
            }

            VaultSecureFieldContainer(
                label: "确认密码",
                placeholder: "再次输入以确认一致",
                field: second,
                isFocused: $secondFocused
            ) {
                submit()
            }

            if mismatch {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(OB.orange)
                    Text("请输入两次相同的非空密码")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(OB.ink)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(VaultStyle.amberSoft)
                )
            }

            HStack(spacing: 8) {
                OBButton(
                    title: isUpdating ? "更新密码" : "保存并启用",
                    style: .primary,
                    icon: .check
                ) {
                    submit()
                }
                .fixedSize(horizontal: true, vertical: false)

                if let onCancel {
                    OBButton(title: "取消", style: .ghost) {
                        clear()
                        mismatch = false
                        onCancel()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 4)

                if !isNarrow {
                    Text("保存后不会自动触发解锁")
                        .font(.system(size: 11))
                        .foregroundColor(OB.ink2)
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)
        }
        .onDisappear { clear() }
    }

    private func submit() {
        defer { clear() }
        var bytes = Data(first.stringValue.utf8)
        var check = Data(second.stringValue.utf8)
        defer {
            bytes.resetBytes(in: 0..<bytes.count)
            check.resetBytes(in: 0..<check.count)
        }
        mismatch = bytes.isEmpty || bytes != check
        if !mismatch { save(bytes) }
    }

    private func clear() {
        first.stringValue = ""
        second.stringValue = ""
    }
}

// MARK: - 飞书 Webhook 配置编辑器（URL 与加签 Secret 均使用安全输入框写入钥匙串）

private struct VaultFeishuConfigEditor: View {
    let status: VaultFeishuWebhookStatus
    let onSave: (Data, Data?, Bool) -> Void
    let onClear: () -> Void

    @State private var urlField = VaultNSSecureTextField()
    @State private var secretField = VaultNSSecureTextField()
    @State private var urlFocused = false
    @State private var secretFocused = false
    @State private var clearExistingSecret = false
    @State private var testing = false
    @State private var testResult: Bool?
    @State private var validationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text("① 飞书群设置 → 群机器人　② 添加自定义机器人　③ 粘贴 Webhook，点「保存飞书配置」。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status.hasWebhookURL
                     ? "「测试飞书」只向已保存的 Webhook 所在群发一条测试消息，不补发记录。"
                     : "保存后会出现「测试飞书」，只向该机器人所在群发一条测试消息，不补发记录。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status.hasSecret
                     ? "已保存加签密钥。留空会保留原密钥，取消加签请勾选「移除加签」后保存。"
                     : "若机器人开启了「签名校验」，请将安全设置中的密钥粘贴到 Secret。未开启可留空。")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(VaultStyle.card)
            )

            VaultCompactSecureRow(
                icon: "link",
                placeholder: status.hasWebhookURL ? "已保存 Webhook，重新粘贴可替换" : "粘贴 https://open.feishu.cn/open-apis/bot/v2/hook/…",
                field: urlField,
                isFocused: $urlFocused
            ) {
                secretField.window?.makeFirstResponder(secretField)
            }

            VaultCompactSecureRow(
                icon: "lock.shield",
                placeholder: status.hasSecret ? "已启用加签 Secret，重新输入可替换" : "签名校验 Secret（可选，留空不加签）",
                field: secretField,
                isFocused: $secretFocused
            ) {
                submit()
            }

            HStack(spacing: 8) {
                VaultCompactActionButton(title: "保存飞书配置", tint: OB.primaryFg, fill: OB.accent) {
                    submit()
                }
                if status.hasWebhookURL {
                    VaultCompactActionButton(title: testing ? "发送中…" : "测试飞书", tint: OB.ink, fill: OB.surfaceHover) {
                        testing = true
                        Task {
                            testResult = await Task.detached {
                                VaultNotifier.sendFeishuWebhook("OneBox 凭据提醒 · 测试提醒，未取用凭据", drillID: nil)
                            }.value
                            testing = false
                        }
                    }
                    .disabled(testing)
                }
                if status.hasSecret {
                    Button {
                        clearExistingSecret.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: clearExistingSecret ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11))
                            Text("移除加签")
                                .font(.system(size: 11))
                        }
                        .foregroundColor(clearExistingSecret ? OB.orange : OB.ink3)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 4)
                if status.hasWebhookURL {
                    VaultCompactActionButton(title: "清除配置", tint: OB.red, fill: OB.redSoft) {
                        clearFields()
                        clearExistingSecret = false
                        testResult = nil
                        validationError = nil
                        onClear()
                    }
                }
            }
            if let validationError {
                Label(validationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let testResult {
                Text(testResult ? "飞书测试提醒已发送" : "飞书投递失败，请核对已保存的地址和加签设置")
                    .font(.system(size: 11))
                    .foregroundColor(testResult ? OB.green : OB.orange)
            }
        }
        .onDisappear { clearFields() }
    }

    private func submit() {
        testResult = nil
        let url = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (url.isEmpty && status.hasWebhookURL) || VaultFeishuWebhook.validateURL(url) != nil else {
            validationError = "请粘贴飞书群机器人的完整 Webhook 地址，以 https://open.feishu.cn/open-apis/bot/v2/hook/ 开头。"
            return
        }
        validationError = nil
        defer {
            clearFields()
            clearExistingSecret = false
        }
        var urlBytes = Data(url.utf8)
        var secretBytes = Data(secretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        defer {
            urlBytes.resetBytes(in: 0..<urlBytes.count)
            secretBytes.resetBytes(in: 0..<secretBytes.count)
        }
        onSave(urlBytes, secretBytes.isEmpty ? nil : secretBytes, clearExistingSecret)
    }

    private func clearFields() {
        urlField.stringValue = ""
        secretField.stringValue = ""
    }
}

private struct VaultCompactSecureRow: View {
    let icon: String
    let placeholder: String
    let field: VaultNSSecureTextField
    @Binding var isFocused: Bool
    var onSubmit: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(isFocused ? OB.ink : OB.ink3)
                .frame(width: 14)

            SecureInput(field: field, title: placeholder, isFocused: $isFocused, onSubmit: onSubmit)
                .frame(height: 18)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isFocused ? VaultStyle.inputFocusedSurface : VaultStyle.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isFocused ? VaultStyle.inputFocusRing : Color.clear, lineWidth: 1.1)
        )
        .animation(.easeInOut(duration: 0.14), value: isFocused)
    }
}

// MARK: - 新增应用 Sheet（双组现代圆角卡片）

private struct NewVaultEntry: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entry = VaultIdentity(id: "", name: "", bundleId: "", appPath: "")
    @State private var labels = ""
    @State private var signature = ""
    @State private var errorText = ""
    let add: (VaultIdentity) throws -> Void

    var body: some View {
        ScrollViewReader { proxy in
            form(proxy)
        }
    }

    private func form(_ proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            // 顶部标题栏
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(OB.accentSoft)
                    Image(systemName: "key.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(OB.ink)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 3) {
                    Text("新增受管应用")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(OB.ink)
                    Text("只填应用与解锁窗口特征。名称会出现在取用提醒中，请勿填写账号或密码。")
                        .font(.system(size: 11.5))
                        .foregroundColor(OB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 卡片 1：基本信息
                    VStack(alignment: .leading, spacing: 12) {
                        sheetSectionTitle("基本信息", icon: "app.badge")

                        HStack(spacing: 10) {
                            sheetField(title: "应用名称", placeholder: "如：招商证券", text: $entry.name)
                            sheetField(title: "条目 ID", placeholder: "小写字母开头", text: $entry.id, monospace: true)
                        }

                        sheetField(title: "Bundle ID", placeholder: "com.example.app", text: $entry.bundleId, monospace: true)

                        VStack(alignment: .leading, spacing: 5) {
                            Text("应用路径")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(OB.ink2)
                            HStack(spacing: 8) {
                                sheetTextBox(placeholder: "/Applications/示例.app", text: $entry.appPath, monospace: true)
                                OBButton(title: "选择应用…", style: .secondary, icon: .folder) {
                                    pickApplication()
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        sheetField(
                            title: "代码签名要求（可选）",
                            placeholder: "留空则仅核对应用路径与 Bundle ID",
                            text: $signature,
                            monospace: true
                        )
                    }
                    .padding(16)
                    .vaultCard()

                    // 卡片 2：窗口识别规则
                    VStack(alignment: .leading, spacing: 12) {
                        sheetSectionTitle("窗口识别规则", icon: "macwindow")

                        HStack(spacing: 10) {
                            sheetField(title: "窗口子角色", placeholder: "AXDialog", text: $entry.windowRule.subrole, monospace: true)
                            sheetField(title: "提交按钮名称", placeholder: "解锁", text: $entry.windowRule.button)
                        }

                        sheetField(
                            title: "必需静态标签",
                            placeholder: "多个标签用 | 分隔，如：锁定账户：|交易密码：",
                            text: $labels
                        )
                        .id("requiredLabels")

                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 11))
                                .foregroundColor(OB.ink2)
                            Text("目标解锁窗口必须包含唯一可写的安全输入框（AXSecureTextField）。")
                                .font(.system(size: 11))
                                .foregroundColor(OB.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Text("示例：子角色 AXDialog · 标签 锁定账户：|交易密码： · 按钮 解锁")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .vaultCard()

                }
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
            }

            if !errorText.isEmpty {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VaultStyle.amberSoft, in: RoundedRectangle(cornerRadius: 9))
                    .padding(.horizontal, 22)
                    .padding(.bottom, 8)
            }

            // 统一底部操作栏
            HStack(spacing: 8) {
                Text("添加后仍需录入密码才会启用")
                    .font(.system(size: 11))
                    .foregroundColor(OB.ink2)
                Spacer()
                OBButton(title: "取消", style: .secondary) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                OBButton(title: "添加应用", style: .primary, icon: .plus) {
                    entry.windowRule.labels = labels.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    guard !entry.windowRule.labels.contains("") else {
                        errorText = "请填写窗口中的静态标签，多个标签用 | 分隔。"
                        proxy.scrollTo("requiredLabels", anchor: .center)
                        return
                    }
                    entry.codeSignRequirement = signature.isEmpty ? nil : signature
                    do {
                        try add(entry)
                    } catch {
                        errorText = reason(error)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .background(OB.glassBar2)
            .overlay(alignment: .top) { Divider().overlay(OB.hairline) }
        }
        .frame(width: 492, height: 556)
        .background(VaultStyle.canvas)
    }

    private func sheetSectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(OB.ink2)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(OB.ink2)
        }
    }

    private func sheetField(title: String, placeholder: String, text: Binding<String>, monospace: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(OB.ink2)
            sheetTextBox(placeholder: placeholder, text: text, monospace: monospace)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sheetTextBox(placeholder: String, text: Binding<String>, monospace: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(monospace ? .system(size: 12, design: .monospaced) : .system(size: 12.5))
            .foregroundColor(OB.ink)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VaultStyle.recessedSurface)
            )
    }

    private func pickApplication() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "选择应用"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        entry.applyApplication(url)
        errorText = ""
    }
}
