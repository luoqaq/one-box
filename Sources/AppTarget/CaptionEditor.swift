import AppKit
import LiveCaptions

extension CaptionAppearance {
    var backgroundColor: NSColor {
        NSColor(srgbRed: 25/255, green: 27/255, blue: 32/255, alpha: CGFloat(backgroundOpacity) / 100)
    }
}

extension CaptionInk {
    var color: NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    var title: String {
        switch self {
        case .white: return "白色"
        case .mist: return "雾灰"
        case .mint: return "薄荷绿"
        case .sky: return "天蓝"
        case .gold: return "浅金"
        case .peach: return "珊瑚粉"
        case .lavender: return "淡紫"
        }
    }
}

private final class CaptionSlider: NSSlider {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
}

@MainActor
final class CaptionEditor: CaptionPanel {
    private var style: CaptionAppearance
    private let apply: (CaptionAppearance) -> Void
    private var refresh: [() -> Void] = []
    private let backdrop = NSView(frame: NSRect(x: 14, y: 251, width: 308, height: 78))
    private let sample = NSTextField(labelWithString: "")

    init(style: CaptionAppearance, apply: @escaping (CaptionAppearance) -> Void,
         dismiss: @escaping () -> Void) {
        self.style = style
        self.apply = apply
        super.init(contentRect: NSRect(x: 0, y: 0, width: 336, height: 384),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "字幕外观"
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        appearance = NSAppearance(named: .darkAqua)
        hasShadow = true
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        contentView = root
        root.wantsLayer = true
        root.layer?.cornerRadius = 16
        root.layer?.backgroundColor = NSColor(srgbRed: 0.115, green: 0.125, blue: 0.15, alpha: 1).cgColor
        root.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        root.layer?.borderWidth = 1
        func label(_ text: String, _ frame: NSRect, _ size: CGFloat, _ tone: CGFloat = 1) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.frame = frame
            field.font = .systemFont(ofSize: size, weight: .medium)
            field.textColor = NSColor(white: tone, alpha: 1)
            root.addSubview(field)
            return field
        }
        func button(_ title: String, _ frame: NSRect, _ action: @escaping () -> Void) -> CaptionButton {
            let b = CaptionButton(frame: frame)
            b.isBordered = false
            b.target = b
            b.action = #selector(CaptionButton.invoke)
            b.actionBlock = action
            b.configure(title, title: title)
            root.addSubview(b)
            return b
        }
        _ = label("字幕外观", NSRect(x: 18, y: 340, width: 90, height: 26), 17)
        _ = button("恢复默认", NSRect(x: 194, y: 340, width: 76, height: 27)) { [weak self] in
            self?.style = CaptionAppearance()
            self?.commit()
        }
        let close = button("关闭外观设置", NSRect(x: 289, y: 340, width: 27, height: 27), dismiss)
        close.configure("关闭外观设置", icon: "xmark")
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 9
        root.addSubview(backdrop)
        sample.alignment = .center
        sample.maximumNumberOfLines = 2
        backdrop.addSubview(sample)
        func row(_ name: String, _ y: CGFloat, _ range: ClosedRange<Int>,
                 _ size: WritableKeyPath<CaptionAppearance, Int>, _ ink: WritableKeyPath<CaptionAppearance, CaptionInk>) {
            _ = label(name, NSRect(x: 18, y: y + 35, width: 50, height: 21), 14)
            let slider = CaptionSlider(frame: NSRect(x: 77, y: y + 35, width: 180, height: 22))
            slider.minValue = Double(range.lowerBound)
            slider.maxValue = Double(range.upperBound)
            slider.isContinuous = true
            slider.trackFillColor = CaptionInk.mint.color
            slider.setAccessibilityLabel(name + "字号")
            slider.target = self
            slider.action = #selector(setSize(_:))
            slider.tag = size == \.englishSize ? 0 : 1
            root.addSubview(slider)
            let value = label("", NSRect(x: 261, y: y + 35, width: 55, height: 21), 13, 0.88)
            value.alignment = .right
            refresh.append { [weak self] in
                guard let self else { return }
                let points = self.style[keyPath: size]
                slider.integerValue = points
                value.stringValue = "\(points) pt"
            }
            for (index, color) in CaptionInk.allCases.enumerated() {
                let title = name + " · " + color.title
                let b = button(title, NSRect(x: 78 + index * 35, y: Int(y), width: 24, height: 24)) { [weak self] in
                    self?.style[keyPath: ink] = color
                    self?.commit()
                }
                b.layer?.cornerRadius = 12
                b.layer?.backgroundColor = color.color.cgColor
                refresh.append { [weak self] in
                    let selected = self?.style[keyPath: ink] == color
                    b.attributedTitle = NSAttributedString(string: selected ? "✓" : "", attributes: [
                        .font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: NSColor.black])
                    b.setAccessibilityValue(selected ? "已选" : "未选")
                }
            }
        }
        row("英文", 178, CaptionAppearance.englishRange, \.englishSize, \.englishInk)
        row("中文", 100, CaptionAppearance.chineseRange, \.chineseSize, \.chineseInk)
        _ = label("不透明度", NSRect(x: 18, y: 54, width: 60, height: 21), 14)
        let opacity = CaptionSlider(frame: NSRect(x: 80, y: 54, width: 177, height: 22))
        opacity.minValue = 0
        opacity.maxValue = 100
        opacity.isContinuous = true
        opacity.trackFillColor = CaptionInk.mint.color
        opacity.setAccessibilityLabel("背景不透明度")
        opacity.target = self
        opacity.action = #selector(setOpacity(_:))
        root.addSubview(opacity)
        let percent = label("", NSRect(x: 261, y: 54, width: 55, height: 21), 13, 0.88)
        percent.alignment = .right
        refresh.append { [weak self] in
            guard let self else { return }
            opacity.integerValue = self.style.backgroundOpacity
            percent.stringValue = "\(self.style.backgroundOpacity)%"
            opacity.setAccessibilityValueDescription(percent.stringValue)
        }
        let hint = label("字号、颜色和背景调整后自动保存", NSRect(x: 14, y: 15, width: 308, height: 20), 12, 0.7)
        hint.alignment = .center
        updatePreview()
    }

    @objc private func setOpacity(_ sender: NSSlider) {
        style.backgroundOpacity = Int(sender.doubleValue.rounded())
        commit()
    }
    @objc private func setSize(_ sender: NSSlider) {
        let points = Int(sender.doubleValue.rounded())
        if sender.tag == 0 { style.englishSize = points } else { style.chineseSize = points }
        commit()
    }
    private func commit() { updatePreview(); apply(style) }
    private func updatePreview() {
        backdrop.layer?.backgroundColor = style.backgroundColor.cgColor
        refresh.forEach { $0() }
        let alignment = NSMutableParagraphStyle()
        alignment.alignment = .center
        let text = NSMutableAttributedString(string: "Think in steps.\n", attributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(style.englishSize)), .foregroundColor: style.englishInk.color,
            .paragraphStyle: alignment])
        text.append(NSAttributedString(string: "一步一步思考。", attributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(style.chineseSize), weight: .medium),
            .foregroundColor: style.chineseInk.color, .paragraphStyle: alignment]))
        sample.attributedStringValue = text
        let h = ceil(sample.intrinsicContentSize.height)
        sample.frame = NSRect(x: 0, y: floor((78 - h) / 2), width: 308, height: h)
    }
}
