import Foundation

public enum CaptionMenuBarPresentation {
    public static func toolTip(recordingTitle: String?, captionsActive: Bool, captionsAction: String) -> String? {
        if recordingTitle != nil { return "OneBox 正在录屏，点击停止并保存" }
        if captionsActive { return "实时字幕：\(captionsAction)" }
        return nil
    }
}


/// Coalesces menu-bar refreshes while detecting both active and activeAction transitions.
public struct CaptionActivityRefresh {
    private var lastActive = false
    private var lastAction = ""
    public init() {}

    public mutating func shouldNotify(active: Bool, action: String) -> Bool {
        guard lastActive != active || lastAction != action else { return false }
        lastActive = active
        lastAction = action
        return true
    }
}
