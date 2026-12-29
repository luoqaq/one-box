import Foundation
import CoreGraphics

public enum CaptionGripEdge: CaseIterable {
    case left, right, bottom, top, bottomLeft, bottomRight, topLeft, topRight

    private var leftEdge: Bool { self == .left || self == .topLeft || self == .bottomLeft }
    private var rightEdge: Bool { self == .right || self == .topRight || self == .bottomRight }
    private var bottomEdge: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }
    private var topEdge: Bool { self == .top || self == .topLeft || self == .topRight }

    public func region(in size: CGSize) -> CGRect {
        let border: CGFloat = 7
        let corner: CGFloat = 14
        let width = leftEdge || rightEdge ? (topEdge || bottomEdge ? corner : border) : size.width - 2 * corner
        let height = bottomEdge || topEdge ? (leftEdge || rightEdge ? corner : border) : size.height - 2 * corner
        return CGRect(x: leftEdge ? 0 : rightEdge ? size.width - width : corner,
                      y: bottomEdge ? 0 : topEdge ? size.height - height : corner, width: width, height: height)
    }

    public func resize(_ frame: CGRect, delta: CGPoint, in screen: CGRect) -> CGRect {
        var result = frame
        if leftEdge || rightEdge {
            let limit = leftEdge ? frame.maxX - screen.minX : screen.maxX - frame.minX
            result.size.width = min(limit, floor(screen.width * 0.9), max(360, frame.width + (leftEdge ? -delta.x : delta.x)))
            if leftEdge { result.origin.x = frame.maxX - result.width }
        }
        if topEdge || bottomEdge {
            let limit = bottomEdge ? frame.maxY - screen.minY : screen.maxY - frame.minY
            result.size.height = min(limit, floor(screen.height * 0.8), max(120, frame.height + (bottomEdge ? -delta.y : delta.y)))
            if bottomEdge { result.origin.y = frame.maxY - result.height }
        }
        return result
    }
}

public struct CaptionHistoryReview {
    public private(set) var offset = 0
    public init() {}

    public mutating func scroll(older: Bool, count: Int) {
        offset = min(count, max(0, offset + (older ? 1 : -1)))
    }

    public func selected(from prior: ArraySlice<CaptionSegment>, priority: [CaptionSegment], layout: CaptionViewport) -> [CaptionSegment] {
        let candidates = prior.filter { !layout.compact || !$0.translation.isEmpty }
        var ids = offset == 0 ? Set(priority.prefix(layout.capacity).map(\.id)) : []
        let skip = min(max(0, offset - 1), max(0, candidates.count - 1))
        for item in candidates.reversed().dropFirst(skip) {
            if ids.count == layout.capacity { break }
            ids.insert(item.id)
        }
        return prior.reversed().filter { ids.contains($0.id) }
    }

    public mutating func resume() { offset = 0 }
}

// At minimum height history moves beside the live lines. Scrolling only
// changes the selected history, never the space reserved for current text.
public struct CaptionViewport {
    public let sideWidth: CGFloat
    public let capacity: Int
    public let compact: Bool
    public let rowHeight: CGFloat
    public let gap: CGFloat

    public init(size: CGSize, english: CGFloat, chinese: CGFloat, desired: CGFloat, unread: Int, scrolling: Bool, hasHistory: Bool = false) {
        gap = size.height < 110 ? 1 : 6
        let minimum = english + chinese + (english > 0 ? gap : 0)
        let row: CGFloat = english > 0 ? 48 : 27
        compact = size.height < minimum + row + gap
        rowHeight = compact ? 27 : row
        let budget = size.height - minimum - gap
        if budget < rowHeight && (hasHistory || unread > 0 || scrolling) {
            sideWidth = floor(size.width * 0.40)
            capacity = 1
        } else {
            sideWidth = 0
            let maximum = max(0, Int((budget + 4) / (rowHeight + 4)))
            let natural = Int((size.height - desired - 10) / (rowHeight + 4))
            capacity = min(maximum, max(1, natural, unread))
        }
    }
}

public enum CaptionGeometry {
    public static func restore(_ saved: CGRect?, screens: [CGRect], fallback: CGRect) -> CGRect {
        func area(_ screen: CGRect, _ frame: CGRect) -> CGFloat {
            let overlap = screen.intersection(frame)
            return overlap.isNull ? 0 : overlap.width * overlap.height
        }
        var screen = fallback
        var frame = CGRect(x: fallback.midX - 310, y: fallback.minY + 88, width: 620, height: 128)
        if let saved, saved.size.width > 0, saved.size.height > 0,
           [saved.minX, saved.minY, saved.maxX, saved.maxY].allSatisfy(\.isFinite) {
            if let best = screens.max(by: { area($0, saved) < area($1, saved) }), area(best, saved) > 0 {
                screen = best
                frame = saved
            } else {
                frame.size = saved.size
                frame.origin.x = fallback.midX - min(saved.width, floor(fallback.width * 0.9)) / 2
            }
        }
        let width = min(floor(screen.width * 0.9), max(360, frame.width))
        let height = min(floor(screen.height * 0.8), max(120, frame.height))
        return CGRect(x: min(screen.maxX - width, max(screen.minX, frame.minX)),
                      y: min(screen.maxY - height, max(screen.minY, frame.minY)), width: width, height: height)
    }
}
