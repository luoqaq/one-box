import Foundation

// MARK: - 账本模型

public enum LedgerEntryStatus: Codable, Sendable, Equatable {
    case pendingIntent
    case trashed
    case skipped(String)
    case failed(String)
    case restored(String)
    case needsVerification(String)
}

public struct LedgerEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let originalPath: String
    public var trashPath: String?
    public let identity: FileIdentity
    public let ruleID: String
    public let ruleVersion: Int
    public let allocatedBytes: UInt64
    public let reclaimablePrivateBytes: UInt64?
    public var status: LedgerEntryStatus
    public let recoveryCommand: RecoveryCommand?

    public init(id: UUID, originalPath: String, trashPath: String?, identity: FileIdentity,
                ruleID: String, ruleVersion: Int, allocatedBytes: UInt64,
                reclaimablePrivateBytes: UInt64?, status: LedgerEntryStatus,
                recoveryCommand: RecoveryCommand?) {
        self.id = id
        self.originalPath = originalPath
        self.trashPath = trashPath
        self.identity = identity
        self.ruleID = ruleID
        self.ruleVersion = ruleVersion
        self.allocatedBytes = allocatedBytes
        self.reclaimablePrivateBytes = reclaimablePrivateBytes
        self.status = status
        self.recoveryCommand = recoveryCommand
    }
}

public struct LedgerBatch: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let volumePath: String
    /// 同口径实测卷可用空间；未测量为 nil，绝不填估算值。
    public var freeBytesBefore: UInt64?
    public var freeBytesAfter: UInt64?
    public let estimatedAllocatedBytes: UInt64
    public let estimatedReclaimableBytes: UInt64?
    public var entries: [LedgerEntry]

    public init(id: UUID, timestamp: Date, volumePath: String,
                freeBytesBefore: UInt64?, freeBytesAfter: UInt64?,
                estimatedAllocatedBytes: UInt64, estimatedReclaimableBytes: UInt64?,
                entries: [LedgerEntry]) {
        self.id = id
        self.timestamp = timestamp
        self.volumePath = volumePath
        self.freeBytesBefore = freeBytesBefore
        self.freeBytesAfter = freeBytesAfter
        self.estimatedAllocatedBytes = estimatedAllocatedBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.entries = entries
    }
}

// MARK: - 持久化账本

/// 本机 JSON 账本：写前意图先落盘，每条更新原子写回；重启后残留 pendingIntent 标为待核对。
public final class CleanupLedgerStore: @unchecked Sendable {
    public static let defaultURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OneBox/disk-cleanup-ledger.json")

    private let fileURL: URL
    private let lock = NSLock()
    private var batches: [LedgerBatch]

    public init(fileURL: URL = CleanupLedgerStore.defaultURL) {
        self.fileURL = fileURL
        var loaded: [LedgerBatch] = []
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([LedgerBatch].self, from: data) {
            loaded = decoded
        }
        var changed = false
        for batchIndex in loaded.indices {
            for entryIndex in loaded[batchIndex].entries.indices {
                if loaded[batchIndex].entries[entryIndex].status == .pendingIntent {
                    loaded[batchIndex].entries[entryIndex].status = .needsVerification("上次清理在完成前中断，请人工核对")
                    changed = true
                }
            }
        }
        self.batches = loaded
        if changed { persist() }
    }

    public func snapshot() -> [LedgerBatch] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }

    public func append(_ batch: LedgerBatch) {
        lock.lock()
        batches.append(batch)
        persist()
        lock.unlock()
    }

    public func updateBatch(_ batchID: UUID, _ mutate: (inout LedgerBatch) -> Void) {
        lock.lock()
        if let index = batches.firstIndex(where: { $0.id == batchID }) {
            mutate(&batches[index])
            persist()
        }
        lock.unlock()
    }

    public func updateEntry(batchID: UUID, entryID: UUID, _ mutate: (inout LedgerEntry) -> Void) {
        lock.lock()
        if let batchIndex = batches.firstIndex(where: { $0.id == batchID }),
           let entryIndex = batches[batchIndex].entries.firstIndex(where: { $0.id == entryID }) {
            mutate(&batches[batchIndex].entries[entryIndex])
            persist()
        }
        lock.unlock()
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(batches)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // 账本写盘失败不阻断清理流程，但状态仅保留在内存中。
            NSLog("OneBox 清理账本写入失败：\(error.localizedDescription)")
        }
    }
}
