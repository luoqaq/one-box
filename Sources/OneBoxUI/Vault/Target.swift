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
                "无法登录", "登录失败", "验证码", "动态码", "二次验证", "您已离线", "退出重新登录", "账户冻结", "账号冻结",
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

enum VaultDialogMode: Equatable {
    case unlock
    case login
}

struct VaultWindowSummary: Equatable {
    let subrole: String?
    let title: String?
    let index: Int
}

struct VaultNodeSnapshot: Equatable {
    let role: String
    let subrole: String?
    let roleDescription: String?
    let title: String?
    /// 仅对 AXStaticText 采样，严禁记录密码框或账号框明文。
    let staticTextValue: String?
    let descriptionText: String?
    let placeholderText: String?
    let helpText: String?
    let enabled: Bool?
    let valueSettable: Bool
    /// 仅记录是否非空（如账号组合框是否已预填），不保留明文值。
    let hasNonEmptyValue: Bool
    let parentRole: String?
    let index: Int

    init(
        role: String,
        subrole: String? = nil,
        roleDescription: String? = nil,
        title: String? = nil,
        staticTextValue: String? = nil,
        descriptionText: String? = nil,
        placeholderText: String? = nil,
        helpText: String? = nil,
        enabled: Bool? = nil,
        valueSettable: Bool = false,
        hasNonEmptyValue: Bool = false,
        parentRole: String? = nil,
        index: Int
    ) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.title = title
        self.staticTextValue = staticTextValue
        self.descriptionText = descriptionText
        self.placeholderText = placeholderText
        self.helpText = helpText
        self.enabled = enabled
        self.valueSettable = valueSettable
        self.hasNonEmptyValue = hasNonEmptyValue
        self.parentRole = parentRole
        self.index = index
    }
}

struct VaultDialogMatch: Equatable {
    let mode: VaultDialogMode
    let fieldIndex: Int
    let buttonIndex: Int
    let submitButtonTitle: String
}

enum VaultDialogMatcher {
    static let loginButtonTitle = "登录"
    static let loginPasswordKeyword = "交易密码"

    static let loginRiskKeywords = [
        "验证码", "图形验证", "图片验证", "动态码", "短信", "手机验证",
        "二次验证", "安全验证", "人机验证", "滑块", "拼图", "人脸",
        "扫码", "二维码", "获取验证码", "发送验证码", "重新发送",
        "captcha", "otp", "sms", "2fa", "totp", "mfa", "verify code", "verification code"
    ]

    static let loginBlockingTextKeywords = [
        "您已离线", "退出重新登录", "已锁定", "被锁定", "账户冻结", "账号冻结", "限制登录", "禁止登录"
    ]

    static let blockingWindowTitleKeywords = [
        "离线", "重新登录", "提示", "警告", "错误", "异常"
    ]

    /// 严格筛选唯一候选弹窗：若存在双弹窗（如离线提示 Form + 登录框）或额外非标准窗口，立即拦截。
    static func selectDialogWindow(from windows: [VaultWindowSummary], rule: WindowRule, preset: Bool) throws -> Int {
        let dialogs = windows.filter { $0.subrole == rule.subrole }
        let nonStandardOthers = windows.filter { $0.subrole != "AXStandardWindow" && $0.subrole != rule.subrole }

        if dialogs.count > 1 {
            throw Failure("检测到多个弹窗（含可能的离线提示框），已拦截")
        }
        if dialogs.count == 1 && !nonStandardOthers.isEmpty {
            throw Failure("检测到额外非标准弹窗（含可能的离线提示框），已拦截")
        }
        guard let dialog = dialogs.first else {
            if !nonStandardOthers.isEmpty {
                throw Failure("检测到非预期提示窗口，未匹配解锁或登录框")
            }
            throw Failure("未匹配唯一解锁对话框")
        }
        if preset {
            for other in windows where other.index != dialog.index {
                let title = other.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if title.caseInsensitiveCompare("Form") == .orderedSame
                    || blockingWindowTitleKeywords.contains(where: title.localizedCaseInsensitiveContains) {
                    throw Failure("检测到离线或异常提示弹窗，已拦截")
                }
            }
        }
        return dialog.index
    }

    static func match(nodes: [VaultNodeSnapshot], rule: WindowRule, preset: Bool) throws -> VaultDialogMatch {
        for node in nodes where node.index > 0 {
            if node.role == "AXSheet"
                || node.role == "AXAlert"
                || node.subrole == "AXDialog"
                || node.subrole == "AXSystemDialog"
                || node.subrole == "AXAlert"
                || node.subrole == "AXApplicationAlert" {
                throw Failure("检测到嵌套弹窗或警告框，已拦截")
            }
        }

        func isSecureField(_ node: VaultNodeSnapshot) -> Bool {
            node.role == "AXTextField" && (
                node.subrole == rule.secureField
                || (preset && node.roleDescription == "secure text field")
            )
        }

        let staticLabels = nodes.filter { $0.role == "AXStaticText" }.compactMap(\.staticTextValue)
        let allTextFields = nodes.filter { $0.role == "AXTextField" }
        let secureFields = allTextFields.filter(isSecureField)
        let unlockButtons = nodes.filter { $0.role == "AXButton" && $0.title == rule.button }
        let loginButtons = preset ? nodes.filter { $0.role == "AXButton" && $0.title == loginButtonTitle } : []

        if !unlockButtons.isEmpty && !loginButtons.isEmpty {
            throw Failure("弹窗同时存在解锁与登录按钮，已拦截")
        }
        if unlockButtons.count > 1 || loginButtons.count > 1 {
            throw Failure("解锁或登录按钮不唯一")
        }

        // 路径 1：原有交易锁解锁框（兼容全部预置与自定义条目）
        if let unlockButton = unlockButtons.first, rule.labels.allSatisfy(staticLabels.contains) {
            try ensure(
                allTextFields.count == 1
                    && secureFields.count == 1
                    && secureFields[0].valueSettable
                    && unlockButton.enabled == true,
                "解锁控件不符"
            )
            return VaultDialogMatch(
                mode: .unlock,
                fieldIndex: secureFields[0].index,
                buttonIndex: unlockButton.index,
                submitButtonTitle: rule.button
            )
        }

        // 路径 2：东方财富离线登录弹窗（仅限预置 eastmoney）
        if preset, let loginButton = loginButtons.first {
            for node in nodes {
                let candidateTexts = [
                    node.title,
                    node.staticTextValue,
                    node.descriptionText,
                    node.placeholderText,
                    node.helpText
                ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                for text in candidateTexts {
                    if loginRiskKeywords.contains(where: text.localizedCaseInsensitiveContains) {
                        throw Failure("登录框包含验证码或风控验证控件，已拦截")
                    }
                }
                if node.role == "AXStaticText" || node.role == "AXWindow" {
                    for text in candidateTexts {
                        if loginBlockingTextKeywords.contains(where: text.localizedCaseInsensitiveContains) {
                            throw Failure("登录框存在离线或异常拦截提示，已拦截")
                        }
                    }
                }
            }

            try ensure(secureFields.count == 1, "登录密码框不唯一或不可用")
            let pwdField = secureFields[0]
            try ensure(pwdField.valueSettable, "登录密码框不可写")

            let fieldLabels = [
                pwdField.title,
                pwdField.descriptionText,
                pwdField.placeholderText,
                pwdField.helpText
            ].compactMap { $0 }
            let hasPasswordLabel = fieldLabels.contains(where: { $0.contains(loginPasswordKeyword) })
                || staticLabels.contains(where: { $0.contains(loginPasswordKeyword) })
            try ensure(hasPasswordLabel, "未匹配交易密码输入框")

            let nonSecureTextFields = allTextFields.filter { !isSecureField($0) }
            try ensure(
                nonSecureTextFields.count <= 1 && nonSecureTextFields.allSatisfy { $0.parentRole == "AXComboBox" },
                "登录框包含额外输入框，已拦截"
            )

            let comboBoxes = nodes.filter { $0.role == "AXComboBox" }
            try ensure(comboBoxes.count == 1, "登录账号控件不符")
            let accountFilled = comboBoxes[0].hasNonEmptyValue || nonSecureTextFields.contains(where: \.hasNonEmptyValue)
            try ensure(accountFilled, "登录账号未预填，已拦截")

            try ensure(loginButton.enabled == true, "登录按钮不可用")

            return VaultDialogMatch(
                mode: .login,
                fieldIndex: pwdField.index,
                buttonIndex: loginButton.index,
                submitButtonTitle: loginButtonTitle
            )
        }

        throw Failure("解锁控件不符")
    }
}

/// 提交解锁后的纯轮询判据状态机：支持「原窗口关闭」，并按需支持「原窗口原位切页（仅解锁模式）」。
struct VaultUnlockPollTracker {
    let preset: Bool
    let allowInPlace: Bool
    let requiredStablePolls: Int
    private(set) var closedCount = 0
    private(set) var inPlaceClearedCount = 0

    init(preset: Bool, allowInPlace: Bool = true, requiredStablePolls: Int = 5) {
        self.preset = preset
        self.allowInPlace = allowInPlace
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
                if allowInPlace && probe.unlockFeaturesCleared {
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
    submitButtonTitle: String? = nil,
    maxNodes: Int = 2000
) -> VaultWindowProbe? {
    let requiredLabels = Set(rule.labels)
    let expectedButton = submitButtonTitle ?? rule.button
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
        if role == "AXButton", text == expectedButton { hasSubmitButton = true }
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
    let mode: VaultDialogMode
    let submitButtonTitle: String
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
        let windowSummaries = windows.enumerated().map { idx, element in
            VaultWindowSummary(
                subrole: attribute(element, "AXSubrole") as? String,
                title: attribute(element, "AXTitle") as? String,
                index: idx
            )
        }
        let dialogIndex = try VaultDialogMatcher.selectDialogWindow(from: windowSummaries, rule: rule, preset: preset)
        window = windows[dialogIndex]
        dialogID = try windowNumber(window)
        if !test {
            try ensure(try windowIDs(target.processIdentifier).contains(dialogID),"窗口配对失败")
        }
        var nodes = [AXUIElement]()
        var snapshots = [VaultNodeSnapshot]()
        func visit(_ node: AXUIElement, parentRole: String?) throws {
            try ensure(nodes.count < 120, "对话框结构异常")
            let index = nodes.count
            let role = attribute(node, "AXRole") as? String ?? ""
            let subrole = attribute(node, "AXSubrole") as? String
            let roleDescription = attribute(node, "AXRoleDescription") as? String
            // 不从 AXComboBox 保留 title/value 文本，避免账号明文落入内存快照。
            var title = role == "AXComboBox" ? nil : (attribute(node, "AXTitle") as? String)
            if title == nil, role != "AXComboBox",
               let titleEl = attribute(node, "AXTitleUIElement"),
               CFGetTypeID(titleEl) == AXUIElementGetTypeID() {
                let titleNode = titleEl as! AXUIElement
                title = (attribute(titleNode, "AXValue") as? String) ?? (attribute(titleNode, "AXTitle") as? String)
            }
            let staticTextValue = role == "AXStaticText" ? (attribute(node, "AXValue") as? String) : nil
            let descriptionText = role == "AXComboBox" ? nil : (attribute(node, "AXDescription") as? String)
            let placeholderText = attribute(node, "AXPlaceholderValue") as? String
            let helpText = attribute(node, "AXHelp") as? String
            let enabled = attribute(node, "AXEnabled") as? Bool
            var writable = DarwinBoolean(false)
            let valueSettable = role == "AXTextField"
                && AXUIElementIsAttributeSettable(node, "AXValue" as CFString, &writable) == .success
                && writable.boolValue
            let hasNonEmptyValue: Bool
            if role == "AXComboBox" || (role == "AXTextField" && parentRole == "AXComboBox") {
                let rawValue = (attribute(node, "AXValue") as? String) ?? (role == "AXComboBox" ? (attribute(node, "AXTitle") as? String) : nil)
                hasNonEmptyValue = !(rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            } else {
                hasNonEmptyValue = false
            }
            nodes.append(node)
            snapshots.append(VaultNodeSnapshot(
                role: role,
                subrole: subrole,
                roleDescription: roleDescription,
                title: title,
                staticTextValue: staticTextValue,
                descriptionText: descriptionText,
                placeholderText: placeholderText,
                helpText: helpText,
                enabled: enabled,
                valueSettable: valueSettable,
                hasNonEmptyValue: hasNonEmptyValue,
                parentRole: parentRole,
                index: index
            ))
            for child in attribute(node,"AXChildren") as? [AXUIElement] ?? [] {
                try visit(child, parentRole: role)
            }
        }
        try visit(window, parentRole: nil)
        let match = try VaultDialogMatcher.match(nodes: snapshots, rule: rule, preset: preset)
        mode = match.mode
        submitButtonTitle = match.submitButtonTitle
        field = nodes[match.fieldIndex]
        button = nodes[match.buttonIndex]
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
            throw Failure(mode == .login ? "登录未提交" : "解锁未提交")
        }
        var tracker = VaultUnlockPollTracker(preset: preset, allowInPlace: mode == .unlock)
        let maxPolls = mode == .login ? 60 : 40
        for _ in 0..<maxPolls {
            usleep(200000)
            guard sessionSafe(), let current = roots(ax) else { throw Failure("结果无法核验") }
            let containsOriginal = current.contains(where: { CFEqual($0, window) })
            let otherAllStandard = current.allSatisfy { CFEqual($0, window) || has($0, "AXSubrole", "AXStandardWindow") }
            let probe = containsOriginal ? inspectWindowProbe(window, rule: rule, preset: preset, submitButtonTitle: submitButtonTitle) : nil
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
        throw Failure(mode == .login ? "登录框未关闭" : "解锁框未关闭")
    }
}
