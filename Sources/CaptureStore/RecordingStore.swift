import Foundation
import AVFoundation
import CoreGraphics

/// 最近录屏存储：recordings/<uuid>.mp4 + recording-thumbnails/<uuid>.png + recordings.sqlite。
/// 与截图存储同根目录、独立表与文件，互不影响。
public actor RecordingStore {
    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("OneBox", isDirectory: true)
    }

    private let root: URL
    private let db: SQLiteDatabase

    public init(directory: URL? = nil) throws {        let root = directory ?? Self.defaultDirectory()
        self.root = root
        try FileManager.default.createDirectory(at: root.appendingPathComponent("recordings", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("recording-thumbnails", isDirectory: true), withIntermediateDirectories: true)
        self.db = try SQLiteDatabase(path: root.appendingPathComponent("recordings.sqlite").path)
        try db.execute("""
        CREATE TABLE IF NOT EXISTS recording_records(
            id TEXT PRIMARY KEY,
            file TEXT NOT NULL,
            thumbnail_file TEXT,
            duration_seconds REAL NOT NULL,
            width INTEGER NOT NULL,
            height INTEGER NOT NULL,
            byte_count INTEGER NOT NULL,
            has_system_audio INTEGER NOT NULL,
            has_microphone INTEGER NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_rec_created ON recording_records(created_at DESC);
        """)
    }

    /// 入库：临时 MP4 原子移入正式目录 + 生成首帧缩略图（失败不阻塞入库）。
    @discardableResult
    public func insert(
        tempFile: URL,
        durationSeconds: Double,
        width: Int,
        height: Int,
        hasSystemAudio: Bool,
        hasMicrophone: Bool
    ) async throws -> RecordingRecord {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: tempFile.path) else {
            throw NSError(domain: "OneBox.RecordingStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "录制临时文件不可读"])
        }
        let byteCount = (try? tempFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let uuid = UUID().uuidString
        let rel = "recordings/\(uuid).mp4"
        let dest = root.appendingPathComponent(rel)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tempFile, to: dest)

        var thumbRel: String?
        if let thumb = await Self.firstFrameThumbnail(of: dest, maxPixel: 320) {
            let rel2 = "recording-thumbnails/\(uuid).png"
            if let _ = try? CaptureStore.atomicWrite(data: thumb, to: root.appendingPathComponent(rel2)) {
                thumbRel = rel2
            }
        }

        let record = RecordingRecord(
            file: rel,
            thumbnailFile: thumbRel,
            durationSeconds: durationSeconds,
            width: width,
            height: height,
            byteCount: byteCount,
            hasSystemAudio: hasSystemAudio,
            hasMicrophone: hasMicrophone
        )
        try db.run("""
        INSERT OR IGNORE INTO recording_records
        (id, file, thumbnail_file, duration_seconds, width, height, byte_count, has_system_audio, has_microphone, created_at)
        VALUES (?,?,?,?,?,?,?,?,?,?);
        """, bind: { s in
            s.bindText(1, record.id.uuidString)
            s.bindText(2, record.file)
            s.bindText(3, record.thumbnailFile)
            s.bindDouble(4, record.durationSeconds)
            s.bindInt(5, Int64(record.width))
            s.bindInt(6, Int64(record.height))
            s.bindInt(7, Int64(record.byteCount))
            s.bindInt(8, record.hasSystemAudio ? 1 : 0)
            s.bindInt(9, record.hasMicrophone ? 1 : 0)
            s.bindDouble(10, record.createdAt.timeIntervalSince1970)
        })
        return record
    }

    public func records(search: String = "", limit: Int = 30) -> [RecordingRecord] {
        var sql = "SELECT * FROM recording_records"
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            sql += " WHERE file LIKE '%\(q.replacingOccurrences(of: "'", with: "''"))%'"
        }
        sql += " ORDER BY created_at DESC LIMIT \(max(1, limit));"
        var results: [RecordingRecord] = []
        try? db.run(sql, row: { s in results.append(Self.parse(s)) })
        return results
    }

    public func record(id: UUID) -> RecordingRecord? {
        var result: RecordingRecord?
        try? db.run("SELECT * FROM recording_records WHERE id = ? LIMIT 1;", bind: { s in
            s.bindText(1, id.uuidString)
        }, row: { s in
            if result == nil { result = Self.parse(s) }
        })
        return result
    }

    public func delete(id: UUID) throws {
        if let r = record(id: id) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(r.file))
            if let t = r.thumbnailFile {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(t))
            }
        }
        try db.run("DELETE FROM recording_records WHERE id = ?;", bind: { s in
            s.bindText(1, id.uuidString)
        })
    }

    public func clear() throws {
        var files: [String] = []
        try db.run("SELECT file, thumbnail_file FROM recording_records;", row: { s in
            files.append(s.text(0) ?? "")
            if let t = s.text(1) { files.append(t) }
        })
        try db.run("DELETE FROM recording_records;")
        for f in files { try? FileManager.default.removeItem(at: root.appendingPathComponent(f)) }
    }

    /// 超数量/超天数清理（默认 30 条或 14 天）。返回删除条数。
    @discardableResult
    public func enforceRetention(limit: Int = 30, days: Int = 14) throws -> Int {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        var removed: [RecordingRecord] = []
        try db.run("SELECT * FROM recording_records WHERE created_at < ?;", bind: { s in
            s.bindDouble(1, cutoff)
        }, row: { s in removed.append(Self.parse(s)) })

        let total = count()
        if total > limit {
            try db.run("SELECT * FROM recording_records ORDER BY created_at ASC LIMIT \(total - limit);", row: { s in
                removed.append(Self.parse(s))
            })
        }
        var deleted = 0
        for r in removed {
            // 同一记录可能同时命中天数与条数两条规则，去重删除。
            guard record(id: r.id) != nil else { continue }
            try delete(id: r.id)
            deleted += 1
        }
        return deleted
    }

    public func count() -> Int {
        var n = 0
        try? db.run("SELECT COUNT(*) FROM recording_records;", row: { s in n = Int(s.int(0)) })
        return n
    }

    public func totalBytes() -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        for name in ["recordings.sqlite", "recordings.sqlite-wal", "recordings.sqlite-shm"] {
            let url = root.appendingPathComponent(name)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64 {
                total += size
            }
        }
        for dir in ["recordings", "recording-thumbnails"] {
            let url = root.appendingPathComponent(dir, isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
                for f in files {
                    if let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                        total += Int64(size)
                    }
                }
            }
        }
        return total
    }

    public func fileURL(of record: RecordingRecord) -> URL {
        root.appendingPathComponent(record.file)
    }

    /// 同步解析记录文件 URL（纯路径拼接，供 UI 即时展示与拖出；不校验存在性）。
    public nonisolated func fileURLSync(of record: RecordingRecord) -> URL {
        root.appendingPathComponent(record.file)
    }

    public func thumbnailURL(of record: RecordingRecord) -> URL? {
        record.thumbnailFile.map { root.appendingPathComponent($0) }
    }

    // MARK: - Private

    private static func parse(_ s: SQLiteDatabase.Statement) -> RecordingRecord {
        RecordingRecord(
            id: UUID(uuidString: s.text(0) ?? "") ?? UUID(),
            file: s.text(1) ?? "",
            thumbnailFile: s.text(2),
            durationSeconds: s.double(3),
            width: Int(s.int(4)),
            height: Int(s.int(5)),
            byteCount: Int(s.int(6)),
            hasSystemAudio: s.int(7) != 0,
            hasMicrophone: s.int(8) != 0,
            createdAt: Date(timeIntervalSince1970: s.double(9))
        )
    }

    /// AVAssetImageGenerator 抽首帧并编码为 PNG；失败返回 nil（不阻塞入库）。
    private static func firstFrameThumbnail(of url: URL, maxPixel: Int) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let frame = try? await generator.image(at: .zero) else { return nil }
        return CaptureStore.thumbnailPNG(from: frame.image, maxPixel: maxPixel)
    }
}
