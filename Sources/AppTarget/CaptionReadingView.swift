import AppKit
import LiveCaptions

// A language gets a fixed top edge and its own viewport. Only overflow scrolls.
@MainActor
private final class ReadingLine: NSView {
    private let field = NSTextField(wrappingLabelWithString: "")
    private var from: CGFloat = 0, target: CGFloat = 0
    private var started: TimeInterval = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        field.isSelectable = false
        addSubview(field)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ text: String, font: NSFont, color: NSColor, animate: Bool, now: TimeInterval) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = ceil(font.pointSize * 0.12)
        paragraph.lineBreakMode = .byWordWrapping
        let hadText = !field.stringValue.isEmpty
        field.preferredMaxLayoutWidth = bounds.width
        field.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph])
        let height = ceil(field.intrinsicContentSize.height)
        // Limit the viewport to whole lines when text overflows.
        if height > bounds.height {
            let line = ceil(font.ascender - font.descender + font.leading) + paragraph.lineSpacing
            let visibleLines = max(1, floor((bounds.height + paragraph.lineSpacing) / line))
            let excess = max(0, bounds.height - visibleLines * line + paragraph.lineSpacing)
            frame.size.height -= excess
            frame.origin.y += excess
        }
        let y = max(0, bounds.height - height)
        let offset = height - field.frame.height
        // Only a genuine extra line moves existing text. Do not restart for every word.
        if offset != 0 || !animate || target != y {
            target = y
            from = animate && hadText && offset > 0 && y == 0 ? max(y - ceil(font.pointSize * 1.45), field.frame.minY - offset) : y
            started = now
        }
        field.setFrameSize(NSSize(width: bounds.width, height: height))
    }

    func step(_ now: TimeInterval) -> Bool {
        let p = min(1, max(0, (now - started) / 0.15))
        field.setFrameOrigin(NSPoint(x: 0, y: target + (from - target) * (1 - p) * (1 - p)))
        return from != target && p < 1
    }

    /// Actual laid-out text line boxes in AppKit screen coordinates (never wider than measured glyph runs).
    func textLineScreenRects() -> [CGRect] {
        guard let window, bounds.width > 0, field.attributedStringValue.length > 0 else { return [] }
        let storage = NSTextStorage(attributedString: field.attributedStringValue)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(1, field.frame.width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let localTop = NSPoint(x: 0, y: field.isFlipped ? field.bounds.minY : field.bounds.maxY)
        let topInScreen = window.convertToScreen(NSRect(origin: field.convert(localTop, to: nil), size: .zero)).origin
        var rects = [CGRect]()
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, usedRect, _, _, _ in
            guard usedRect.width > 0, usedRect.height > 0 else { return }
            rects.append(CGRect(x: topInScreen.x + usedRect.minX, y: topInScreen.y - usedRect.maxY, width: usedRect.width, height: usedRect.height))
        }
        return rects
    }
}

@MainActor
private final class PastGroup: NSView {
    let english = ReadingLine(), chinese = ReadingLine()
    private let earlier = NSTextField(labelWithString: "")
    var groupID = 0
    var restingY: CGFloat = 0
    var shift: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(english)
        addSubview(chinese)
        earlier.font = .systemFont(ofSize: 11, weight: .medium)
        earlier.textColor = .secondaryLabelColor
        addSubview(earlier)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ group: CaptionSegment, style: CaptionAppearance, originals: Bool, compact: Bool, side: Bool, enHeight: CGFloat, now: TimeInterval) {
        groupID = group.id
        earlier.isHidden = !compact
        earlier.stringValue = "第 \(group.id) 组"
        let labelWidth = ceil(earlier.intrinsicContentSize.width) + 4
        earlier.frame = NSRect(x: 0, y: side ? bounds.height - 17 : 5, width: labelWidth, height: 16)
        let indent: CGFloat = compact && !side ? labelWidth + 4 : 0
        let top = side ? bounds.height - 18 : bounds.height
        english.isHidden = !originals
        english.frame = NSRect(x: 0, y: top - enHeight, width: bounds.width, height: enHeight)
        chinese.frame = NSRect(x: indent, y: 0, width: bounds.width - indent, height: top - enHeight)
        english.update(originals ? group.source : "", font: .systemFont(ofSize: min(15, CGFloat(style.englishSize))),
                       color: style.englishInk.color, animate: false, now: now)
        chinese.update(group.translation + (group.finalized || group.translation.isEmpty ? "" : "…"),
                       font: .systemFont(ofSize: min(19, CGFloat(style.chineseSize)), weight: .medium),
                       color: style.chineseInk.color, animate: false, now: now)
        _ = english.step(now)
        _ = chinese.step(now)
    }
}

@MainActor
final class CaptionReadingView: NSView {
    private var history: [PastGroup] = []
    private let focus = NSView(), marker = NSView()
    private let english = ReadingLine(), chinese = ReadingLine()
    private var motion = CaptionMotion()
    private var timer: Timer?
    private var tracker = CaptionReadingTracker()
    private var lastVisibilityCheck: TimeInterval = 0
    private var groups: [CaptionSegment] = []
    private var style = CaptionAppearance()
    private var originals = true, reduced = false, paused = false
    private var lastSize = NSSize.zero
    private var review = CaptionHistoryReview()
    private var waiting = false
    private var exitReview: DispatchWorkItem?
    var occluders: () -> [CGRect] = { [] }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(focus)
        focus.addSubview(english)
        focus.addSubview(chinese)
        focus.addSubview(marker)
        marker.wantsLayer = true
        marker.layer?.backgroundColor = CaptionInk.mint.color.cgColor
        marker.layer?.cornerRadius = 1.5
    }
    required init?(coder: NSCoder) { nil }

    private func rows(_ font: NSFont, count: Int) -> CGFloat {
        let line = ceil(font.ascender - font.descender + font.leading) + ceil(font.pointSize * 0.12)
        return line * CGFloat(count) + 3
    }

    func height(style: CaptionAppearance, originals: Bool, width: CGFloat) -> CGFloat {
        let en = NSFont.systemFont(ofSize: CGFloat(style.englishSize))
        let zh = NSFont.systemFont(ofSize: CGFloat(style.chineseSize), weight: .medium)
        let lines = width < 540 ? 3 : 2
        return (originals ? rows(en, count: lines) + 6 + 21 : 0) + rows(zh, count: lines) + 27 + 14
    }

    private func unread(_ group: CaptionSegment, at time: TimeInterval) -> Bool {
        !tracker.hasRead(group, at: time)
    }
    func hasRead(_ group: CaptionSegment) -> Bool { !unread(group, at: now) }
    var canClear: Bool { groups.allSatisfy(hasRead) }

    func update(_ session: CaptionSession, style: CaptionAppearance, reduceMotion: Bool) {
        guard let current = session.groups.last else { reset(); return }
        let time = now
        let newFocus = current.id != groups.last?.id
        let animate = !reduceMotion && session.phase == .running && !groups.isEmpty && lastSize == bounds.size
            && originals == session.originals && self.style.englishSize == style.englishSize && self.style.chineseSize == style.chineseSize
        if newFocus { exitReview?.cancel(); review.resume() }
        groups = session.groups
        tracker.retain(groups)
        self.style = style
        originals = session.originals
        reduced = reduceMotion
        paused = session.phase != .running
        lastSize = bounds.size
        motion.update(previousID: session.reading.previous?.id, animated: animate, now: time)
        arrange(at: time, animateText: animate && !newFocus, newFocus: newFocus)
        tick()
    }

    override func scrollWheel(with event: NSEvent) {
        guard groups.count > 1, event.scrollingDeltaY != 0 else { return }
        exitReview?.cancel()
        review.scroll(older: event.scrollingDeltaY < 0, count: groups.count - 1)
        if review.offset > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.review.resume()
                self.arrange(at: self.now)
                self.tick()
            }
            exitReview = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
        arrange(at: now)
        tick()
    }

    private func arrange(at time: TimeInterval, animateText: Bool = false, newFocus: Bool = false) {
        guard let current = groups.last else { return }
        let en = NSFont.systemFont(ofSize: CGFloat(style.englishSize))
        let zh = NSFont.systemFont(ofSize: CGFloat(style.chineseSize), weight: .medium)
        let enMin = originals ? ceil(en.ascender - en.descender + en.leading) + 2 : 0
        let zhMin = ceil(zh.ascender - zh.descender + zh.leading) + 2
        let scrollOffset = review.offset
        let prior = groups.dropLast()
        let priority = prior.filter { unread($0, at: time) }
        let desired = height(style: style, originals: originals, width: bounds.width) - (originals ? 48 : 27) - 14
        let layout = CaptionViewport(size: bounds.size, english: enMin, chinese: zhMin, desired: desired,
                                     unread: priority.count, scrolling: scrollOffset > 0, hasHistory: !prior.isEmpty)
        let side = layout.sideWidth > 0
        let gap = layout.gap, row = layout.rowHeight, capacity = layout.capacity
        let candidates = prior.filter { !layout.compact || !$0.translation.isEmpty }
        var selected = scrollOffset == 0 ? Array(priority.prefix(capacity)) : []
        let skip = min(max(0, scrollOffset - 1), max(0, candidates.count - 1))
        for item in candidates.reversed().dropFirst(skip) where selected.count < capacity {
            if !selected.contains(where: { $0.id == item.id }) { selected.append(item) }
        }
        let selectedIDs = Set(selected.map(\.id))
        selected = prior.reversed().filter { selectedIDs.contains($0.id) }
        waiting = priority.count > capacity && scrollOffset == 0
        let count = selected.count
        let rowSpace = CGFloat(count) * (row + 4) - 4
        let available = count == 0 || side ? bounds.height : bounds.height - rowSpace - gap
        let h = min(desired, available)
        let focusWidth = bounds.width - layout.sideWidth
        let w = max(1, focusWidth - 14)
        let enHeight = originals ? min(h, max(enMin, min(rows(en, count: w < 540 ? 3 : 2), h - zhMin - gap))) : 0
        let zhHeight = max(0, h - enHeight - (originals ? gap : 0))
        let animateLines = animateText && focus.frame.size == NSSize(width: focusWidth, height: h)
        focus.frame = NSRect(x: 0, y: bounds.height - h, width: focusWidth, height: h)
        english.frame = NSRect(x: 14, y: h - enHeight, width: w, height: enHeight)
        chinese.frame = NSRect(x: 14, y: 0, width: w, height: zhHeight)
        marker.frame = NSRect(x: 0, y: 3, width: 3, height: max(0, h - 6))
        english.isHidden = !originals
        let suffix = current.finalized ? "" : "…"
        english.update(originals ? current.source + suffix : "", font: en, color: style.englishInk.color, animate: animateLines, now: time)
        chinese.update(current.translation.isEmpty && originals ? "" : current.translation + suffix, font: zh,
                       color: style.chineseInk.color, animate: animateLines, now: time)
        while history.count > count { history.removeLast().removeFromSuperview() }
        while history.count < count {
            let past = PastGroup()
            history.append(past)
            addSubview(past, positioned: .below, relativeTo: focus)
        }
        var top = side ? bounds.height : bounds.height - h - min(14, max(gap, bounds.height - h - rowSpace))
        var spare = max(0, top - rowSpace)
        let shift = min(row + 4, max(0, bounds.height - h - top))
        for (past, group) in zip(history, selected) {
            let bilingual = originals && (!layout.compact || side)
            let enFont = NSFont.systemFont(ofSize: min(15, CGFloat(style.englishSize)))
            let zhFont = NSFont.systemFont(ofSize: min(19, CGFloat(style.chineseSize)), weight: .medium)
            let wrapEN = bilingual && spare >= 21 && (group.source as NSString).size(withAttributes: [.font: enFont]).width > w
            let extraEN: CGFloat = wrapEN ? 21 : 0
            spare -= extraEN
            let wrapZH = !layout.compact && spare >= 27 && (group.translation as NSString).size(withAttributes: [.font: zhFont]).width > w
            let extraZH: CGFloat = wrapZH ? 27 : 0
            spare -= extraZH
            let height = side ? bounds.height : row + extraEN + extraZH
            if newFocus { past.shift = shift }
            else { past.shift = min(past.shift, shift) }
            past.restingY = top - height
            past.frame = NSRect(x: side ? focusWidth + 8 : 14, y: past.restingY,
                                width: side ? layout.sideWidth - 8 : w, height: height)
            past.show(group, style: style, originals: bilingual, compact: layout.compact, side: side,
                      enHeight: bilingual ? 21 + (side ? 0 : extraEN) : 0, now: time)
            top = past.restingY - 4
        }
        var observed = Set<Int>()
        func observe(_ group: CaptionSegment, line: ReadingLine) {
            observed.insert(group.id)
            guard let window, !isHiddenOrHasHiddenAncestor, !line.isHiddenOrHasHiddenAncestor else {
                tracker.hide(groupID: group.id, at: time)
                return
            }
            let viewScreen = window.convertToScreen(convert(bounds, to: nil))
            let lineClipScreen = window.convertToScreen(line.convert(line.bounds, to: nil))
            let contentScreen = window.contentView.map { window.convertToScreen($0.convert($0.bounds, to: nil)) } ?? viewScreen
            let windowVisible = window.isVisible && window.occlusionState.contains(.visible)
            tracker.update(groupID: group.id, translation: group.translation, lineRects: line.textLineScreenRects(),
                           viewports: [viewScreen, lineClipScreen, contentScreen], occluders: occluders(),
                           paused: paused, windowVisible: windowVisible, at: time)
        }
        observe(current, line: chinese)
        for (past, group) in zip(history, selected) { observe(group, line: past.chinese) }
        for group in groups where !observed.contains(group.id) { tracker.hide(groupID: group.id, at: time) }
    }

    func reset() {
        exitReview?.cancel()
        exitReview = nil
        waiting = false
        review.resume()
        timer?.invalidate()
        timer = nil
        motion = CaptionMotion()
        groups = []
        tracker.reset()
        history.forEach { $0.removeFromSuperview() }
        history = []
        for line in [english, chinese] {
            line.update("", font: .systemFont(ofSize: 15), color: .white, animate: false, now: 0)
        }
    }

    @objc private func tick() {
        let time = now
        let p = motion.progress(at: time)
        // External windows can cover/uncover lines without changing our occlusionState; re-check visible lines periodically.
        if !paused, time - lastVisibilityCheck >= 0.2, groups.contains(where: { unread($0, at: time) }) {
            lastVisibilityCheck = time
            arrange(at: time)
        }
        if waiting && !paused && history.contains(where: { past in
            groups.contains { $0.id == past.groupID && !unread($0, at: time) }
        }) {
            arrange(at: time)
        }
        var moving = p < 1
        for past in history {
            let alpha = tracker.alpha(for: past.groupID, at: time, reduceMotion: reduced)
            past.alphaValue = max(alpha, 1 - 0.62 * p)
            past.setFrameOrigin(NSPoint(x: past.frame.minX, y: past.restingY + (1 - p) * past.shift))
            if alpha > 0.38 { moving = true }
        }
        let movingEN = english.step(time), movingZH = chinese.step(time)
        let hasUnread = groups.contains { unread($0, at: time) }
        let settled = !moving && !movingEN && !movingZH
        if paused || (settled && !hasUnread) {
            timer?.invalidate()
            timer = nil
        } else {
            // After text settles, poll visibility/occlusion at 4Hz instead of spinning at 60fps while occluded.
            let interval = settled ? 0.25 : 1.0 / 60.0
            if timer == nil || abs(timer!.timeInterval - interval) > 0.0001 {
                timer?.invalidate()
                let clock = Timer(timeInterval: interval, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
                RunLoop.main.add(clock, forMode: .common)
                timer = clock
            }
        }
    }
}
