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
struct VaultTarget {
    let test: Bool
    let preset: Bool
    let dialogID: CGWindowID
    let app: NSRunningApplication
    let ax: AXUIElement
    let window, field, button: AXUIElement
    let baseline: ScreenLock

    init(_ identity: VaultIdentity, test: Bool) throws {
        self.test = test
        preset = identity == .eastmoney
        let rule = identity.windowRule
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
        belongs(window) && belongs(field) && belongs(button) && !app.isTerminated && !app.isActive && baseline.verified(with: readLock()).state == "unlocked"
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
    func submit(_ store: VaultKey) throws {
        try fill(store)
        guard safe(), AXUIElementPerformAction(button,"AXPress" as CFString) == .success else {
            _ = AXUIElementSetAttributeValue(field,"AXValue" as CFString,"" as CFString)
            throw Failure("解锁未提交")
        }
        var closed = 0
        for _ in 0..<40 {
            usleep(200000)
            guard safe(), let current = roots(ax) else { throw Failure("结果无法核验") }
            if current.contains(where:{ CFEqual($0,window) }) {
                try ensure(current.allSatisfy { CFEqual($0,window) || has($0,"AXSubrole","AXStandardWindow") }, "出现额外对话框")
                closed = 0
            } else {
                try ensure((!preset || !current.isEmpty) && current.allSatisfy { has($0,"AXSubrole","AXStandardWindow") }, "出现异常窗口")
                closed += 1
                if closed == 5 {
                    if !test {
                        let ids = try windowIDs(app.processIdentifier)
                        try ensure((!preset || !ids.isEmpty) && !ids.contains(dialogID), "原窗口关闭未确认")
                    }
                    return
                }
            }
        }
        throw Failure("解锁框未关闭")
    }
}
