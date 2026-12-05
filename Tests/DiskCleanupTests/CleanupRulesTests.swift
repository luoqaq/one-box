import Foundation
import Testing
@testable import DiskCleanup

/// 5 大开发生态规则 + 仓库/worktree 聚合的正反例。
struct CleanupRulesTests {
    private func norm(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private func makeRoot(_ name: String = "onebox-rules") throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func git(_ root: URL, _ args: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commitAll(_ root: URL, _ message: String = "commit") throws {
        try git(root, ["add", "-A"])
        try git(root, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", message])
    }

    private func context(processNames: [String] = [], root: URL) -> RuleEngineContext {
        RuleEngineContext(processNames: { processNames },
                          derivedDataRoot: root.appendingPathComponent("DerivedData"),
                          homebrewDownloads: root.appendingPathComponent("HomebrewDownloads"))
    }

    /// 在指定目录构造一个已提交 Node 项目（含忽略规则），返回 node_modules 路径。
    @discardableResult
    private func makeNodeProject(at dir: URL, commit: Bool = true) throws -> URL {
        try write("{}", to: dir.appendingPathComponent("package.json"))
        try write("lockfileVersion: '9.0'\n", to: dir.appendingPathComponent("pnpm-lock.yaml"))
        try write("node_modules/\n", to: dir.appendingPathComponent(".gitignore"))
        if commit { try commitAll(dir) }
        let modules = dir.appendingPathComponent("node_modules")
        try write("module.exports = 1\n", to: modules.appendingPathComponent("dep/index.js"))
        return modules
    }

    // MARK: Node / pnpm

    @Test func nodeModulesIsReviewRequiredWithPnpmRecovery() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q"])
        let modules = try makeNodeProject(at: repo)
        let output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let candidate = try #require(output.candidates.first { norm($0.url) == norm(modules) })
        #expect(candidate.disposal == .reviewRequired)
        #expect(candidate.rebuildCost == .mayNeedNetwork)
        #expect(candidate.ecosystem == .node)
        #expect(candidate.ruleID == "node-modules")
        #expect(candidate.recoveryCommand?.command == "pnpm install --frozen-lockfile")
        #expect(candidate.recoveryCommand?.workingDirectory == norm(repo))
        #expect(candidate.allocatedBytes > 0)
        #expect(candidate.repositoryGroup != nil)
        #expect(candidate.worktreeLabel == "主目录")
        #expect(candidate.reasons.contains { $0.contains("pnpm store") })
    }

    @Test func nodeModulesProtectedWhenWorktreeDirty() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q"])
        let modules = try makeNodeProject(at: repo)
        try write("changed", to: repo.appendingPathComponent("package.json"))
        let output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let candidate = try #require(output.candidates.first { norm($0.url) == norm(modules) })
        #expect(candidate.disposal == .protected)
        #expect(candidate.reasons.contains { $0.contains("未提交改动") })
    }

    @Test func nodeModulesProtectedWhenTrackedNestedGitOrBusy() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q"])
        let modules = try makeNodeProject(at: repo)

        // 嵌套 .git
        try FileManager.default.createDirectory(at: modules.appendingPathComponent(".git"), withIntermediateDirectories: true)
        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        var candidate = try #require(output.candidates.first { norm($0.url) == norm(modules) })
        #expect(candidate.disposal == .protected)
        #expect(candidate.reasons.contains { $0.contains("嵌套 .git") })
        try FileManager.default.removeItem(at: modules.appendingPathComponent(".git"))

        // Git 跟踪文件
        try write("tracked", to: modules.appendingPathComponent("tracked.js"))
        try git(repo, ["add", "-f", "node_modules/tracked.js"])
        try git(repo, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "track"])
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        candidate = try #require(output.candidates.first { norm($0.url) == norm(modules) })
        #expect(candidate.disposal == .protected)
        #expect(candidate.reasons.contains { $0.contains("Git 跟踪文件") })

        // 活跃进程证据
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(processNames: ["/usr/local/bin/node"], root: root))
        candidate = try #require(output.candidates.first { norm($0.url) == norm(modules) })
        #expect(candidate.disposal == .protected)
        #expect(candidate.reasons.contains { $0.contains("node") })
    }

    @Test func worktreesAggregateAndLockedOrDirtyOnesAreProtected() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("main")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try git(main, ["init", "-q"])
        let mainModules = try makeNodeProject(at: main)
        let worktree = root.appendingPathComponent("wt-feature")
        try git(main, ["worktree", "add", "-q", worktree.path, "-b", "feature"])
        let wtModules = try makeNodeProject(at: worktree)

        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let group = try #require(output.repositories.first)
        #expect(output.repositories.count == 1)
        #expect(group.worktrees.count == 2)
        #expect(group.worktrees.contains { $0.isMain && $0.label == "主目录" && $0.clean == true })
        #expect(group.worktrees.contains { !$0.isMain && $0.label == "wt-feature" && $0.clean == true })
        let mainCandidate = try #require(output.candidates.first { norm($0.url) == norm(mainModules) })
        let wtCandidate = try #require(output.candidates.first { norm($0.url) == norm(wtModules) })
        #expect(mainCandidate.disposal == .reviewRequired)
        #expect(wtCandidate.disposal == .reviewRequired)
        #expect(wtCandidate.worktreeLabel == "wt-feature")
        #expect(mainCandidate.repositoryGroup == wtCandidate.repositoryGroup)

        // 锁定 worktree → 保护
        try git(main, ["worktree", "lock", worktree.path])
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        #expect(output.candidates.first { norm($0.url) == norm(wtModules) }?.disposal == .protected)
        #expect(output.candidates.first { norm($0.url) == norm(wtModules) }?.reasons.contains { $0.contains("锁定") } == true)
        try git(main, ["worktree", "unlock", worktree.path])

        // worktree 变脏 → 保护
        try write("dirty", to: worktree.appendingPathComponent("package.json"))
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        #expect(output.candidates.first { norm($0.url) == norm(wtModules) }?.disposal == .protected)
        #expect(output.candidates.first { norm($0.url) == norm(mainModules) }?.disposal == .reviewRequired)
    }

    // MARK: Xcode DerivedData

    @Test func xcodeDerivedDataRules() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let derivedData = root.appendingPathComponent("DerivedData")
        let project = root.appendingPathComponent("StudioKit")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let owned = derivedData.appendingPathComponent("StudioKit-abc123")
        try write("x", to: owned.appendingPathComponent("Build/Intermediates.noindex/obj.o"))
        try write("x", to: owned.appendingPathComponent("Build/Products/app.bin"))
        try write("x", to: owned.appendingPathComponent("Archives/release.xcarchive/data"))
        let plist: [String: Any] = ["WorkspacePath": project.path]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: owned.appendingPathComponent("info.plist"))
        // 归属无法核对的项目
        let unknown = derivedData.appendingPathComponent("Ghost-zzz999")
        try write("x", to: unknown.appendingPathComponent("Build/Intermediates.noindex/obj.o"))
        let ghostPlist: [String: Any] = ["WorkspacePath": root.appendingPathComponent("NoSuchProject").path]
        try PropertyListSerialization.data(fromPropertyList: ghostPlist, format: .xml, options: 0)
            .write(to: unknown.appendingPathComponent("info.plist"))

        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let intermediates = try #require(output.candidates.first { $0.url.path.contains("Intermediates.noindex") && $0.url.path.contains("StudioKit") })
        #expect(intermediates.disposal == .batchable)
        #expect(intermediates.rebuildCost == .localRebuildable)
        #expect(output.candidates.contains { $0.url.path.contains("Products") })
        // Archives 严格保护：不生成候选
        #expect(!output.candidates.contains { $0.url.path.contains("Archives") })
        // 归属不明 → 保护
        let ghost = try #require(output.candidates.first { $0.url.path.contains("Ghost") })
        #expect(ghost.disposal == .protected)

        // Xcode 运行中 → 保护
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(processNames: ["/Applications/Xcode.app/Contents/MacOS/Xcode"], root: root))
        #expect(output.candidates.first { $0.url.path.contains("StudioKit") && $0.url.path.contains("Intermediates") }?.disposal == .protected)
    }

    // MARK: SwiftPM

    @Test func swiftPMProtectsCheckoutsAndRequiresCleanTree() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q"])
        try write("// swift-tools-version:6.0\n", to: repo.appendingPathComponent("Package.swift"))
        try write(".build/\n", to: repo.appendingPathComponent(".gitignore"))
        try commitAll(repo)
        let build = repo.appendingPathComponent(".build")
        try write("obj", to: build.appendingPathComponent("arm64-apple-macosx/debug/main.o"))
        try write("obj", to: build.appendingPathComponent("arm64-apple-macosx/release/main.o"))
        try write("src", to: build.appendingPathComponent("checkouts/dep/Sources/dep.swift"))
        try write("repo", to: build.appendingPathComponent("repositories/dep.git/objects/pack"))
        try write("art", to: build.appendingPathComponent("artifacts/lib.xcframework/lib"))

        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let swiftCandidates = output.candidates.filter { $0.ecosystem == .swiftPM }
        #expect(swiftCandidates.count == 2)
        #expect(swiftCandidates.allSatisfy { $0.disposal == .batchable })
        #expect(swiftCandidates.allSatisfy { $0.rebuildCost == .localRebuildable })
        #expect(!output.candidates.contains { $0.url.path.contains("checkouts") })
        #expect(!output.candidates.contains { $0.url.path.contains("repositories") })
        #expect(!output.candidates.contains { $0.url.path.contains("artifacts") })
        #expect(swiftCandidates.first?.recoveryCommand?.command == "swift build")

        // swiftc 活跃 → 保护
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(processNames: ["swiftc"], root: root))
        #expect(output.candidates.filter { $0.ecosystem == .swiftPM }.allSatisfy { $0.disposal == .protected })
    }

    // MARK: Rust / Cargo

    @Test func rustTargetRequiresLockfileAndNoBusyProcess() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q"])
        try write("[package]\nname = \"demo\"\n", to: repo.appendingPathComponent("Cargo.toml"))
        try write("target/\n", to: repo.appendingPathComponent(".gitignore"))
        try write("obj", to: repo.appendingPathComponent("target/debug/demo"))
        try write("obj", to: repo.appendingPathComponent("target/release/demo"))
        try commitAll(repo)

        // 缺 Cargo.lock → 保护
        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        #expect(output.candidates.filter { $0.ecosystem == .rust }.count == 2)
        #expect(output.candidates.filter { $0.ecosystem == .rust }.allSatisfy { $0.disposal == .protected })

        // 补 Cargo.lock 并提交 → 可批量
        try write("version = 3\n", to: repo.appendingPathComponent("Cargo.lock"))
        try commitAll(repo)
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let rustCandidates = output.candidates.filter { $0.ecosystem == .rust }
        #expect(rustCandidates.allSatisfy { $0.disposal == .batchable })
        #expect(rustCandidates.first?.recoveryCommand?.command == "cargo build --locked")

        // cargo 活跃 → 保护
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(processNames: ["cargo"], root: root))
        #expect(output.candidates.filter { $0.ecosystem == .rust }.allSatisfy { $0.disposal == .protected })
    }

    // MARK: Homebrew

    @Test func homebrewDownloadsExcludeIncompleteLocksAndRecentFiles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("HomebrewDownloads")
        let old = downloads.appendingPathComponent("wget-1.24.tar.gz")
        try write("archive", to: old)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 24 * 3600)], ofItemAtPath: old.path)
        try write("partial", to: downloads.appendingPathComponent("curl-8.0.tar.gz.incomplete"))
        try write("lock", to: downloads.appendingPathComponent("brew.lock"))
        try write("recent", to: downloads.appendingPathComponent("recent-1.0.tar.gz"))

        var output = CleanupRuleEngine().evaluate(roots: [root], context: context(root: root))
        let brewCandidates = output.candidates.filter { $0.ecosystem == .homebrew }
        #expect(brewCandidates.count == 1)
        #expect(brewCandidates.first.map { norm($0.url) } == norm(old))
        #expect(brewCandidates.first?.disposal == .reviewRequired)
        #expect(brewCandidates.first?.rebuildCost == .mayNeedNetwork)

        // brew 活跃 → 保护
        output = CleanupRuleEngine().evaluate(roots: [root], context: context(processNames: ["brew"], root: root))
        #expect(output.candidates.first { $0.ecosystem == .homebrew }?.disposal == .protected)
    }

    // MARK: 矩形树图

    @Test func treemapLayoutFillsAreaWithoutOverlap() throws {
        let items = [TreemapLayout.Item(id: "a", value: 6), TreemapLayout.Item(id: "b", value: 3), TreemapLayout.Item(id: "c", value: 1)]
        let rects = TreemapLayout.layout(items, width: 100, height: 100)
        #expect(rects.count == 3)
        let totalArea = rects.reduce(0.0) { $0 + $1.rect.width * $1.rect.height }
        #expect(abs(totalArea - 10000) < 1)
        for (index, first) in rects.enumerated() {
            #expect(first.rect.x >= -0.001 && first.rect.y >= -0.001)
            #expect(first.rect.x + first.rect.width <= 100.001)
            #expect(first.rect.y + first.rect.height <= 100.001)
            for second in rects.dropFirst(index + 1) {
                let overlapX = max(0, min(first.rect.x + first.rect.width, second.rect.x + second.rect.width) - max(first.rect.x, second.rect.x))
                let overlapY = max(0, min(first.rect.y + first.rect.height, second.rect.y + second.rect.height) - max(first.rect.y, second.rect.y))
                #expect(overlapX * overlapY < 0.01)
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: rects.map { ($0.id, $0.rect) })
        let areaA = try #require(byID["a"]).width * (byID["a"]?.height ?? 0)
        let areaB = try #require(byID["b"]).width * (byID["b"]?.height ?? 0)
        #expect(areaA > areaB)
        #expect(TreemapLayout.layout([], width: 100, height: 100).isEmpty)
    }
}
