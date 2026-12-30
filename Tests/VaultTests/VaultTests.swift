import Foundation
import Testing
@testable import OneBoxUI

@Suite("Vault 原位解锁判据与三通道通知测试")
struct VaultTests {

    private var tradingPage: VaultPageEvidence {
        var page = VaultPageEvidence()
        for title in ["持仓", "资金", "成交"] {
            page.observe(role: "AXButton", subrole: nil, text: title)
        }
        return page
    }

    @Test("空容器、标题栏、确认提示和内联错误均不能触发原位成功")
    func rejectEmptyAndErrorPages() throws {
        var tracker = VaultUnlockPollTracker(preset: true)
        func poll(_ page: VaultPageEvidence) throws -> VaultPollOutcome {
            let probe = VaultWindowProbe(childCount: 165, matchedLabels: [], hasSecureField: false,
                                         hasSubmitButton: false, page: page)
            return try tracker.record(containsOriginalWindow: true, otherWindowsAllStandard: true,
                                      hasAnyWindow: true, originalWindowProbe: probe)
        }
        var blank = VaultPageEvidence()
        blank.observe(role: "AXGroup", subrole: nil, text: nil)
        blank.observe(role: "AXButton", subrole: "AXCloseButton", text: "关闭")
        blank.observe(role: "AXButton", subrole: nil, text: "确定")
        blank.observe(role: "AXButton", subrole: nil, text: "取消")
        blank.observe(role: "AXButton", subrole: nil, text: "重试")
        blank.observe(role: "AXCell", subrole: nil, text: nil)
        for _ in 0..<4 { #expect(try poll(tradingPage) == .pending) }
        for _ in 0..<8 { #expect(try poll(blank) == .pending) }
        #expect(tracker.inPlaceClearedCount == 0)
        for warning in ["交易密码错误", "解锁失败", "会话异常", "Invalid password"] {
            var page = tradingPage
            page.observe(role: "AXStaticText", subrole: nil, text: warning)
            #expect(throws: Failure.self) { _ = try poll(page) }
        }
        var alert = tradingPage
        alert.observe(role: "AXGroup", subrole: "AXApplicationAlert", text: nil)
        #expect(throws: Failure.self) { _ = try poll(alert) }
    }

    // MARK: - 1. 原位切页解锁与密码错误保护

    @Test("原位切页解锁成功：原窗口保留、解锁特征全部消失且稳定 5 轮后判成功")
    func inPlaceUnlockSucceedsAfterFiveStablePolls() throws {
        var tracker = VaultUnlockPollTracker(preset: true)
        let unlockedTradingPage = VaultWindowProbe(
            childCount: 165,
            matchedLabels: [],
            hasSecureField: false,
            hasSubmitButton: false, page: tradingPage
        )
        #expect(unlockedTradingPage.unlockFeaturesCleared)

        for poll in 1...4 {
            let outcome = try tracker.record(
                containsOriginalWindow: true,
                otherWindowsAllStandard: true,
                hasAnyWindow: true,
                originalWindowProbe: unlockedTradingPage
            )
            #expect(outcome == .pending)
            #expect(tracker.inPlaceClearedCount == poll)
        }

        let fifth = try tracker.record(
            containsOriginalWindow: true,
            otherWindowsAllStandard: true,
            hasAnyWindow: true,
            originalWindowProbe: unlockedTradingPage
        )
        #expect(fifth == .completed(.inPlace))
    }

    @Test("解锁框仍在（密码错误或部分特征残留）：轮询不判成功，交由上层触发熔断")
    func wrongPasswordKeepsUnlockControlsAndNeverCompletes() throws {
        var tracker = VaultUnlockPollTracker(preset: true)
        let wrongPasswordProbes: [VaultWindowProbe] = [
            // 完整解锁框仍在
            VaultWindowProbe(childCount: 18, matchedLabels: ["锁定账户：", "交易密码："], hasSecureField: true, hasSubmitButton: true, page: tradingPage),
            // 仅残留安全输入框
            VaultWindowProbe(childCount: 30, matchedLabels: [], hasSecureField: true, hasSubmitButton: false, page: tradingPage),
            // 仅残留一个标签
            VaultWindowProbe(childCount: 30, matchedLabels: ["交易密码："], hasSecureField: false, hasSubmitButton: false, page: tradingPage),
            // 仅残留解锁按钮
            VaultWindowProbe(childCount: 30, matchedLabels: [], hasSecureField: false, hasSubmitButton: true, page: tradingPage),
            // 控件树异常为空（瞬时空白）
            VaultWindowProbe(childCount: 0, matchedLabels: [], hasSecureField: false, hasSubmitButton: false, page: tradingPage),
        ]

        for probe in wrongPasswordProbes {
            #expect(!probe.unlockFeaturesCleared)
            for _ in 0..<10 {
                let outcome = try tracker.record(
                    containsOriginalWindow: true,
                    otherWindowsAllStandard: true,
                    hasAnyWindow: true,
                    originalWindowProbe: probe
                )
                #expect(outcome == .pending)
                #expect(tracker.inPlaceClearedCount == 0)
            }
        }
    }

    @Test("解锁期间出现额外对话框或内嵌弹窗时立即报错拦截")
    func extraDialogOrNestedSheetThrowsImmediately() {
        var tracker = VaultUnlockPollTracker(preset: true)
        let clearedProbe = VaultWindowProbe(childCount: 165, matchedLabels: [], hasSecureField: false, hasSubmitButton: false, page: tradingPage)

        #expect(throws: Failure.self) {
            _ = try tracker.record(
                containsOriginalWindow: true,
                otherWindowsAllStandard: false,
                hasAnyWindow: true,
                originalWindowProbe: clearedProbe
            )
        }

        let nestedSheetProbe = VaultWindowProbe(
            childCount: 120,
            matchedLabels: [],
            hasSecureField: false,
            hasSubmitButton: false,
            hasNestedDialog: true
        )
        #expect(throws: Failure.self) {
            _ = try tracker.record(
                containsOriginalWindow: true,
                otherWindowsAllStandard: true,
                hasAnyWindow: true,
                originalWindowProbe: nestedSheetProbe
            )
        }
    }

    @Test("原位解锁稳定性中断后清零计数，必须重新连续稳定 5 轮")
    func inPlaceStabilityResetsWhenUnlockFeatureReappears() throws {
        var tracker = VaultUnlockPollTracker(preset: true)
        let cleared = VaultWindowProbe(childCount: 165, matchedLabels: [], hasSecureField: false, hasSubmitButton: false, page: tradingPage)
        let stillLocked = VaultWindowProbe(childCount: 14, matchedLabels: ["交易密码："], hasSecureField: true, hasSubmitButton: true, page: tradingPage)

        for _ in 0..<4 {
            let outcome = try tracker.record(
                containsOriginalWindow: true,
                otherWindowsAllStandard: true,
                hasAnyWindow: true,
                originalWindowProbe: cleared
            )
            #expect(outcome == .pending)
        }
        #expect(tracker.inPlaceClearedCount == 4)

        let interrupted = try tracker.record(
            containsOriginalWindow: true,
            otherWindowsAllStandard: true,
            hasAnyWindow: true,
            originalWindowProbe: stillLocked
        )
        #expect(interrupted == .pending)
        #expect(tracker.inPlaceClearedCount == 0)

        for i in 1...5 {
            let outcome = try tracker.record(
                containsOriginalWindow: true,
                otherWindowsAllStandard: true,
                hasAnyWindow: true,
                originalWindowProbe: cleared
            )
            if i < 5 {
                #expect(outcome == .pending)
            } else {
                #expect(outcome == .completed(.inPlace))
            }
        }
    }

    @Test("传统关闭窗口解锁仍保持连续 5 轮确认")
    func windowCloseUnlockSucceedsAfterFiveStablePolls() throws {
        var tracker = VaultUnlockPollTracker(preset: false)
        for i in 1...5 {
            let outcome = try tracker.record(
                containsOriginalWindow: false,
                otherWindowsAllStandard: true,
                hasAnyWindow: true,
                originalWindowProbe: nil
            )
            if i < 5 {
                #expect(outcome == .pending)
            } else {
                #expect(outcome == .completed(.closed))
            }
        }
    }

    // MARK: - 2. 飞书自定义机器人 Webhook 签名与载荷

    @Test("飞书自定义机器人 HMAC-SHA256 Base64 签名严格符合官方规范")
    func feishuWebhookSignMatchesOfficialSpec() {
        let sign = VaultFeishuWebhook.sign(timestamp: 1599360473, secret: Data("demo-secret-key".utf8))
        #expect(sign == "q7yGrDH162Z6e7wOJwqGAM4bJcck2QI2jnyqU2G3zfs=")
    }

    @Test("飞书 Webhook 请求体、URL 校验与响应解析")
    func feishuWebhookPayloadAndValidation() throws {
        // 带加签密钥
        let signedData = try VaultFeishuWebhook.makePayload(
            text: "凭据提醒测试",
            secret: Data("demo-secret-key".utf8),
            timestamp: 1599360473
        )
        let signedJSON = try #require(try JSONSerialization.jsonObject(with: signedData) as? [String: Any])
        #expect(signedJSON["timestamp"] as? String == "1599360473")
        #expect(signedJSON["sign"] as? String == "q7yGrDH162Z6e7wOJwqGAM4bJcck2QI2jnyqU2G3zfs=")
        #expect(signedJSON["msg_type"] as? String == "text")
        let content = try #require(signedJSON["content"] as? [String: String])
        #expect(content["text"] == "凭据提醒测试")

        // 不带加签密钥时不含 timestamp/sign
        let unsignedData = try VaultFeishuWebhook.makePayload(text: "无加签", secret: nil, timestamp: 1599360473)
        let unsignedJSON = try #require(try JSONSerialization.jsonObject(with: unsignedData) as? [String: Any])
        #expect(unsignedJSON["timestamp"] == nil)
        #expect(unsignedJSON["sign"] == nil)

        // URL 校验仅接受 HTTPS
        #expect(VaultFeishuWebhook.validateURL("https://open.feishu.cn/open-apis/bot/v2/hook/abc123") != nil)
        #expect(VaultFeishuWebhook.validateURL("http://open.feishu.cn/open-apis/bot/v2/hook/abc123") == nil)
        #expect(VaultFeishuWebhook.validateURL("not-a-url") == nil)
        #expect(VaultFeishuWebhook.validateURL("   ") == nil)

        #expect(VaultFeishuWebhook.validateURL("https://example.com/open-apis/bot/v2/hook/test") == nil)
        #expect(VaultFeishuWebhook.validateURL("https://open.feishu.cn/") == nil)

        // 响应码解析兼容 v2 (code) 与 v1 (StatusCode)
        #expect(VaultFeishuWebhook.isSuccessResponse(statusCode: 200, data: Data(#"{"code":0,"msg":"success"}"#.utf8)))
        #expect(VaultFeishuWebhook.isSuccessResponse(statusCode: 200, data: Data(#"{"StatusCode":0,"StatusMessage":"success"}"#.utf8)))
        #expect(!VaultFeishuWebhook.isSuccessResponse(statusCode: 200, data: Data(#"{"code":19021,"msg":"sign match fail"}"#.utf8)))
        #expect(!VaultFeishuWebhook.isSuccessResponse(statusCode: 500, data: Data(#"{"code":0}"#.utf8)))
    }

    // MARK: - 3. 通用三通道通知配置与 pending 补投

    @Test("默认通知配置按本机是否安装 Orca 自适应")
    func multiChannelDefaultConfigAdaptsToOrcaPresence() {
        let withOrca = VaultNotifyConfig.defaultConfig(orcaInstalled: true)
        #expect(withOrca.macOSNotificationEnabled)
        #expect(!withOrca.feishuWebhookEnabled)
        #expect(withOrca.orcaBotEnabled)
        #expect(withOrca.orcaBotName == "珍珠")

        let withoutOrca = VaultNotifyConfig.defaultConfig(orcaInstalled: false)
        #expect(withoutOrca.macOSNotificationEnabled)
        #expect(!withoutOrca.feishuWebhookEnabled)
        #expect(!withoutOrca.orcaBotEnabled)
        #expect(withoutOrca.orcaBotName.isEmpty)
    }

    @Test("三通道组合投递：任一已启用通道成功即返回成功，并支持自定义 Orca Bot 名称")
    func multiChannelDeliverySucceedsIfAnyEnabledChannelDelivers() {
        var called: [String] = []
        let notifier = VaultNotifier(
            deliverMacOS: { _ in called.append("macos"); return false },
            deliverFeishu: { _ in called.append("feishu"); return true },
            deliverOrca: { _, bot in called.append("orca:\(bot)"); return false }
        )

        let config = VaultNotifyConfig(
            macOSNotificationEnabled: true,
            feishuWebhookEnabled: true,
            orcaBotEnabled: true,
            orcaBotName: "运维助手"
        )
        #expect(notifier.deliver("测试", config: config))
        #expect(called == ["macos", "feishu", "orca:运维助手"])

        called.removeAll()
        let localFirst = VaultNotifier(
            deliverMacOS: { _ in called.append("macos"); return true },
            deliverFeishu: { _ in called.append("feishu"); return false },
            deliverOrca: { _, _ in called.append("orca"); return false }
        )
        #expect(localFirst.deliver("测试", config: config))
        #expect(called == ["macos", "feishu", "orca"])

        // 全部关闭时返回 false
        called.removeAll()
        let allOff = VaultNotifyConfig(
            macOSNotificationEnabled: false,
            feishuWebhookEnabled: false,
            orcaBotEnabled: false,
            orcaBotName: "运维助手"
        )
        #expect(!notifier.deliver("测试", config: allOff))
        #expect(called.isEmpty)
    }

    @Test("通知配置持久化与待补投队列（失败保留，任一通道成功后清空）")
    func notifyPendingQueueClearedOnSuccessAndRetainedOnFailure() throws {
        let store = VaultStore(drillID: UUID())
        defer { try? FileManager.default.removeItem(at: store.dir) }

        let customConfig = VaultNotifyConfig(
            macOSNotificationEnabled: true,
            feishuWebhookEnabled: true,
            orcaBotEnabled: false,
            orcaBotName: ""
        )
        try store.saveNotifyConfig(customConfig)
        #expect(store.loadNotifyConfig(orcaInstalled: true) == customConfig)

        // 投递失败时保留待补队列
        let failed = try store.notify("eastmoney", test: true) { _ in false }
        #expect(!failed)
        let pendingAfterFail = try store.locked { $0.first(where: { $0.id == "eastmoney" })?.pending.count ?? 0 }
        #expect(pendingAfterFail == 1)

        // 补投成功后队列清空
        var receivedMessage = ""
        let retried = try store.notify("eastmoney", test: false) { msg in
            receivedMessage = msg
            return true
        }
        #expect(retried)
        #expect(receivedMessage.contains("测试提醒"))
        let pendingAfterRetry = try store.locked { $0.first(where: { $0.id == "eastmoney" })?.pending.count ?? -1 }
        #expect(pendingAfterRetry == 0)
        let audit = try store.locked { $0.first?.log ?? [] }
        #expect(audit.count == 1)
        #expect(audit.first?.contains("测试提醒") == true)
    }

    @Test("测试提醒向全部已开启渠道发送本条目的测试消息和积压记录")
    func testReminderIncludesPendingAndAllEnabledChannels() throws {
        let store = VaultStore(drillID: UUID())
        defer { try? FileManager.default.removeItem(at: store.dir) }
        var config = VaultNotifyConfig.defaultConfig(orcaInstalled: false)
        config.feishuWebhookEnabled = true
        try store.saveNotifyConfig(config)
        try store.update(.eastmoney) { $0.record("隔离待补记录") }
        var delivered: [String: String] = [:]
        let notifier = VaultNotifier(
            deliverMacOS: { delivered["macOS"] = $0; return true },
            deliverFeishu: { delivered["group"] = $0; return true },
            deliverOrca: { message, _ in delivered["private"] = message; return true }
        )
        let success = try store.notify("eastmoney", test: true) {
            notifier.deliver($0, config: store.loadNotifyConfig(orcaInstalled: false))
        }
        #expect(success)
        #expect(Set(delivered.keys) == ["macOS", "group"])
        #expect(delivered["macOS"] == delivered["group"])
        #expect(delivered["group"]?.contains("隔离待补记录") == true)
        #expect(delivered["group"]?.contains("测试提醒") == true)
        let pending = try store.locked { $0.first?.pending }
        #expect(pending?.isEmpty == true)
    }

    // MARK: - 4. 选 App 自动生成条目 ID

    @Test("选取应用读取真实 Bundle 元数据，不启动应用且保留用户自定义 ID")
    func pickApplicationMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Demo.app")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "org.example.Demo", "CFBundleDisplayName": "示例应用", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: url.appendingPathComponent("Contents/Info.plist"))
        var entry = VaultIdentity(id: "", name: "", bundleId: "", appPath: "")
        entry.applyApplication(url)
        #expect(entry.name == "示例应用")
        #expect(entry.id == "demo")
        #expect(entry.bundleId == "org.example.Demo")
        #expect(entry.appPath == url.path)
        entry.id = "custom"
        entry.applyApplication(url)
        #expect(entry.id == "custom")
    }

    @Test("选择应用自动生成的默认条目 ID 始终满足小写校验规则")
    func suggestedIDProducesValidLowercaseIdentifiers() throws {
        let id1 = VaultIdentityHelper.suggestedID(
            appName: "招商证券",
            bundleId: "com.cmschina.mac",
            appPath: "/Applications/招商证券.app"
        )
        #expect(id1 == "cmschina")

        let id2 = VaultIdentityHelper.suggestedID(
            appName: "123 Trade",
            bundleId: "com.123trade.app",
            appPath: "/Applications/123 Trade.app"
        )
        #expect(id2.hasPrefix("app-"))

        let id3 = VaultIdentityHelper.suggestedID(
            appName: "Drill Helper",
            bundleId: "com.example.drill-client",
            appPath: "/Applications/Drill Helper.app"
        )
        #expect(!id3.hasPrefix("drill-"))

        let sample = VaultIdentity(
            id: id1,
            name: "招商证券",
            bundleId: "com.cmschina.mac",
            appPath: "/Applications/招商证券.app"
        )
        try sample.validate()
    }
}
