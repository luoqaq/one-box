import Foundation

public enum CaptionVisibility {
    /// `viewports` are nested clipping containers; `occluders` are windows above the panel in screen coordinates.
    public static func visibleLineIndices(lineRects: [CGRect], viewports: [CGRect], occluders: [CGRect], minimumCoverage: CGFloat = 0.98) -> Set<Int> {
        guard let first = viewports.first else { return [] }
        let viewport = viewports.dropFirst().reduce(first) { $0.intersection($1) }
        guard !viewport.isNull, viewport.width > 0, viewport.height > 0 else { return [] }
        var result = Set<Int>()
        for (index, rawLine) in lineRects.enumerated() {
            let line = rawLine.standardized
            let area = line.width * line.height
            guard area > 0 else { continue }
            let pieces = subtract(rect: line.intersection(viewport), by: occluders)
            let visibleArea = pieces.reduce(0) { $0 + max(0, $1.width) * max(0, $1.height) }
            if visibleArea / area >= minimumCoverage { result.insert(index) }
        }
        return result
    }

    public static func allLinesVisible(lineRects: [CGRect], viewports: [CGRect], occluders: [CGRect]) -> Bool {
        !lineRects.isEmpty && visibleLineIndices(lineRects: lineRects, viewports: viewports, occluders: occluders).count == lineRects.count
    }

    public static func appKitRect(fromQuartz rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func subtract(rect: CGRect, by occluders: [CGRect]) -> [CGRect] {
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { return [] }
        var pieces = [rect]
        for occluderRaw in occluders {
            let occluder = occluderRaw.standardized
            guard occluder.width > 0, occluder.height > 0 else { continue }
            var next: [CGRect] = []
            for piece in pieces {
                let overlap = piece.intersection(occluder)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { next.append(piece); continue }
                if overlap.minY > piece.minY {
                    next.append(CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: overlap.minY - piece.minY))
                }
                if overlap.maxY < piece.maxY {
                    next.append(CGRect(x: piece.minX, y: overlap.maxY, width: piece.width, height: piece.maxY - overlap.maxY))
                }
                if overlap.minX > piece.minX {
                    next.append(CGRect(x: piece.minX, y: overlap.minY, width: overlap.minX - piece.minX, height: overlap.height))
                }
                if overlap.maxX < piece.maxX {
                    next.append(CGRect(x: overlap.maxX, y: overlap.minY, width: piece.maxX - overlap.maxX, height: overlap.height))
                }
            }
            pieces = next
            if pieces.isEmpty { break }
        }
        return pieces
    }
}

/// A visible line earns a turn in the history slot. Only full visibility earns reading time.
public struct CaptionReadingTracker {
    // Never project visibility past the last sample. A cover detected on the next
    // poll invalidates the entire interval since the preceding visible frame.
    private var confirmed: [Int: TimeInterval] = [:]
    private var exposure: [Int: CaptionHighlight] = [:]
    private var highlights: [Int: CaptionHighlight] = [:]
    public init() {}

    public mutating func retain(_ groups: [CaptionSegment]) {
        let ids = Set(groups.map(\.id))
        confirmed = confirmed.filter { ids.contains($0.key) }
        exposure = exposure.filter { ids.contains($0.key) }
        highlights = highlights.filter { ids.contains($0.key) }
    }

    public mutating func hide(groupID: Int, at time: TimeInterval) {
        let end = confirmed[groupID] ?? time
        exposure[groupID]?.hide(at: end)
        highlights[groupID]?.hide(at: end)
    }

    public mutating func update(groupID: Int, translation: String, lineRects: [CGRect], viewports: [CGRect], occluders: [CGRect], paused: Bool, windowVisible: Bool, at time: TimeInterval) {
        guard windowVisible, !paused, !translation.isEmpty else { hide(groupID: groupID, at: time); return }
        let lines = CaptionVisibility.visibleLineIndices(lineRects: lineRects, viewports: viewports, occluders: occluders)
        guard !lines.isEmpty else { hide(groupID: groupID, at: time); return }
        exposure[groupID, default: CaptionHighlight()].show(translation, at: time)
        if lines.count == lineRects.count { highlights[groupID, default: CaptionHighlight()].show(translation, at: time) }
        else { highlights[groupID]?.hide(at: confirmed[groupID] ?? time) }
        confirmed[groupID] = time
    }

    public func needsExposure(_ group: CaptionSegment, at time: TimeInterval) -> Bool {
        (exposure[group.id] ?? CaptionHighlight()).needsReading(group.translation, at: confirmed[group.id] ?? time)
    }

    public func hasRead(_ group: CaptionSegment, at now: TimeInterval) -> Bool {
        !(highlights[group.id] ?? CaptionHighlight()).needsReading(group.translation, at: confirmed[group.id] ?? now)
    }

    public func alpha(for groupID: Int, at now: TimeInterval, reduceMotion: Bool) -> Double {
        guard let clock = exposure[groupID] else { return 0.38 }
        let sampled = clock.alpha(at: confirmed[groupID] ?? now, reduceMotion: reduceMotion)
        return sampled == 1 ? 1 : clock.alpha(at: now, reduceMotion: reduceMotion)
    }

    public mutating func reset() { highlights.removeAll(); exposure.removeAll(); confirmed.removeAll() }
}
