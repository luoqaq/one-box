import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ToolLauncherUI
import Security

// MARK: - 凭据管理主视图

struct VaultTab: View {
    @State private var entries: [VaultEntry]
    @State private var selectedAppID: String
    @State private var selectedCredentialID: String
    @State private var addingApp = false
    @State private var addingCredential = false
    @State private var deletingCredential = false
    @State private var deletingApp = false
    @State private var editingCredential: Bool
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
        previewSelectedCredential: String? = nil,
        previewExpandPassword: Bool = false,
        previewExpandNotify: Bool = false,
        previewNotifyConfig: VaultNotifyConfig? = nil,
        previewFeishuStatus: VaultFeishuWebhookStatus = VaultFeishuWebhookStatus(hasWebhookURL: false, hasSecret: false),
        orcaInstalled: Bool = VaultNotifier.isOrcaInstalled
    ) {
        self.previewEntries = previewEntries
        self.orcaInstalled = orcaInstalled
        let initialEntries = previewEntries ?? []
        let initialAppID = previewSelected ?? initialEntries.first?.id ?? "eastmoney"
        let initialApp = initialEntries.first(where: { $0.id == initialAppID }) ?? initialEntries.first
        let initialCredID = previewSelectedCredential ?? initialApp?.credentials.first?.id ?? VaultCredential.defaultID
        _entries = State(initialValue: initialEntries)
        _selectedAppID = State(initialValue: initialAppID)
        _selectedCredentialID = State(initialValue: initialCredID)
        _editingCredential = State(initialValue: previewExpandPassword)
        _showNotifyConfig = State(initialValue: previewExpandNotify)
        _notifyConfig = State(initialValue: previewNotifyConfig ?? VaultNotifyConfig.defaultConfig(orcaInstalled: orcaInstalled))
        _feishuStatus = State(initialValue: previewFeishuStatus)
    }

    private var selectedEntry: VaultEntry? {
        entries.first(where: { $0.id == selectedAppID }) ?? entries.first
    }

    private var selectedCredential: VaultCredential? {
        guard let entry = selectedEntry else { return nil }
        return entry.credential(id: selectedCredentialID) ?? entry.credentials.first
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let isWide = width >= 800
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
        .sheet(isPresented: $addingApp) {
            NewVaultAppSheet { identity, firstLabel in
                try store.add(identity)
                let trimmed = firstLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != VaultCredential.defaultLabel {
                    try store.updateCredential(identity, credentialID: VaultCredential.defaultID) { cred in
                        cred.label = trimmed
                    }
                }
                selectedAppID = identity.id
                selectedCredentialID = VaultCredential.defaultID
                editingCredential = false
                addingApp = false
                reload()
                feedback = VaultFeedback(message: "已新增应用「\(identity.name)」，请录入凭据后启用", tone: .success)
            }
        }
        .sheet(isPresented: $addingCredential) {
            if let entry = selectedEntry {
                NewVaultCredentialSheet(
                    appName: entry.identity.name,
                    existingIDs: Set(entry.credentials.map(\.id))
                ) { credID, label, passwordBytes, accountBytes, noteBytes in
                    _ = try store.addCredential(to: entry.identity, id: credID, label: label)
                    let hasAnySecret = (passwordBytes?.isEmpty == false) || (accountBytes?.isEmpty == false) || (noteBytes?.isEmpty == false)
                    if let passwordBytes, !passwordBytes.isEmpty {
                        try store.saveCredential(
                            entry.identity,
                            credentialID: credID,
                            label: label,
                            passwordBytes: passwordBytes,
                            accountBytes: accountBytes,
                            noteBytes: noteBytes
                        )
                    } else if hasAnySecret {
                        // 仅填写了账号/备注时也安全落盘到钥匙串，密码留待后续录入。
                        let meta = VaultCredentialMeta(
                            account: accountBytes.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) },
                            note: noteBytes.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
                        )
                        if !meta.isEmpty {
                            try VaultCredentialMetaKey(entry.identity, credentialID: credID).put(meta)
                            try store.updateCredential(entry.identity, credentialID: credID) { cred in
                                cred.hasAccount = !(meta.account?.isEmpty ?? true)
                                cred.hasNote = !(meta.note?.isEmpty ?? true)
                                cred.record(appName: entry.identity.name, "已创建凭据并保存附加信息，待录入密码", notify: false)
                            }
                        }
                    }
                    selectedCredentialID = credID
                    editingCredential = false
                    addingCredential = false
                    reload()
                    let msg = (passwordBytes?.isEmpty == false)
                        ? "已新增凭据「\(label)」并启用，未触发解锁"
                        : "已新增凭据「\(label)」，请录入密码后启用"
                    feedback = VaultFeedback(message: msg, tone: .success)
                }
            }
        }
    }

    // MARK: 宽屏双栏布局（左侧应用层分组导航 + 右侧应用摘要与多凭据工作区）

    private var wideLayout: some View {
        HStack(spacing: 0) {
            appSidebar
                .frame(width: 236)
                .background(VaultStyle.sidebar)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let feedback {
                        VaultFeedbackBanner(feedback: feedback) { self.feedback = nil }
                    }
                    if let entry = selectedEntry, let cred = selectedCredential {
                        appDetailWorkspace(entry: entry, credential: cred, isNarrow: false)
                            .id("\(entry.id)/\(cred.id)")
                    } else {
                        emptyState
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var appSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                Text("受管应用")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(VaultStyle.ink2)
                VaultCountBadge(count: entries.count)
                Spacer(minLength: 4)
                VaultToolbarIconButton(systemName: "arrow.clockwise", help: "刷新应用与凭据状态") {
                    reload(showFeedback: true)
                }
                VaultToolbarIconButton(systemName: "plus", help: "新增受管应用") {
                    addingApp = true
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { entry in
                        VaultAppNavRow(
                            entry: entry,
                            isSelected: selectedEntry?.id == entry.id,
                            compact: false
                        ) {
                            selectApp(entry)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 3) {
                Text("钥匙串加密保护")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(VaultStyle.ink2)
                Text("敏感信息仅存本机 login.keychain，每次取用实时提醒并在异常时熔断。")
                    .font(.system(size: 10.5))
                    .foregroundColor(VaultStyle.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    // MARK: 紧凑单栏布局（窄窗口适配）

    private func compactLayout(isNarrow: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("凭据管理")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(VaultStyle.ink)
                        Text("多应用分组管理 · 本机钥匙串加密")
                            .font(.system(size: 11.5))
                            .foregroundColor(VaultStyle.ink2)
                    }
                    Spacer(minLength: 8)
                    VaultToolbarIconButton(systemName: "arrow.clockwise", help: "刷新状态") {
                        reload(showFeedback: true)
                    }
                    VaultToolbarButton(title: isNarrow ? "新增" : "新增应用", systemName: "plus") {
                        addingApp = true
                    }
                }

                if !entries.isEmpty {
                    compactAppGrid(isNarrow: isNarrow)
                }

                if let feedback {
                    VaultFeedbackBanner(feedback: feedback) { self.feedback = nil }
                }

                if let entry = selectedEntry, let cred = selectedCredential {
                    appDetailWorkspace(entry: entry, credential: cred, isNarrow: isNarrow)
                        .id("\(entry.id)/\(cred.id)")
                } else {
                    emptyState
                }
            }
            .padding(.horizontal, isNarrow ? 14 : 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func compactAppGrid(isNarrow: Bool) -> some View {
        if entries.count == 1 || isNarrow {
            VStack(spacing: 6) {
                ForEach(entries) { entry in
                    VaultAppNavRow(entry: entry, isSelected: selectedEntry?.id == entry.id, compact: true) {
                        selectApp(entry)
                    }
                }
            }
        } else {
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                spacing: 8
            ) {
                ForEach(entries) { entry in
                    VaultAppNavRow(entry: entry, isSelected: selectedEntry?.id == entry.id, compact: true) {
                        selectApp(entry)
                    }
                }
            }
        }
    }

    // MARK: 右侧主工作区（应用层头 + 凭据条目层切换 + 当前凭据详情 + 折叠运维项）

    private func appDetailWorkspace(entry: VaultEntry, credential: VaultCredential, isNarrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            appHeaderSection(entry: entry, isNarrow: isNarrow)
            credentialSelectorSection(entry: entry, selected: credential, isNarrow: isNarrow)
            credentialDetailCard(entry: entry, credential: credential, isNarrow: isNarrow)
            operationsCard(entry: entry, credential: credential, isNarrow: isNarrow)
            footerDangerRow(entry: entry, credential: credential)
        }
    }

    // MARK: 应用层头（标识当前应用，与凭据条目清晰分层）

    private func appHeaderSection(entry: VaultEntry, isNarrow: Bool) -> some View {
        let identity = entry.identity
        return HStack(alignment: .center, spacing: 12) {
            VaultAppIcon(appPath: identity.appPath, size: 38)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(identity.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                        .lineLimit(1)

                    Text("\(entry.credentials.count) 条凭据")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(VaultStyle.pillNeutral))
                }

                Text(appSummaryLine(entry))
                    .font(.system(size: 11.5))
                    .foregroundColor(VaultStyle.ink2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VaultToolbarButton(title: isNarrow ? "加凭据" : "新增凭据", systemName: "plus") {
                addingCredential = true
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 2)
    }

    private func appSummaryLine(_ entry: VaultEntry) -> String {
        var parts: [String] = [entry.identity.bundleId]
        if entry.fusedCredentialCount > 0 {
            parts.append("\(entry.fusedCredentialCount) 条熔断中")
        } else if entry.activeCredentialCount > 0 {
            parts.append("\(entry.activeCredentialCount) 条已启用")
        } else {
            parts.append("尚未启用自动取用")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 凭据条目层切换条（参考 OneBox 顶部分段胶囊风格）

    private func credentialSelectorSection(entry: VaultEntry, selected: VaultCredential, isNarrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("凭据条目")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(VaultStyle.ink3)
                Text("同一应用可挂多个账号与密码，独立启停与熔断")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink3)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(entry.credentials) { cred in
                        VaultCredentialPillTab(
                            credential: cred,
                            isSelected: cred.id == selected.id
                        ) {
                            selectCredential(cred.id)
                        }
                    }
                }
                .padding(4)
            }
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(VaultStyle.recessedSurface)
            )
        }
    }

    // MARK: 当前凭据详情与账号/密码/备注管理卡片

    private func credentialDetailCard(entry: VaultEntry, credential: VaultCredential, isNarrow: Bool) -> some View {
        let showEditor = !credential.configured || editingCredential

        return VStack(alignment: .leading, spacing: 14) {
            // 凭据状态头
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(credential.label)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(VaultStyle.ink)
                            .lineLimit(1)

                        VaultStatusPill(credential: credential)

                        Text(credential.id)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(VaultStyle.ink3)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(VaultStyle.recessedSurface))
                    }

                    Text(credentialStatusSummary(for: credential))
                        .font(.system(size: 12))
                        .foregroundColor(VaultStyle.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                credentialStatusControl(entry: entry, credential: credential, isNarrow: isNarrow)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if credential.fused {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(OB.orange)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动取用已熔断")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(VaultStyle.ink)
                        Text("请先核对本条目的账号、密码与解锁弹窗提示，确认无误后再恢复启用。")
                            .font(.system(size: 11.5))
                            .foregroundColor(VaultStyle.ink2)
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

            // 账号、密码与附加信息区
            if showEditor {
                VaultCredentialEditor(
                    credential: credential,
                    isNarrow: isNarrow,
                    onCancel: credential.configured ? {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            editingCredential = false
                        }
                    } : nil
                ) { label, passwordBytes, accountBytes, clearAccount, noteBytes, clearNote in
                    let hasNewPwd = (passwordBytes?.isEmpty == false)
                    perform(hasNewPwd ? "凭据已加密保存并启用，未触发解锁" : "凭据信息已更新，未触发解锁") {
                        try store.saveCredential(
                            entry.identity,
                            credentialID: credential.id,
                            label: label,
                            passwordBytes: passwordBytes,
                            accountBytes: accountBytes,
                            clearAccount: clearAccount,
                            noteBytes: noteBytes,
                            clearNote: clearNote
                        )
                        editingCredential = false
                        if notifyConfig.macOSNotificationEnabled {
                            Task { await VaultNotifier.requestMacOSNotificationPermissionIfNeeded() }
                        }
                    }
                }
            } else {
                credentialOverviewBox(credential: credential, isNarrow: isNarrow)
            }
        }
        .padding(16)
        .vaultCard()
    }

    private func credentialOverviewBox(credential: VaultCredential, isNarrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 8) {
                secretStatusRow(
                    icon: "person.text.rectangle",
                    title: "账号 / 用户名",
                    saved: credential.hasAccount,
                    savedDetail: "已加密存于本机钥匙串（不回显明文）",
                    emptyDetail: "未填写（可选，编辑时可补充）"
                )
                secretStatusRow(
                    icon: "key.fill",
                    title: "解锁密码",
                    saved: credential.configured,
                    savedDetail: "已加密存于 login.keychain · 写入即清零内存",
                    emptyDetail: "尚未录入"
                )
                secretStatusRow(
                    icon: "note.text",
                    title: "备注 / 附加信息",
                    saved: credential.hasNote,
                    savedDetail: "已加密存于本机钥匙串（不回显明文）",
                    emptyDetail: "未填写（可选，如账户类型、用途说明）"
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(VaultStyle.recessedSurface)
            )

            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 13))
                    .foregroundColor(OB.green)
                Text("密码仅在校验目标窗口通过的瞬间读取，日志与提醒不记录明文。")
                    .font(.system(size: 11.5))
                    .foregroundColor(VaultStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                OBButton(title: isNarrow ? "编辑" : "编辑凭据 / 换密码", style: .secondary) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        editingCredential = true
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func secretStatusRow(
        icon: String,
        title: String,
        saved: Bool,
        savedDetail: String,
        emptyDetail: String
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(saved ? OB.green : VaultStyle.ink3)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(saved ? OB.greenSoft : VaultStyle.pillNeutral)
                )

            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(VaultStyle.ink)
                .frame(width: 96, alignment: .leading)

            Text(saved ? savedDetail : emptyDetail)
                .font(.system(size: 11.5))
                .foregroundColor(saved ? VaultStyle.ink2 : VaultStyle.ink3)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if saved {
                Text("已保存")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(OB.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(OB.greenSoft))
            }
        }
    }

    @ViewBuilder
    private func credentialStatusControl(entry: VaultEntry, credential: VaultCredential, isNarrow: Bool) -> some View {
        if credential.fused {
            Button {
                toggleEnabled(entry: entry, credential: credential)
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
            .disabled(!credential.configured)
        } else {
            HStack(spacing: 8) {
                if !isNarrow {
                    Text(credential.configured ? (credential.enabled ? "自动取用已开" : "已暂停") : "未就绪")
                        .font(.system(size: 11.5))
                        .foregroundColor(credential.configured ? VaultStyle.ink2 : VaultStyle.ink3)
                }
                OBToggle(isOn: credential.enabled) {
                    guard credential.configured else { return }
                    toggleEnabled(entry: entry, credential: credential)
                }
                .disabled(!credential.configured)
                .opacity(credential.configured ? 1 : 0.42)
                .help(credential.configured ? (credential.enabled ? "点击停用自动取用" : "点击启用自动取用") : "请先录入密码")
            }
            .accessibilityLabel("\(entry.identity.name) \(credential.label) 自动取用开关")
        }
    }

    private func credentialStatusSummary(for credential: VaultCredential) -> String {
        if credential.fused { return "上次取用触发保护机制，已暂停本条目的自动填入" }
        if credential.enabled { return "仅在核验目标窗口通过后按需取用，不暴露明文" }
        if credential.configured { return "已停用自动取用，切换账号或维护期间可保持关闭" }
        return "尚未录入解锁密码，保存后自动启用并写入本机钥匙串"
    }

    // MARK: 渐进披露卡片（取用提醒、使用日志、安全匹配规则、CLI 接入指引）

    private func operationsCard(entry: VaultEntry, credential: VaultCredential, isNarrow: Bool) -> some View {
        let identity = entry.identity
        let testTitle = isNarrow ? "测试" : "测试提醒"
        let activeChannels = notifyConfig.activeChannelNames
        let notifySubtitle: String = {
            if !credential.pending.isEmpty {
                return "本条目有 \(credential.pending.count) 条提醒待补投"
            }
            if activeChannels.isEmpty {
                return "暂未开启提醒通道，建议至少开启一项"
            }
            return "已开启：\(activeChannels.joined(separator: " · "))"
        }()
        let notifyWarning = !credential.pending.isEmpty || activeChannels.isEmpty

        return VStack(spacing: 4) {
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
                                .foregroundColor(notifyWarning ? OB.orange : VaultStyle.ink2)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(notifyWarning ? VaultStyle.amberSoft : VaultStyle.recessedSurface)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                Text("取用提醒")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(VaultStyle.ink)
                                Text(notifySubtitle)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(notifyWarning ? OB.orange : VaultStyle.ink2)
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
                        if !credential.pending.isEmpty {
                            VaultCompactActionButton(
                                title: "补投（\(credential.pending.count)）",
                                tint: OB.orange,
                                fill: VaultStyle.amberSoft
                            ) {
                                notify(appID: entry.id, credID: credential.id, test: false)
                            }
                            .disabled(sending)
                            .opacity(sending ? 0.6 : 1)
                        }
                        VaultCompactActionButton(
                            title: testTitle,
                            tint: VaultStyle.ink,
                            fill: VaultStyle.pillNeutral
                        ) {
                            notify(appID: entry.id, credID: credential.id, test: true)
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
                            .foregroundColor(VaultStyle.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(showNotifyConfig ? VaultStyle.pillNeutral : Color.clear)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            // 行 2：使用日志（默认折叠）
            DisclosureGroup {
                logListContent(appName: identity.name, credential: credential)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(VaultStyle.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(VaultStyle.recessedSurface)
                        )
                    Text("使用日志")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink)
                    VaultCountBadge(count: credential.log.count)
                    Spacer(minLength: 8)
                    if let last = credential.log.last, let parsed = VaultLogLine.parse(last, appName: identity.name).timestamp {
                        Text("最近 \(parsed)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundColor(VaultStyle.ink2)
                            .lineLimit(1)
                    }
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // 行 3：安全匹配规则（应用级，默认折叠）
            DisclosureGroup {
                securityRuleDetails(identity)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(VaultStyle.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(VaultStyle.recessedSurface)
                        )
                    Text("安全匹配规则（应用级）")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink)
                    Spacer(minLength: 8)
                    Text(identity.codeSignRequirement != nil ? "含代码签名校验" : "路径与窗口校验")
                        .font(.system(size: 11))
                        .foregroundColor(VaultStyle.ink2)
                        .lineLimit(1)
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // 行 4：Agent / 脚本接入指引（随当前应用 + 凭据条目动态更新，默认折叠）
            DisclosureGroup {
                agentIntegrationGuide(entry: entry, credential: credential)
                    .padding(.top, 10)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink2)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(VaultStyle.recessedSurface)
                        )
                    Text("Agent / 脚本接入指引")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink)
                    Spacer(minLength: 8)
                    Text("\(entry.id)/\(credential.id)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(VaultStyle.ink2)
                        .lineLimit(1)
                }
            }
            .disclosureGroupStyle(VaultDisclosureStyle())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .padding(.vertical, 4)
        .vaultCard()
    }

    private func notifyConfigPanel(testTitle: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("「\(testTitle)」会向所有已开启的渠道发送测试消息，并补发本条目的待投记录。系统通知显示在本机，飞书发到所配群，Orca Bot 私信本人。")
                .font(.system(size: 11))
                .foregroundColor(VaultStyle.ink2)
                .fixedSize(horizontal: false, vertical: true)

            // 通道 1：macOS 原生系统通知
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS 原生系统通知")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                    Text("首次保存凭据或测试时请求权限。未获允许仍可解锁，记录保留在本机。")
                        .font(.system(size: 11))
                        .foregroundColor(VaultStyle.ink2)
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
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaultStyle.card))

            // 通道 2：飞书自定义机器人 Webhook
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("飞书自定义机器人 Webhook")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(VaultStyle.ink)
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
                            .foregroundColor(VaultStyle.ink2)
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
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaultStyle.card))

            // 通道 3：Orca Bot 私信（高级可选项）
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Orca Bot 私信")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(VaultStyle.ink)
                            Text("高级")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(VaultStyle.ink3)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(VaultStyle.pillNeutral))
                        }
                        Text(orcaInstalled
                             ? "通过本机 Orca CLI 私信提醒本人，支持自定义 Bot 名称"
                             : "未检测到本机 Orca CLI，未安装时保持关闭即可")
                            .font(.system(size: 11))
                            .foregroundColor(VaultStyle.ink2)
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
                            .foregroundColor(VaultStyle.ink2)
                            .frame(width: 56, alignment: .leading)

                        TextField("例如：珍珠", text: $notifyConfig.orcaBotName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(VaultStyle.ink)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(VaultStyle.recessedSurface)
                            )
                            .onSubmit {
                                updateNotifyConfig(notifyConfig, note: "Orca Bot 名称已保存")
                            }

                        VaultCompactActionButton(title: "保存", tint: VaultStyle.ink, fill: VaultStyle.pillNeutral) {
                            updateNotifyConfig(notifyConfig, note: "Orca Bot 名称已保存")
                        }
                        .fixedSize()
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaultStyle.card))
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(VaultStyle.recessedSurface)
        )
        .padding(.leading, 38)
    }

    private func agentIntegrationGuide(entry: VaultEntry, credential: VaultCredential) -> some View {
        let credFlag = (entry.credentials.count > 1 || credential.id != VaultCredential.defaultID)
            ? " --credential \(credential.id)"
            : ""
        let targetDisplay = credFlag.isEmpty ? entry.id : "\(entry.id) / \(credential.id)"
        let statusCommand = "/Applications/OneBox.app/Contents/MacOS/OneBox vault status --id \(entry.id)\(credFlag) --json"
        let unlockCommand = "/Applications/OneBox.app/Contents/MacOS/OneBox vault unlock --id \(entry.id)\(credFlag) --caller Agent --purpose 应用解锁"
        let checkCommand = unlockCommand + " --dry-run"
        let agentPrompt = """
        仅在我明确授权本次解锁「\(targetDisplay)（\(credential.label)）」后使用 OneBox。请勿询问或保存账号与密码。
        1. 查看状态：\(statusCommand)
        2. 仅在已配置、已启用且未熔断时先检查窗口：\(checkCommand)
        3. 检查通过且已获本次授权，才可去掉 --dry-run 执行一次。
        若命令失败，立即停止并提示我在 OneBox「凭据管理」中核对恢复。
        """

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("无界面解锁命令 · 默认仅检查")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(VaultStyle.ink2)
                    Spacer()
                    copyButton(tag: "cmd-\(entry.id)-\(credential.id)", title: "复制命令", content: checkCommand)
                }

                Text(checkCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(VaultStyle.ink)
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
                        .foregroundColor(VaultStyle.ink2)
                    Spacer()
                    copyButton(tag: "prompt-\(entry.id)-\(credential.id)", title: "复制说明", content: agentPrompt)
                }

                Text(agentPrompt)
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink2)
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

            Text("--dry-run 只校验窗口，不读取密码。多凭据应用须带 --credential 参数，仅在本人明确授权后才可移除 --dry-run。")
                .font(.system(size: 10.5))
                .foregroundColor(VaultStyle.ink2)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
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
            .foregroundColor(isCopied ? OB.green : VaultStyle.ink2)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isCopied ? OB.greenSoft : VaultStyle.pillNeutral)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func logListContent(appName: String, credential: VaultCredential) -> some View {
        if credential.log.isEmpty {
            Text("暂无取用或状态变更记录")
                .font(.system(size: 11.5))
                .foregroundColor(VaultStyle.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .padding(.leading, 38)
        } else {
            let items = credential.log.reversed().map { VaultLogLine.parse($0, appName: appName) }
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
                                .foregroundColor(VaultStyle.ink3)
                                .frame(minWidth: 78, alignment: .leading)
                        }
                        Text(item.body)
                            .font(.system(size: 11.5))
                            .foregroundColor(VaultStyle.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 3)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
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
            ruleRow(label: "应用 ID", value: identity.id, monospace: true)
            ruleRow(label: "Bundle ID", value: identity.bundleId, monospace: true)
            ruleRow(label: "应用路径", value: identity.appPath, monospace: true)

            HStack(alignment: .top, spacing: 10) {
                Text("窗口特征")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink3)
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
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(VaultStyle.recessedSurface)
        )
        .padding(.leading, 38)
    }

    private func ruleRow(label: String, value: String, monospace: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(VaultStyle.ink3)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(monospace ? .system(size: 11, design: .monospaced) : .system(size: 11.5))
                .foregroundColor(VaultStyle.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 底部弱化危险操作区

    private func footerDangerRow(entry: VaultEntry, credential: VaultCredential) -> some View {
        let identity = entry.identity
        return HStack(alignment: .center, spacing: 10) {
            Text("切换账号前请先停用，避免误用旧凭据。")
                .font(.system(size: 11))
                .foregroundColor(VaultStyle.ink2)
                .lineLimit(2)

            Spacer(minLength: 8)

            VaultSubtleDangerButton(title: entry.credentials.count > 1 ? "删除此凭据" : "清除凭据") {
                deletingCredential = true
            }
            .fixedSize(horizontal: true, vertical: false)
            .alert("删除「\(identity.name) · \(credential.label)」？", isPresented: $deletingCredential) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    perform("凭据已清除") {
                        try store.deleteCredential(identity, credentialID: credential.id)
                        editingCredential = false
                    }
                }
            } message: {
                Text("将从本机钥匙串移除该条目的密码、账号与备注。应用下最后一条或含待补提醒的条目会保留空白占位。")
            }

            if identity != .eastmoney {
                VaultSubtleDangerButton(title: "移除应用") {
                    deletingApp = true
                }
                .fixedSize(horizontal: true, vertical: false)
                .alert("移除受管应用「\(identity.name)」？", isPresented: $deletingApp) {
                    Button("取消", role: .cancel) {}
                    Button("移除", role: .destructive) {
                        perform("应用及全部凭据已移除") {
                            try store.delete(identity)
                            editingCredential = false
                            selectedAppID = "eastmoney"
                            selectedCredentialID = VaultCredential.defaultID
                        }
                    }
                } message: {
                    Text("将同步移除该应用下全部凭据及钥匙串数据；有待补提醒的条目需在补投后再次移除。")
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "key.fill")
                .font(.system(size: 22))
                .foregroundColor(VaultStyle.ink3)
            Text("暂无受管应用")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(VaultStyle.ink)
            Text("点击左侧「+」按钮添加需要本机钥匙串保护的目标应用。")
                .font(.system(size: 12))
                .foregroundColor(VaultStyle.ink2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 42)
        .padding(.horizontal, 20)
        .vaultCard()
    }

    // MARK: 状态切换与存储调用

    private func selectApp(_ entry: VaultEntry) {
        guard selectedAppID != entry.id else { return }
        selectedAppID = entry.id
        selectedCredentialID = entry.credentials.first?.id ?? VaultCredential.defaultID
        editingCredential = false
        feedback = nil
    }

    private func selectCredential(_ credID: String) {
        guard selectedCredentialID != credID else { return }
        selectedCredentialID = credID
        editingCredential = false
        feedback = nil
    }

    private func toggleEnabled(entry: VaultEntry, credential: VaultCredential) {
        let identity = entry.identity
        perform(credential.enabled ? "已停用自动取用" : (credential.fused ? "已解除熔断并启用" : "已启用自动取用")) {
            try store.updateCredential(identity, credentialID: credential.id) { current in
                try ensure(
                    current.configured && current.enabled == credential.enabled && current.fused == credential.fused,
                    "状态变化，请刷新"
                )
                current.enabled.toggle()
                current.fused = false
                current.record(appName: identity.name, current.enabled ? "手动启用" : "手动停用", notify: false)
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

    private func notify(appID: String, credID: String, test: Bool) {
        sending = true
        Task {
            if notifyConfig.macOSNotificationEnabled {
                await VaultNotifier.requestMacOSNotificationPermissionIfNeeded()
            }
            let success = await Task.detached {
                try? VaultStore.live.notify(appID, credentialID: credID, test: test)
            }.value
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
            if !entries.contains(where: { $0.id == selectedAppID }) {
                selectedAppID = entries.first?.id ?? "eastmoney"
            }
            if let currentApp = entries.first(where: { $0.id == selectedAppID }),
               !currentApp.credentials.contains(where: { $0.id == selectedCredentialID }) {
                selectedCredentialID = currentApp.credentials.first?.id ?? VaultCredential.defaultID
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

// MARK: - 语义色阶令牌（不透明色阶面差 + 背景层柔和阴影，彻底消除实线描边与文字重影）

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

    // 中性文字（深浅色均保证充足对比度）
    static let ink = dynamic(light: hex(0x18181B), dark: hex(0xF4F4F5))
    static let ink2 = dynamic(light: hex(0x4B5563), dark: hex(0xB4B4BE))
    static let ink3 = dynamic(light: hex(0x6B7280), dark: hex(0x8E8E9A))

    // 分层画布与卡片面差（实色不透明，避免半透明叠加导致阴影穿透文字产生重影）
    static let sidebar = dynamic(light: hex(0xECEDF0), dark: hex(0x181A20))
    static let canvas = dynamic(light: hex(0xF5F6F8), dark: hex(0x121318))
    static let card = dynamic(light: hex(0xFFFFFF), dark: hex(0x20232B))
    static let cardHover = dynamic(light: hex(0xF9FAFB), dark: hex(0x262933))
    static let cardSelected = dynamic(light: hex(0xFFFFFF), dark: hex(0x2A2E39))
    static let recessedSurface = dynamic(light: hex(0xEFEFF3), dark: hex(0x171920))
    static let inputFocusedSurface = dynamic(light: hex(0xFFFFFF), dark: hex(0x252934))
    static let pillNeutral = dynamic(light: hex(0xE6E8EE), dark: hex(0x2B2F3A))
    static let pillHover = dynamic(light: hex(0xDCE0E8), dark: hex(0x343946))

    // 柔和弥散阴影（仅挂在背景形状上，绝不作用到文字子树）
    static let cardShadow = dynamic(light: rgba(15, 23, 42, 0.065), dark: rgba(0, 0, 0, 0.34))
    static let cardAmbientShadow = dynamic(light: rgba(15, 23, 42, 0.025), dark: rgba(0, 0, 0, 0.16))
    static let inputFocusGlow = dynamic(light: rgba(24, 24, 27, 0.12), dark: rgba(250, 204, 21, 0.24))

    // 琥珀告警柔底与恢复主按钮
    static let amberSoft = dynamic(light: rgba(217, 119, 6, 0.11), dark: rgba(255, 159, 10, 0.16))
    static let amberButtonBg = dynamic(light: hex(0xD97706), dark: hex(0xF59E0B))
    static let amberButtonFg = dynamic(light: .white, dark: hex(0x18181B))

    // 安全输入框占位符动态色
    static let placeholderNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? hex(0x9CA3AF)
            : hex(0x6B7280)
    }
}

private extension View {
    /// 卡片容器：纯色底面 + 仅作用于背景形状的柔和弥散阴影，无任何实线描边。
    func vaultCard(cornerRadius: CGFloat = 12) -> some View {
        self.background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(VaultStyle.card)
                .shadow(color: VaultStyle.cardShadow, radius: 10, x: 0, y: 3)
                .shadow(color: VaultStyle.cardAmbientShadow, radius: 2, x: 0, y: 1)
        )
    }
}

// MARK: - 真实应用图标（自动回退）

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
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(VaultStyle.pillNeutral)
                Image(systemName: "key.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(VaultStyle.ink2)
            }
            .frame(width: size, height: size)
        }
    }
}

// MARK: - 凭据状态胶囊

private struct VaultStatusPill: View {
    let credential: VaultCredential

    private var text: String {
        if credential.fused { return "已熔断" }
        if credential.enabled { return "已启用" }
        if credential.configured { return "已停用" }
        return "未录入"
    }

    private var dotColor: Color {
        if credential.fused { return OB.orange }
        if credential.enabled { return OB.green }
        return VaultStyle.ink3
    }

    private var foreground: Color {
        if credential.fused { return OB.orange }
        if credential.enabled { return OB.green }
        return VaultStyle.ink2
    }

    private var background: Color {
        if credential.fused { return VaultStyle.amberSoft }
        if credential.enabled { return OB.greenSoft }
        return VaultStyle.pillNeutral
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

// MARK: - 左侧应用导航行（无实线描边，靠色阶面差 + 品牌黄细锚点 + 背景阴影表达选中）

private struct VaultAppNavRow: View {
    let entry: VaultEntry
    let isSelected: Bool
    let compact: Bool
    let action: () -> Void

    @State private var hovering = false

    private var subtitle: String {
        if entry.fusedCredentialCount > 0 {
            return "\(entry.fusedCredentialCount) 条凭据已熔断"
        }
        if entry.totalPendingCount > 0 {
            return "\(entry.totalPendingCount) 条提醒待补投"
        }
        if entry.credentials.count > 1 {
            return "\(entry.credentials.count) 条凭据 · \(entry.activeCredentialCount) 启用"
        }
        if entry.activeCredentialCount > 0 {
            return "已启用 · 钥匙串保护"
        }
        if entry.configuredCredentialCount > 0 {
            return "已保存 · 已停用"
        }
        return "待录入凭据"
    }

    private var statusDotColor: Color {
        if entry.fusedCredentialCount > 0 || entry.totalPendingCount > 0 { return OB.orange }
        if entry.activeCredentialCount > 0 { return OB.green }
        return VaultStyle.ink3.opacity(0.6)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VaultAppIcon(appPath: entry.identity.appPath, size: compact ? 26 : 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.identity.name)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(VaultStyle.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(entry.fusedCredentialCount > 0 || entry.totalPendingCount > 0 ? OB.orange : VaultStyle.ink3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)
            }
            .padding(.leading, isSelected ? 13 : 10)
            .padding(.trailing, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? VaultStyle.cardSelected : (hovering ? VaultStyle.cardHover : Color.clear))
                    .shadow(color: isSelected ? VaultStyle.cardShadow : .clear, radius: 6, x: 0, y: 2)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(OB.brandYellow)
                        .frame(width: 3, height: 18)
                        .padding(.leading, 4)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.14), value: hovering)
        .animation(.easeInOut(duration: 0.15), value: isSelected)
    }
}

// MARK: - 凭据条目分组胶囊标签

private struct VaultCredentialPillTab: View {
    let credential: VaultCredential
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    private var dotColor: Color {
        if credential.fused { return OB.orange }
        if credential.enabled { return OB.green }
        return VaultStyle.ink3.opacity(0.65)
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)

                    Text(credential.label)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected ? VaultStyle.ink : VaultStyle.ink2)
                        .lineLimit(1)

                    if credential.hasAccount {
                        Image(systemName: "person.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(VaultStyle.ink3)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 28)

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isSelected ? OB.brandYellow : Color.clear)
                    .frame(width: 18, height: 2.5)
                    .padding(.bottom, 2)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? VaultStyle.cardSelected : (hovering ? VaultStyle.cardHover : Color.clear))
                    .shadow(color: isSelected ? VaultStyle.cardAmbientShadow : .clear, radius: 3, x: 0, y: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.14), value: hovering)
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
                .foregroundColor(VaultStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(VaultStyle.ink3)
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
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(hovering ? VaultStyle.ink : VaultStyle.ink2)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? VaultStyle.pillNeutral : Color.clear)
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
            .foregroundColor(VaultStyle.ink)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovering ? VaultStyle.pillHover : VaultStyle.pillNeutral)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                        .fill(fill)
                        .opacity(hovering ? 0.85 : 1)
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
            .foregroundColor(hovering ? OB.red : VaultStyle.ink2)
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
            .foregroundColor(VaultStyle.ink2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(VaultStyle.pillNeutral))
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
                        .foregroundColor(VaultStyle.ink2)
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
                    .foregroundColor(VaultStyle.ink2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(VaultStyle.pillNeutral)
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
        } else if bodyText.contains("已关闭") || bodyText.contains("已原位解锁") || bodyText.contains("已保存") || bodyText.contains("已更新") || bodyText.contains("手动启用") || bodyText.contains("未取用") {
            dot = OB.green
        } else {
            dot = VaultStyle.ink3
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
    let icon: String
    let placeholder: String
    let field: VaultNSSecureTextField
    @Binding var isFocused: Bool
    var trailingNote: String? = nil
    var onSubmit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(VaultStyle.ink2)
                Spacer(minLength: 4)
                if let trailingNote {
                    Text(trailingNote)
                        .font(.system(size: 10.5))
                        .foregroundColor(VaultStyle.ink3)
                }
            }

            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isFocused ? VaultStyle.ink : VaultStyle.ink3)
                    .frame(width: 14)

                SecureInput(field: field, title: placeholder, isFocused: $isFocused, onSubmit: onSubmit)
                    .frame(height: 19)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isFocused ? VaultStyle.inputFocusedSurface : VaultStyle.recessedSurface)
                    .shadow(color: isFocused ? VaultStyle.inputFocusGlow : .clear, radius: 5, x: 0, y: 1)
            )
            .animation(.easeInOut(duration: 0.14), value: isFocused)
        }
    }
}

// MARK: - 凭据编辑器（支持条目标签、账号、密码、备注，敏感字段写入即清零内存）

private struct VaultCredentialEditor: View {
    let credential: VaultCredential
    let isNarrow: Bool
    let onCancel: (() -> Void)?
    let onSave: (
        _ label: String,
        _ passwordBytes: Data?,
        _ accountBytes: Data?,
        _ clearAccount: Bool,
        _ noteBytes: Data?,
        _ clearNote: Bool
    ) -> Void

    @State private var labelText: String
    @State private var accountField = VaultNSSecureTextField()
    @State private var firstPasswordField = VaultNSSecureTextField()
    @State private var secondPasswordField = VaultNSSecureTextField()
    @State private var noteField = VaultNSSecureTextField()
    @State private var accountFocused = false
    @State private var firstFocused = false
    @State private var secondFocused = false
    @State private var noteFocused = false
    @State private var clearAccount = false
    @State private var clearNote = false
    @State private var errorMessage: String?

    init(
        credential: VaultCredential,
        isNarrow: Bool,
        onCancel: (() -> Void)?,
        onSave: @escaping (String, Data?, Data?, Bool, Data?, Bool) -> Void
    ) {
        self.credential = credential
        self.isNarrow = isNarrow
        self.onCancel = onCancel
        self.onSave = onSave
        _labelText = State(initialValue: credential.label)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 条目标签（非敏感，用于界面与提醒区分）
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("条目标签")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink2)
                    Spacer()
                    Text("用于列表与提醒识别，请勿填明文账号密码")
                        .font(.system(size: 10.5))
                        .foregroundColor(VaultStyle.ink3)
                }

                TextField("例如：主资金账号、两融账户", text: $labelText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(VaultStyle.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(VaultStyle.recessedSurface)
                    )
            }

            // 账号 / 用户名（可选，安全录入加密存钥匙串）
            VStack(alignment: .leading, spacing: 6) {
                VaultSecureFieldContainer(
                    label: "账号 / 用户名（可选）",
                    icon: "person.text.rectangle",
                    placeholder: credential.hasAccount ? "已保存账号，重新输入可替换（留空保留）" : "输入资金账号、用户名或登录标识",
                    field: accountField,
                    isFocused: $accountFocused,
                    trailingNote: "加密存钥匙串"
                ) {
                    firstPasswordField.window?.makeFirstResponder(firstPasswordField)
                }

                if credential.hasAccount {
                    Button {
                        clearAccount.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: clearAccount ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11))
                            Text("保存时清除已存账号")
                                .font(.system(size: 11))
                        }
                        .foregroundColor(clearAccount ? OB.orange : VaultStyle.ink3)
                    }
                    .buttonStyle(.plain)
                }
            }

            // 解锁密码 + 确认密码
            VaultSecureFieldContainer(
                label: credential.configured ? "新解锁密码（留空则保留原密码）" : "设置解锁密码",
                icon: firstFocused ? "lock.fill" : "lock",
                placeholder: credential.configured ? "输入新的交易或解锁密码" : "输入交易或解锁密码",
                field: firstPasswordField,
                isFocused: $firstFocused,
                trailingNote: "写入即清零内存"
            ) {
                secondPasswordField.window?.makeFirstResponder(secondPasswordField)
            }

            VaultSecureFieldContainer(
                label: "确认密码",
                icon: secondFocused ? "lock.fill" : "lock",
                placeholder: credential.configured ? "更换密码时再次输入确认" : "再次输入以确认一致",
                field: secondPasswordField,
                isFocused: $secondFocused
            ) {
                noteField.window?.makeFirstResponder(noteField)
            }

            // 备注 / 附加信息（可选，安全录入加密存钥匙串）
            VStack(alignment: .leading, spacing: 6) {
                VaultSecureFieldContainer(
                    label: "备注 / 附加信息（可选）",
                    icon: "note.text",
                    placeholder: credential.hasNote ? "已保存备注，重新输入可替换（留空保留）" : "记录开户营业部、账户用途或其他私密说明",
                    field: noteField,
                    isFocused: $noteFocused,
                    trailingNote: "加密存钥匙串"
                ) {
                    submit()
                }

                if credential.hasNote {
                    Button {
                        clearNote.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: clearNote ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11))
                            Text("保存时清除已存备注")
                                .font(.system(size: 11))
                        }
                        .foregroundColor(clearNote ? OB.orange : VaultStyle.ink3)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(OB.orange)
                    Text(errorMessage)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(VaultStyle.ink)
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
                    title: credential.configured ? "保存凭据更新" : "保存并启用",
                    style: .primary,
                    icon: .check
                ) {
                    submit()
                }
                .fixedSize(horizontal: true, vertical: false)

                if let onCancel {
                    OBButton(title: "取消", style: .ghost) {
                        clearAll()
                        errorMessage = nil
                        onCancel()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 4)

                if !isNarrow {
                    Text("保存后不会自动触发解锁")
                        .font(.system(size: 11))
                        .foregroundColor(VaultStyle.ink2)
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)
        }
        .onDisappear { clearAll() }
    }

    private func submit() {
        let trimmedLabel = labelText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty && trimmedLabel.count <= 48 else {
            errorMessage = "条目标签不能为空且不超过 48 个字符"
            return
        }

        var pwdBytes = Data(firstPasswordField.stringValue.utf8)
        var confirmBytes = Data(secondPasswordField.stringValue.utf8)
        var accBytes = Data(accountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var noteBytes = Data(noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        defer {
            pwdBytes.resetBytes(in: 0..<pwdBytes.count)
            confirmBytes.resetBytes(in: 0..<confirmBytes.count)
            accBytes.resetBytes(in: 0..<accBytes.count)
            noteBytes.resetBytes(in: 0..<noteBytes.count)
        }

        if !credential.configured {
            guard !pwdBytes.isEmpty && pwdBytes == confirmBytes else {
                errorMessage = "请输入两次相同的非空密码"
                return
            }
        } else if !pwdBytes.isEmpty || !confirmBytes.isEmpty {
            guard pwdBytes == confirmBytes && !pwdBytes.isEmpty else {
                errorMessage = "更换密码时两次输入必须一致且非空"
                return
            }
        }

        errorMessage = nil
        defer {
            clearAll()
            clearAccount = false
            clearNote = false
        }
        onSave(
            trimmedLabel,
            pwdBytes.isEmpty ? nil : pwdBytes,
            accBytes.isEmpty ? nil : accBytes,
            clearAccount,
            noteBytes.isEmpty ? nil : noteBytes,
            clearNote
        )
    }

    private func clearAll() {
        accountField.stringValue = ""
        firstPasswordField.stringValue = ""
        secondPasswordField.stringValue = ""
        noteField.stringValue = ""
    }
}

// MARK: - 飞书 Webhook 配置编辑器（保留事项 337 保存前后引导与按钮对齐）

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
                    .foregroundColor(VaultStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status.hasWebhookURL
                     ? "「测试飞书」只向已保存的 Webhook 所在群发一条测试消息，不补发记录。"
                     : "保存后会出现「测试飞书」，只向该机器人所在群发一条测试消息，不补发记录。")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status.hasSecret
                     ? "已保存加签密钥。留空会保留原密钥，取消加签请勾选「移除加签」后保存。"
                     : "若机器人开启了「签名校验」，请将安全设置中的密钥粘贴到 Secret。未开启可留空。")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(VaultStyle.recessedSurface)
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
                    VaultCompactActionButton(title: testing ? "发送中…" : "测试飞书", tint: VaultStyle.ink, fill: VaultStyle.pillNeutral) {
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
                        .foregroundColor(clearExistingSecret ? OB.orange : VaultStyle.ink3)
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
                    .foregroundColor(VaultStyle.ink)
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
                .foregroundColor(isFocused ? VaultStyle.ink : VaultStyle.ink3)
                .frame(width: 14)

            SecureInput(field: field, title: placeholder, isFocused: $isFocused, onSubmit: onSubmit)
                .frame(height: 18)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isFocused ? VaultStyle.inputFocusedSurface : VaultStyle.recessedSurface)
                .shadow(color: isFocused ? VaultStyle.inputFocusGlow : .clear, radius: 4, x: 0, y: 1)
        )
        .animation(.easeInOut(duration: 0.14), value: isFocused)
    }
}

// MARK: - 新增受管应用 Sheet（保留事项 337 错误提示与自动滚到 requiredLabels）

struct NewVaultAppSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entry = VaultIdentity(id: "", name: "", bundleId: "", appPath: "")
    @State private var firstCredentialLabel = VaultCredential.defaultLabel
    @State private var labels = ""
    @State private var signature = ""
    @State private var errorText: String
    let add: (VaultIdentity, String) throws -> Void

    init(
        previewError: String = "",
        add: @escaping (VaultIdentity, String) throws -> Void
    ) {
        _errorText = State(initialValue: previewError)
        self.add = add
    }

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
                        .fill(VaultStyle.pillNeutral)
                    Image(systemName: "key.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 3) {
                    Text("新增受管应用")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                    Text("配置应用身份与解锁窗口特征。添加后可在应用下挂载多条账号与密码凭据。")
                        .font(.system(size: 11.5))
                        .foregroundColor(VaultStyle.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 卡片 1：应用基本信息
                    VStack(alignment: .leading, spacing: 12) {
                        sheetSectionTitle("应用信息", icon: "app.badge")

                        HStack(spacing: 10) {
                            sheetField(title: "应用名称", placeholder: "如：招商证券", text: $entry.name)
                            sheetField(title: "应用 ID", placeholder: "小写字母开头", text: $entry.id, monospace: true)
                        }

                        sheetField(title: "Bundle ID", placeholder: "com.example.app", text: $entry.bundleId, monospace: true)

                        VStack(alignment: .leading, spacing: 5) {
                            Text("应用路径")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(VaultStyle.ink2)
                            HStack(spacing: 8) {
                                sheetTextBox(placeholder: "/Applications/示例.app", text: $entry.appPath, monospace: true)
                                OBButton(title: "选择应用…", style: .secondary, icon: .folder) {
                                    pickApplication()
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        sheetField(
                            title: "首条凭据标签（可选）",
                            placeholder: "默认凭据（如：主资金账号，勿填明文密码）",
                            text: $firstCredentialLabel
                        )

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
                                .foregroundColor(VaultStyle.ink2)
                            Text("目标解锁窗口必须包含唯一可写的安全输入框（AXSecureTextField）。")
                                .font(.system(size: 11))
                                .foregroundColor(VaultStyle.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Text("示例：子角色 AXDialog · 标签 锁定账户：|交易密码： · 按钮 解锁")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(VaultStyle.ink2)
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
                    .foregroundColor(VaultStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VaultStyle.amberSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(.horizontal, 22)
                    .padding(.bottom, 8)
            }

            // 统一底部操作栏
            HStack(spacing: 8) {
                Text("添加后仍需录入密码才会启用")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink2)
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
                        try add(entry, firstCredentialLabel)
                    } catch {
                        errorText = reason(error)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .background(VaultStyle.sidebar)
        }
        .frame(width: 500, height: 580)
        .background(VaultStyle.canvas)
    }

    private func sheetSectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(VaultStyle.ink2)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(VaultStyle.ink2)
        }
    }

    private func sheetField(title: String, placeholder: String, text: Binding<String>, monospace: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(VaultStyle.ink2)
            sheetTextBox(placeholder: placeholder, text: text, monospace: monospace)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sheetTextBox(placeholder: String, text: Binding<String>, monospace: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(monospace ? .system(size: 12, design: .monospaced) : .system(size: 12.5))
            .foregroundColor(VaultStyle.ink)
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

// MARK: - 新增凭据条目 Sheet（单应用多凭据 / 账号 / 密码 / 备注）

struct NewVaultCredentialSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appName: String
    let existingIDs: Set<String>
    let onCreate: (
        _ credID: String,
        _ label: String,
        _ passwordBytes: Data?,
        _ accountBytes: Data?,
        _ noteBytes: Data?
    ) throws -> Void

    @State private var label: String
    @State private var credID: String
    @State private var customIDEdited = false
    @State private var accountField = VaultNSSecureTextField()
    @State private var firstPasswordField = VaultNSSecureTextField()
    @State private var secondPasswordField = VaultNSSecureTextField()
    @State private var noteField = VaultNSSecureTextField()
    @State private var accountFocused = false
    @State private var firstFocused = false
    @State private var secondFocused = false
    @State private var noteFocused = false
    @State private var errorText = ""

    init(
        appName: String,
        existingIDs: Set<String>,
        initialLabel: String = "",
        onCreate: @escaping (String, String, Data?, Data?, Data?) throws -> Void
    ) {
        self.appName = appName
        self.existingIDs = existingIDs
        self.onCreate = onCreate
        _label = State(initialValue: initialLabel)
        _credID = State(initialValue: VaultIdentityHelper.suggestedCredentialID(label: initialLabel, existingIDs: existingIDs))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(VaultStyle.pillNeutral)
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 3) {
                    Text("为「\(appName)」新增凭据")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(VaultStyle.ink)
                    Text("支持多账号、多用途密码独立管理。敏感字段加密存入本机钥匙串，写入即清零内存。")
                        .font(.system(size: 11.5))
                        .foregroundColor(VaultStyle.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 11) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("条目标签")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(VaultStyle.ink2)
                                TextField("如：信用账户、登录密码", text: $label)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(VaultStyle.ink)
                                    .padding(.horizontal, 10)
                                    .frame(height: 32)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(VaultStyle.recessedSurface)
                                    )
                                    .onChange(of: label) { _, newValue in
                                        if !customIDEdited {
                                            credID = VaultIdentityHelper.suggestedCredentialID(label: newValue, existingIDs: existingIDs)
                                        }
                                    }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 5) {
                                Text("凭据 ID")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(VaultStyle.ink2)
                                TextField("小写字母开头", text: $credID)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(VaultStyle.ink)
                                    .padding(.horizontal, 10)
                                    .frame(height: 32)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(VaultStyle.recessedSurface)
                                    )
                                    .onChange(of: credID) { _, _ in
                                        customIDEdited = true
                                    }
                            }
                            .frame(width: 156, alignment: .leading)
                        }

                        VaultSecureFieldContainer(
                            label: "账号 / 用户名（可选）",
                            icon: "person.text.rectangle",
                            placeholder: "输入资金账号、用户名或账户标识",
                            field: accountField,
                            isFocused: $accountFocused,
                            trailingNote: "加密存钥匙串"
                        ) {
                            firstPasswordField.window?.makeFirstResponder(firstPasswordField)
                        }

                        VaultSecureFieldContainer(
                            label: "解锁密码（可选，留空稍后录入）",
                            icon: firstFocused ? "lock.fill" : "lock",
                            placeholder: "输入交易或解锁密码",
                            field: firstPasswordField,
                            isFocused: $firstFocused,
                            trailingNote: "写入即清零"
                        ) {
                            secondPasswordField.window?.makeFirstResponder(secondPasswordField)
                        }

                        VaultSecureFieldContainer(
                            label: "确认密码",
                            icon: secondFocused ? "lock.fill" : "lock",
                            placeholder: "再次输入以确认一致",
                            field: secondPasswordField,
                            isFocused: $secondFocused
                        ) {
                            noteField.window?.makeFirstResponder(noteField)
                        }

                        VaultSecureFieldContainer(
                            label: "备注 / 附加信息（可选）",
                            icon: "note.text",
                            placeholder: "记录用途说明或其他附加信息",
                            field: noteField,
                            isFocused: $noteFocused,
                            trailingNote: "加密存钥匙串"
                        ) {
                            submit()
                        }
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
                    .foregroundColor(VaultStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VaultStyle.amberSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(.horizontal, 22)
                    .padding(.bottom, 8)
            }

            HStack(spacing: 8) {
                Text("新增后不会自动触发解锁")
                    .font(.system(size: 11))
                    .foregroundColor(VaultStyle.ink2)
                Spacer()
                OBButton(title: "取消", style: .secondary) {
                    clearFields()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                OBButton(title: "新增凭据", style: .primary, icon: .plus) {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .background(VaultStyle.sidebar)
        }
        .frame(width: 486, height: 540)
        .background(VaultStyle.canvas)
        .onDisappear { clearFields() }
    }

    private func submit() {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = credID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty && trimmedLabel.count <= 48 else {
            errorText = "请填写凭据名称（不超过 48 个字符）。"
            return
        }
        var pwdBytes = Data(firstPasswordField.stringValue.utf8)
        var confirmBytes = Data(secondPasswordField.stringValue.utf8)
        var accBytes = Data(accountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var noteBytes = Data(noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        defer {
            pwdBytes.resetBytes(in: 0..<pwdBytes.count)
            confirmBytes.resetBytes(in: 0..<confirmBytes.count)
            accBytes.resetBytes(in: 0..<accBytes.count)
            noteBytes.resetBytes(in: 0..<noteBytes.count)
        }

        if !pwdBytes.isEmpty || !confirmBytes.isEmpty {
            guard pwdBytes == confirmBytes && !pwdBytes.isEmpty else {
                errorText = "两次输入的密码不一致，请核对。"
                return
            }
        }

        do {
            try onCreate(
                trimmedID,
                trimmedLabel,
                pwdBytes.isEmpty ? nil : pwdBytes,
                accBytes.isEmpty ? nil : accBytes,
                noteBytes.isEmpty ? nil : noteBytes
            )
            clearFields()
        } catch {
            errorText = reason(error)
        }
    }

    private func clearFields() {
        accountField.stringValue = ""
        firstPasswordField.stringValue = ""
        secondPasswordField.stringValue = ""
        noteField.stringValue = ""
    }
}
