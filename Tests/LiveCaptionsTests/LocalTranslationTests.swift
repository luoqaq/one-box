import Foundation
import Testing
@testable import LiveCaptions

@Test func selectionMustReturnChinese() {
    let text = "Chris Hemsworth e Anthony Mackie trocando de lugar."
    #expect(LocalTranslation.isTranslation("克里斯和安东尼互换位置。", of: text))
    #expect(!LocalTranslation.isTranslation(text, of: text))
    #expect(!LocalTranslation.isTranslation("They are swapping places.", of: text))
    #expect(!LocalTranslation.isTranslation("Hello 你好", of: "Hello 你好"))
}

@Test func missingTranslationRuntime() {
    let missing = URL(fileURLWithPath: "/missing-hymt")
    let paths = ModelPaths(lab: missing, helper: missing)
    #expect(throws: CaptionError.models) { try paths.validateTranslation() }
}
