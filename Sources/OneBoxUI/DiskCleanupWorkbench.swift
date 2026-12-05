import SwiftUI
import AppKit
import DiskCleanup
import ToolLauncherUI

// MARK: - 磁盘清理状态模型

@MainActor
final class DiskCleanupModel: ObservableObject {
    enum Page: String, CaseIterable {
        case disk = "磁盘总览"
        case development = "开发产物"
        case models = "本地模型"
        case ledger = "清理账本"
        case memory = "内存"

        var icon: String {
            switch self {
            case .disk: return "internaldrive"
            case .development: return "arrow.triangle.branch"
            case .models: return "cube"
            case .ledger: return "clock.arrow.circlepath"
            case .memory: return "memorychip"
            }
        }
    }

    enum OverviewMeasure: String, CaseIterable {
        case allocated = "磁盘实占"
        case reclaimable = "预计可释放"
        case shared = "共享 / 未知"
    }

    @Published var page: Page = .disk
    @Published var roots: [URL]
    @Published var scanning = false
    @Published var scanLive = DiskScanLiveState()
    @Published var statusText = "选择目录后开始只读梳理"
    @Published var summary: DiskOverviewSummary? {
        didSet { rebuildOverviewCache() }
    }
    @Published var lastCompleteSummary: DiskOverviewSummary?
    @Published var showLastComplete = false {
        didSet { rebuildOverviewCache() }
    }
    /// 缓存当前展示总览的路径索引（O(1) 查找，避免勾选/切换时在 View.body 中全树递归）。
    private(set) var overviewNodeIndex: [String: OverviewNode] = [:]
    private(set) var overviewTopSamples: [OverviewNode] = []
    @Published var candidates: [CleanupCandidate] = [] {
        didSet { rebuildEligibleCache() }
    }
    private(set) var eligibleCandidateIDs: Set<UUID> = []
    private(set) var sortedEligibleCandidates: [CleanupCandidate] = []
    @Published var repositories: [RepositoryGroup] = []
    @Published var ruleIssues: [String] = []
    @Published var selection: Set<UUID> = []
    @Published var batches: [LedgerBatch] = []
    @Published var inventory: ModelInventory?
    @Published var memory: MemorySample?
    @Published var awake = KeepAwakeController.shared.isEnabled
    @Published var executing = false
    @Published var showReview = false
    @Published var toast: String?
    @Published var restoreConflict: RestoreConflict?
    /// 用户手动保护的仓库（common dir），其候选不进入清理清单。
    @Published var protectedRepositories: Set<String> {
        didSet {
            UserDefaults.standard.set(protectedRepositories.sorted(), forKey: Self.protectedKey)
            rebuildEligibleCache()
        }
    }

    struct RestoreConflict: Identifiable {
        let entry: LedgerEntry
        let batchID: UUID
        let suggested: URL
        var id: UUID { entry.id }
    }

    let ledger: CleanupLedgerStore
    private var scanTask: Task<(DiskOverviewSummary, CleanupRuleEngine.Output), Never>?
    private var scanActivity: NSObjectProtocol?
    private static let rootsKey = "onebox.diskCleanup.roots.v1"
    private static let protectedKey = "onebox.diskCleanup.protectedRepos.v1"

    init(ledger: CleanupLedgerStore = CleanupLedgerStore()) {
        self.ledger = ledger
        protectedRepositories = Set(UserDefaults.standard.stringArray(forKey: Self.protectedKey) ?? [])
        let saved = UserDefaults.standard.stringArray(forKey: Self.rootsKey)?
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if let saved, !saved.isEmpty {
            roots = saved
        } else {
            roots = Self.probeDefaultRoots()
        }
        batches = ledger.snapshot()
    }

    static func probeDefaultRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Projects", "Developer", "dev", "Code", "code", "Documents"]
            .map { home.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func persistRoots() {
        UserDefaults.standard.set(roots.map(\.path), forKey: Self.rootsKey)
    }

    func addRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "添加目录"
        if panel.runModal() == .OK, let url = panel.url, !roots.contains(url) {
            roots.append(url)
            persistRoots()
        }
    }

    func removeRoot(_ url: URL) {
        roots.removeAll { $0 == url }
        persistRoots()
    }

    var activeSummary: DiskOverviewSummary? {
        showLastComplete ? (lastCompleteSummary ?? summary) : summary
    }

    private func rebuildOverviewCache() {
        guard let active = activeSummary else {
            overviewNodeIndex = [:]
            overviewTopSamples = []
            return
        }
        var map: [String: OverviewNode] = [:]
        func walk(_ node: OverviewNode) {
            map[node.path] = node
            for child in node.children { walk(child) }
        }
        for root in active.rootNodes { walk(root) }
        overviewNodeIndex = map
        overviewTopSamples = Array(
            active.rootNodes.flatMap(\.sortedChildren)
                .sorted { $0.allocatedBytes > $1.allocatedBytes }
                .prefix(3)
        )
    }

    private func rebuildEligibleCache() {
        let eligible = candidates.filter {
            ($0.disposal == .batchable || $0.disposal == .reviewRequired) && !isRepositoryProtected($0)
        }
        eligibleCandidateIDs = Set(eligible.map(\.id))
        sortedEligibleCandidates = eligible.sorted { lhs, rhs in
            let lp = lhs.disposal == .batchable
            let rp = rhs.disposal == .batchable
            if lp != rp { return lp }
            let lv = lhs.reclaimablePrivateBytes ?? lhs.allocatedBytes
            let rv = rhs.reclaimablePrivateBytes ?? rhs.allocatedBytes
            return lv > rv
        }
    }

    /// 可进入清理清单的候选（保护项、工具管理项与已保护仓库除外）。
    var eligibleCandidates: [CleanupCandidate] {
        sortedEligibleCandidates
    }

    func isRepositoryProtected(_ candidate: CleanupCandidate) -> Bool {
        guard let group = candidate.repositoryGroup else { return false }
        return protectedRepositories.contains(group)
    }

    func toggleRepositoryProtection(_ group: String) {
        if protectedRepositories.contains(group) {
            protectedRepositories.remove(group)
        } else {
            protectedRepositories.insert(group)
            let blocked = Set(candidates.filter { $0.repositoryGroup == group }.map(\.id))
            selection.subtract(blocked)
        }
    }

    /// 账本中仍在废纸篓的实占合计（用于容量条「本次移入废纸篓」段）。
    var trashedAllocatedBytes: UInt64 {
        batches.reduce(0) { total, batch in
            total &+ batch.entries.reduce(0) { sum, entry in
                if case .trashed = entry.status { return sum &+ entry.allocatedBytes }
                return sum
            }
        }
    }

    var selectedCandidates: [CleanupCandidate] {
        eligibleCandidates.filter { selection.contains($0.id) }
    }

    var selectedEstimatedBytes: UInt64 {
        selectedCandidates.reduce(0) { $0 &+ ($1.reclaimablePrivateBytes ?? 0) }
    }

    func toggleSelection(_ id: UUID) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    func selectRecommended() {
        selection = Set(
            eligibleCandidates
                .filter { $0.disposal == .batchable && $0.rebuildCost == .localRebuildable }
                .map(\.id)
        )
    }

    func selectAllEligible() {
        selection = Set(eligibleCandidates.map(\.id))
    }

    func clearSelection() {
        selection.removeAll()
    }

    // MARK: 一键梳理（异步只读，可取消）

    func scan() {
        guard !scanning, !roots.isEmpty else { return }
        scanning = true
        scanLive = DiskScanLiveState(
            phase: .scanningFiles,
            stageTitle: "正在遍历目录与 APFS 独占核算",
            currentPath: roots.first?.path ?? ""
        )
        statusText = "正在只读梳理 · 可随时取消"
        let roots = self.roots
        // 关闭窗口后仍保持全速后台梳理，防止 macOS App Nap 降频暂停扫描任务。
        if let prev = scanActivity {
            ProcessInfo.processInfo.endActivity(prev)
        }
        scanActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "OneBox 磁盘只读梳理"
        )
        let emitLive: @Sendable (DiskScanLiveState, String) -> Void = { [weak self] state, status in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.scanning else { return }
                model.scanLive = state
                model.statusText = status
            }
        }
        let task = Task.detached(priority: .userInitiated) { () -> (DiskOverviewSummary, CleanupRuleEngine.Output) in
            final class CounterBox: @unchecked Sendable {
                var files = 0
                var dirs = 0
                var bytes: UInt64 = 0
            }
            let counters = CounterBox()
            let volume = roots.first.flatMap { VolumeInfo.read(for: $0) }
            let summary = DiskScanner().scanOverview(
                roots: roots,
                volume: volume,
                isCancelled: { Task.isCancelled }
            ) { progress in
                counters.files = progress.filesScanned
                counters.dirs = progress.directoriesScanned
                counters.bytes = progress.allocatedBytes
                emitLive(
                    DiskScanLiveState(
                        phase: .scanningFiles,
                        stageTitle: "正在遍历目录与 APFS 独占核算",
                        currentPath: progress.currentPath,
                        filesScanned: progress.filesScanned,
                        directoriesScanned: progress.directoriesScanned,
                        allocatedBytes: progress.allocatedBytes
                    ),
                    "正在梳理 · 已扫 \(progress.filesScanned.formatted()) 个文件 · \(obBytes(progress.allocatedBytes))"
                )
            }
            let finalFiles = counters.files
            let finalDirs = counters.dirs
            let finalBytes = counters.bytes
            let output = CleanupRuleEngine().evaluate(roots: roots, isCancelled: { Task.isCancelled }) { stage, path in
                emitLive(
                    DiskScanLiveState(
                        phase: .analyzingRules,
                        stageTitle: stage,
                        currentPath: path,
                        filesScanned: finalFiles,
                        directoriesScanned: finalDirs,
                        allocatedBytes: finalBytes
                    ),
                    "正在\(stage)…"
                )
            }
            return (summary, output)
        }
        scanTask = task
        Task { @MainActor in
            let (newSummary, output) = await task.value
            if let activity = scanActivity {
                ProcessInfo.processInfo.endActivity(activity)
                scanActivity = nil
            }
            scanning = false
            scanTask = nil
            if newSummary.cancelled, let prev = summary, prev.complete {
                lastCompleteSummary = prev
            } else if newSummary.complete {
                // 正常完成时释放旧树，避免内存保留双份目录树。
                lastCompleteSummary = nil
            }
            summary = newSummary
            candidates = output.candidates
            repositories = output.repositories
            ruleIssues = output.issues
            // 默认仅预选未受保护且本地可重建的低成本项，人工勾选在确认页调整。
            selection = Set(eligibleCandidates.filter { $0.disposal == .batchable }.map(\.id))
            showLastComplete = false
            if newSummary.cancelled {
                statusText = "已取消梳理 · 保留上次完整结果"
            } else if newSummary.complete {
                statusText = "只读梳理完成 · \(eligibleCandidates.count) 项建议 · 未移动文件"
            } else {
                statusText = "梳理完成 · \(newSummary.issues.count) 项范围受限"
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    // MARK: 一键清理

    func executeCleanup() {
        let chosen = selectedCandidates
        guard !chosen.isEmpty, !executing else { return }
        executing = true
        let ledger = self.ledger
        let engine = CleanupRuleEngine()
        Task.detached(priority: .userInitiated) {
            let executor = CleanupExecutor(ledger: ledger, recheck: { engine.executionRecheck(for: $0) })
            let batch = executor.execute(candidates: chosen)
            await MainActor.run {
                self.executing = false
                self.showReview = false
                self.batches = ledger.snapshot()
                let movedIDs = Set(batch.entries.compactMap { entry -> UUID? in
                    if case .trashed = entry.status { return entry.id }
                    return nil
                })
                self.candidates.removeAll { movedIDs.contains($0.id) }
                self.selection.removeAll()
                self.page = .ledger
                let moved = batch.entries.filter { if case .trashed = $0.status { return true }; return false }.count
                let skipped = batch.entries.count - moved
                self.statusText = skipped > 0 ? "清理完成 · \(moved) 项入废纸篓 · \(skipped) 项跳过" : "清理完成 · \(moved) 项已移入废纸篓"
                self.toast = "已移入废纸篓 \(moved) 项"
            }
        }
    }

    // MARK: 放回

    func reloadBatches() {
        batches = ledger.snapshot()
    }

    func restore(batchID: UUID, entry: LedgerEntry, allowCopyOnConflict: Bool = false) {
        let ledger = self.ledger
        Task.detached(priority: .userInitiated) {
            let outcome = CleanupExecutor(ledger: ledger).restore(batchID: batchID, entryID: entry.id, allowCopyOnConflict: allowCopyOnConflict)
            await MainActor.run {
                self.batches = ledger.snapshot()
                switch outcome {
                case .restored(let url):
                    self.restoreConflict = nil
                    self.toast = url.path == entry.originalPath ? "已放回原位" : "已恢复为副本"
                case .conflict(_, let suggested):
                    self.restoreConflict = RestoreConflict(entry: entry, batchID: batchID, suggested: suggested)
                case .trashMissing:
                    self.toast = "废纸篓项已缺失，请人工核对"
                case .identityMismatch:
                    self.toast = "废纸篓项身份不匹配，请人工核对"
                case .parentUnavailable(let path):
                    self.toast = "原父目录不可写：\(path)"
                case .failed(let reason):
                    self.toast = "放回失败：\(reason)"
                }
            }
        }
    }

    // MARK: 诊断

    func refreshDiagnostics() {
        Task { @MainActor in
            let values = await Task.detached(priority: .utility) { () -> (ModelInventory, MemorySample?) in
                async let inventory = ModelInventory.load()
                let memory = MemorySampler.sample()
                return await (inventory, memory)
            }.value
            inventory = values.0
            memory = values.1
        }
    }

    func setAwake(_ enabled: Bool) {
        do {
            try KeepAwakeController.shared.setEnabled(enabled)
            awake = KeepAwakeController.shared.isEnabled
        } catch {
            awake = KeepAwakeController.shared.isEnabled
            toast = "防休眠设置失败：\(error.localizedDescription)"
        }
    }

    func showToast(_ text: String) {
        toast = text
    }
}

// MARK: - 工作台外壳

public struct DiskCleanupWorkbenchView: View {
    @StateObject private var model = DiskCleanupModel()
    private let onBack: () -> Void
    private let onClose: () -> Void

    public init(onBack: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onBack = onBack
        self.onClose = onClose
    }

    public var body: some View {
        ToolWorkbenchShell {
            VStack(spacing: 0) {
                ToolTopbar(title: "磁盘清理", onBack: onBack, onClose: onClose) {
                    KeepAwakeCapsule(awake: model.awake) { model.setAwake(!model.awake) }
                    ScanTopbarButton(scanning: model.scanning, disabled: model.scanning || model.roots.isEmpty) {
                        model.scan()
                    }
                    if !model.scanning && !model.selectedCandidates.isEmpty {
                        OBButton(title: "确认清理（\(model.selectedCandidates.count)）", style: .primary, icon: .trash) {
                            model.showReview = true
                        }
                        .help("预计可释放 \(obBytes(model.selectedEstimatedBytes))，核对后移入废纸篓")
                    }
                }
                subtitleBar
                navTabs
                Divider().overlay(OB.hairline)
                ScrollView {
                    tabContent
                        .padding(.horizontal, 24)
                        .padding(.vertical, 18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                statusFooter
            }
        }
        .sheet(isPresented: $model.showReview) {
            CleanupReviewSheet(model: model)
        }
        .sheet(item: $model.restoreConflict) { conflict in
            RestoreConflictSheet(conflict: conflict, model: model)
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                ToastView(text: toast)
                    .padding(.bottom, 40)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                            if model.toast == toast { model.toast = nil }
                        }
                    }
            }
        }
    }

    private var subtitleBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "internaldrive")
                .font(.system(size: 12))
                .foregroundColor(OB.ink3)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    private var subtitle: String {
        if let volume = model.activeSummary?.volume {
            return "\(volume.name) · \(volume.fileSystemType.uppercased())"
        }
        return model.roots.isEmpty ? "尚未选择扫描目录" : model.roots.map { $0.lastPathComponent }.joined(separator: " · ")
    }

    private var navTabs: some View {
        HStack(spacing: 18) {
            ForEach(DiskCleanupModel.Page.allCases, id: \.self) { item in
                Button { model.page = item } label: {
                    VStack(spacing: 0) {
                        HStack(spacing: 5) {
                            Image(systemName: item.icon)
                                .font(.system(size: 12, weight: .medium))
                            Text(item.rawValue)
                                .font(.system(size: 13, weight: model.page == item ? .semibold : .regular))
                            if let count = tabBadgeCount(for: item) {
                                Text("\(count)")
                                    .font(.system(size: 10, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundColor(OB.ink)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        Capsule().fill(
                                            item == .development && !model.eligibleCandidates.isEmpty
                                                ? OB.brandYellow.opacity(0.28)
                                                : OB.surfaceHover
                                        )
                                    )
                            }
                        }
                        .foregroundColor(model.page == item ? OB.ink : OB.ink2)
                        .padding(.vertical, 8)
                        Rectangle()
                            .fill(model.page == item ? OB.brandYellow : Color.clear)
                            .frame(height: 3)
                            .clipShape(RoundedRectangle(cornerRadius: 1.5))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.page {
        case .disk: DiskOverviewTab(model: model)
        case .development: DevProductsTab(model: model)
        case .models: ModelsTab(model: model)
        case .ledger: LedgerTab(model: model)
        case .memory: MemoryTab(model: model)
        }
    }

    private var statusFooter: some View {
        HStack(spacing: 8) {
            ScanningPulseDot(active: model.scanning)
            Text(model.statusText)
                .font(.system(size: 11))
                .foregroundColor(OB.ink2)
                .lineLimit(1)
            Spacer()
            if model.scanning {
                Button("取消") { model.cancelScan() }
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundColor(OB.accentInk)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 9)
        .overlay(alignment: .top) { Divider().overlay(OB.hairline) }
    }

    private func tabBadgeCount(for page: DiskCleanupModel.Page) -> Int? {
        switch page {
        case .development:
            let eligible = model.eligibleCandidates.count
            if eligible > 0 { return eligible }
            return model.candidates.isEmpty ? nil : model.candidates.count
        case .ledger:
            return model.batches.isEmpty ? nil : model.batches.count
        default:
            return nil
        }
    }
}

// MARK: - 防休眠胶囊（原型 .awake：开启时暖黄高亮）

private struct KeepAwakeCapsule: View {
    let awake: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "sun.max")
                    .font(.system(size: 11, weight: .medium))
                Text("防休眠")
                    .font(.system(size: 11, weight: .semibold))
                Capsule()
                    .fill(awake ? Color(hex: 0xb58618) : Color(hex: 0xc7cfdb))
                    .frame(width: 26, height: 15)
                    .overlay(alignment: awake ? .trailing : .leading) {
                        Circle()
                            .fill(Color.white)
                            .shadow(color: .black.opacity(0.2), radius: 1, x: 0, y: 1)
                            .frame(width: 11, height: 11)
                            .padding(2)
                    }
                Text(awake ? "已开启" : "关闭")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(awake ? Color(hex: 0x6d510e) : OB.ink2)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(awake ? Color(hex: 0xfff2ca) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("防止 Mac 自动休眠，仅本次 App 会话有效，退出时自动释放")
    }
}

// MARK: - 恢复冲突确认（原型 restore-conflict）

private struct RestoreConflictSheet: View {
    let conflict: DiskCleanupModel.RestoreConflict
    let model: DiskCleanupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("原位置已有同名项目")
                .font(.system(size: 17, weight: .semibold))
            Text("该位置已在清理后被重新创建。恢复为副本可保留当前目录。")
                .font(.system(size: 12))
                .foregroundColor(OB.ink2)
            VStack(alignment: .leading, spacing: 6) {
                Text("原位置").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(conflict.entry.originalPath)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                Text("副本位置").font(.system(size: 11)).foregroundColor(OB.ink3)
                Text(conflict.suggested.path)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(OB.surfaceSubtle))
            HStack {
                Spacer()
                OBButton(title: "取消", style: .secondary) { model.restoreConflict = nil }
                OBButton(title: "恢复为副本", style: .primary) {
                    model.restore(batchID: conflict.batchID, entry: conflict.entry, allowCopyOnConflict: true)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
