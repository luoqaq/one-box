import Foundation
import Testing
import SelectionAssistant

@Test func filtersAndLimits() {
    for text in ["", "123", "!!!", "这是一段中文", "a@example.com", "https://example.com", "let x = 1", String(repeating: "a", count: 501)] {
        #expect(Selection(text, allowSearch: false) == nil)
    }
    for text in ["I", "API", "This API 支持 streaming.", String(repeating: "a", count: 500)] {
        #expect(Selection(text, allowSearch: false)?.translate == true)
    }
    #expect(Selection("中文", allowSearch: true)?.translate == false)
    #expect(Selection(String(repeating: "a", count: 101), allowSearch: true)?.search == false)
    #expect(Selection("hello", allowSearch: false)?.url(for: .x) == nil)
}

@Test func searchEncoding() throws {
    let item = try #require(Selection(" C++\n中文 R&D A/B #?% ", allowSearch: true))
    for site in Selection.Platform.allCases {
        let url = try #require(item.url(for: site))
        #expect(url.absoluteString.hasSuffix("C%2B%2B%20%E4%B8%AD%E6%96%87%20R%26D%20A%2FB%20%23%3F%25"))
        #expect(url.fragment == nil)
    }
}

@Test func floatingPanelStaysOnScreen() {
    let screen = CGRect(x: -1440, y: -210, width: 1440, height: 860)
    for point in [CGPoint(x: -1, y: -209), CGPoint(x: -1439, y: 648)] {
        let frame = Selection.frame(size: CGSize(width: 330, height: 242), anchor: point, visible: screen)
        #expect(screen.contains(frame))
    }
}

@Test func applicationExclusions() throws {
    let suite = "SelectionScope-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "selection.safari")
    let scope = SelectionScope(defaults: defaults)
    #expect(!scope.allows("com.apple.Safari"))
    #expect(scope.allows("com.google.Chrome"))
    #expect(scope.allows("com.citrolabs.ego.lite"))
    #expect(scope.allows("com.apple.Preview"))
    #expect(!scope.allows("com.onebox.app"))
    scope.exclude("com.citrolabs.ego.lite", name: "ego lite")
    scope.restore("com.apple.Safari")
    let reopened = SelectionScope(defaults: defaults)
    #expect(!reopened.allows("com.citrolabs.ego.lite"))
    #expect(reopened.allows("com.apple.Safari"))
    reopened.restore("com.citrolabs.ego.lite")
    #expect(scope.allows("com.citrolabs.ego.lite"))
}

@Test func multilingualTranslation() {
    for text in ["Chris Hemsworth e Anthony Mackie trocando de lugar.", "お元気ですか", "안녕하세요", "Привет", "مرحبا", "Ça va ?"] {
        #expect(Selection(text, allowSearch: false)?.translate == true)
    }
    #expect(Selection("纯中文内容。", allowSearch: true)?.translate == false)
}
