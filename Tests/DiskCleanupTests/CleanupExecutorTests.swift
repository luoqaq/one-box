import Foundation
import Testing
@testable import DiskCleanup
import Darwin

/// 执行器与账本：去重、TOCTOU、真实废纸篓往返、冲突副本、持久化与恢复命令转义。
struct CleanupExecutorTests {
    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("onebox-exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeStore(_ root: URL) -> CleanupLedgerStore {
        CleanupLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
    }

    private func makeCandidate(for url: URL, ruleID: String = "test-rule") -> CleanupCandidate {
        var info = stat()
        lstat(url.path, &info)
        var parentInfo = stat()
        lstat(url.deletingLastPathComponent().path, &parentInfo)
        let entry = DiskScanner.measureFile(at: url)
        return CleanupCandidate(url: url, identity: FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino)),
                                parentIdentity: FileIdentity(device: UInt64(UInt32(bitPattern: parentInfo.st_dev)), inode: UInt64(parentInfo.st_ino)),
                                ruleID: ruleID, ruleVersion: 1, ecosystem: .node,
                                repositoryGroup: nil, worktreeLabel: nil,
                                disposal: .batchable, rebuildCost: .localRebuildable,
                                allocatedBytes: entry?.allocatedBytes ?? UInt64(max(0, info.st_blocks)) * 512,
                                reclaimablePrivateBytes: entry?.privateBytes,
                                sharedOrUnknownBytes: 0, reasons: ["测试候选"], recoveryCommand: nil)
    }

    @Test func overlappingParentAndChildKeepOuterOnly() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let child = parent.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: child.appendingPathComponent("f"))
        let store = makeStore(root)
        let executor = CleanupExecutor(ledger: store)
        let batch = executor.execute(candidates: [makeCandidate(for: child), makeCandidate(for: parent)])
        #expect(batch.entries.count == 2)
        let childEntry = try #require(batch.entries.first { $0.originalPath == child.path })
        let parentEntry = try #require(batch.entries.first { $0.originalPath == parent.path })
        guard case .skipped(let reason) = childEntry.status else {
            Issue.record("子目录应被跳过")
            return
        }
        #expect(reason.contains("重叠"))
        guard case .trashed = parentEntry.status else {
            Issue.record("外层目录应已入废纸篓")
            return
        }
        // 清理：放回原位
        _ = executor.restore(batchID: batch.id, entryID: parentEntry.id)
    }

    @Test func toctouReplacedFileIsSkipped() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("victim")
        try Data("original".utf8).write(to: file)
        let candidate = makeCandidate(for: file)
        // 扫描后文件被替换（身份变化）
        try FileManager.default.removeItem(at: file)
        try Data("replaced".utf8).write(to: file)
        let store = makeStore(root)
        let batch = CleanupExecutor(ledger: store).execute(candidates: [candidate])
        guard case .skipped(let reason) = batch.entries.first?.status else {
            Issue.record("被替换的文件应被跳过")
            return
        }
        #expect(reason.contains("身份"))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func recheckFailureSkipsCandidate() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("busy")
        try Data("x".utf8).write(to: file)
        let store = makeStore(root)
        let executor = CleanupExecutor(ledger: store, recheck: { _ in "工作树出现未提交改动" })
        let batch = executor.execute(candidates: [makeCandidate(for: file)])
        guard case .skipped(let reason) = batch.entries.first?.status else {
            Issue.record("复核失败应跳过")
            return
        }
        #expect(reason.contains("未提交"))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func trashAndRestoreRoundTrip() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("artifact.bin")
        try Data(repeating: 3, count: 2048).write(to: file)
        let store = makeStore(root)
        let executor = CleanupExecutor(ledger: store)
        let batch = executor.execute(candidates: [makeCandidate(for: file)])
        let entry = try #require(batch.entries.first)
        guard case .trashed = entry.status else {
            Issue.record("应已移入废纸篓")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let trashPath = try #require(entry.trashPath)
        #expect(FileManager.default.fileExists(atPath: trashPath))
        #expect(batch.freeBytesBefore != nil)
        #expect(batch.freeBytesAfter != nil)

        let outcome = executor.restore(batchID: batch.id, entryID: entry.id)
        guard case .restored(let restored) = outcome else {
            Issue.record("应放回原位，实际 \(outcome)")
            return
        }
        #expect(restored.path == file.path)
        #expect(FileManager.default.fileExists(atPath: file.path))
        let reloaded = store.snapshot().first?.entries.first
        guard case .restored(let path) = reloaded?.status else {
            Issue.record("账本应记录 restored")
            return
        }
        #expect(path == file.path)
    }

    @Test func restoreConflictOffersCopyThenRestoresAsCopy() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("output.log")
        try Data("v1".utf8).write(to: file)
        let store = makeStore(root)
        let executor = CleanupExecutor(ledger: store)
        let batch = executor.execute(candidates: [makeCandidate(for: file)])
        let entry = try #require(batch.entries.first)
        guard case .trashed = entry.status else {
            Issue.record("应已移入废纸篓")
            return
        }
        // 原位置被同名项目占用
        try Data("v2".utf8).write(to: file)
        let conflict = executor.restore(batchID: batch.id, entryID: entry.id)
        guard case .conflict(let original, let suggested) = conflict else {
            Issue.record("应返回冲突，实际 \(conflict)")
            return
        }
        #expect(original.path == file.path)
        #expect(suggested.lastPathComponent == "output (已恢复).log")
        // 未确认前不移动
        #expect(String(data: try Data(contentsOf: file), encoding: .utf8) == "v2")

        let restored = executor.restore(batchID: batch.id, entryID: entry.id, allowCopyOnConflict: true)
        guard case .restored(let url) = restored else {
            Issue.record("应恢复为副本，实际 \(restored)")
            return
        }
        #expect(url.lastPathComponent == "output (已恢复).log")
        #expect(String(data: try Data(contentsOf: url), encoding: .utf8) == "v1")
        #expect(String(data: try Data(contentsOf: file), encoding: .utf8) == "v2")
    }

    @Test func restoreMissingTrashItemNeedsVerification() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("gone.bin")
        try Data("x".utf8).write(to: file)
        let store = makeStore(root)
        let executor = CleanupExecutor(ledger: store)
        let batch = executor.execute(candidates: [makeCandidate(for: file)])
        let entry = try #require(batch.entries.first)
        let trashPath = try #require(entry.trashPath)
        // 模拟废纸篓被清空
        try FileManager.default.removeItem(atPath: trashPath)
        let outcome = executor.restore(batchID: batch.id, entryID: entry.id)
        #expect(outcome == .trashMissing)
        guard case .needsVerification = store.snapshot().first?.entries.first?.status else {
            Issue.record("缺失后应标为待核对")
            return
        }
    }

    @Test func ledgerPersistsAcrossRestartAndFlagsPendingIntent() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let entry = LedgerEntry(id: UUID(), originalPath: "/tmp/x", trashPath: nil,
                                identity: FileIdentity(device: 1, inode: 2), ruleID: "r", ruleVersion: 1,
                                allocatedBytes: 10, reclaimablePrivateBytes: 8,
                                status: .pendingIntent, recoveryCommand: nil)
        let batch = LedgerBatch(id: UUID(), timestamp: Date(), volumePath: "/",
                                freeBytesBefore: 100, freeBytesAfter: nil,
                                estimatedAllocatedBytes: 10, estimatedReclaimableBytes: 8,
                                entries: [entry])
        store.append(batch)
        // 模拟重启后重新加载
        let reloaded = CleanupLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
        let loaded = try #require(reloaded.snapshot().first)
        #expect(loaded.freeBytesBefore == 100)
        guard case .needsVerification = loaded.entries.first?.status else {
            Issue.record("残留 pendingIntent 应标为待核对")
            return
        }
    }

    @Test func recoveryCommandShellQuoting() throws {
        let command = RecoveryCommand(workingDirectory: "/tmp/a b'c", command: "pnpm install --frozen-lockfile", precondition: "需要联网")
        #expect(command.shellText == "cd '/tmp/a b'\\''c' && pnpm install --frozen-lockfile")
        let plain = RecoveryCommand(workingDirectory: "/tmp/plain", command: "swift build", precondition: "")
        #expect(plain.shellText == "cd '/tmp/plain' && swift build")
    }
}
