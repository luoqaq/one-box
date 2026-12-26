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
    private static let safariKey = "selection.safari"
    private static let chromeKey = "selection.chrome"
    @AppStorage(safariKey) private var safari = true
    @AppStorage(chromeKey) private var chrome = true
    @AppStorage(searchKey) private var search = false
    @State private var trusted = AccessibilityPermission.isTrusted
    @State private var configuration: TranslationSession.Configuration?
    @State private var status = "检查语言包…"
    @State private var needsDownload = false

    static func allowed(_ id: String) -> Bool {
        let key: String
        switch id {
        case "com.apple.Safari": key = safariKey
        case "com.google.Chrome": key = chromeKey
        default: return false
        }
        return UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    private func check() async {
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
            Section("在以下浏览器的网页正文中拖选或双击英文（最多 500 字）") {
                Toggle("Safari", isOn: $safari)
                Toggle("Google Chrome", isOn: $chrome)
            }
            Section {
                Toggle("划词搜索", isOn: $search)
            } footer: {
                Text("选文在本机翻译，不保存。仅在点击搜索平台时，将关键词交给浏览器和该网站。")
            }
        }
        .formStyle(.grouped).toggleStyle(.switch).frame(width: 430, height: 390)
        .task { await check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await check() } }
        .translationTask(configuration) { session in
            do { try await session.prepareTranslation(); await check() }
            catch { status = "语言包未就绪，请重试" }
            configuration = nil
        }
    }
}

struct SelectionBubble: View {
    let item: Selection
    let openSettings: () -> Void
    let dismiss: () -> Void
    let hover: (Bool) -> Void
    let resize: (CGSize) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var mode = Mode.bar
    @State private var configuration: TranslationSession.Configuration?
    @State private var message = ""
    @State private var copied = false
    private enum Mode { case bar, sites, checking, needsLanguage, translating, translated, failed }
    private var accent: Color { scheme == .dark ? Color(red: 1, green: 0.85, blue: 0.34) : Color(red: 0.52, green: 0.32, blue: 0.02) }

    var body: some View {
        Group {
            switch mode {
            case .bar: bar
            case .sites: sites
            default: result
            }
        }
        .buttonStyle(SelectionButtonStyle())
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.primary)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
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
                    HStack(spacing: 6) { Image(systemName: "translate").foregroundStyle(accent); Text("翻译") }
                }
            }
            if item.search {
                Button { hover(true); mode = .sites } label: {
                    HStack(alignment: .center, spacing: 5) {
                        Image(systemName: "magnifyingglass").foregroundStyle(accent)
                        Text("搜索")
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .frame(width: 11, height: 14, alignment: .center).accessibilityHidden(true)
                    }
                }
            }
        }.padding(4).onHover { if mode == .bar { hover($0) } }
    }

    private var sites: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(item.text).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                close
            }.padding(.leading, 9)
            ForEach(Selection.Platform.allCases, id: \.self) { platform in
                Button {
                    guard let url = item.url(for: platform), NSWorkspace.shared.open(url) else { NSSound.beep(); return }
                    dismiss()
                } label: {
                    HStack { Text(platform.rawValue); Spacer(); Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }.frame(width: 176).padding(5)
    }

    private var close: some View {
        Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }.help("关闭")
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 8) {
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
        }.frame(width: 292).padding(12)
    }

    private var translationText: some View {
        Text(message).font(.system(size: 16)).lineSpacing(4).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(width: 292, alignment: .leading)
    }
}

private struct SelectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }
    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        @State private var inside = false
        var body: some View {
            configuration.label.padding(.horizontal, 9).frame(height: 29).contentShape(Rectangle())
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : inside ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 8))
                .onHover { inside = $0 }
        }
    }
}
