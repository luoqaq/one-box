import Foundation
import Darwin

// MARK: - 放回结果

public enum RestoreOutcome: Sendable, Equatable {
    case restored(URL)
    /// 原位置已有同名项目，需用户确认后恢复为副本。
    case conflict(original: URL, suggestedCopy: URL)
    case trashMissing
    case identityMismatch
    case parentUnavailable(String)
    case failed(String)
}

// MARK: - 安全废纸篓执行器

/// 只接受扫描产出的不可变候选；逐项 TOCTOU 复核后移入废纸篓并写账本。
public struct CleanupExecutor: Sendable {
    public let ledger: CleanupLedgerStore
    /// 保护边界复核：返回非 nil 表示跳过原因（如工作树突然变脏）。
    public let recheck: @Sendable (CleanupCandidate) -> String?

    public init(ledger: CleanupLedgerStore, recheck: @escaping @Sendable (CleanupCandidate) -> String? = { _ in nil }) {
        self.ledger = ledger
        self.recheck = recheck
    }

    private static func identity(of info: stat) -> FileIdentity {
        FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
    }

    /// 父子目录同时入选时保留外层，内层记为跳过。
    public static func deduplicate(_ candidates: [CleanupCandidate]) -> (kept: [CleanupCandidate], skipped: [(CleanupCandidate, String)]) {
        let sorted = candidates.sorted { $0.url.path.count < $1.url.path.count }
        var kept: [CleanupCandidate] = []
        var skipped: [(CleanupCandidate, String)] = []
        for candidate in sorted {
            if let outer = kept.first(where: { candidate.url.path.hasPrefix($0.url.path + "/") }) {
                skipped.append((candidate, "与已选中的外层目录重叠：\(outer.url.path)"))
            } else {
                kept.append(candidate)
            }
        }
        return (kept, skipped)
    }

    @discardableResult
    public func execute(candidates: [CleanupCandidate]) -> LedgerBatch {
        let (kept, skipped) = Self.deduplicate(candidates)
        let volume = kept.first.flatMap { VolumeInfo.read(for: $0.url) }
        var entries: [UUID: LedgerEntry] = [:]
        var orderedIDs: [UUID] = []
        for (candidate, reason) in skipped {
            let entry = LedgerEntry(id: candidate.id, originalPath: candidate.url.path, trashPath: nil,
                                    identity: candidate.identity, ruleID: candidate.ruleID, ruleVersion: candidate.ruleVersion,
                                    allocatedBytes: candidate.allocatedBytes, reclaimablePrivateBytes: candidate.reclaimablePrivateBytes,
                                    status: .skipped(reason), recoveryCommand: candidate.recoveryCommand)
            entries[entry.id] = entry
            orderedIDs.append(entry.id)
        }
        for candidate in kept {
            let entry = LedgerEntry(id: candidate.id, originalPath: candidate.url.path, trashPath: nil,
                                    identity: candidate.identity, ruleID: candidate.ruleID, ruleVersion: candidate.ruleVersion,
                                    allocatedBytes: candidate.allocatedBytes, reclaimablePrivateBytes: candidate.reclaimablePrivateBytes,
                                    status: .pendingIntent, recoveryCommand: candidate.recoveryCommand)
            entries[entry.id] = entry
            orderedIDs.append(entry.id)
        }
        let batch = LedgerBatch(id: UUID(), timestamp: Date(),
                                volumePath: volume?.url.path ?? "/",
                                freeBytesBefore: volume?.availableBytes, freeBytesAfter: nil,
                                estimatedAllocatedBytes: kept.reduce(0) { $0 &+ $1.allocatedBytes },
                                estimatedReclaimableBytes: kept.reduce(0) { $0 &+ ($1.reclaimablePrivateBytes ?? 0) },
                                entries: orderedIDs.compactMap { entries[$0] })
        // Write-ahead：全部意图先落盘，再逐项执行并原子更新。
        ledger.append(batch)

        for candidate in kept {
            let entryID = candidate.id
            func mark(_ status: LedgerEntryStatus, trashPath: String? = nil) {
                ledger.updateEntry(batchID: batch.id, entryID: entryID) { entry in
                    entry.status = status
                    if let trashPath { entry.trashPath = trashPath }
                }
            }
            // TOCTOU 复核：身份、父目录、符号链接、保护边界。
            var info = stat()
            guard lstat(candidate.url.path, &info) == 0 else {
                mark(.skipped("路径已不存在"))
                continue
            }
            guard (info.st_mode & mode_t(S_IFMT)) != mode_t(S_IFLNK) else {
                mark(.skipped("路径已变为符号链接"))
                continue
            }
            guard Self.identity(of: info) == candidate.identity else {
                mark(.skipped("文件身份已变化（可能被替换）"))
                continue
            }
            if let parentIdentity = candidate.parentIdentity {
                var parentInfo = stat()
                guard lstat(candidate.url.deletingLastPathComponent().path, &parentInfo) == 0,
                      Self.identity(of: parentInfo) == parentIdentity else {
                    mark(.skipped("父目录身份已变化"))
                    continue
                }
            }
            if let reason = recheck(candidate) {
                mark(.skipped(reason))
                continue
            }
            do {
                var resulting: NSURL?
                try FileManager.default.trashItem(at: candidate.url, resultingItemURL: &resulting)
                mark(.trashed, trashPath: resulting?.path)
            } catch {
                mark(.failed(error.localizedDescription))
            }
        }
        let after = VolumeInfo.read(for: URL(fileURLWithPath: batch.volumePath))
        ledger.updateBatch(batch.id) { $0.freeBytesAfter = after?.availableBytes }
        return ledger.snapshot().first { $0.id == batch.id } ?? batch
    }

    // MARK: 放回

    /// 原子无覆盖移动；冲突时返回建议副本名，由 UI 二次确认。
    public func restore(batchID: UUID, entryID: UUID, allowCopyOnConflict: Bool = false) -> RestoreOutcome {
        guard let batch = ledger.snapshot().first(where: { $0.id == batchID }),
              let entry = batch.entries.first(where: { $0.id == entryID }) else {
            return .failed("账本条目不存在")
        }
        guard case .trashed = entry.status, let trashPath = entry.trashPath else {
            return .failed("该条目不在废纸篓中")
        }
        var info = stat()
        guard lstat(trashPath, &info) == 0 else {
            ledger.updateEntry(batchID: batchID, entryID: entryID) {
                $0.status = .needsVerification("废纸篓项已缺失，请人工核对")
            }
            return .trashMissing
        }
        guard Self.identity(of: info) == entry.identity else {
            ledger.updateEntry(batchID: batchID, entryID: entryID) {
                $0.status = .needsVerification("废纸篓项身份不匹配，请人工核对")
            }
            return .identityMismatch
        }
        let original = URL(fileURLWithPath: entry.originalPath)
        let parent = original.deletingLastPathComponent()
        var parentInfo = stat()
        guard lstat(parent.path, &parentInfo) == 0,
              (parentInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              FileManager.default.isWritableFile(atPath: parent.path) else {
            return .parentUnavailable(parent.path)
        }
        let destination: URL
        if FileManager.default.fileExists(atPath: original.path) || lstat(original.path, &info) == 0 {
            let suggested = Self.suggestedCopyURL(for: original)
            guard allowCopyOnConflict else { return .conflict(original: original, suggestedCopy: suggested) }
            destination = suggested
        } else {
            destination = original
        }
        let result = renameatx_np(AT_FDCWD, trashPath, AT_FDCWD, destination.path, UInt32(RENAME_EXCL))
        if result == 0 {
            ledger.updateEntry(batchID: batchID, entryID: entryID) { $0.status = .restored(destination.path) }
            return .restored(destination)
        }
        if errno == EEXIST {
            return .conflict(original: original, suggestedCopy: Self.suggestedCopyURL(for: original))
        }
        return .failed(String(cString: strerror(errno)))
    }

    /// 「原名 (已恢复)」；仍冲突时追加序号。
    public static func suggestedCopyURL(for original: URL) -> URL {
        let parent = original.deletingLastPathComponent()
        let ext = original.pathExtension
        let base = ext.isEmpty ? original.lastPathComponent : String(original.lastPathComponent.dropLast(ext.count + 1))
        func name(_ suffix: String) -> String {
            ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
        }
        var candidate = parent.appendingPathComponent(name("(已恢复)"))
        var index = 2
        var probe = stat()
        while FileManager.default.fileExists(atPath: candidate.path) || lstat(candidate.path, &probe) == 0 {
            candidate = parent.appendingPathComponent(name("(已恢复 \(index))"))
            index += 1
        }
        return candidate
    }
}
