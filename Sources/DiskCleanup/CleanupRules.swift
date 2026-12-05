import Foundation
import Darwin

// MARK: - 处置与重建成本

/// 处置结论：只有证据完整、本地可重建的项才允许预选。
public enum CleanupDisposal: String, Codable, Sendable, CaseIterable {
    case batchable        // 可批量：证据完整、本地可重建，可预选
    case reviewRequired   // 逐项审阅：可能联网或证据需人工确认，不预选
    case toolManaged      // 工具管理：仅诊断，不进入通用清理
    case protected        // 保留：命中保护红线
}

public enum RebuildCost: String, Codable, Sendable {
    case localRebuildable
    case mayNeedNetwork
    case unknown
}

public enum CleanupEcosystem: String, Codable, Sendable {
    case node, xcode, swiftPM, rust, homebrew
}

/// 恢复命令只复制不执行；shellText 对目录做安全引用。
public struct RecoveryCommand: Codable, Sendable, Equatable {
    public let workingDirectory: String
    public let command: String
    public let precondition: String

    public init(workingDirectory: String, command: String, precondition: String) {
        self.workingDirectory = workingDirectory
        self.command = command
        self.precondition = precondition
    }

    public var shellText: String { "cd \(Self.quote(workingDirectory)) && \(command)" }

    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// 不可变清理候选：UI 与执行层只传 id，不传任意路径。
public struct CleanupCandidate: Codable, Sendable, Identifiable {
    public let id: UUID
    public let url: URL
    public let identity: FileIdentity
    public let parentIdentity: FileIdentity?
    public let ruleID: String
    public let ruleVersion: Int
    public let ecosystem: CleanupEcosystem
    public let repositoryGroup: String?
    public let worktreeLabel: String?
    public let disposal: CleanupDisposal
    public let rebuildCost: RebuildCost
    public let allocatedBytes: UInt64
    public let reclaimablePrivateBytes: UInt64?
    public let sharedOrUnknownBytes: UInt64
    /// 支持与反对证据链，按核对顺序排列。
    public let reasons: [String]
    public let recoveryCommand: RecoveryCommand?

    public init(id: UUID = UUID(), url: URL, identity: FileIdentity, parentIdentity: FileIdentity?,
                ruleID: String, ruleVersion: Int, ecosystem: CleanupEcosystem,
                repositoryGroup: String?, worktreeLabel: String?,
                disposal: CleanupDisposal, rebuildCost: RebuildCost,
                allocatedBytes: UInt64, reclaimablePrivateBytes: UInt64?, sharedOrUnknownBytes: UInt64,
                reasons: [String], recoveryCommand: RecoveryCommand?) {
        self.id = id
        self.url = url
        self.identity = identity
        self.parentIdentity = parentIdentity
        self.ruleID = ruleID
        self.ruleVersion = ruleVersion
        self.ecosystem = ecosystem
        self.repositoryGroup = repositoryGroup
        self.worktreeLabel = worktreeLabel
        self.disposal = disposal
        self.rebuildCost = rebuildCost
        self.allocatedBytes = allocatedBytes
        self.reclaimablePrivateBytes = reclaimablePrivateBytes
        self.sharedOrUnknownBytes = sharedOrUnknownBytes
        self.reasons = reasons
        self.recoveryCommand = recoveryCommand
    }
}

// MARK: - 仓库与 Worktree 聚合

public struct WorktreeStatus: Sendable, Identifiable {
    public let id: String
    public let path: String
    public let label: String
    public let isMain: Bool
    public let locked: Bool
    public let prunable: Bool
    /// nil 表示无法确认（不在授权范围内或探针失败）。
    public let clean: Bool?
    public let inScope: Bool
    public let busyEvidence: [String]

    public init(path: String, label: String, isMain: Bool, locked: Bool, prunable: Bool,
                clean: Bool?, inScope: Bool, busyEvidence: [String]) {
        self.id = path
        self.path = path
        self.label = label
        self.isMain = isMain
        self.locked = locked
        self.prunable = prunable
        self.clean = clean
        self.inScope = inScope
        self.busyEvidence = busyEvidence
    }
}

public struct RepositoryGroup: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let commonDirectory: String
    public let worktrees: [WorktreeStatus]

    public init(commonDirectory: String, worktrees: [WorktreeStatus]) {
        self.id = commonDirectory
        self.commonDirectory = commonDirectory
        self.name = worktrees.first(where: \.isMain).map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? URL(fileURLWithPath: commonDirectory).deletingLastPathComponent().lastPathComponent
        self.worktrees = worktrees
    }
}

// MARK: - 卷信息与磁盘总览

public struct VolumeInfo: Sendable {
    public let url: URL
    public let name: String
    public let totalBytes: UInt64
    public let availableBytes: UInt64
    public let fileSystemType: String
    public let isAPFS: Bool

    public static func read(for url: URL) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey, .volumeNameKey, .volumeURLKey]
        guard let values = try? url.resourceValues(forKeys: keys), let total = values.volumeTotalCapacity else { return nil }
        let available = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
            ?? values.volumeAvailableCapacity.map { UInt64(max(0, $0)) } ?? 0
        let volumeURL = values.volume ?? url
        var fs = statfs()
        let fsType = statfs(volumeURL.path, &fs) == 0
            ? withUnsafePointer(to: &fs.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            : "未知"
        return VolumeInfo(url: volumeURL, name: values.volumeName ?? volumeURL.lastPathComponent,
                          totalBytes: UInt64(max(0, total)), availableBytes: available,
                          fileSystemType: fsType, isAPFS: fsType.lowercased() == "apfs")
    }
}

/// 目录树节点：目录值为后代文件聚合；独占与共享/未知分列。
public struct OverviewNode: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let allocatedBytes: UInt64
    public let exclusiveBytes: UInt64
    public let sharedOrUnknownBytes: UInt64
    public let children: [OverviewNode]

    public init(id: String, name: String, path: String, isDirectory: Bool,
                allocatedBytes: UInt64, exclusiveBytes: UInt64, sharedOrUnknownBytes: UInt64,
                children: [OverviewNode]) {
        self.id = id
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.exclusiveBytes = exclusiveBytes
        self.sharedOrUnknownBytes = sharedOrUnknownBytes
        self.children = children
    }

    public var sortedChildren: [OverviewNode] { children.sorted { $0.allocatedBytes > $1.allocatedBytes } }
}

public struct LargeFile: Sendable, Identifiable {
    public let id: String
    public let url: URL
    public let allocatedBytes: UInt64
    public let exclusiveBytes: UInt64
    public let shared: Bool
}

public struct DiskOverviewSummary: Sendable {
    public let volume: VolumeInfo?
    public let roots: [URL]
    public let rootNodes: [OverviewNode]
    public let scannedAllocatedBytes: UInt64
    public let scannedLogicalBytes: UInt64
    /// 仅汇总可核实独占字节；外部硬链接与未知计 0。
    public let verifiedReclaimableBytes: UInt64
    public let sharedOrUnknownBytes: UInt64
    public let largeFiles: [LargeFile]
    public let issues: [ScanIssue]
    public let cancelled: Bool
    public let scannedAt: Date
    public var complete: Bool { !cancelled && issues.isEmpty }
}

public enum OverviewBuilder {
    public static let largeFileThreshold: UInt64 = 100 * 1024 * 1024

    private final class NodeBox {
        let entry: DiskEntry
        var children: [NodeBox] = []
        var allocated: UInt64 = 0
        var exclusive: UInt64 = 0
        var sharedOrUnknown: UInt64 = 0
        init(entry: DiskEntry) { self.entry = entry }
    }

    public static func build(results: [DiskScanResult], volume: VolumeInfo?) -> DiskOverviewSummary {
        var rootBoxes: [NodeBox] = []
        var largeFiles: [LargeFile] = []
        var issues: [ScanIssue] = []
        var cancelled = false
        var scannedAt = Date.distantPast
        var totalAllocated: UInt64 = 0
        var totalLogical: UInt64 = 0
        var totalExclusive: UInt64 = 0

        var seenFiles = Set<FileIdentity>()
        for result in results {
            cancelled = cancelled || result.cancelled
            issues.append(contentsOf: result.issues)
            scannedAt = max(scannedAt, result.scannedAt)
            var boxes: [String: NodeBox] = [:]
            for entry in result.entries {
                if !entry.isDirectory, !seenFiles.insert(entry.identity).inserted {
                    continue
                }
                let box = NodeBox(entry: entry)
                boxes[entry.url.standardizedFileURL.path] = box
                if !entry.isDirectory {
                    totalAllocated &+= entry.allocatedBytes
                    totalLogical &+= entry.logicalBytes
                    totalExclusive &+= entry.privateBytes ?? 0
                    if entry.allocatedBytes >= largeFileThreshold {
                        largeFiles.append(LargeFile(id: entry.url.path, url: entry.url,
                                                    allocatedBytes: entry.allocatedBytes,
                                                    exclusiveBytes: entry.privateBytes ?? 0,
                                                    shared: entry.shared))
                    }
                }
            }
            for box in boxes.values {
                let parentPath = box.entry.url.deletingLastPathComponent().standardizedFileURL.path
                if let parent = boxes[parentPath], parent !== box {
                    parent.children.append(box)
                } else {
                    rootBoxes.append(box)
                }
            }
        }

        func aggregate(_ box: NodeBox) {
            var allocated = box.entry.isDirectory ? 0 : box.entry.allocatedBytes
            var exclusive = box.entry.isDirectory ? 0 : (box.entry.privateBytes ?? 0)
            for child in box.children {
                aggregate(child)
                allocated &+= child.allocated
                exclusive &+= child.exclusive
            }
            box.allocated = allocated
            box.exclusive = exclusive
            box.sharedOrUnknown = allocated > exclusive ? allocated - exclusive : 0
        }
        for box in rootBoxes { aggregate(box) }

        func freeze(_ box: NodeBox) -> OverviewNode {
            OverviewNode(id: box.entry.url.path, name: box.entry.url.lastPathComponent,
                         path: box.entry.url.path, isDirectory: box.entry.isDirectory,
                         allocatedBytes: box.allocated, exclusiveBytes: box.exclusive,
                         sharedOrUnknownBytes: box.sharedOrUnknown,
                         children: box.children.map(freeze))
        }
        let totalSharedOrUnknown = totalAllocated > totalExclusive ? totalAllocated - totalExclusive : 0
        return DiskOverviewSummary(volume: volume,
                                   roots: results.map(\.root),
                                   rootNodes: rootBoxes.map(freeze),
                                   scannedAllocatedBytes: totalAllocated,
                                   scannedLogicalBytes: totalLogical,
                                   verifiedReclaimableBytes: totalExclusive,
                                   sharedOrUnknownBytes: totalSharedOrUnknown,
                                   largeFiles: largeFiles.sorted { $0.allocatedBytes > $1.allocatedBytes },
                                   issues: issues, cancelled: cancelled, scannedAt: scannedAt)
    }
}

// MARK: - 矩形树图布局（squarified，纯逻辑可测）

public enum TreemapLayout {
    public struct Item: Sendable, Equatable {
        public let id: String
        public let value: Double
        public init(id: String, value: Double) { self.id = id; self.value = value }
    }

    public struct Rect: Sendable, Equatable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }
    }

    public static func layout(_ items: [Item], width: Double, height: Double) -> [(id: String, rect: Rect)] {
        let total = items.reduce(0.0) { $0 + max(0, $1.value) }
        guard total > 0, width > 0, height > 0 else { return [] }
        var pending = items.filter { $0.value > 0 }
            .sorted { $0.value > $1.value }
            .map { (item: $0, area: $0.value / total * width * height) }
        var result: [(id: String, rect: Rect)] = []
        var x = 0.0, y = 0.0, w = width, h = height

        func worst(_ entries: [(item: Item, area: Double)], edge: Double) -> Double {
            let areas = entries.map(\.area)
            let sum = areas.reduce(0, +)
            guard sum > 0, let maxArea = areas.max(), let minArea = areas.min(), minArea > 0 else { return .infinity }
            let span = edge * edge / (sum * sum)
            return max(span * maxArea, 1 / (span * minArea))
        }

        while !pending.isEmpty, w > 0, h > 0 {
            let horizontal = w <= h
            let edge = horizontal ? w : h
            var entries = [pending.removeFirst()]
            while let next = pending.first, worst(entries + [next], edge: edge) <= worst(entries, edge: edge) {
                entries.append(pending.removeFirst())
            }
            let breadth = entries.reduce(0.0) { $0 + $1.area } / edge
            var offset = 0.0
            for entry in entries {
                let length = entry.area / breadth
                let rect = horizontal
                    ? Rect(x: x + offset, y: y, width: length, height: breadth)
                    : Rect(x: x, y: y + offset, width: breadth, height: length)
                result.append((entry.item.id, rect))
                offset += length
            }
            if horizontal { y += breadth; h -= breadth } else { x += breadth; w -= breadth }
        }
        return result
    }
}

// MARK: - 规则引擎上下文

public struct RuleEngineContext: Sendable {
    public var processNames: @Sendable () -> [String]
    public var now: @Sendable () -> Date
    public var homebrewActiveInterval: TimeInterval
    public var derivedDataRoot: URL
    public var homebrewDownloads: URL

    public init(processNames: @escaping @Sendable () -> [String] = { CleanupRuleEngine.runningProcessNames() },
                now: @escaping @Sendable () -> Date = { Date() },
                homebrewActiveInterval: TimeInterval = 24 * 3600,
                derivedDataRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/Xcode/DerivedData"),
                homebrewDownloads: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Homebrew/downloads")) {
        self.processNames = processNames
        self.now = now
        self.homebrewActiveInterval = homebrewActiveInterval
        self.derivedDataRoot = derivedDataRoot
        self.homebrewDownloads = homebrewDownloads
    }
}

// MARK: - 规则引擎

/// 确定性规则引擎：只读核对，产出不可变候选与保护理由。
public struct CleanupRuleEngine: Sendable {
    public static let ruleVersion = 1

    public let git: GitProbe
    public init(git: GitProbe = GitProbe()) {
        self.git = git
    }

    public struct Output: Sendable {
        public let candidates: [CleanupCandidate]
        public let repositories: [RepositoryGroup]
        public let issues: [String]
    }

    public static func runningProcessNames() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: 项目发现

    private struct Project {
        let root: URL
        var nodeLockfile: String?
        var hasPackageSwift = false
        var hasCargoLock = false
        var nodeModules: URL?
        var swiftBuild: URL?
        var cargoTarget: URL?
    }

    private static let lockfiles = ["pnpm-lock.yaml", "package-lock.json", "yarn.lock"]
    private static let bundleExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "xcarchive"]

    private func discover(root: URL, projects: inout [Project], issues: inout [String]) {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else {
            issues.append("无法读取目录 \(root.path)")
            return
        }
        let device = rootInfo.st_dev

        func children(of dir: URL) -> [(name: String, url: URL, isDirectory: Bool)] {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
                issues.append("无法枚举目录 \(dir.path)")
                return []
            }
            var result: [(String, URL, Bool)] = []
            for name in names {
                let url = dir.appendingPathComponent(name)
                var info = stat()
                guard lstat(url.path, &info) == 0 else { continue }
                let type = info.st_mode & mode_t(S_IFMT)
                guard type != mode_t(S_IFLNK), info.st_dev == device else { continue }
                result.append((name, url, type == mode_t(S_IFDIR)))
            }
            return result
        }

        let homePath = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        func walk(_ dir: URL, _ depth: Int) {
            guard depth <= 8 else { return }
            let isHomeDir = dir.path == homePath
            let items = children(of: dir)
            let names = Set(items.map(\.name))
            var project: Project?
            if names.contains("package.json") || names.contains("Package.swift") || names.contains("Cargo.toml") {
                var p = Project(root: dir)
                p.nodeLockfile = Self.lockfiles.first(where: names.contains)
                p.hasPackageSwift = names.contains("Package.swift")
                p.hasCargoLock = names.contains("Cargo.lock")
                project = p
            }
            for item in items where item.isDirectory {
                if item.name == ".git" { continue }
                // 扫描用户主目录时跳过 ~/Library 与 ~/.Trash（Xcode/Homebrew 缓存由独立规则处理，避免海量系统目录遍历）。
                if isHomeDir && (item.name == "Library" || item.name == ".Trash") { continue }
                if Self.bundleExtensions.contains(item.url.pathExtension.lowercased()) { continue }
                // 产物目录永不下钻：内部可能含嵌套 package.json / Package.swift，避免误判项目。
                if item.name == "node_modules" {
                    if project?.nodeLockfile != nil { project?.nodeModules = item.url }
                    continue
                }
                if item.name == ".build" {
                    if project?.hasPackageSwift == true { project?.swiftBuild = item.url }
                    continue
                }
                if item.name == "target" {
                    if names.contains("Cargo.toml") { project?.cargoTarget = item.url }
                    continue
                }
                walk(item.url, depth + 1)
            }
            if let project { projects.append(project) }
        }
        walk(root, 0)
    }

    // MARK: 占用证据

    private func busyEvidence(ecosystem: CleanupEcosystem, processes: Set<String>) -> [String] {
        let names: [String]
        switch ecosystem {
        case .node: names = ["node", "pnpm", "npm", "yarn"]
        case .xcode: names = ["xcode"]
        case .swiftPM: names = ["swift", "swiftc", "swift-frontend"]
        case .rust: names = ["cargo", "rustc"]
        case .homebrew: names = ["brew"]
        }
        return names.filter(processes.contains).map { "检测到运行中的 \($0) 进程" }
    }

    // MARK: 主流程

    public func evaluate(
        roots: [URL],
        context: RuleEngineContext = RuleEngineContext(),
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (String, String) -> Void)? = nil
    ) -> Output {
        var issues: [String] = []
        let processes = Set(context.processNames().map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() })
        // 所有路径比较前统一解析符号链接：本机 /private/tmp 与 /tmp 互为链接，
        // Git 报告逻辑路径而 Foundation 解析为物理路径，不统一会导致归属误判。
        func normalize(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        var projects: [Project] = []
        let uniqueRoots = DiskScanner.deduplicatedRoots(roots)
        for root in uniqueRoots {
            if isCancelled() { break }
            onProgress?("发现项目与开发生态", root.path)
            discover(root: root, projects: &projects, issues: &issues)
        }

        // Git 聚合：同一 commonDirectory 的主目录与授权范围内 worktree。
        var evidenceCache: [String: GitEvidence?] = [:]
        func evidence(for url: URL) -> GitEvidence? {
            let key = url.path
            if let cached = evidenceCache[key] { return cached }
            let value = git.inspect(at: url)
            evidenceCache[key] = value
            return value
        }
        let scopePaths = roots.map { normalize($0.path) }
        func inScope(_ path: String) -> Bool {
            scopePaths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        var repoWorktrees: [String: [WorktreeStatus]] = [:]
        for project in projects {
            if isCancelled() { break }
            onProgress?("核对 Git 仓库与工作树状态", project.root.path)
            guard let gitEvidence = evidence(for: project.root) else { continue }
            let common = normalize(gitEvidence.commonDirectory)
            if repoWorktrees[common] == nil {
                repoWorktrees[common] = gitEvidence.worktrees.enumerated().map { index, tree in
                    let treePath = normalize(tree.path)
                    let scoped = inScope(treePath)
                    let clean = scoped ? evidence(for: URL(fileURLWithPath: treePath))?.clean : nil
                    return WorktreeStatus(path: treePath, label: index == 0 ? "主目录" : URL(fileURLWithPath: treePath).lastPathComponent,
                                          isMain: index == 0, locked: tree.locked, prunable: tree.prunable,
                                          clean: clean, inScope: scoped, busyEvidence: [])
                }
            }
        }
        let repositories = repoWorktrees.map { RepositoryGroup(commonDirectory: $0.key, worktrees: $0.value) }
            .sorted { $0.name < $1.name }

        var candidates: [CleanupCandidate] = []
        for project in projects {
            if isCancelled() { break }
            onProgress?("核算项目构建产物与保护规则", project.root.path)
            let evidence = evidence(for: project.root)
            let common = evidence.map { normalize($0.commonDirectory) }
            let worktree = common.flatMap { common in
                repositories.first { $0.commonDirectory == common }?
                    .worktrees.first { wt in
                        project.root.path == wt.path || project.root.path.hasPrefix(wt.path + "/")
                    }
            }
            if let nodeModules = project.nodeModules, let lockfile = project.nodeLockfile {
                if let candidate = nodeCandidate(nodeModules: nodeModules, project: project, lockfile: lockfile,
                                                 worktree: worktree, common: common, processes: processes) {
                    candidates.append(candidate)
                }
            }
            if let build = project.swiftBuild {
                candidates.append(contentsOf: swiftCandidates(build: build, project: project,
                                                              worktree: worktree, common: common, processes: processes))
            }
            if let target = project.cargoTarget {
                candidates.append(contentsOf: rustCandidates(target: target, project: project,
                                                             worktree: worktree, common: common, processes: processes))
            }
        }
        if !isCancelled() {
            onProgress?("核对 Xcode DerivedData", context.derivedDataRoot.path)
            candidates.append(contentsOf: xcodeCandidates(root: context.derivedDataRoot, processes: processes))
        }
        if !isCancelled() {
            onProgress?("核对 Homebrew 下载缓存", context.homebrewDownloads.path)
            candidates.append(contentsOf: homebrewCandidates(downloads: context.homebrewDownloads, context: context, processes: processes))
        }
        return Output(candidates: candidates.sorted { $0.allocatedBytes > $1.allocatedBytes },
                      repositories: repositories, issues: issues)
    }

    // MARK: 尺寸核算

    private func measure(directory: URL) -> (allocated: UInt64, exclusive: UInt64?, identity: FileIdentity?, parent: FileIdentity?) {
        let measured = DiskScanner.measureDirectory(at: directory)
        var identity = stat()
        let dirID: FileIdentity? = lstat(directory.path, &identity) == 0
            ? FileIdentity(device: UInt64(UInt32(bitPattern: identity.st_dev)), inode: UInt64(identity.st_ino)) : nil
        var parentInfo = stat()
        let parentID: FileIdentity? = lstat(directory.deletingLastPathComponent().path, &parentInfo) == 0
            ? FileIdentity(device: UInt64(UInt32(bitPattern: parentInfo.st_dev)), inode: UInt64(parentInfo.st_ino)) : nil
        return (measured.allocated, measured.exclusive, dirID, parentID)
    }

    private func measure(file: URL) -> (allocated: UInt64, exclusive: UInt64?, identity: FileIdentity?, parent: FileIdentity?) {
        guard let entry = DiskScanner.measureFile(at: file) else { return (0, nil, nil, nil) }
        var parentInfo = stat()
        let parentID: FileIdentity? = lstat(file.deletingLastPathComponent().path, &parentInfo) == 0
            ? FileIdentity(device: UInt64(UInt32(bitPattern: parentInfo.st_dev)), inode: UInt64(parentInfo.st_ino)) : nil
        return (entry.allocatedBytes, entry.privateBytes, entry.identity, parentID)
    }

    private func containsNestedGit(_ dir: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        return names.contains(".git")
    }

    // MARK: Node / pnpm

    private func nodeCandidate(nodeModules: URL, project: Project, lockfile: String,
                               worktree: WorktreeStatus?, common: String?,
                               processes: Set<String>) -> CleanupCandidate? {
        guard let measured = Optional(measure(directory: nodeModules)), measured.identity != nil else { return nil }
        var reasons: [String] = ["已核对 package.json 与 \(lockfile)"]
        var protected: [String] = []

        if let worktree {
            if worktree.locked { protected.append("工作树已锁定") }
            if worktree.clean == false { protected.append("工作树有未提交改动") }
            if worktree.clean == nil, worktree.inScope { protected.append("工作树状态无法确认") }
        } else {
            protected.append("非 Git 仓库或 Git 状态无法确认")
        }
        protected.append(contentsOf: busyEvidence(ecosystem: .node, processes: processes))
        if containsNestedGit(nodeModules) { protected.append("目录内含嵌套 .git 仓库") }
        if common != nil, let tracked = git.trackedFiles(under: "node_modules", at: project.root), !tracked.isEmpty {
            protected.append("目录内含 Git 跟踪文件")
        }
        if common != nil {
            switch git.isIgnored("node_modules/", at: project.root) {
            case .some(true): reasons.append("node_modules 已被 Git 忽略")
            case .some(false): protected.append("node_modules 未被 Git 忽略")
            case .none: protected.append("Git 忽略状态无法确认")
            }
        }
        reasons.append("pnpm store 保留，不在清理范围")
        if !protected.isEmpty { reasons.append(contentsOf: protected.map { "保护：\($0)" }) }

        let recovery: RecoveryCommand? = lockfile == "pnpm-lock.yaml"
            ? RecoveryCommand(workingDirectory: project.root.path, command: "pnpm install --frozen-lockfile",
                              precondition: "需要联网；pnpm 版本未核实，请先确认本机工具链")
            : nil
        let sharedBytes = measured.allocated > (measured.exclusive ?? 0) ? measured.allocated - (measured.exclusive ?? 0) : 0
        return CleanupCandidate(url: nodeModules, identity: measured.identity!, parentIdentity: measured.parent,
                                ruleID: "node-modules", ruleVersion: Self.ruleVersion, ecosystem: .node,
                                repositoryGroup: common, worktreeLabel: worktree?.label,
                                disposal: protected.isEmpty ? .reviewRequired : .protected,
                                rebuildCost: .mayNeedNetwork,
                                allocatedBytes: measured.allocated, reclaimablePrivateBytes: measured.exclusive,
                                sharedOrUnknownBytes: sharedBytes,
                                reasons: reasons, recoveryCommand: recovery)
    }

    // MARK: SwiftPM

    private func swiftCandidates(build: URL, project: Project, worktree: WorktreeStatus?,
                                 common: String?, processes: Set<String>) -> [CleanupCandidate] {
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: build.path) else { return [] }
        var outputs: [URL] = []
        for name in children {
            let url = build.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { continue }
            if name == "index-build" || name == "debug" || name == "release" {
                outputs.append(url)
            } else if name.contains("-apple-") || name.contains("apple-macosx") {
                for config in ["debug", "release"] {
                    let sub = url.appendingPathComponent(config)
                    var subInfo = stat()
                    if lstat(sub.path, &subInfo) == 0, (subInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
                        outputs.append(sub)
                    }
                }
            }
        }
        // checkouts、repositories、artifacts 与用户文件严格保留，不生成候选。
        var protected: [String] = []
        if let worktree {
            if worktree.locked { protected.append("工作树已锁定") }
            if worktree.clean == false { protected.append("工作树有未提交改动") }
            if worktree.clean == nil, worktree.inScope { protected.append("工作树状态无法确认") }
        } else {
            protected.append("非 Git 仓库或 Git 状态无法确认")
        }
        protected.append(contentsOf: busyEvidence(ecosystem: .swiftPM, processes: processes))
        if common != nil {
            if let tracked = git.trackedFiles(under: ".build", at: project.root), !tracked.isEmpty {
                protected.append(".build 内含 Git 跟踪文件")
            }
            switch git.isIgnored(".build/", at: project.root) {
            case .some(true): break
            case .some(false): protected.append(".build 未被 Git 忽略")
            case .none: protected.append("Git 忽略状态无法确认")
            }
        }
        return outputs.compactMap { url in
            let measured = measure(directory: url)
            guard let identity = measured.identity else { return nil }
            var reasons = ["Package.swift 归属明确，仅编译输出子树", "checkouts / repositories / artifacts 保留"]
            if !protected.isEmpty { reasons.append(contentsOf: protected.map { "保护：\($0)" }) }
            let sharedBytes = measured.allocated > (measured.exclusive ?? 0) ? measured.allocated - (measured.exclusive ?? 0) : 0
            return CleanupCandidate(url: url, identity: identity, parentIdentity: measured.parent,
                                    ruleID: "swiftpm-build", ruleVersion: Self.ruleVersion, ecosystem: .swiftPM,
                                    repositoryGroup: common, worktreeLabel: worktree?.label,
                                    disposal: protected.isEmpty ? .batchable : .protected,
                                    rebuildCost: .localRebuildable,
                                    allocatedBytes: measured.allocated, reclaimablePrivateBytes: measured.exclusive,
                                    sharedOrUnknownBytes: sharedBytes,
                                    reasons: reasons,
                                    recoveryCommand: RecoveryCommand(workingDirectory: project.root.path, command: "swift build",
                                                                     precondition: "依赖需已在本机缓存，否则可能联网解析"))
        }
    }

    // MARK: Rust / Cargo

    private func rustCandidates(target: URL, project: Project, worktree: WorktreeStatus?,
                                common: String?, processes: Set<String>) -> [CleanupCandidate] {
        var protected: [String] = []
        if let worktree {
            if worktree.locked { protected.append("工作树已锁定") }
            if worktree.clean == false { protected.append("工作树有未提交改动") }
            if worktree.clean == nil, worktree.inScope { protected.append("工作树状态无法确认") }
        } else {
            protected.append("非 Git 仓库或 Git 状态无法确认")
        }
        protected.append(contentsOf: busyEvidence(ecosystem: .rust, processes: processes))
        if common != nil {
            if let tracked = git.trackedFiles(under: "target", at: project.root), !tracked.isEmpty {
                protected.append("target 内含 Git 跟踪文件")
            }
            switch git.isIgnored("target/", at: project.root) {
            case .some(true): break
            case .some(false): protected.append("target 未被 Git 忽略")
            case .none: protected.append("Git 忽略状态无法确认")
            }
        }
        var outputs: [URL] = []
        for config in ["debug", "release"] {
            let url = target.appendingPathComponent(config)
            var info = stat()
            if lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
                outputs.append(url)
            }
        }
        return outputs.compactMap { url in
            let measured = measure(directory: url)
            guard let identity = measured.identity else { return nil }
            var reasons = ["Cargo.toml 归属明确，标准 target 下已知编译产物"]
            reasons.append(project.hasCargoLock ? "已核对 Cargo.lock" : "缺少 Cargo.lock，重建版本无法锁定")
            if !protected.isEmpty { reasons.append(contentsOf: protected.map { "保护：\($0)" }) }
            let recovery: RecoveryCommand? = project.hasCargoLock
                ? RecoveryCommand(workingDirectory: project.root.path, command: "cargo build --locked",
                                  precondition: "所需依赖包需已在本机缓存，工具链版本未核实")
                : nil
            let sharedBytes = measured.allocated > (measured.exclusive ?? 0) ? measured.allocated - (measured.exclusive ?? 0) : 0
            return CleanupCandidate(url: url, identity: identity, parentIdentity: measured.parent,
                                    ruleID: "cargo-target", ruleVersion: Self.ruleVersion, ecosystem: .rust,
                                    repositoryGroup: common, worktreeLabel: worktree?.label,
                                    disposal: protected.isEmpty && project.hasCargoLock ? .batchable : .protected,
                                    rebuildCost: .localRebuildable,
                                    allocatedBytes: measured.allocated, reclaimablePrivateBytes: measured.exclusive,
                                    sharedOrUnknownBytes: sharedBytes,
                                    reasons: reasons, recoveryCommand: recovery)
        }
    }

    // MARK: Xcode DerivedData

    private func xcodeCandidates(root: URL, processes: Set<String>) -> [CleanupCandidate] {
        guard let projects = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        let xcodeBusy = busyEvidence(ecosystem: .xcode, processes: processes)
        var candidates: [CleanupCandidate] = []
        for name in projects {
            let projectDir = root.appendingPathComponent(name)
            var info = stat()
            guard lstat(projectDir.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { continue }
            // info.plist 的 WorkspacePath 核对真实工程归属；无法核对的自定义目录严格保护。
            let infoURL = projectDir.appendingPathComponent("info.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let workspace = plist["WorkspacePath"] as? String else { continue }
            let ownershipConfirmed = FileManager.default.fileExists(atPath: workspace)
            let buildDir = projectDir.appendingPathComponent("Build")
            for output in ["Intermediates.noindex", "Products"] {
                let url = buildDir.appendingPathComponent(output)
                var outputInfo = stat()
                guard lstat(url.path, &outputInfo) == 0, (outputInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { continue }
                let measured = measure(directory: url)
                guard let identity = measured.identity else { continue }
                var reasons = ["DerivedData 编译输出", ownershipConfirmed ? "工程归属已核对：\(workspace)" : "工程归属无法核对"]
                var protected = xcodeBusy
                if !ownershipConfirmed { protected.append("工程归属无法核对") }
                if !protected.isEmpty { reasons.append(contentsOf: protected.map { "保护：\($0)" }) }
                reasons.append("Archives 与未知自定义目录保留")
                let sharedBytes = measured.allocated > (measured.exclusive ?? 0) ? measured.allocated - (measured.exclusive ?? 0) : 0
                let disposal: CleanupDisposal = !protected.isEmpty ? .protected : (output == "Intermediates.noindex" ? .batchable : .reviewRequired)
                candidates.append(CleanupCandidate(url: url, identity: identity, parentIdentity: measured.parent,
                                                   ruleID: "xcode-derived-data", ruleVersion: Self.ruleVersion, ecosystem: .xcode,
                                                   repositoryGroup: nil, worktreeLabel: nil,
                                                   disposal: disposal,
                                                   rebuildCost: .localRebuildable,
                                                   allocatedBytes: measured.allocated, reclaimablePrivateBytes: measured.exclusive,
                                                   sharedOrUnknownBytes: sharedBytes,
                                                   reasons: reasons, recoveryCommand: nil))
            }
        }
        return candidates
    }

    // MARK: Homebrew 下载缓存

    private func homebrewCandidates(downloads: URL, context: RuleEngineContext, processes: Set<String>) -> [CleanupCandidate] {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: downloads.path) else { return [] }
        let cutoff = context.now().addingTimeInterval(-context.homebrewActiveInterval)
        let brewBusy = busyEvidence(ecosystem: .homebrew, processes: processes)
        var candidates: [CleanupCandidate] = []
        for name in files.sorted() {
            if name.hasSuffix(".incomplete") || name.hasSuffix(".lock") { continue }
            let url = downloads.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            guard modified < cutoff else { continue }
            let measured = measure(file: url)
            guard let identity = measured.identity else { continue }
            var reasons = ["已完成的下载归档，超过 24 小时未活跃", "Cellar 与 Caskroom 严格保留"]
            if !brewBusy.isEmpty { reasons.append(contentsOf: brewBusy.map { "保护：\($0)" }) }
            let sharedBytes = measured.allocated > (measured.exclusive ?? 0) ? measured.allocated - (measured.exclusive ?? 0) : 0
            candidates.append(CleanupCandidate(url: url, identity: identity, parentIdentity: measured.parent,
                                               ruleID: "homebrew-downloads", ruleVersion: Self.ruleVersion, ecosystem: .homebrew,
                                               repositoryGroup: nil, worktreeLabel: nil,
                                               disposal: brewBusy.isEmpty ? .reviewRequired : .protected,
                                               rebuildCost: .mayNeedNetwork,
                                               allocatedBytes: measured.allocated, reclaimablePrivateBytes: measured.exclusive,
                                               sharedOrUnknownBytes: sharedBytes,
                                               reasons: reasons, recoveryCommand: nil))
        }
        return candidates
    }

    // MARK: 执行前复核（保护边界）

    /// 返回 nil 表示仍可清理；否则为跳过原因。身份复核由执行器负责。
    public func executionRecheck(for candidate: CleanupCandidate, context: RuleEngineContext = RuleEngineContext()) -> String? {
        let processes = Set(context.processNames().map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() })
        let busy = busyEvidence(ecosystem: candidate.ecosystem, processes: processes)
        if !busy.isEmpty { return busy.joined(separator: "；") }
        switch candidate.ecosystem {
        case .node, .swiftPM, .rust:
            if candidate.repositoryGroup != nil {
                // 在候选的父目录（而非产物目录内部）复核 Git 状态，避免产物目录内嵌套 .git 干扰。
                let probeDir = candidate.url.deletingLastPathComponent()
                guard let evidence = git.inspect(at: probeDir) else { return "Git 状态无法复核" }
                if !evidence.clean { return "工作树出现未提交改动" }
            }
        case .xcode, .homebrew:
            break
        }
        return nil
    }
}
