import SwiftUI
import ToolLauncherUI
import Security

struct VaultTab: View {
    @State private var entries = [VaultEntry]()
    @State private var selected = "eastmoney"
    @State private var adding = false
    @State private var deleting = false
    @State private var feedback = ""
    @State private var sending = false
    private let store = VaultStore.live

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("凭据管理").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button("刷新") { reload() }
                    Button("新增应用") { adding = true }.buttonStyle(.borderedProminent)
                }
                Text("密码仅存本机登录钥匙串。每次取用都会通知本人，失败一次即停用。切换账号前请停用。")
                    .foregroundColor(OB.ink2).fixedSize(horizontal: false, vertical: true)
                ForEach(entries) { entry in
                    Button {
                        selected = entry.id
                        feedback = ""
                    } label: {
                        HStack {
                            Image(systemName: selected == entry.id ? "checkmark.circle.fill" : "key")
                                .foregroundStyle(selected == entry.id ? Color.accentColor : OB.ink3)
                            Text(entry.identity.name).fontWeight(.medium).lineLimit(1)
                            Text(entry.id).foregroundColor(OB.ink3).lineLimit(1)
                            Spacer()
                            OBBadge(text: entry.fused ? "已熔断" : entry.enabled ? "已启用" : entry.configured ? "已停用" : "未录入",
                                    tone: entry.fused ? .warn : entry.enabled ? .good : .neutral)
                        }
                        .padding(12)
                        .background(selected == entry.id ? Color.accentColor.opacity(0.11) : OB.cardSurface,
                                    in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
                if !feedback.isEmpty { Text(feedback).foregroundColor(OB.ink2) }
                if let entry = entries.first(where: { $0.id == selected }) {
                    detail(entry).id(entry.id)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 24).padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .sheet(isPresented: $adding) {
            NewVaultEntry { identity in
                try store.add(identity)
                selected = identity.id
                adding = false
                reload()
            }
        }
    }

    private func detail(_ entry: VaultEntry) -> some View {
        let identity = entry.identity
        return VStack(alignment: .leading, spacing: 12) {
            Text(identity.name).font(.headline)
            Text(identity.bundleId + " · " + identity.appPath).foregroundColor(OB.ink2).textSelection(.enabled)
            Text(([identity.windowRule.subrole] + identity.windowRule.labels + ["安全输入框", identity.windowRule.button])
                .joined(separator: "  ·  ")).foregroundColor(OB.ink3)
            if entry.fused { Text("请核对账号、密码和应用提示后再恢复。").foregroundColor(.orange) }
            VaultPassword { bytes in
                perform("已保存并启用，未触发解锁") { try store.put(identity, bytes: bytes) }
            }
            HStack {
                Button(entry.enabled ? "停用" : entry.fused ? "解除熔断并启用" : "启用") {
                    perform("状态已更新") {
                        try store.update(identity) { current in
                            try ensure(current.configured && current.enabled == entry.enabled && current.fused == entry.fused, "状态变化，请刷新")
                            current.enabled.toggle()
                            current.fused = false
                            current.record(current.enabled ? "手动启用" : "手动停用", notify: false)
                        }
                    }
                }.disabled(!entry.configured)
                Spacer()
                Button("彻底删除凭据", role: .destructive) { deleting = true }
                    .alert("删除「\(identity.name)」的凭据？", isPresented: $deleting) {
                        Button("取消", role: .cancel) {}
                        Button("删除", role: .destructive) {
                            perform("凭据已删除") {
                                try store.delete(identity)
                                selected = "eastmoney"
                            }
                        }
                    } message: { Text("同时清除本地记录。内置应用保留空白模板，有待补提醒的自定义条目请在补投后再次删除。") }
            }
            HStack {
                Button("测试飞书提醒") { notify(entry.id, test: true) }
                Button("补投提醒（\(entry.pending.count)）") { notify(entry.id, test: false) }
                    .disabled(entry.pending.isEmpty)
                if sending { ProgressView().controlSize(.small) }
            }.disabled(sending)
            DisclosureGroup("使用日志（\(entry.log.count)）") {
                ForEach(entry.log.indices.reversed(), id: \.self) { i in
                    Text(entry.log[i]).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                }
            }
        }
        .padding(16).background(OB.cardSurface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func notify(_ id: String, test: Bool) {
        sending = true
        Task {
            let success = await Task.detached { try? VaultStore.live.notify(id, test: test) }.value
            sending = false
            reload()
            feedback = success == true ? "提醒已发送" : success == false ? "通知待补投" : "通知操作失败，请刷新"
        }
    }

    private func perform(_ message: String, action: () throws -> Void) {
        do {
            try action()
            reload()
            feedback = message
        } catch { feedback = reason(error) }
    }

    private func reload() {
        do {
            entries = try store.locked { $0 }
            if !entries.contains(where: { $0.id == selected }) { selected = "eastmoney" }
            feedback = ""
        } catch { feedback = reason(error) }
    }
}

private struct SecureInput: NSViewRepresentable {
    let field: NSSecureTextField
    let title: String
    func makeNSView(context: Context) -> NSSecureTextField {
        field.placeholderString = title
        field.setAccessibilityLabel(title)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ view: NSSecureTextField, context: Context) {}
}

private struct VaultPassword: View {
    @State private var first = NSSecureTextField()
    @State private var second = NSSecureTextField()
    @State private var mismatch = false
    let save: (Data) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureInput(field: first, title: "新密码")
            SecureInput(field: second, title: "再次输入密码")
            if mismatch { Text("请输入两次相同的非空密码").foregroundColor(.orange) }
            Button("保存或替换并启用") {
                defer { clear() }
                var bytes = Data(first.stringValue.utf8)
                var check = Data(second.stringValue.utf8)
                defer {
                    bytes.resetBytes(in: 0..<bytes.count)
                    check.resetBytes(in: 0..<check.count)
                }
                mismatch = bytes.isEmpty || bytes != check
                if !mismatch { save(bytes) }
            }.buttonStyle(.borderedProminent)
        }.onDisappear { clear() }
    }

    private func clear() {
        first.stringValue = ""
        second.stringValue = ""
    }
}

private struct NewVaultEntry: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entry = VaultIdentity(id: "", name: "", bundleId: "", appPath: "")
    @State private var labels = ""
    @State private var signature = ""
    @State private var errorText = ""
    let add: (VaultIdentity) throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新增应用").font(.headline)
            Text("只填应用和窗口信息。名称会出现在飞书提醒中，请勿填写账号或密码。").foregroundColor(OB.ink2)
            Form {
                TextField("名称", text: $entry.name)
                TextField("ID", text: $entry.id, prompt: Text("小写字母开头"))
                TextField("Bundle ID", text: $entry.bundleId)
                TextField("应用路径", text: $entry.appPath, prompt: Text("/Applications/示例.app"))
                TextField("签名要求", text: $signature, prompt: Text("可选，留空仅核对路径和 Bundle ID"))
                TextField("窗口子角色", text: $entry.windowRule.subrole)
                TextField("必需静态标签", text: $labels, prompt: Text("多个标签用 | 分隔"))
                TextField("提交按钮", text: $entry.windowRule.button)
            }
            Text("窗口必须有唯一可写的安全输入框。").foregroundColor(OB.ink2)
            if !errorText.isEmpty { Text(errorText).foregroundColor(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("添加") {
                    entry.windowRule.labels = labels.components(separatedBy: "|")
                    entry.codeSignRequirement = signature.isEmpty ? nil : signature
                    do { try add(entry) } catch { errorText = reason(error) }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 440)
    }
}
