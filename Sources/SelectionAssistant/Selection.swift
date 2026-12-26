import Foundation

public struct Selection: Sendable {
    public let text: String
    public let translate: Bool
    public let search: Bool

    public init?(_ raw: String, allowSearch: Bool) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 500,
              value.range(of: #"(?i)^(?:\w+://|www\.|\S+@\S+\.|(?:let|var|const|func|def|import)\s+)|[{}]|=>|=="#, options: .regularExpression) == nil else { return nil }
        let letters = value.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        // Hy-MT infers the source language. Skip Han-only selections, but allow kana and Hangul.
        translate = value.range(of: #"[\p{L}&&[^\p{Han}]]"#, options: .regularExpression) != nil
        search = allowSearch && !letters.isEmpty && value.count <= 100 && value != "." && value != ".."
        guard translate || search else { return nil }
        text = value
    }

    public enum Platform: String, CaseIterable, Sendable {
        case x = "X", bilibili = "B 站", zhihu = "知乎", douyin = "抖音"
        var prefix: String {
            switch self {
            case .x: return "https://x.com/search?q="
            case .bilibili: return "https://search.bilibili.com/all?keyword="
            case .zhihu: return "https://www.zhihu.com/search?type=content&q="
            case .douyin: return "https://www.douyin.com/search/"
            }
        }
    }

    public func url(for site: Platform) -> URL? {
        let keyword = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard search, let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: site.prefix + encoded)
    }

    public static func frame(size: CGSize, anchor: CGPoint, visible: CGRect) -> CGRect {
        let area = visible.insetBy(dx: 6, dy: 6)
        let below = anchor.y - 15 - size.height
        let y = below >= area.minY ? below : anchor.y + 19
        return CGRect(x: min(max(area.minX, anchor.x - size.width * 0.65), area.maxX - size.width),
                      y: min(max(area.minY, y), area.maxY - size.height), width: size.width, height: size.height).integral
    }
}
