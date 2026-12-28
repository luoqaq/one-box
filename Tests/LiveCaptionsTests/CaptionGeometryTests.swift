import Foundation
import CoreGraphics
import Testing
@testable import LiveCaptions

struct CaptionGeometryTests {
    private let screen = CGRect(x: -1200, y: 100, width: 1200, height: 800)
    private let frame = CGRect(x: -1000, y: 300, width: 600, height: 300)

    @Test(arguments: CaptionGripEdge.allCases)
    func hitsAndAnchors(_ edge: CaptionGripEdge) {
        let hit = edge.region(in: frame.size)
        let point = CGPoint(x: hit.midX, y: hit.midY)
        #expect(CaptionGripEdge.allCases.filter { $0.region(in: frame.size).contains(point) } == [edge])
        let left = hit.minX == 0, right = hit.maxX == frame.width
        let bottom = hit.minY == 0, top = hit.maxY == frame.height
        for amount: CGFloat in [-5000, 30, 5000] {
            let delta = CGPoint(x: left ? -amount : amount, y: bottom ? -amount : amount)
            let resized = edge.resize(frame, delta: delta, in: screen)
            #expect(screen.contains(resized))
            #expect((360...1080).contains(resized.width) && (120...640).contains(resized.height))
            #expect((left || frame.minX == resized.minX) && (right || frame.maxX == resized.maxX))
            #expect((bottom || frame.minY == resized.minY) && (top || frame.maxY == resized.maxY))
            if amount == 30 {
                #expect(resized.width == (left || right ? 630 : 600))
                #expect(resized.height == (top || bottom ? 330 : 300))
            }
        }
    }

    @Test func liveBilingualViewportSurvivesHistoryReview() {
        var review = CaptionHistoryReview()
        for (older, expected) in [(false, 0), (true, 1), (true, 2), (false, 1), (false, 0)] {
            review.scroll(older: older, count: 4)
            #expect(review.offset == expected)
            let scrolling = review.offset > 0
            let tiny = CaptionViewport(size: CGSize(width: 328, height: 77), english: 33, chinese: 43,
                                       desired: 248, unread: 4, scrolling: scrolling)
            #expect(tiny.sideWidth > 0 && tiny.capacity == 1)
            #expect(328 - tiny.sideWidth > 180)
            let regular = CaptionViewport(size: CGSize(width: 588, height: 85), english: 21, chinese: 29,
                                          desired: 112, unread: 4, scrolling: scrolling)
            #expect(regular.capacity == 1 && regular.sideWidth == 0)
            #expect(85 - regular.rowHeight - 2 * regular.gap >= 21 + 29)
        }
        review.scroll(older: true, count: 4)
        review.resume()
        #expect(review.offset == 0)
        let back = CaptionViewport(size: CGSize(width: 328, height: 77), english: 33, chinese: 43,
                                   desired: 248, unread: 0, scrolling: false)
        #expect(back.capacity == 0 && back.sideWidth == 0)
    }

    @Test func lateHistoryDoesNotChangeLiveWidth() {
        let widths = [0, 1, 4, 0].map { unread in
            CaptionViewport(size: CGSize(width: 328, height: 77), english: 33, chinese: 43,
                            desired: 248, unread: unread, scrolling: false, hasHistory: true).sideWidth
        }
        #expect(Set(widths) == [131])
    }

    @Test func restoration() {
        let main = CGRect(x: 0, y: 0, width: 1000, height: 600)
        for bad in [CGRect.zero, CGRect(x: CGFloat.nan, y: 0, width: 1, height: 10),
                    CGRect(x: 0, y: 0, width: -100, height: 200), NSRectFromString("broken")] {
            #expect(CaptionGeometry.restore(bad, screens: [main], fallback: main) == CGRect(x: 190, y: 88, width: 620, height: 128))
        }
        let saved = NSRectFromString(NSStringFromRect(frame))
        #expect(CaptionGeometry.restore(saved, screens: [main, screen], fallback: main) == frame)
        #expect(main.contains(CaptionGeometry.restore(saved, screens: [main], fallback: main)))
        let huge = CGRect(x: -1000, y: 350, width: 1300, height: 950)
        let limited = CaptionGeometry.restore(huge, screens: [main, screen], fallback: main)
        #expect(screen.contains(limited) && limited.size == CGSize(width: 1080, height: 640))
    }
}
