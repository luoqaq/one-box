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
}

@MainActor
private final class PastGroup: NSView {
    let english = ReadingLine(), chinese = ReadingLine()
    private let earlier = NSTextField(labelWithString: "上句")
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

    func show(_ group: CaptionSegment, style: CaptionAppearance, originals: Bool, compact: Bool, enHeight: CGFloat, now: TimeInterval) {
        groupID = group.id
        earlier.isHidden = !compact
        earlier.frame = NSRect(x: 0, y: 5, width: 30, height: 16)
        let indent: CGFloat = compact ? 33 : 0
        english.isHidden = !originals
        english.frame = NSRect(x: 0, y: bounds.height - enHeight, width: bounds.width, height: enHeight)
        chinese.frame = NSRect(x: indent, y: 0, width: bounds.width - indent, height: bounds.height - enHeight)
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
    private var highlights: [Int: CaptionHighlight] = [:]
    private var groups: [CaptionSegment] = []
    private var style = CaptionAppearance()
    private var originals = true, reduced = false, paused = false
    private var lastSize = NSSize.zero
    private var scrollOffset = 0
    private var waiting = false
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
        (highlights[group.id] ?? CaptionHighlight()).needsReading(group.translation, at: time)
    }
    var canClear: Bool { !groups.contains { unread($0, at: now) } }

    func update(_ session: CaptionSession, style: CaptionAppearance, reduceMotion: Bool) {
        guard let current = session.groups.last else { reset(); return }
        let time = now
        let newFocus = current.id != groups.last?.id
        let animate = !reduceMotion && session.phase == .running && !groups.isEmpty && lastSize == bounds.size
            && originals == session.originals && self.style.englishSize == style.englishSize && self.style.chineseSize == style.chineseSize
        if newFocus { scrollOffset = 0 }
        groups = session.groups
        highlights = highlights.filter { key, _ in groups.contains { $0.id == key } }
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
        scrollOffset = min(groups.count - 1, max(0, scrollOffset + (event.scrollingDeltaY < 0 ? 1 : -1)))
        arrange(at: now)
        tick()
    }

    private func arrange(at time: TimeInterval, animateText: Bool = false, newFocus: Bool = false) {
        guard let current = groups.last else { return }
        let en = NSFont.systemFont(ofSize: CGFloat(style.englishSize))
        let zh = NSFont.systemFont(ofSize: CGFloat(style.chineseSize), weight: .medium)
        let w = max(1, bounds.width - 14)
        let enMin = originals ? ceil(en.ascender - en.descender + en.leading) + 2 : 0
        let zhMin = ceil(zh.ascender - zh.descender + zh.leading) + 2
        let gap: CGFloat = bounds.height < 110 ? 1 : 6
        let minimum = enMin + zhMin + (originals ? gap : 0)
        let fullRow: CGFloat = originals ? 48 : 27
        let compact = bounds.height < minimum + fullRow + gap
        let row: CGFloat = compact ? 27 : fullRow
        let prior = groups.dropLast()
        let candidates = prior.filter { !compact || !$0.translation.isEmpty }
        // At minimum height a pending English line can share the viewport with
        // the previous translation. A separate marker identifies the new group.
        let priority = candidates.filter { unread($0, at: time) }
        let borrow = compact && originals && bounds.height < minimum + row + gap && (!priority.isEmpty || scrollOffset > 0 && !candidates.isEmpty)
        let reserve = borrow ? enMin : minimum
        let budget = max(0, bounds.height - reserve - gap)
        let desired = height(style: style, originals: originals, width: bounds.width) - fullRow - 14
        let maximum = max(0, Int((budget + 4) / (row + 4)))
        let natural = Int((bounds.height - desired - 10) / (row + 4))
        let capacity = min(maximum, max(1, natural, priority.count))
        var selected = Array(priority.prefix(capacity))
        if scrollOffset > 0 { selected = [] }
        for item in candidates.reversed().dropFirst(min(max(0, scrollOffset - 1), max(0, candidates.count - 1))) where selected.count < capacity {
            if !selected.contains(where: { $0.id == item.id }) { selected.append(item) }
        }
        selected.sort { $0.id > $1.id }
        waiting = (priority.count > capacity || borrow) && capacity > 0 && scrollOffset == 0
        let count = selected.count
        let rowSpace = CGFloat(count) * (row + 4) - 4
        let available = count == 0 ? bounds.height : bounds.height - rowSpace - gap
        let h = borrow ? enMin : min(desired, available)
        let enHeight = originals ? min(h, max(enMin, min(rows(en, count: w < 540 ? 3 : 2), h - zhMin - gap))) : 0
        let zhHeight = max(0, h - enHeight - (originals ? gap : 0))
        focus.frame = NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
        english.frame = NSRect(x: 14, y: h - enHeight, width: w, height: enHeight)
        chinese.frame = NSRect(x: 14, y: 0, width: w, height: zhHeight)
        marker.frame = NSRect(x: 0, y: 3, width: 3, height: max(0, h - 6))
        english.isHidden = !originals
        let suffix = current.finalized ? "" : "…"
        english.update(originals ? current.source + suffix : "", font: en, color: style.englishInk.color, animate: animateText, now: time)
        chinese.update(current.translation.isEmpty && originals ? "" : current.translation + suffix, font: zh,
                       color: style.chineseInk.color, animate: animateText, now: time)
        let visible = Set(selected.map(\.id) + (borrow ? [] : [current.id]))
        for id in Array(highlights.keys) where !visible.contains(id) || paused { highlights[id]?.hide(at: time) }
        if !paused && !borrow { highlights[current.id, default: CaptionHighlight()].show(current.translation, at: time) }
        while history.count > count { history.removeLast().removeFromSuperview() }
        while history.count < count {
            let past = PastGroup()
            history.append(past)
            addSubview(past, positioned: .below, relativeTo: focus)
        }
        var top = bounds.height - h - min(14, max(gap, bounds.height - h - rowSpace))
        var spare = max(0, top - rowSpace)
        let shift = min(row + 4, max(0, bounds.height - h - top))
        for (past, group) in zip(history, selected) {
            if !paused { highlights[group.id, default: CaptionHighlight()].show(group.translation, at: time) }
            let bilingual = originals && !compact
            let enFont = NSFont.systemFont(ofSize: min(15, CGFloat(style.englishSize)))
            let zhFont = NSFont.systemFont(ofSize: min(19, CGFloat(style.chineseSize)), weight: .medium)
            let wrapEN = bilingual && spare >= 21 && (group.source as NSString).size(withAttributes: [.font: enFont]).width > w
            let extraEN: CGFloat = wrapEN ? 21 : 0
            spare -= extraEN
            let wrapZH = !compact && spare >= 27 && (group.translation as NSString).size(withAttributes: [.font: zhFont]).width > w
            let extraZH: CGFloat = wrapZH ? 27 : 0
            spare -= extraZH
            let height = row + extraEN + extraZH
            if newFocus { past.shift = shift }
            else { past.shift = min(past.shift, shift) }
            past.restingY = top - height
            past.frame = NSRect(x: 14, y: past.restingY, width: w, height: height)
            past.show(group, style: style, originals: bilingual, compact: compact, enHeight: bilingual ? 21 + extraEN : 0, now: time)
            top = past.restingY - 4
        }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        motion = CaptionMotion()
        groups = []
        highlights = [:]
        history.forEach { $0.removeFromSuperview() }
        history = []
        for line in [english, chinese] {
            line.update("", font: .systemFont(ofSize: 15), color: .white, animate: false, now: 0)
        }
    }

    @objc private func tick() {
        let time = now
        let p = motion.progress(at: time)
        if waiting && !paused && history.contains(where: { (highlights[$0.groupID]?.alpha(at: time, reduceMotion: reduced) ?? 0) < 1 }) {
            arrange(at: time)
        }
        var moving = p < 1
        for past in history {
            let alpha = highlights[past.groupID]?.alpha(at: time, reduceMotion: reduced) ?? 0.38
            past.alphaValue = max(alpha, 1 - 0.62 * p)
            past.setFrameOrigin(NSPoint(x: 14, y: past.restingY + (1 - p) * past.shift))
            if alpha > 0.38 { moving = true }
        }
        let movingEN = english.step(time), movingZH = chinese.step(time)
        if paused || (!moving && !movingEN && !movingZH) {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let clock = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            RunLoop.main.add(clock, forMode: .common)
            timer = clock
        }
    }
}
