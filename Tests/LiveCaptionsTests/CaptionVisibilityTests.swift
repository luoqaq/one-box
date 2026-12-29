import CoreGraphics
import Testing
@testable import LiveCaptions

private func group(_ id: Int, _ text: String = "这是一段完整的中文译文，用来验证阅读计时。") -> CaptionSegment {
    CaptionSegment(id: id, source: "source", translation: text)
}

@Test func visibleLineGeometryCoversPerLinePartialAndViewportClipping() {
    // Three 40pt-high lines stacked from bottom (y=0) to top (y=120).
    let lines = [
        CGRect(x: 0, y: 80, width: 200, height: 40),
        CGRect(x: 0, y: 40, width: 200, height: 40),
        CGRect(x: 0, y: 0, width: 200, height: 40),
    ]
    let full = CGRect(x: 0, y: 0, width: 200, height: 120)
    #expect(CaptionVisibility.visibleLineIndices(lineRects: lines, viewports: [full], occluders: []) == [0, 1, 2])

    // Another window covers only the middle line; the other two remain individually visible.
    let coverMiddle = CGRect(x: 10, y: 45, width: 180, height: 30)
    #expect(CaptionVisibility.visibleLineIndices(lineRects: lines, viewports: [full], occluders: [coverMiddle]) == [0, 2])

    // Only the bottom line is exposed by the viewport: partial line exposure is never a full group.
    let bottomOnly = CGRect(x: 0, y: 0, width: 200, height: 42)
    #expect(CaptionVisibility.visibleLineIndices(lineRects: lines, viewports: [bottomOnly], occluders: []) == [2])
    #expect(!CaptionVisibility.allLinesVisible(lineRects: lines, viewports: [bottomOnly], occluders: []))

    // Half-covered line is excluded under the minimum coverage threshold.
    let halfCover = CGRect(x: 0, y: 0, width: 100, height: 120)
    #expect(CaptionVisibility.visibleLineIndices(lineRects: lines, viewports: [full], occluders: [halfCover]) == [])
}

@Test func quartzWindowBoundsConvertToAppKitScreenCoordinates() {
    let quartz = CGRect(x: 10, y: 100, width: 200, height: 40)
    let appKit = CaptionVisibility.appKitRect(fromQuartz: quartz, primaryHeight: 1440)
    #expect(appKit == CGRect(x: 10, y: 1300, width: 200, height: 40))
}

@Test func occlusionFreezesThenRestoresReadingWithoutCountingHiddenTime() {
    let item = group(1)
    let line = [CGRect(x: 0, y: 0, width: 200, height: 40)]
    let viewport = [CGRect(x: 0, y: 0, width: 200, height: 40)]
    let occluder = [CGRect(x: 0, y: 0, width: 200, height: 40)]
    var tracker = CaptionReadingTracker()

    tracker.update(groupID: 1, translation: item.translation, lineRects: line, viewports: viewport, occluders: [], paused: false, windowVisible: true, at: 0)
    tracker.update(groupID: 1, translation: item.translation, lineRects: line, viewports: viewport, occluders: [], paused: false, windowVisible: true, at: 0.5)
    // Covered by another window: must freeze elapsed and stay at full alpha, not age into gray.
    tracker.update(groupID: 1, translation: item.translation, lineRects: line, viewports: viewport, occluders: occluder, paused: false, windowVisible: true, at: 0.5)
    #expect(!tracker.hasRead(item, at: 10))
    #expect(tracker.alpha(for: 1, at: 10, reduceMotion: false) == 1)

    // Uncovered again: resumes from 0.5s rather than resetting or counting the hidden interval.
    tracker.update(groupID: 1, translation: item.translation, lineRects: line, viewports: viewport, occluders: [], paused: false, windowVisible: true, at: 10)
    #expect(!tracker.hasRead(item, at: 10.6)) // 0.5 + 0.6 = 1.1s
    #expect(tracker.hasRead(item, at: 10.8)) // 0.5 + 0.8 = 1.3s > 1.24s
}

@Test func onlyExposedLastLineNeverMarksLongTranslationReadAndPauseFreezes() {
    let long = group(7, String(repeating: "译文内容", count: 30))
    let lines = [
        CGRect(x: 0, y: 90, width: 200, height: 30),
        CGRect(x: 0, y: 60, width: 200, height: 30),
        CGRect(x: 0, y: 30, width: 200, height: 30),
        CGRect(x: 0, y: 0, width: 200, height: 30),
    ]
    let bottomViewport = [CGRect(x: 0, y: 0, width: 200, height: 31)]
    var tracker = CaptionReadingTracker()
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: bottomViewport, occluders: [], paused: false, windowVisible: true, at: 0)
    #expect(!tracker.hasRead(long, at: 30))

    // Restore whole text and accumulate 0.5s, then pause session for 60s: frozen.
    let fullViewport = [CGRect(x: 0, y: 0, width: 200, height: 120)]
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: false, windowVisible: true, at: 30)
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: false, windowVisible: true, at: 30.5)
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: true, windowVisible: true, at: 30.5)
    #expect(!tracker.hasRead(long, at: 90.0))
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: false, windowVisible: true, at: 100)
    #expect(!tracker.hasRead(long, at: 100.6))
    #expect(tracker.hasRead(long, at: 100.8))

    // Window-level invisibility also blocks reading even with unoccluded line rects.
    tracker.reset()
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: false, windowVisible: false, at: 200)
    #expect(!tracker.hasRead(long, at: 300))
}

@Test func menuBarTooltipMatchesActiveActionInsteadOfRemovedRightClickStop() {
    let pause = CaptionMenuBarPresentation.toolTip(recordingTitle: nil, captionsActive: true, captionsAction: "暂停实时字幕")
    #expect(pause?.contains("暂停实时字幕") == true)
    #expect(pause?.contains("右键可停止") == false)
    let cancel = CaptionMenuBarPresentation.toolTip(recordingTitle: nil, captionsActive: true, captionsAction: "取消启动实时字幕")
    #expect(cancel?.contains("取消启动实时字幕") == true)
    #expect(CaptionMenuBarPresentation.toolTip(recordingTitle: nil, captionsActive: false, captionsAction: "暂停实时字幕") == nil)
    #expect(CaptionMenuBarPresentation.toolTip(recordingTitle: "00:12", captionsActive: true, captionsAction: "暂停实时字幕") == "OneBox 正在录屏，点击停止并保存")
}

@Test func menuBarRefreshNotifiesOnActiveAndActionTransitionsOnly() {
    var refresh = CaptionActivityRefresh()
    let first = refresh.shouldNotify(active: true, action: "取消启动实时字幕")
    let duplicate = refresh.shouldNotify(active: true, action: "取消启动实时字幕")
    #expect(first && !duplicate)
    // Preparing/authorizing -> running changes activeAction while active stays true.
    let actionChanged = refresh.shouldNotify(active: true, action: "暂停实时字幕")
    let actionDuplicate = refresh.shouldNotify(active: true, action: "暂停实时字幕")
    #expect(actionChanged && !actionDuplicate)
    #expect(refreshActiveChange(&refresh))
}


private func refreshActiveChange(_ refresh: inout CaptionActivityRefresh) -> Bool {
    refresh.shouldNotify(active: false, action: "取消启动实时字幕")
}
