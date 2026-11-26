import Foundation

/// 最近录屏记录（MP4 原文件 + 首帧缩略图）。
public struct RecordingRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// 相对存储根目录：recordings/<uuid>.mp4
    public var file: String
    public var thumbnailFile: String?
    public var durationSeconds: Double
    public var width: Int
    public var height: Int
    public var byteCount: Int
    public var hasSystemAudio: Bool
    public var hasMicrophone: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        file: String,
        thumbnailFile: String? = nil,
        durationSeconds: Double,
        width: Int,
        height: Int,
        byteCount: Int,
        hasSystemAudio: Bool,
        hasMicrophone: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.file = file
        self.thumbnailFile = thumbnailFile
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.hasSystemAudio = hasSystemAudio
        self.hasMicrophone = hasMicrophone
        self.createdAt = createdAt
    }
}
