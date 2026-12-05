import SwiftUI
import DiskCleanup
import ToolLauncherUI

// MARK: - 共享格式化

func obBytes(_ value: UInt64) -> String {
    if value == 0 { return "0 KB" }
    return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
}

func obBytes(_ value: UInt64?) -> String {
    value.map { obBytes($0) } ?? "未知"
}

/// 展示给用户的友好名称（例如 Homebrew 下载归档去掉 64 位 SHA256 前缀，完整路径仍展示在下方）。
func candidateDisplayName(_ candidate: CleanupCandidate) -> String {
    let raw = candidate.url.lastPathComponent
    if candidate.ecosystem == .homebrew, let range = raw.range(of: "--") {
        let prefix = raw[..<range.lowerBound]
        if prefix.count >= 32, prefix.allSatisfy(\.isHexDigit) {
            let trimmed = String(raw[range.upperBound...])
            if !trimmed.isEmpty { return trimmed }
        }
    }
    return raw
}

// MARK: - 徽章（原型 .badge）

struct OBBadge: View {
    enum Tone { case neutral, good, warn, blue }
    let text: String
    var tone: Tone = .neutral

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(background))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return OB.ink2
        case .good: return OB.green
        case .warn: return OB.accentInk
        case .blue: return OB.accent
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return OB.surfaceHover
        case .good: return OB.green.opacity(0.14)
        case .warn: return OB.brandYellow.opacity(0.20)
        case .blue: return OB.accent.opacity(0.14)
        }
    }
}

extension CleanupDisposal {
    var badgeText: String {
        switch self {
        case .batchable: return "可批量"
        case .reviewRequired: return "逐项审阅"
        case .toolManaged: return "工具管理"
        case .protected: return "保留"
        }
    }

    var badgeTone: OBBadge.Tone {
        switch self {
        case .batchable: return .good
        case .reviewRequired: return .warn
        case .toolManaged: return .blue
        case .protected: return .neutral
        }
    }
}

extension RebuildCost {
    var label: String {
        switch self {
        case .localRebuildable: return "本地可重建"
        case .mayNeedNetwork: return "可能联网"
        case .unknown: return "无法确认"
        }
    }
}

extension CleanupEcosystem {
    var label: String {
        switch self {
        case .node: return "Node / pnpm"
        case .xcode: return "Xcode"
        case .swiftPM: return "SwiftPM"
        case .rust: return "Rust / Cargo"
        case .homebrew: return "Homebrew"
        }
    }
}

// MARK: - 指标行（原型 .metric-line）

struct MetricRow: View {
    let label: String
    let value: String
    var good: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(OB.ink2)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(good ? OB.green : OB.ink)
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Rectangle().fill(OB.hairline).frame(height: 0.5) }
    }
}

// MARK: - 矩形树图调色板（原型 colors）

enum TreemapPalette {
    struct Scheme {
        let base: Color
        let tiles: [Color]
        let inks: [Color]
    }

    static let schemes: [Scheme] = [
        Scheme(base: Color(hex: 0xdce6fc),
               tiles: [Color(hex: 0x4c69c7), Color(hex: 0x7894df), Color(hex: 0xaec2f4), Color(hex: 0xc4d3f6)],
               inks: [Color.white, Color(hex: 0x152542), Color(hex: 0x233763), Color(hex: 0x233763)]),
        Scheme(base: Color(hex: 0xfff0cb),
               tiles: [Color(hex: 0xf1c652), Color(hex: 0xf7d77a), Color(hex: 0xf9e4a8)],
               inks: [Color(hex: 0x3c2c04), Color(hex: 0x3c2c04), Color(hex: 0x3c2c04)]),
        Scheme(base: Color(hex: 0xede6f7),
               tiles: [Color(hex: 0xb69edb), Color(hex: 0xcab8e7), Color(hex: 0xd8caeb)],
               inks: [Color(hex: 0x302146), Color(hex: 0x302146), Color(hex: 0x302146)]),
        Scheme(base: Color(hex: 0xdcf1ed),
               tiles: [Color(hex: 0x78bfb1), Color(hex: 0xa7d9ce)],
               inks: [Color(hex: 0x173a34), Color(hex: 0x173a34)]),
        Scheme(base: Color(hex: 0xf9e9e3),
               tiles: [Color(hex: 0xe5a99a), Color(hex: 0xefc9bf), Color(hex: 0xf4d8cd)],
               inks: [Color(hex: 0x4c2d27), Color(hex: 0x4c2d27), Color(hex: 0x4c2d27)]),
        Scheme(base: Color(hex: 0xe6ecf3),
               tiles: [Color(hex: 0xa8b9d1), Color(hex: 0xc5d2e2)],
               inks: [Color(hex: 0x26354c), Color(hex: 0x26354c)])
    ]

    static func scheme(_ index: Int) -> Scheme { schemes[index % schemes.count] }
}

// MARK: - 矩形树图（原型 .map-wrap：分组标签 + 两级图块）

struct TreemapGroup: Identifiable {
    let id: String
    let name: String
    let total: UInt64
    let tiles: [TreemapTile]
}

struct TreemapTile: Identifiable {
    let id: String
    let name: String
    let value: UInt64
    let scheme: Int
}

struct TreemapView: View {
    let groups: [TreemapGroup]
    let selectedID: String?
    let onSelectGroup: (String) -> Void
    let onSelectTile: (String) -> Void

    var body: some View {
        GeometryReader { geometry in
            let layout = TreemapLayout.layout(groups.map { TreemapLayout.Item(id: $0.id, value: Double($0.total)) },
                                              width: geometry.size.width, height: geometry.size.height)
            ZStack(alignment: .topLeading) {
                ForEach(Array(layout.enumerated()), id: \.element.id) { index, entry in
                    if let group = groups.first(where: { $0.id == entry.id }), entry.rect.width > 24, entry.rect.height > 24 {
                        groupView(group, index: index, rect: entry.rect)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(OB.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    @ViewBuilder
    private func groupView(_ group: TreemapGroup, index: Int, rect: TreemapLayout.Rect) -> some View {
        let scheme = TreemapPalette.scheme(index)
        let showChildren = rect.width > 110 && rect.height > 72 && !group.tiles.isEmpty
        VStack(spacing: 0) {
            Button { onSelectGroup(group.id) } label: {
                HStack {
                    Text(group.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(obBytes(group.total)).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                }
                // 组底色为浅色色板，始终配深色字确保深色模式下依然清晰可读。
                .foregroundColor(scheme.inks.last ?? Color(hex: 0x152542))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showChildren {
                let inner = TreemapLayout.layout(group.tiles.map { TreemapLayout.Item(id: $0.id, value: Double($0.value)) },
                                                 width: rect.width - 6, height: rect.height - 30)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(inner.enumerated()), id: \.element.id) { tileIndex, tileEntry in
                        if let tile = group.tiles.first(where: { $0.id == tileEntry.id }),
                           tileEntry.rect.width > 14, tileEntry.rect.height > 14 {
                            tileView(tile, shadeIndex: tileIndex, rect: tileEntry.rect, scheme: scheme)
                        }
                    }
                }
                .frame(width: rect.width - 6, height: rect.height - 30)
            }
        }
        .frame(width: rect.width - 2, height: rect.height - 2)
        .background(scheme.base)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .position(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
    }

    @ViewBuilder
    private func tileView(_ tile: TreemapTile, shadeIndex: Int, rect: TreemapLayout.Rect, scheme: TreemapPalette.Scheme) -> some View {
        let shade = shadeIndex % scheme.tiles.count
        let compact = rect.width < 103 || rect.height < 44
        Button { onSelectTile(tile.id) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Spacer(minLength: 0)
                Text(tile.name)
                    .font(.system(size: compact ? 9 : 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !compact {
                    Text(obBytes(tile.value))
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                }
            }
            .foregroundColor(scheme.inks[shade])
            .padding(.horizontal, compact ? 4 : 8)
            .padding(.vertical, compact ? 3 : 6)
            .frame(width: rect.width - 2, height: rect.height - 2, alignment: .bottomLeading)
            .background(scheme.tiles[shade])
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(selectedID == tile.id ? Color(hex: 0x192d5d) : Color.white.opacity(0.85),
                                  lineWidth: selectedID == tile.id ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .help("\(tile.name) · \(obBytes(tile.value))")
        .position(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
    }
}

// MARK: - 空状态

struct DiskEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundColor(OB.ink3)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(OB.surfaceSubtle))
    }
}

// MARK: - 梳理中实时动效舞台（雷达扫描环 + 实时文件/体积跳动 + 流光扫描条）

struct DiskScanLiveState: Equatable {
    enum Phase: Equatable {
        case scanningFiles
        case analyzingRules
    }
    var phase: Phase = .scanningFiles
    var stageTitle: String = "遍历目录与 APFS 独占核算"
    var currentPath: String = ""
    var filesScanned: Int = 0
    var directoriesScanned: Int = 0
    var allocatedBytes: UInt64 = 0
}

struct DiskScanningStageView: View {
    let live: DiskScanLiveState
    var compact: Bool = false
    let onCancel: () -> Void

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let spinDegrees = (t.truncatingRemainder(dividingBy: 1.15) / 1.15) * 360.0
            let wave = (sin(t * .pi * 2.0 / 1.5) + 1.0) * 0.5
            let beamPhase = -0.35 + CGFloat(t.truncatingRemainder(dividingBy: 1.4) / 1.4) * 1.40

            VStack(spacing: compact ? 12 : 16) {
                // 雷达扫描盘图标：双层呼吸光环 + 旋转扫描弧 + 核心磁盘徽章（TimelineView 驱动，隐藏重开永不冻结）
                ZStack {
                    Circle()
                        .stroke(OB.brandYellow.opacity(0.28 - wave * 0.22), lineWidth: 1.5)
                        .frame(width: compact ? 64 : 84, height: compact ? 64 : 84)
                        .scaleEffect(0.92 + wave * 0.32)
                    Circle()
                        .fill(OB.accent.opacity(0.11 - wave * 0.07))
                        .frame(width: compact ? 52 : 66, height: compact ? 52 : 66)
                        .scaleEffect(0.96 + wave * 0.12)
                    Circle()
                        .stroke(OB.hairline, lineWidth: 2)
                        .frame(width: compact ? 44 : 54, height: compact ? 44 : 54)
                    Circle()
                        .trim(from: 0, to: 0.32)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [
                                    OB.brandYellow.opacity(0.04),
                                    OB.brandYellow,
                                    OB.accent
                                ]),
                                center: .center,
                                startAngle: .degrees(0),
                                endAngle: .degrees(115)
                            ),
                            style: StrokeStyle(lineWidth: 2.8, lineCap: .round)
                        )
                        .frame(width: compact ? 44 : 54, height: compact ? 44 : 54)
                        .rotationEffect(.degrees(spinDegrees))
                    Image(systemName: live.phase == .scanningFiles ? "internaldrive" : "arrow.triangle.branch")
                        .font(.system(size: compact ? 16 : 20, weight: .semibold))
                        .foregroundColor(OB.ink)
                }
                .frame(height: compact ? 68 : 88)

                // 阶段步骤胶囊
                HStack(spacing: 8) {
                    phasePill(step: "1", title: "APFS 目录核算", active: live.phase == .scanningFiles, done: live.phase == .analyzingRules)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(OB.ink3)
                    phasePill(step: "2", title: "Git 与开发生态规则", active: live.phase == .analyzingRules, done: false)
                }

                VStack(spacing: 4) {
                    Text(live.stageTitle)
                        .font(.system(size: compact ? 13 : 14.5, weight: .semibold))
                        .foregroundColor(OB.ink)
                    Text(shortPath(live.currentPath))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(OB.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 460)
                }

                // 实时扫描统计（等宽数字跳动）
                HStack(spacing: 20) {
                    liveMetric(label: "已扫描文件", value: "\(live.filesScanned.formatted())")
                    Rectangle().fill(OB.hairline).frame(width: 1, height: 22)
                    liveMetric(label: "已遍历目录", value: "\(live.directoriesScanned.formatted())")
                    Rectangle().fill(OB.hairline).frame(width: 1, height: 22)
                    liveMetric(label: "累计实占", value: obBytes(live.allocatedBytes))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(OB.contentBg.opacity(0.85)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))

                // 流动光束进度条
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(OB.surfaceHover)
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [OB.accent.opacity(0.2), OB.brandYellow, OB.accent],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(48, geo.size.width * 0.32))
                            .offset(x: beamPhase * geo.size.width)
                    }
                }
                .frame(maxWidth: 320, maxHeight: 5)
                .clipShape(Capsule())

                OBButton(title: "取消梳理", style: .secondary, action: onCancel)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, compact ? 22 : 34)
            .padding(.horizontal, 20)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(OB.surfaceSubtle))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.hairline, lineWidth: 0.5))
        }
    }

    private func phasePill(step: String, title: String, active: Bool, done: Bool) -> some View {
        HStack(spacing: 4) {
            if done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundColor(OB.green)
            } else {
                Text(step)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(active ? Color(hex: 0x6d510e) : OB.ink3)
                    .frame(width: 15, height: 15)
                    .background(Circle().fill(active ? OB.brandYellow : OB.surfaceHover))
            }
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundColor(active ? OB.ink : OB.ink3)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(active ? OB.accentSoft : Color.clear)
        )
    }

    private func liveMetric(label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 13.5, weight: .bold))
                .monospacedDigit()
                .foregroundColor(OB.ink)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(OB.ink3)
        }
    }

    private func shortPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "只读扫描 · 不会修改任何文件" }
        return raw.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}

/// 顶栏梳理按钮：空闲时标准次按钮，梳理中带持续旋转图标与暖黄脉动。
struct ScanTopbarButton: View {
    let scanning: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button {
            guard !scanning, !disabled else { return }
            action()
        } label: {
            HStack(spacing: 5) {
                if scanning {
                    SpinningRefreshIcon()
                        .foregroundColor(OB.brandYellow)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(OB.ink)
                }
                Text(scanning ? "梳理中…" : "一键梳理")
                    .font(.system(size: 12, weight: scanning ? .semibold : .medium))
                    .foregroundColor(OB.ink)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(scanning ? OB.brandYellow.opacity(0.20) : OB.surfaceSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(scanning ? OB.brandYellow.opacity(0.75) : OB.hairline, lineWidth: scanning ? 1 : 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled && !scanning)
        .opacity(disabled && !scanning ? 0.45 : 1)
    }
}

private struct SpinningRefreshIcon: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let angle = (t.truncatingRemainder(dividingBy: 0.95) / 0.95) * 360.0
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 11.5, weight: .semibold))
                .rotationEffect(.degrees(angle))
        }
    }
}

/// 底部状态脉冲圆点：梳理中暖黄呼吸，空闲时常亮绿点。
struct ScanningPulseDot: View {
    let active: Bool

    var body: some View {
        ZStack {
            if active {
                TimelineView(.animation) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let wave = (sin(t * .pi * 2.0 / 0.85) + 1.0) * 0.5
                    Circle()
                        .fill(OB.brandYellow.opacity(0.45 - wave * 0.30))
                        .frame(width: 12, height: 12)
                        .scaleEffect(0.85 + wave * 0.50)
                }
            }
            Circle()
                .fill(active ? OB.brandYellow : OB.green)
                .frame(width: 6, height: 6)
        }
        .frame(width: 12, height: 12)
    }
}
