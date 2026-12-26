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
    private let english = NSTextField(labelWithString: ""), chinese = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [english, chinese] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingHead
            addSubview(label)
        }
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func show(english source: String, chinese translation: String, style: CaptionAppearance, originals: Bool) {
        english.frame = NSRect(x: 0, y: bounds.height - 21, width: bounds.width, height: 21)
        english.font = .systemFont(ofSize: min(15, CGFloat(style.englishSize)))
        english.textColor = style.englishInk.color
        english.stringValue = originals ? source : ""
        english.isHidden = !originals
        chinese.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 27)
        chinese.font = .systemFont(ofSize: min(19, CGFloat(style.chineseSize)), weight: .medium)
        chinese.textColor = style.chineseInk.color
        chinese.stringValue = translation
        isHidden = false
    }

    func place(width: CGFloat, top: CGFloat, gap: CGFloat) {
        let height = english.isHidden ? 27 : 48 + gap
        frame = NSRect(x: 14, y: top - height, width: width, height: height)
        english.setFrameOrigin(NSPoint(x: 0, y: height - 21))
    }

    func clear() {
        isHidden = true
        english.stringValue = ""
        chinese.stringValue = ""
    }
}

@MainActor
final class CaptionReadingView: NSView {
    private var history = PastGroup(), outgoing = PastGroup()
    private let focus = NSView(), marker = NSView()
    private let english = ReadingLine(), chinese = ReadingLine()
    private var motion = CaptionMotion()
    private var timer: Timer?
    private var focusY: CGFloat = 0
    private var hasContent = false
    private var appearanceKey = CaptionAppearance()
    private var showsOriginal = true
    private var lastWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(outgoing)
        addSubview(history)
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

    func update(_ session: CaptionSession, style: CaptionAppearance, reduceMotion: Bool) {
        let (current, previous) = session.reading
        let previousID = previous?.id
        let currentEN = session.originals ? current?.source ?? "" : ""
        let currentZH = current?.translation ?? ""
        let ellipsis = session.following ? "…" : ""
        let now = ProcessInfo.processInfo.systemUptime
        let canMove = !reduceMotion && session.phase == .running && hasContent && appearanceKey == style
            && showsOriginal == session.originals && lastWidth == bounds.width
        let sameGroup = previousID == motion.previousID
        motion.update(previousID: previousID, animated: canMove, now: now)
        appearanceKey = style
        showsOriginal = session.originals
        lastWidth = bounds.width
        hasContent = true
        let w = bounds.width - 14
        let historyHeight: CGFloat = session.originals ? 48 : 27
        if !sameGroup {
            swap(&history, &outgoing)
            history.clear()
        }
        if !canMove || previousID == nil { outgoing.clear() }
        if previousID != nil {
            history.setFrameSize(NSSize(width: w, height: historyHeight))
            let partial = session.following && previousID != session.pairs.last?.id
            let translation = previous?.translation ?? ""
            let pastZH = partial && !translation.isEmpty ? translation + "…" : translation
            history.show(english: previous?.source ?? "", chinese: pastZH,
                         style: style, originals: session.originals)
        }
        focusY = historyHeight + 14
        let h = max(1, bounds.height - focusY)
        focus.setFrameSize(NSSize(width: bounds.width, height: h))
        let en = NSFont.systemFont(ofSize: CGFloat(style.englishSize))
        let zh = NSFont.systemFont(ofSize: CGFloat(style.chineseSize), weight: .medium)
        let desiredEN = rows(en, count: bounds.width < 540 ? 3 : 2)
        let enHeight = session.originals ? min(desiredEN, h - rows(zh, count: 1) - 6) : 0
        let zhHeight = h - enHeight - (session.originals ? 6 : 0)
        english.frame = NSRect(x: 14, y: h - enHeight, width: w, height: enHeight)
        chinese.frame = NSRect(x: 14, y: 0, width: w, height: zhHeight)
        marker.frame = NSRect(x: 0, y: 3, width: 3, height: h - 6)
        english.isHidden = !session.originals
        english.update(currentEN.isEmpty ? "" : currentEN + ellipsis, font: en, color: style.englishInk.color,
                       animate: canMove && sameGroup, now: now)
        chinese.update(currentZH.isEmpty && session.originals ? "" : currentZH + ellipsis, font: zh, color: style.chineseInk.color,
                       animate: canMove && sameGroup, now: now)
        tick()
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        guard hasContent else { return }
        motion = CaptionMotion()
        hasContent = false
        history.clear()
        outgoing.clear()
        for line in [english, chinese] {
            line.update("", font: .systemFont(ofSize: 15), color: .white, animate: false, now: 0)
        }
    }

    @objc private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let p = motion.progress(at: now)
        // AppKit coordinates grow upwards. Move both history rows down together,
        // and start the new group just above the same reading anchor each time.
        let restingHeight = focusY - 14
        let top = restingHeight + (1 - p) * (bounds.height - restingHeight)
        // Start both languages at their reading baselines before closing the gap.
        let gap = showsOriginal ? max(0, english.frame.height + 6 - 21) : 0
        history.alphaValue = 0.38 + (1 - p) * 0.62
        history.place(width: bounds.width - 14, top: top, gap: (1 - p) * gap)
        if !outgoing.isHidden {
            outgoing.alphaValue = 0.38 * (1 - p)
            outgoing.setFrameOrigin(NSPoint(x: 14, y: -p * (outgoing.frame.height + 8)))
            if p == 1 { outgoing.clear() }
        }
        focus.alphaValue = max(0, (p - 0.35) / 0.65)
        focus.setFrameOrigin(NSPoint(x: 0, y: focusY + (1 - p) * 10))
        let movingEN = english.step(now), movingZH = chinese.step(now)
        if p == 1 && !movingEN && !movingZH {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let clock = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            RunLoop.main.add(clock, forMode: .common)
            timer = clock
        }
    }
}
