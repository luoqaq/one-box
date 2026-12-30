import Cocoa
import Security

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success else { return nil }
    return value
}
func has(_ element: AXUIElement, _ key: String, _ value: String) -> Bool {
    attribute(element,key) as? String == value
}
// AXWindows may be empty on a different Space. Focused/main are app-local AX references.
func roots(_ ax: AXUIElement) -> [AXUIElement]? {
    guard var list = attribute(ax,"AXWindows") as? [AXUIElement] else { return nil }
    for key in ["AXFocusedWindow","AXMainWindow"] {
        if let value = attribute(ax,key), CFGetTypeID(value) == AXUIElementGetTypeID(),
           !list.contains(where:{ CFEqual($0,value) }) { list.append(value as! AXUIElement) }
    }
    return list
}
// Cross-check the original dialog even if focus moves to a different Space.
func windowNumber(_ element: AXUIElement) throws -> CGWindowID {
    typealias Lookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    var number: CGWindowID = 0
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow"),
          unsafeBitCast(symbol, to: Lookup.self)(element, &number) == .success, number > 0 else {
        throw Failure("窗口编号不可用")
    }
    return number
}
func windowIDs(_ pid: pid_t) throws -> Set<CGWindowID> {
    guard let rows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String:Any]] else {
        throw Failure("窗口清单不可用")
    }
    return Set(rows.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
                             $0[kCGWindowLayer as String] as? Int == 0 }
        .compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
}

// 仅有容器、标题栏或确认按钮不能证明已进入应用页面。
struct VaultPageEvidence: Equatable {
    private var actions = Set<String>()
    private var hasData = false
    private var hasText = false
    private(set) var hasWarning = false

    var hasContent: Bool { (hasData && hasText) || actions.count >= 3 }

    mutating func observe(role: String, subrole: String?, text: String?) {
        if ["AXAlert", "AXSheet"].contains(role) ||
            ["AXAlert", "AXApplicationAlert", "AXSystemDialog", "AXDialog"].contains(subrole) {
            hasWarning = true
        }
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if role == "AXRow" || role == "AXCell" { hasData = true }
        if role == "AXStaticText" && !value.isEmpty { hasText = true }
        if role == "AXStaticText" || role == "AXWindow" {
            if ["错误", "失败", "异常", "重试", "有误", "不正确", "不匹配", "超时", "请稍候", "请重试", "已锁定", "被锁定", "警告", "无法解锁",
                "error", "failed", "incorrect", "invalid", "try again"].contains(where: value.localizedCaseInsensitiveContains) {
                hasWarning = true
            }
        }
        if ["AXLink", "AXRadioButton", "AXCheckBox", "AXButton"].contains(role),
           !value.isEmpty, subrole == nil || subrole == "AXUnknown",
           !["确定", "取消", "关闭", "重试", "返回", "帮助", "ok", "cancel", "close", "retry"].contains(value.lowercased()) {
            actions.insert(value)
        }
    }
}

struct VaultWindowProbe: Equatable {
    let childCount: Int
    let matchedLabels: Set<String>
    let hasSecureField: Bool
    let hasSubmitButton: Bool
    let hasNestedDialog: Bool
    let page: VaultPageEvidence

    init(
        childCount: Int,
        matchedLabels: Set<String>,
        hasSecureField: Bool,
        hasSubmitButton: Bool,
        hasNestedDialog: Bool = false,
        page: VaultPageEvidence = VaultPageEvidence()
    ) {
        self.childCount = childCount
        self.matchedLabels = matchedLabels
        self.hasSecureField = hasSecureField
        self.hasSubmitButton = hasSubmitButton
        self.hasNestedDialog = hasNestedDialog
        self.page = page
    }

    /// 原窗口内已有渲染子控件且全部解锁特征（标签、安全输入框、提交按钮）均已消失。
    var unlockFeaturesCleared: Bool {
        childCount > 0 && page.hasContent && !page.hasWarning && matchedLabels.isEmpty && !hasSecureField && !hasSubmitButton && !hasNestedDialog
    }
}

enum VaultUnlockCompletion: Equatable {
    case closed
    case inPlace
}

enum VaultPollOutcome: Equatable {
    case pending
    case completed(VaultUnlockCompletion)
}

/// 提交解锁后的纯轮询判据状态机：同时支持「原窗口关闭」与「原窗口原位切页（解锁特征全部消失）」。
struct VaultUnlockPollTracker {
    let preset: Bool
    let requiredStablePolls: Int
    private(set) var closedCount = 0
    private(set) var inPlaceClearedCount = 0

    init(preset: Bool, requiredStablePolls: Int = 5) {
        self.preset = preset
        self.requiredStablePolls = requiredStablePolls
    }

    mutating func record(
        containsOriginalWindow: Bool,
        otherWindowsAllStandard: Bool,
        hasAnyWindow: Bool,
        originalWindowProbe: VaultWindowProbe?
    ) throws -> VaultPollOutcome {
        if containsOriginalWindow {
            try ensure(otherWindowsAllStandard, "出现额外对话框")
            closedCount = 0
            if let probe = originalWindowProbe {
                try ensure(!probe.hasNestedDialog, "出现额外对话框")
                try ensure(!probe.page.hasWarning, "出现异常提示")
                if probe.unlockFeaturesCleared {
                    inPlaceClearedCount += 1
                    if inPlaceClearedCount >= requiredStablePolls {
                        return .completed(.inPlace)
                    }
                    return .pending
                }
            }
            inPlaceClearedCount = 0
            return .pending
        } else {
            try ensure((!preset || hasAnyWindow) && otherWindowsAllStandard, "出现异常窗口")
            inPlaceClearedCount = 0
            closedCount += 1
            if closedCount >= requiredStablePolls {
                return .completed(.closed)
            }
            return .pending
        }
    }
}

/// 安全遍历原窗口控件树（上限 2000 节点，兼容东方财富解锁后 165+ 控件的原位交易界面；超出上限则 fail-closed 返回 nil）。
func inspectWindowProbe(
    _ window: AXUIElement,
    rule: WindowRule,
    preset: Bool,
    maxNodes: Int = 2000
) -> VaultWindowProbe? {
    let requiredLabels = Set(rule.labels)
    var stack: [AXUIElement] = [window]
    var visited = 0
    var matchedLabels = Set<String>()
    var hasSecureField = false
    var hasSubmitButton = false
    var hasNestedDialog = false
    var page = VaultPageEvidence()

    // 不支持某个可选属性是正常情况，通信失败则整轮作废，不能当作控件消失。
    var readable = true
    func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: readable = false; return nil
        }
    }

    while let node = stack.popLast() {
        visited += 1
        guard visited <= maxNodes, let role = read(node, "AXRole") as? String else { return nil }
        let subrole = read(node, "AXSubrole") as? String
        var text: String?
        if role == "AXStaticText" {
            text = read(node, "AXValue") as? String
            if let text, requiredLabels.contains(text) { matchedLabels.insert(text) }
        } else if ["AXWindow", "AXButton", "AXLink", "AXRadioButton", "AXCheckBox"].contains(role) {
            text = read(node, "AXTitle") as? String
        }
        // 原窗口本身可一直保留 AXDialog 子角色，嵌套对话框则必须拦截。
        let rootDialog = visited == 1 && subrole == rule.subrole && subrole == "AXDialog"
        page.observe(role: role, subrole: rootDialog ? nil : subrole, text: text)
        if visited > 1 && (role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog") {
            hasNestedDialog = true
        }
        if role == "AXTextField" && (subrole == rule.secureField ||
            (preset && read(node, "AXRoleDescription") as? String == "secure text field")) {
            hasSecureField = true
        }
        if role == "AXButton", text == rule.button { hasSubmitButton = true }
        if let value = read(node, "AXChildren") {
            guard let children = value as? [AXUIElement], visited + stack.count + children.count <= maxNodes else { return nil }
            stack.append(contentsOf: children)
        }
        guard readable else { return nil }
    }

    return VaultWindowProbe(
        childCount: max(0, visited - 1),
        matchedLabels: matchedLabels,
        hasSecureField: hasSecureField,
        hasSubmitButton: hasSubmitButton,
        hasNestedDialog: hasNestedDialog,
        page: page
    )
}

struct VaultTarget {
    let test: Bool
    let preset: Bool
    let rule: WindowRule
    let dialogID: CGWindowID
    let app: NSRunningApplication
    let ax: AXUIElement
    let window, field, button: AXUIElement
    let baseline: ScreenLock

    init(_ identity: VaultIdentity, test: Bool) throws {
        self.test = test
        preset = identity == .eastmoney
        let rule = identity.windowRule
        self.rule = rule
        baseline = readLock()
        try ensure(baseline.state == "unlocked" && AXIsProcessTrusted(), "锁屏、会话未知或无辅助功能权限")
        let id = identity.bundleId
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:id)
        guard apps.count == 1, let target = apps.first, !target.isActive,
              target.bundleURL?.path == identity.appPath else { throw Failure("目标身份或前台状态不符") }
        if let signature = identity.codeSignRequirement {
            var code: SecCode?, requirement: SecRequirement?
            let attrs = [kSecGuestAttributePid:target.processIdentifier] as CFDictionary
            try ensure(SecCodeCopyGuestWithAttributes(nil,attrs,[],&code) == 0 &&
                       SecRequirementCreateWithString(signature as CFString,[],&requirement) == 0 &&
                       SecCodeCheckValidity(code!,[],requirement) == 0, "客户端签名不符")
        }
        app = target
        ax = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 2)
        let windows = roots(ax) ?? []
        let dialogs = windows.filter { has($0,"AXSubrole",rule.subrole) }
        try ensure(dialogs.count == 1 && windows.allSatisfy { has($0,"AXSubrole","AXStandardWindow") || has($0,"AXSubrole",rule.subrole) }, "未匹配唯一解锁对话框")
        window = dialogs[0]
        dialogID = try windowNumber(window)
        if !test {
            try ensure(try windowIDs(target.processIdentifier).contains(dialogID),"窗口配对失败")
        }
        var nodes = [AXUIElement]()
        func visit(_ node: AXUIElement) throws {
            try ensure(nodes.count < 80, "对话框结构异常")
            nodes.append(node)
            for child in attribute(node,"AXChildren") as? [AXUIElement] ?? [] { try visit(child) }
        }
        try visit(window)
        let labels = nodes.filter { has($0,"AXRole","AXStaticText") }.compactMap { attribute($0,"AXValue") as? String }
        let fields = nodes.filter { has($0,"AXRole","AXTextField") }
        let buttons = nodes.filter { has($0,"AXRole","AXButton") && has($0,"AXTitle",rule.button) }
        var writable = DarwinBoolean(false)
        try ensure(rule.labels.allSatisfy(labels.contains) &&
                   fields.count == 1 &&
                   (has(fields[0],"AXSubrole",rule.secureField) ||
                    (preset && has(fields[0],"AXRoleDescription","secure text field"))) &&
                   AXUIElementIsAttributeSettable(fields[0],"AXValue" as CFString,&writable) == .success && writable.boolValue &&
                   buttons.count == 1 && attribute(buttons[0],"AXEnabled") as? Bool == true, "解锁控件不符")
        field = fields[0]
        button = buttons[0]
        try ensure(safe(), "会话变化")
    }

    private func belongs(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid == app.processIdentifier
    }

    func safe() -> Bool {
        belongs(window) && belongs(field) && belongs(button) && sessionSafe()
    }
    private func sessionSafe() -> Bool {
        !app.isTerminated && !app.isActive && baseline.verified(with: readLock()).state == "unlocked"
    }
    func fill(_ store: VaultKey) throws {
        try autoreleasepool {
            var bytes = try store.read()
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            try bytes.withUnsafeMutableBytes { raw in
                defer { _ = memset_s(raw.baseAddress!, raw.count, 0, raw.count) }
                guard let value = CFStringCreateWithBytesNoCopy(nil,raw.bindMemory(to:UInt8.self).baseAddress!,raw.count,
                        CFStringBuiltInEncodings.UTF8.rawValue,false,kCFAllocatorNull), safe(),
                      AXUIElementSetAttributeValue(field,"AXValue" as CFString,value) == .success else { throw Failure("安全输入失败") }
            }
        }
    }
    @discardableResult
    func submit(_ store: VaultKey) throws -> VaultUnlockCompletion {
        try fill(store)
        guard safe(), AXUIElementPerformAction(button,"AXPress" as CFString) == .success else {
            _ = AXUIElementSetAttributeValue(field,"AXValue" as CFString,"" as CFString)
            throw Failure("解锁未提交")
        }
        var tracker = VaultUnlockPollTracker(preset: preset)
        for _ in 0..<40 {
            usleep(200000)
            guard sessionSafe(), let current = roots(ax) else { throw Failure("结果无法核验") }
            let containsOriginal = current.contains(where: { CFEqual($0, window) })
            let otherAllStandard = current.allSatisfy { CFEqual($0, window) || has($0, "AXSubrole", "AXStandardWindow") }
            let probe = containsOriginal ? inspectWindowProbe(window, rule: rule, preset: preset) : nil
            // 提交后原输入框和按钮可被销毁。此时校验进程、会话和现存窗口。
            guard sessionSafe(), !containsOriginal || belongs(window) else { throw Failure("会话变化") }
            switch try tracker.record(
                containsOriginalWindow: containsOriginal,
                otherWindowsAllStandard: otherAllStandard,
                hasAnyWindow: !current.isEmpty,
                originalWindowProbe: probe
            ) {
            case .pending:
                continue
            case .completed(.closed):
                if !test {
                    let ids = try windowIDs(app.processIdentifier)
                    try ensure((!preset || !ids.isEmpty) && !ids.contains(dialogID), "原窗口关闭未确认")
                }
                return .closed
            case .completed(.inPlace):
                if !test {
                    let ids = try windowIDs(app.processIdentifier)
                    try ensure(ids.contains(dialogID), "原窗口状态异常")
                }
                return .inPlace
            }
        }
        throw Failure("解锁框未关闭")
    }
}
