import AppKit
import SwiftUI
import Translation
import ClipboardHistory
import SelectionAssistant
import OneBoxUI

private let english = Locale.Language(identifier: "en")
private let chinese = Locale.Language(identifier: "zh-Hans")

struct SelectionSettings: View {
    static let searchKey = "selection.search"
    private let scope = SelectionScope()
    @State private var excluded = SelectionScope().excluded
    @State private var running = [String: String]()
    @AppStorage(searchKey) private var search = false
    @State private var trusted = AccessibilityPermission.isTrusted
    @State private var configuration: TranslationSession.Configuration?
    @State private var status = "检查语言包…"
    @State private var needsDownload = false

    static func allowed(_ id: String) -> Bool {
        SelectionScope().allows(id)
    }

    private func refreshApps() {
        excluded = scope.excluded
        var apps = [String: String]()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier, scope.allows(id) { apps[id] = app.localizedName ?? id }
        }
        running = apps
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "排除应用"
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
              scope.allows(id) else { return }
        scope.exclude(id, name: url.deletingPathExtension().lastPathComponent)
        refreshApps()
    }

    private var exclusions: some View {
        Section {
            HStack {
                Text("不使用划词助手的应用")
                Spacer()
                Menu("添加应用") {
                    ForEach(running.keys.sorted(by: { running[$0]! < running[$1]! }), id: \.self) { id in
                        Button(running[id] ?? id) {
                            scope.exclude(id, name: running[id] ?? id)
                            refreshApps()
                        }
                    }
                    Divider()
                    Button("选择其他应用…", action: chooseApp)
                }.fixedSize()
            }
            ForEach(excluded.keys.sorted(), id: \.self) { id in
                HStack {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 22, height: 22)
                    }
                    Text(excluded[id] ?? id).lineLimit(1).help(id)
                    Spacer()
                    Button("恢复") { scope.restore(id); refreshApps() }
                }
            }
        } footer: {
            Text("默认在各应用中生效。拖选或双击可读取的英文正文，最多 500 字。跳过密码框和输入区域。")
        }
    }

    private func check() async {
        refreshApps()
        trusted = AccessibilityPermission.isTrusted
        let available = await LanguageAvailability().status(from: english, to: chinese)
        needsDownload = available == .supported
        switch available {
        case .installed: status = "语言包已就绪，可离线翻译"
        case .supported: status = "首次使用需下载系统语言包"
        default: status = "当前系统不支持此语言对"
        }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(trusted ? "辅助功能已授权" : "需要辅助功能权限", systemImage: "accessibility")
                    Spacer()
                    if !trusted {
                        Button("打开系统设置") {
                            AccessibilityPermission.promptIfNeeded()
                            AccessibilityPermission.openSystemSettings()
                        }
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("英语 → 简体中文")
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if needsDownload {
                        Button("准备语言包") { configuration = .init(source: english, target: chinese) }
                            .disabled(configuration != nil)
                    }
                }
            }
            exclusions
            Section {
                Toggle("划词搜索", isOn: $search)
            } footer: {
                Text("选文在本机翻译，不保存。仅在点击搜索平台时，将关键词交给浏览器和该网站。")
            }
        }
        .formStyle(.grouped).toggleStyle(.switch).frame(width: 450, height: 446)
        .task { await check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await check() } }
        .translationTask(configuration) { session in
            do { try await session.prepareTranslation(); await check() }
            catch { status = "语言包未就绪，请重试" }
            configuration = nil
        }
    }
}

/// A separate, click-through surface lets the shadow extend beyond the interactive panel.
struct SelectionShadow: View {
    static let inset: CGFloat = 26
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(.black.opacity(scheme == .dark ? 0.42 : 0.22))
            .shadow(color: .black.opacity(0.85), radius: 9, y: 5)
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            .padding(Self.inset + 1)
    }
}

struct SelectionBubble: View {
    let item: Selection
    let sourceName: String
    let excludeSource: () -> Void
    let openSettings: () -> Void
    let dismiss: () -> Void
    let hover: (Bool) -> Void
    let resize: (CGSize) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var mode = Mode.bar
    @State private var configuration: TranslationSession.Configuration?
    @State private var message = ""
    @State private var copied = false
    private enum Mode { case bar, closeOptions, sites, checking, needsLanguage, translating, translated, failed }
    private var accent: Color { scheme == .dark ? Color(red: 1, green: 0.85, blue: 0.34) : Color(red: 0.52, green: 0.32, blue: 0.02) }

    var body: some View {
        Group {
            switch mode {
            case .bar: bar
            case .closeOptions: closeOptions
            case .sites: sites
            default: result
            }
        }
        .buttonStyle(SelectionButtonStyle())
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.primary)
        .focusEffectDisabled()
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(scheme == .dark ? Color(red: 0.17, green: 0.17, blue: 0.185) : Color.white)
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resize($0) }
        .task(id: mode) {
            guard mode == .checking else { return }
            let availability = await LanguageAvailability().status(from: english, to: chinese)
            guard !Task.isCancelled else { return }
            if availability == .installed {
                mode = .translating
                configuration = .init(source: english, target: chinese)
            } else {
                message = availability == .supported ? "首次翻译需要下载系统语言包。" : "当前系统不支持英语到简体中文的翻译。"
                mode = .needsLanguage
            }
        }
        .translationTask(configuration) { session in
            do {
                let response = try await session.translate(item.text)
                guard !Task.isCancelled else { return }
                message = response.targetText
                mode = .translated
            } catch {
                guard !Task.isCancelled else { return }
                message = "翻译未完成。请在划词助手中检查系统语言包。"
                mode = .failed
            }
            configuration = nil
        }
    }

    private func translate() {
        hover(true)
        mode = .checking
    }

    private var bar: some View {
        HStack(spacing: 1) {
            if item.translate {
                Button(action: translate) {
                    HStack(spacing: 5) { Image(systemName: "translate").foregroundStyle(accent); Text("翻译") }
                }
            }
            if item.search {
                Button { hover(true); mode = .sites } label: {
                    HStack(alignment: .center, spacing: 4) {
                        Image(systemName: "magnifyingglass").foregroundStyle(accent)
                        Text("搜索")
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                            .frame(width: 10, height: 12, alignment: .center).accessibilityHidden(true)
                    }
                }
            }
            Button { hover(true); mode = .closeOptions } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 12)
            }
            .accessibilityLabel("关闭选项")
            .help("关闭本次浮窗或在当前应用中停用")
        }.padding(3).onHover { if mode == .bar { hover($0) } }
        .contextMenu {
            Button("在「\(sourceName)」中关闭划词助手", action: excludeSource)
        }
    }

    private var closeOptions: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button(action: dismiss) {
                HStack(spacing: 7) {
                    Image(systemName: "xmark").frame(width: 15).foregroundStyle(.secondary)
                    Text("仅关闭这次")
                    Spacer()
                }
            }
            Button(action: excludeSource) {
                HStack(spacing: 7) {
                    Image(systemName: "eye.slash").frame(width: 15).foregroundStyle(.secondary)
                    Text("在「\(sourceName)」中不再显示").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }.help("在「\(sourceName)」中停用，可在划词助手设置中恢复")
        }.frame(width: 222).padding(4)
    }

    private var sites: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(item.text).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                close
            }.padding(.leading, 7)
            ForEach(Selection.Platform.allCases, id: \.self) { platform in
                Button {
                    guard let url = item.url(for: platform), NSWorkspace.shared.open(url) else { NSSound.beep(); return }
                    dismiss()
                } label: {
                    HStack { Text(platform.rawValue); Spacer(); Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }.frame(width: 160).padding(4)
    }

    private var close: some View {
        Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }.help("关闭")
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "translate").foregroundStyle(accent)
                Text("英语 → 简体中文").font(.caption).foregroundStyle(.secondary)
                Spacer()
                close
            }
            if mode == .translating || mode == .checking {
                HStack { ProgressView().controlSize(.small); Text("正在翻译…") }.padding(.bottom, 8)
            } else {
                ViewThatFits(in: .vertical) {
                    translationText
                    ScrollView { translationText }.frame(height: 210)
                }.frame(maxHeight: 210)
                HStack {
                    Spacer()
                    if mode == .needsLanguage {
                        Button("打开划词助手") { dismiss(); openSettings() }
                    } else if mode == .failed { Button("重试", action: translate) }
                    else {
                        Button {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            let entry = NSPasteboardItem()
                            entry.setString("1", forType: .init(OneBoxPasteboardMarker.type))
                            entry.setString(message, forType: .string)
                            copied = pb.writeObjects([entry])
                        } label: { Label(copied ? "已复制" : "复制译文", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    }
                }
            }
        }.frame(width: 274).padding(10)
    }

    private var translationText: some View {
        Text(message).font(.system(size: 15)).lineSpacing(3).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(width: 274, alignment: .leading)
    }
}

private struct SelectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }
    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        @State private var inside = false
        var body: some View {
            configuration.label.padding(.horizontal, 7).frame(height: 26).contentShape(Rectangle())
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : inside ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7))
                .onHover { inside = $0 }
        }
    }
}
