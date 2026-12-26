import Foundation
import Testing
@testable import CaptureStore

/// RecordingStore 测试：入库、查询、删除、保留清理与文件同步。
final class RecordingStoreTests {
    private let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ob-rec-tests-\(UUID().uuidString)", isDirectory: true)

    deinit {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() throws -> (RecordingStore, URL) {
        return (try RecordingStore(directory: dir), dir)
    }

    /// 写入一个占位 MP4 临时文件（内容非真实视频：首帧缩略图生成会失败并降级为 nil，不阻塞入库）。
    private func makeTempMP4(bytes: Int = 2048) throws -> URL {
        let url = dir.appendingPathComponent("ob-rec-tmp-\(UUID().uuidString).mp4")
        try Data(repeating: 0x42, count: bytes).write(to: url)
        return url
    }

    private func insert(
        _ store: RecordingStore,
        duration: Double = 12,
        system: Bool = false,
        mic: Bool = false
    ) async throws -> RecordingRecord {
        try await store.insert(
            tempFile: try makeTempMP4(),
            durationSeconds: duration,
            width: 1280,
            height: 720,
            hasSystemAudio: system,
            hasMicrophone: mic
        )
    }

    @Test("入库：临时文件原子移入正式目录并可查询")
    func insertAndList() async throws {
        let (store, _) = try makeStore()
        let temp = try makeTempMP4()
        let record = try await store.insert(
            tempFile: temp,
            durationSeconds: 14.5,
            width: 1280,
            height: 720,
            hasSystemAudio: true,
            hasMicrophone: false
        )

        #expect(!FileManager.default.fileExists(atPath: temp.path))
        #expect(record.byteCount == 2048)
        #expect(record.durationSeconds == 14.5)
        #expect(record.hasSystemAudio)
        #expect(!record.hasMicrophone)
        #expect(record.file.hasPrefix("recordings/"))

        let url = await store.fileURL(of: record)
        #expect(FileManager.default.fileExists(atPath: url.path))

        let list = await store.records()
        #expect(list.count == 1)
        #expect(list.first?.id == record.id)
        #expect(list.first?.hasSystemAudio == true)
    }

    @Test("列表按时间倒序，支持按文件名搜索")
    func listOrderAndSearch() async throws {
        let (store, _) = try makeStore()
        let a = try await insert(store)
        try await Task.sleep(nanoseconds: 50_000_000)
        let b = try await insert(store)
        let list = await store.records()
        #expect(list.map(\.id) == [b.id, a.id])

        let fragment = String(b.file.suffix(8))
        let searched = await store.records(search: fragment)
        #expect(searched.count == 1)
        #expect(searched.first?.id == b.id)
    }

    @Test("删除记录同步删除 MP4 与缩略图文件")
    func deleteRemovesFiles() async throws {
        let (store, _) = try makeStore()
        let record = try await insert(store)
        let url = await store.fileURL(of: record)
        let thumbURL = await store.thumbnailURL(of: record)
        try await store.delete(id: record.id)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        if let thumbURL {
            #expect(!FileManager.default.fileExists(atPath: thumbURL.path))
        }
        let count = await store.count()
        #expect(count == 0)
    }

    @Test("clear 清空全部记录与文件")
    func clearAll() async throws {
        let (store, _) = try makeStore()
        let first = try await insert(store)
        _ = try await insert(store)
        let url = await store.fileURL(of: first)
        try await store.clear()
        let count = await store.count()
        #expect(count == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("保留策略：超出数量上限清理最早记录")
    func retentionByCount() async throws {
        let (store, _) = try makeStore()
        for _ in 0..<5 {
            _ = try await insert(store)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let removed = try await store.enforceRetention(limit: 2, days: 3650)
        #expect(removed == 3)
        let count = await store.count()
        #expect(count == 2)
    }

    @Test("保留策略：超期记录被清理")
    func retentionByDays() async throws {
        let (store, _) = try makeStore()
        _ = try await insert(store)
        // days = 0 → cutoff 为当前时间，已有记录全部过期
        let removed = try await store.enforceRetention(limit: 30, days: 0)
        #expect(removed == 1)
        let count = await store.count()
        #expect(count == 0)
    }

    @Test("入库文件不可读时抛错")
    func insertMissingFile() async throws {
        let (store, _) = try makeStore()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("ob-rec-missing-\(UUID().uuidString).mp4")
        await #expect(throws: (any Error).self) {
            _ = try await store.insert(
                tempFile: missing,
                durationSeconds: 1,
                width: 100,
                height: 100,
                hasSystemAudio: false,
                hasMicrophone: false
            )
        }
    }

    @Test("统计占用包含 sqlite 与视频文件")
    func totalBytes() async throws {
        let (store, _) = try makeStore()
        _ = try await insert(store)
        let total = await store.totalBytes()
        #expect(total > 2048)
    }
}
