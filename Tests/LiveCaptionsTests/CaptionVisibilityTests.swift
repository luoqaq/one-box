import CoreGraphics
import Testing
@testable import LiveCaptions

private func group(_ id: Int, _ text: String = "这是一段完整的中文译文，用来验证阅读计时。") -> CaptionSegment {
    CaptionSegment(id: id, source: "source", translation: text)
}

@Test func lateCoverMustNotCreditUnobservedTimeOrReleaseTheSlot() {
    let item = group(8), rect = CGRect(x: 0, y: 0, width: 200, height: 24)
    var tracker = CaptionReadingTracker()
    func sample(_ time: Double, covered: Bool) {
        tracker.update(groupID: item.id, translation: item.translation, lineRects: [rect], viewports: [rect],
                       occluders: covered ? [rect] : [], paused: false, windowVisible: true, at: time)
    }
    sample(0, covered: false)
    sample(1.1, covered: false)
    #expect(!tracker.hasRead(item, at: 1.35))
    sample(1.36, covered: true)
    #expect(!tracker.hasRead(item, at: 30) && tracker.needsExposure(item, at: 30))
    sample(31, covered: false)
    sample(31.1, covered: false)
    #expect(!tracker.hasRead(item, at: 31.1))
    sample(31.2, covered: false)
    #expect(tracker.hasRead(item, at: 31.2))
}

@Test func defaultHistoryAdvancesAfterVisibleTurnsWithoutMarkingClippedTextRead() {
    let prior = [group(1, String(repeating: "甲", count: 80)), group(2, String(repeating: "乙", count: 90))][...]
    let layout = CaptionViewport(size: CGSize(width: 620 - 32, height: 128 - 43), english: 21,
                                 chinese: 29, desired: 110, unread: 2, scrolling: false, hasHistory: true)
    #expect(layout.capacity == 1)
    var tracker = CaptionReadingTracker(), review = CaptionHistoryReview()
    let bottom = CGRect(x: 0, y: 0, width: 520, height: 22)
    let lines = [bottom.offsetBy(dx: 0, dy: 25), bottom]
    func observe(_ index: Int, _ time: Double, covered: Bool = false, full: Bool = false) {
        let item = prior[index]
        tracker.update(groupID: item.id, translation: item.translation, lineRects: lines,
                       viewports: [full ? bottom.union(lines[0]) : bottom], occluders: covered ? [bottom] : [],
                       paused: false, windowVisible: true, at: time)
    }
    func current(_ time: Double) -> Int? {
        let priority = prior.filter { tracker.needsExposure($0, at: time) }
        return review.selected(from: prior, priority: priority, layout: layout).first?.id
    }
    observe(0, 0)
    observe(0, 0.5)
    observe(0, 0.5, covered: true)
    #expect(current(10) == 1)
    observe(0, 10)
    #expect(current(10.7) == 1)
    observe(0, 10.8)
    #expect(current(10.8) == 2)
    #expect(!tracker.hasRead(prior[0], at: 10.8))
    tracker.hide(groupID: 1, at: 10.8)
    observe(1, 10.8)
    #expect(tracker.alpha(for: 2, at: 12, reduceMotion: false) == 1)
    observe(1, 12.1)
    #expect(!tracker.needsExposure(prior[1], at: 12.1))
    review.scroll(older: true, count: 2)
    review.scroll(older: true, count: 2)
    #expect(current(13) == 1)
    observe(0, 13, full: true)
    #expect(!tracker.hasRead(prior[0], at: 14))
    observe(0, 14.3, full: true)
    #expect(tracker.hasRead(prior[0], at: 14.3))
    review.resume()
    #expect(current(15) == 2 && !tracker.hasRead(prior[1], at: 15))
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
    tracker.update(groupID: 1, translation: item.translation, lineRects: line, viewports: viewport, occluders: [], paused: false, windowVisible: true, at: 10.8)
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
    tracker.update(groupID: 7, translation: long.translation, lineRects: lines, viewports: fullViewport, occluders: [], paused: false, windowVisible: true, at: 100.8)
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
