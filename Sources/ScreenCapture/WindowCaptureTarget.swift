import Foundation
import CoreGraphics

struct WindowCaptureTarget: Equatable {
    let id: CGWindowID
    let frame: CGRect

    /// WindowServer 按前到后返回窗口。过滤桌面和系统浮层，框选仍可截取这些内容。
    static func onScreen(primaryTop: CGFloat, excludingWindowIDs: [CGWindowID]) -> [Self] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let entries = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        let excluded = Set(excludingWindowIDs)
        return entries.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID, !excluded.contains(id),
                  (entry[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.normalWindow)),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), !frame.isEmpty else { return nil }
            return Self(id: id, frame: appKitFrame(from: frame, primaryTop: primaryTop))
        }
    }

    static func isClick(from start: CGPoint, to end: CGPoint) -> Bool {
        abs(end.x - start.x) <= 4 && abs(end.y - start.y) <= 4
    }

    static func appKitFrame(from quartzFrame: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: quartzFrame.minX, y: primaryTop - quartzFrame.maxY,
               width: quartzFrame.width, height: quartzFrame.height)
    }
}
