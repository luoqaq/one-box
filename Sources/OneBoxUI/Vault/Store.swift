import Cocoa
import Security
import CryptoKit
import UserNotifications

struct Failure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}
func ensure(_ valid: Bool, _ message: String) throws {
    if !valid { throw Failure(message) }
}
func checked(_ code: OSStatus, signing: VaultSigningIdentity = .current()) throws {
    if code == errSecSuccess { return }
    if code == errSecAuthFailed {
        if signing.usesCDHashKeychainPartition {
            throw Failure("钥匙串授权失效（-25293）：OneBox 已更新或重打包，当前签名与旧钥匙串项不匹配，请在凭据管理中重录密码（非目标客户端密码错误）")
        }
        throw Failure("钥匙串授权被拒绝（-25293）：请检查本机登录钥匙串访问权限（非目标客户端密码错误）")
    }
    throw Failure("钥匙串错误 \(code)")
}
func reason(_ error: Error) -> String { (error as? Failure)?.reason ?? "本机状态异常" }

struct VaultSigningIdentity: Equatable {
    static let cdHashMismatchWarning = "OneBox 已更新，请重录密码刷新钥匙串授权"

    let cdHash: String?
    let teamIdentifier: String?
    let isAppleSigned: Bool

    init(cdHash: String?, teamIdentifier: String?, isAppleSigned: Bool) {
        let trimmedHash = cdHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedTeam = teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cdHash = (trimmedHash?.isEmpty == false) ? trimmedHash : nil
        self.teamIdentifier = (trimmedTeam?.isEmpty == false) ? trimmedTeam : nil
        self.isAppleSigned = isAppleSigned
    }

    /// 无 Apple Team ID 且非 Apple 锚点签名时，macOS securityd 将 login.keychain-db 项的 ACL 分区绑定到二进制 CDHash。
    var usesCDHashKeychainPartition: Bool {
        !isAppleSigned && teamIdentifier == nil
    }

    static func current() -> VaultSigningIdentity {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
            return VaultSigningIdentity(cdHash: nil, teamIdentifier: nil, isAppleSigned: false)
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else {
            return VaultSigningIdentity(cdHash: nil, teamIdentifier: nil, isAppleSigned: false)
        }
        return from(staticCode: staticCode)
    }

    static func from(staticCode: SecStaticCode) -> VaultSigningIdentity {
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        ) == errSecSuccess, let info = infoRef as? [String: Any] else {
            return VaultSigningIdentity(cdHash: nil, teamIdentifier: nil, isAppleSigned: false)
        }
        let cdHash = (info[kSecCodeInfoUnique as String] as? Data)?
            .map { String(format: "%02x", $0) }
            .joined()
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        var appleReq: SecRequirement?
        let isAppleSigned = SecRequirementCreateWithString("anchor apple generic" as CFString, [], &appleReq) == errSecSuccess
            && appleReq.map { SecStaticCodeCheckValidity(staticCode, [], $0) == errSecSuccess } == true
        return VaultSigningIdentity(cdHash: cdHash, teamIdentifier: teamID, isAppleSigned: isAppleSigned)
    }
}

/// 统一的钥匙串项安全写入逻辑：重录或遇 -25293（ACL 失配）时先删后建，确保以当前构建重建 ACL。
enum VaultKeychainUpsert {
    struct Operations {
        let update: () -> OSStatus
        let delete: () -> OSStatus
        let add: () -> OSStatus
    }

    static func execute(
        hasValue: Bool,
        emptyMessage: String,
        recreate: Bool,
        signing: VaultSigningIdentity = .current(),
        ops: Operations
    ) throws {
        try ensure(hasValue, emptyMessage)
        if !recreate {
            let updateStatus = ops.update()
            if updateStatus == errSecSuccess { return }
            if updateStatus != errSecItemNotFound && updateStatus != errSecAuthFailed {
                try checked(updateStatus, signing: signing)
            }
            if updateStatus == errSecAuthFailed {
                let deleteStatus = ops.delete()
                if deleteStatus != errSecItemNotFound {
                    try checked(deleteStatus, signing: signing)
                }
            }
        } else {
            let deleteStatus = ops.delete()
            if deleteStatus != errSecItemNotFound {
                try checked(deleteStatus, signing: signing)
            }
        }
        var addStatus = ops.add()
        if addStatus == errSecDuplicateItem {
            let deleteStatus = ops.delete()
            if deleteStatus != errSecItemNotFound {
                try checked(deleteStatus, signing: signing)
            }
            addStatus = ops.add()
        }
        try checked(addStatus, signing: signing)
    }

    static func putGenericPassword(
        searchQuery: [CFString: Any],
        value: Data,
        emptyMessage: String = "凭据为空",
        recreate: Bool,
        signing: VaultSigningIdentity = .current()
    ) throws {
        var addQuery = searchQuery
        addQuery[kSecUseKeychain] = (addQuery.removeValue(forKey: kSecMatchSearchList) as! [SecKeychain])[0]
        addQuery[kSecValueData] = value
        try execute(
            hasValue: !value.isEmpty,
            emptyMessage: emptyMessage,
            recreate: recreate,
            signing: signing,
            ops: Operations(
                update: { SecItemUpdate(searchQuery as CFDictionary, [kSecValueData: value] as CFDictionary) },
                delete: { SecItemDelete(searchQuery as CFDictionary) },
                add: { SecItemAdd(addQuery as CFDictionary, nil) }
            )
        )
    }
}

struct WindowRule: Codable, Equatable {
    var subrole = "AXDialog"
    var labels = ["锁定账户：", "交易密码："]
    var secureField = "AXSecureTextField"
    var button = "解锁"
}

struct VaultIdentity: Codable, Equatable {
    var id: String
    var name: String
    var bundleId: String
    var appPath: String
    var codeSignRequirement: String?
    var windowRule = WindowRule()

    static let eastmoney = VaultIdentity(id: "eastmoney", name: "东方财富",
        bundleId: "com.eastmoney.explore", appPath: "/Applications/东方财富 2.app",
        codeSignRequirement: #"identifier "com.eastmoney.explore" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists"#)

    mutating func applyApplication(_ url: URL) {
        let previousID = VaultIdentityHelper.suggestedID(appName: self.name, bundleId: self.bundleId, appPath: self.appPath)
        self.appPath = url.path
        let bundle = Bundle(url: url)
        self.bundleId = bundle?.bundleIdentifier ?? ""
        let bundleName = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
        let display = bundleName ?? FileManager.default.displayName(atPath: url.path)
        let cleanName = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
        if !cleanName.isEmpty {
            self.name = cleanName
        }
        if self.id.isEmpty || self.id == previousID {
            self.id = VaultIdentityHelper.suggestedID(
                appName: self.name,
                bundleId: self.bundleId,
                appPath: self.appPath
            )
        }
    }

    func validate() throws {
        if id == Self.eastmoney.id {
            return try ensure(self == .eastmoney, "预置规则不可修改")
        }
        try ensure(id.range(of: #"^[a-z][a-z0-9_-]{0,47}\z"#, options: .regularExpression) != nil &&
                   !id.hasPrefix("drill-"), "ID 请用小写字母开头，限字母、数字、横线和下划线")
        try ensure(!name.isEmpty && name.count <= 48 && !bundleId.isEmpty &&
                   bundleId.lowercased() != Self.eastmoney.bundleId && appPath.hasPrefix("/") &&
                   appPath.hasSuffix(".app") && !windowRule.labels.isEmpty &&
                   windowRule.labels.allSatisfy { !$0.isEmpty } && windowRule.subrole.hasPrefix("AX") &&
                   windowRule.secureField == "AXSecureTextField" && !windowRule.button.isEmpty, "请检查应用和窗口规则")
    }
}

enum VaultIdentityHelper {
    /// 根据应用名称、Bundle ID 或路径生成符合校验规则的默认小写条目 ID。
    static func suggestedID(appName: String, bundleId: String, appPath: String) -> String {
        let bundleParts = bundleId
            .split(separator: ".")
            .map(String.init)
            .filter { !$0.isEmpty }
        let genericSegments: Set<String> = ["com", "cn", "org", "net", "io", "app", "mac", "macos", "desktop", "client", "explore"]
        let meaningfulBundlePart = bundleParts.reversed().first { !genericSegments.contains($0.lowercased()) }
            ?? bundleParts.last

        let fileStem = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        let candidates = [meaningfulBundlePart, appName, fileStem].compactMap { $0 }

        for raw in candidates {
            let cleaned = sanitize(raw)
            if !cleaned.isEmpty { return cleaned }
        }
        return "app"
    }

    private static func sanitize(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var prevSep = false
        for scalar in lowered.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.unicodeScalars.append(scalar)
                prevSep = false
            } else if scalar == "-" || scalar == "_" || scalar == " " || scalar == "." {
                if !out.isEmpty && !prevSep {
                    out.append("-")
                    prevSep = true
                }
            }
        }
        while out.hasSuffix("-") || out.hasSuffix("_") { out.removeLast() }
        guard !out.isEmpty else { return "" }
        if let first = out.unicodeScalars.first, !(first >= "a" && first <= "z") {
            out = "app-" + out
        }
        if out.hasPrefix("drill-") {
            out = "app-" + out
        }
        if out.count > 48 {
            out = String(out.prefix(48))
            while out.hasSuffix("-") || out.hasSuffix("_") { out.removeLast() }
        }
        return out
    }

    /// 根据凭据标签生成应用内唯一、符合小写规则的凭据 ID。
    static func suggestedCredentialID(label: String, existingIDs: Set<String>) -> String {
        let baseRaw = sanitize(label)
        let base = baseRaw.isEmpty ? "cred" : baseRaw
        if !existingIDs.contains(base) {
            return base
        }
        for index in 2...999 {
            let suffix = "-\(index)"
            let trimmedBase = String(base.prefix(max(1, 48 - suffix.count)))
            let candidate = trimmedBase + suffix
            if !existingIDs.contains(candidate) {
                return candidate
            }
        }
        return "cred-\(UUID().uuidString.prefix(8).lowercased())"
    }
}

struct VaultCredentialMeta: Codable, Equatable {
    var account: String?
    var note: String?

    var isEmpty: Bool {
        (account?.isEmpty ?? true) && (note?.isEmpty ?? true)
    }
}

struct VaultCredential: Codable, Identifiable, Equatable {
    static let defaultID = "default"
    static let defaultLabel = "默认凭据"

    var id: String
    var label: String
    var configured: Bool = false
    var hasAccount: Bool = false
    var hasNote: Bool = false
    var enabled: Bool = false
    var fused: Bool = false
    /// 写入密码时当前二进制的公开 CDHash（非敏感信息），用于无 Apple Team ID 签名下提前识别重打包导致的钥匙串 ACL 失配。
    var binaryCDHash: String? = nil
    var log: [String] = []
    var pending: [String] = []

    init(
        id: String = defaultID,
        label: String = defaultLabel,
        configured: Bool = false,
        hasAccount: Bool = false,
        hasNote: Bool = false,
        enabled: Bool = false,
        fused: Bool = false,
        binaryCDHash: String? = nil,
        log: [String] = [],
        pending: [String] = []
    ) {
        self.id = id
        self.label = label
        self.configured = configured
        self.hasAccount = hasAccount
        self.hasNote = hasNote
        self.enabled = enabled
        self.fused = fused
        self.binaryCDHash = binaryCDHash
        self.log = log
        self.pending = pending
    }

    func isKeychainAuthorizationStale(for signing: VaultSigningIdentity = .current()) -> Bool {
        guard configured, signing.usesCDHashKeychainPartition, let currentHash = signing.cdHash else {
            return false
        }
        guard let storedHash = binaryCDHash?.trimmingCharacters(in: .whitespacesAndNewlines), !storedHash.isEmpty else {
            return true
        }
        return storedHash.lowercased() != currentHash.lowercased()
    }

    func validate() throws {
        try ensure(
            id.range(of: #"^[a-z][a-z0-9_-]{0,47}\z"#, options: .regularExpression) != nil,
            "凭据 ID 请用小写字母开头，限字母、数字、横线和下划线"
        )
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        try ensure(!trimmed.isEmpty && trimmed.count <= 48, "凭据名称不能为空且不超过 48 个字符")
    }

    mutating func record(appName: String, _ text: String, notify: Bool = true) {
        let suffix = label == Self.defaultLabel ? "" : "（\(label)）"
        let line = ISO8601DateFormatter().string(from: Date()) + " " + appName + suffix + " · " + text
        log = Array((log + [line]).suffix(200))
        if notify { pending.append(line) }
    }
}

struct VaultEntry: Codable, Identifiable, Equatable {
    let identity: VaultIdentity
    var id: String { identity.id }
    var credentials: [VaultCredential]

    init(identity: VaultIdentity, credentials: [VaultCredential]) {
        self.identity = identity
        self.credentials = credentials.isEmpty ? [VaultCredential()] : credentials
    }

    init(
        identity: VaultIdentity,
        configured: Bool = false,
        enabled: Bool = false,
        fused: Bool = false,
        log: [String] = [],
        pending: [String] = []
    ) {
        self.identity = identity
        self.credentials = [
            VaultCredential(
                id: VaultCredential.defaultID,
                label: VaultCredential.defaultLabel,
                configured: configured,
                enabled: enabled,
                fused: fused,
                log: log,
                pending: pending
            )
        ]
    }

    private enum CodingKeys: String, CodingKey {
        case identity, credentials
        case configured, enabled, fused, log, pending
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identity = try container.decode(VaultIdentity.self, forKey: .identity)
        if let decoded = try container.decodeIfPresent([VaultCredential].self, forKey: .credentials) {
            credentials = decoded.isEmpty ? [VaultCredential()] : decoded
        } else {
            // 平滑兼容旧版单条目 entries.json 格式。
            let configured = try container.decodeIfPresent(Bool.self, forKey: .configured) ?? false
            let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            let fused = try container.decodeIfPresent(Bool.self, forKey: .fused) ?? false
            let log = try container.decodeIfPresent([String].self, forKey: .log) ?? []
            let pending = try container.decodeIfPresent([String].self, forKey: .pending) ?? []
            credentials = [
                VaultCredential(
                    id: VaultCredential.defaultID,
                    label: VaultCredential.defaultLabel,
                    configured: configured,
                    enabled: enabled,
                    fused: fused,
                    log: log,
                    pending: pending
                )
            ]
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identity, forKey: .identity)
        try container.encode(credentials, forKey: .credentials)
    }

    // 应用层聚合状态，供应用导航与向后兼容查询使用。
    var activeCredentialCount: Int { credentials.filter { $0.enabled && !$0.fused }.count }
    var fusedCredentialCount: Int { credentials.filter(\.fused).count }
    var configuredCredentialCount: Int { credentials.filter(\.configured).count }
    var totalPendingCount: Int { credentials.reduce(0) { $0 + $1.pending.count } }

    func hasStaleKeychainAuthorization(for signing: VaultSigningIdentity = .current()) -> Bool {
        credentials.contains { $0.isKeychainAuthorizationStale(for: signing) }
    }

    var configured: Bool {
        get { credentials.contains(where: \.configured) }
        set { if !credentials.isEmpty { credentials[0].configured = newValue } }
    }
    var enabled: Bool {
        get { credentials.contains(where: { $0.enabled && !$0.fused }) }
        set { if !credentials.isEmpty { credentials[0].enabled = newValue } }
    }
    var fused: Bool {
        get { credentials.contains(where: \.fused) }
        set { if !credentials.isEmpty { credentials[0].fused = newValue } }
    }
    var log: [String] {
        get { credentials.first?.log ?? [] }
        set { if !credentials.isEmpty { credentials[0].log = newValue } }
    }
    var pending: [String] {
        get { credentials.flatMap(\.pending) }
        set { if !credentials.isEmpty { credentials[0].pending = newValue } }
    }

    func credential(id: String) -> VaultCredential? {
        credentials.first(where: { $0.id == id })
    }

    mutating func record(_ text: String, notify: Bool = true) {
        if credentials.isEmpty { credentials = [VaultCredential()] }
        credentials[0].record(appName: identity.name, text, notify: notify)
    }
}

// MARK: - 通用三通道通知配置与钥匙串凭据

struct VaultNotifyConfig: Codable, Equatable {
    var macOSNotificationEnabled: Bool
    var feishuWebhookEnabled: Bool
    var orcaBotEnabled: Bool
    var orcaBotName: String

    static func defaultConfig(orcaInstalled: Bool = VaultNotifier.isOrcaInstalled) -> VaultNotifyConfig {
        VaultNotifyConfig(
            macOSNotificationEnabled: true,
            feishuWebhookEnabled: false,
            orcaBotEnabled: orcaInstalled,
            orcaBotName: orcaInstalled ? "珍珠" : ""
        )
    }

    var activeChannelNames: [String] {
        var names: [String] = []
        if macOSNotificationEnabled { names.append("系统通知") }
        if feishuWebhookEnabled { names.append("飞书 Webhook") }
        if orcaBotEnabled && !orcaBotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append("Orca Bot")
        }
        return names
    }
}

struct VaultFeishuWebhookStatus: Equatable {
    let hasWebhookURL: Bool
    let hasSecret: Bool
}

struct VaultNotifySecretKey {
    enum Kind: String {
        case feishuWebhookURL = "feishu.webhook"
        case feishuWebhookSecret = "feishu.secret"
    }

    let kind: Kind
    let drillID: UUID?

    init(_ kind: Kind, drillID: UUID? = nil) {
        self.kind = kind
        self.drillID = drillID
    }

    var serviceName: String {
        if let drillID {
            return "local.luo.onebox.vault.notify.drill.\(drillID.uuidString.lowercased()).\(kind.rawValue)"
        }
        return "local.luo.onebox.vault.notify.\(kind.rawValue)"
    }

    func query() throws -> [CFString: Any] {
        var keychain: SecKeychain?
        try checked(SecKeychainOpen(
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path,
            &keychain
        ))
        guard let keychain else { throw Failure("登录钥匙串不可用") }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: kind.rawValue,
            kSecAttrSynchronizable: false,
            kSecMatchSearchList: [keychain]
        ]
    }

    func put(_ bytes: Data) throws {
        let q = try query()
        try VaultKeychainUpsert.putGenericPassword(
            searchQuery: q,
            value: bytes,
            emptyMessage: "通知配置为空",
            recreate: true
        )
    }

    func remove() throws {
        let q = try query() as CFDictionary
        let code = SecItemDelete(q)
        if code != errSecItemNotFound { try checked(code) }
    }

    func read() throws -> Data? {
        var q = try query()
        var item: CFTypeRef?
        q[kSecReturnData] = true
        let code = SecItemCopyMatching(q as CFDictionary, &item)
        if code == errSecItemNotFound { return nil }
        try checked(code)
        guard let data = item as? Data, !data.isEmpty else { return nil }
        return data
    }

    func exists() -> Bool {
        guard let q = try? query() else { return false }
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
}

enum VaultFeishuWebhook {
    /// 校验飞书自定义机器人 Webhook 地址（强制 HTTPS）。
    static func validateURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "open.feishu.cn",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.path.range(of: #"^/open-apis/bot/v2/hook/[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return url
    }

    /// 飞书官方自定义机器人签名校验：以 `timestamp + "\n" + secret` 作为 HMAC-SHA256 密钥对空串签名并 Base64 编码。
    static func sign(timestamp: Int64, secret: Data) -> String {
        var keyMaterial = Data("\(timestamp)\n".utf8)
        keyMaterial.append(secret)
        defer { keyMaterial.resetBytes(in: 0..<keyMaterial.count) }
        let key = SymmetricKey(data: keyMaterial)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(), using: key)
        return Data(mac).base64EncodedString()
    }

    static func makePayload(text: String, secret: Data?, timestamp: Int64 = Int64(Date().timeIntervalSince1970)) throws -> Data {
        var body: [String: Any] = [
            "msg_type": "text",
            "content": ["text": text]
        ]
        if let secret, !secret.isEmpty {
            body["timestamp"] = String(timestamp)
            body["sign"] = sign(timestamp: timestamp, secret: secret)
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func isSuccessResponse(statusCode: Int, data: Data) -> Bool {
        guard (200..<300).contains(statusCode) else { return false }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let code = json["code"] as? Int { return code == 0 }
        if let status = json["StatusCode"] as? Int { return status == 0 }
        return false
    }

    static func send(url: URL, secret: Data?, text: String, timeout: TimeInterval = 12) -> Bool {
        guard let payload = try? makePayload(text: text, secret: secret) else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload

        final class NoRedirect: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask,
                            willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
                completionHandler(nil)
            }
        }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()

        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  let data else { return }
            box.ok = isSuccessResponse(statusCode: http.statusCode, data: data)
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + timeout + 2) == .success else { return false }
        return box.ok
    }
}

struct VaultNotifier {
    static let orcaBinaryPath = "/Applications/Orca.app/Contents/Resources/bin/orca"
    static var isOrcaInstalled: Bool {
        fm.isExecutableFile(atPath: orcaBinaryPath)
    }

    let deliverMacOS: (String) -> Bool
    let deliverFeishu: (String) -> Bool
    let deliverOrca: (String, String) -> Bool

    init(
        deliverMacOS: @escaping (String) -> Bool,
        deliverFeishu: @escaping (String) -> Bool,
        deliverOrca: @escaping (String, String) -> Bool
    ) {
        self.deliverMacOS = deliverMacOS
        self.deliverFeishu = deliverFeishu
        self.deliverOrca = deliverOrca
    }

    init(store: VaultStore) {
        self.deliverMacOS = { message in
            Self.sendMacOSNotification(message)
        }
        self.deliverFeishu = { message in
            Self.sendFeishuWebhook(message, drillID: store.drillID)
        }
        self.deliverOrca = { message, botName in
            Self.sendOrcaBot(message, botName: botName)
        }
    }

    /// 依次投递所有已启用的通道；只要任一通道成功即返回 true（清空待补队列），全部失败或均未启用则返回 false。
    func deliver(_ message: String, config: VaultNotifyConfig) -> Bool {
        var anySucceeded = false
        if config.macOSNotificationEnabled {
            if deliverMacOS(message) { anySucceeded = true }
        }
        if config.feishuWebhookEnabled {
            if deliverFeishu(message) { anySucceeded = true }
        }
        let bot = config.orcaBotName.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.orcaBotEnabled && !bot.isEmpty {
            if deliverOrca(message, bot) { anySucceeded = true }
        }
        return anySucceeded
    }

    static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    static func requestMacOSNotificationPermissionIfNeeded() async {
        guard canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    static func sendMacOSNotification(_ message: String) -> Bool {
        guard canUseUserNotifications else { return false }
        let center = UNUserNotificationCenter.current()
        let settingsSem = DispatchSemaphore(value: 0)
        final class StatusBox: @unchecked Sendable { var status: UNAuthorizationStatus = .notDetermined }
        let statusBox = StatusBox()

        center.getNotificationSettings { settings in
            statusBox.status = settings.authorizationStatus
            settingsSem.signal()
        }
        guard settingsSem.wait(timeout: .now() + 2) == .success else { return false }
        guard statusBox.status == .authorized || statusBox.status == .provisional else {
            return false
        }

        let content = UNMutableNotificationContent()
        content.title = "OneBox 凭据提醒"
        content.body = message
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "onebox.vault.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        let addSem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable { var ok = false }
        let resultBox = ResultBox()

        center.add(request) { error in
            resultBox.ok = (error == nil)
            addSem.signal()
        }
        guard addSem.wait(timeout: .now() + 2) == .success else { return false }
        return resultBox.ok
    }

    static func sendFeishuWebhook(_ message: String, drillID: UUID?) -> Bool {
        guard var urlData = try? VaultNotifySecretKey(.feishuWebhookURL, drillID: drillID).read() else {
            return false
        }
        defer { urlData.resetBytes(in: 0..<urlData.count) }
        guard let urlText = String(data: urlData, encoding: .utf8),
              let url = VaultFeishuWebhook.validateURL(urlText) else {
            return false
        }
        var secretData: Data?
        do { secretData = try VaultNotifySecretKey(.feishuWebhookSecret, drillID: drillID).read() }
        catch { return false }
        defer {
            if var s = secretData {
                s.resetBytes(in: 0..<s.count)
                secretData = nil
            }
        }
        return VaultFeishuWebhook.send(url: url, secret: secretData, text: message)
    }

    static func sendOrcaBot(_ message: String, botName: String) -> Bool {
        guard isOrcaInstalled else { return false }
        let trimmedBot = botName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBot.isEmpty else { return false }

        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: url) }
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: orcaBinaryPath)
        task.arguments = ["bot", "post", "--to", "owner", "--bot", trimmedBot, "--text-file", url.path, "--environment", "local", "--json"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do {
            try Data(message.utf8).write(to: url, options: .withoutOverwriting)
            try task.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if task.isRunning { task.terminate() } }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return task.terminationStatus == 0 && response?["ok"] as? Bool == true
        } catch { return false }
    }
}

private let fm = FileManager.default
struct VaultStore {
    let drillID: UUID?
    let signing: VaultSigningIdentity
    static var live: VaultStore { VaultStore(drillID: nil) }

    init(drillID: UUID? = nil, signing: VaultSigningIdentity = .current()) {
        self.drillID = drillID
        self.signing = signing
    }
    var dir: URL {
        if let drillID { return fm.temporaryDirectory.appendingPathComponent("OneBox-" + drillID.uuidString) }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OneBox/Vault")
    }
    var file: URL { dir.appendingPathComponent("entries.json") }
    var notifyConfigFile: URL { dir.appendingPathComponent("notify.json") }

    func locked<T>(_ body: (inout [VaultEntry]) throws -> T) throws -> T {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(dir.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        try ensure(fd >= 0, "状态不可用")
        defer { close(fd) }
        try ensure(flock(fd, LOCK_EX | LOCK_NB) == 0, "正在处理，请稍后刷新")
        var entries = fm.fileExists(atPath: file.path) ?
            try JSONDecoder().decode([VaultEntry].self, from: Data(contentsOf: file)) : [VaultEntry(identity: .eastmoney)]
        try ensure(Set(entries.map(\.id)).count == entries.count && entries.first?.identity == .eastmoney, "配置异常")
        for entry in entries {
            try ensure(!entry.credentials.isEmpty && Set(entry.credentials.map(\.id)).count == entry.credentials.count, "凭据配置异常")
            for cred in entry.credentials {
                try cred.validate()
            }
            if let drillID, entry.identity == fixtureIdentity(drillID) { continue }
            try entry.identity.validate()
        }
        return try body(&entries)
    }
    func save(_ entries: [VaultEntry]) throws {
        try JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
    func add(_ identity: VaultIdentity) throws {
        if drillID.map(fixtureIdentity) != identity { try identity.validate() }
        try locked { entries in
            try ensure(!entries.contains { $0.id == identity.id }, "ID 已存在")
            entries.append(VaultEntry(identity: identity))
            try save(entries)
        }
    }
    func update(_ identity: VaultIdentity, _ change: (inout VaultEntry) throws -> Void) throws {
        try locked { entries in
            guard let index = entries.firstIndex(where: { $0.identity == identity }) else { throw Failure("条目已变化") }
            try change(&entries[index])
            try save(entries)
        }
    }
    func addCredential(to identity: VaultIdentity, id: String, label: String) throws -> VaultCredential {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cred = VaultCredential(id: id.trimmingCharacters(in: .whitespacesAndNewlines), label: trimmedLabel)
        try cred.validate()
        try update(identity) { entry in
            try ensure(!entry.credentials.contains(where: { $0.id == cred.id }), "凭据 ID 已存在")
            entry.credentials.append(cred)
        }
        return cred
    }
    func updateCredential(
        _ identity: VaultIdentity,
        credentialID: String = VaultCredential.defaultID,
        _ change: (inout VaultCredential) throws -> Void
    ) throws {
        try update(identity) { entry in
            guard let index = entry.credentials.firstIndex(where: { $0.id == credentialID }) else {
                throw Failure("凭据已变化")
            }
            try change(&entry.credentials[index])
            try entry.credentials[index].validate()
        }
    }
    func put(_ identity: VaultIdentity, credentialID: String = VaultCredential.defaultID, bytes: Data) throws {
        let currentHash = signing.cdHash
        try updateCredential(identity, credentialID: credentialID) { cred in
            try VaultKey(identity, credentialID: credentialID, drillID: drillID).put(bytes, replace: cred.configured)
            cred.configured = true
            cred.enabled = true
            cred.fused = false
            cred.binaryCDHash = currentHash
            cred.record(appName: identity.name, "已保存并启用，未取用", notify: false)
        }
    }
    func setCredentialEnabled(
        _ identity: VaultIdentity,
        credentialID: String = VaultCredential.defaultID,
        expectedEnabled: Bool,
        expectedFused: Bool
    ) throws {
        let activeSigning = signing
        try updateCredential(identity, credentialID: credentialID) { current in
            try ensure(
                current.configured && current.enabled == expectedEnabled && current.fused == expectedFused,
                "状态变化，请刷新"
            )
            let nextEnabled = !current.enabled
            if nextEnabled && current.isKeychainAuthorizationStale(for: activeSigning) {
                throw Failure(VaultSigningIdentity.cdHashMismatchWarning)
            }
            current.enabled = nextEnabled
            current.fused = false
            current.record(appName: identity.name, current.enabled ? "手动启用" : "手动停用", notify: false)
        }
    }
    func saveCredential(
        _ identity: VaultIdentity,
        credentialID: String,
        label: String? = nil,
        passwordBytes: Data? = nil,
        accountBytes: Data? = nil,
        clearAccount: Bool = false,
        noteBytes: Data? = nil,
        clearNote: Bool = false
    ) throws {
        let currentHash = signing.cdHash
        try updateCredential(identity, credentialID: credentialID) { cred in
            if let label {
                let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                try ensure(!trimmed.isEmpty && trimmed.count <= 48, "凭据名称不能为空且不超过 48 个字符")
                cred.label = trimmed
            }

            let hasNewPassword = (passwordBytes?.isEmpty == false)
            if !cred.configured && !hasNewPassword {
                throw Failure("请先设置解锁密码")
            }

            if let passwordBytes, !passwordBytes.isEmpty {
                try VaultKey(identity, credentialID: credentialID, drillID: drillID).put(passwordBytes, replace: cred.configured)
                cred.configured = true
                cred.enabled = true
                cred.fused = false
                cred.binaryCDHash = currentHash
            }

            let metaKey = VaultCredentialMetaKey(identity, credentialID: credentialID, drillID: drillID)
            let updatingAccount = clearAccount || (accountBytes?.isEmpty == false)
            let updatingNote = clearNote || (noteBytes?.isEmpty == false)

            if updatingAccount || updatingNote {
                var currentMeta = (try? metaKey.read()) ?? VaultCredentialMeta()
                if clearAccount {
                    currentMeta.account = nil
                } else if let accountBytes, !accountBytes.isEmpty {
                    currentMeta.account = String(decoding: accountBytes, as: UTF8.self)
                }
                if clearNote {
                    currentMeta.note = nil
                } else if let noteBytes, !noteBytes.isEmpty {
                    currentMeta.note = String(decoding: noteBytes, as: UTF8.self)
                }

                if currentMeta.isEmpty {
                    try metaKey.remove()
                    cred.hasAccount = false
                    cred.hasNote = false
                } else {
                    try metaKey.put(currentMeta)
                    cred.hasAccount = !(currentMeta.account?.isEmpty ?? true)
                    cred.hasNote = !(currentMeta.note?.isEmpty ?? true)
                }
            }

            if hasNewPassword {
                cred.record(appName: identity.name, "已保存并启用，未取用", notify: false)
            } else {
                cred.record(appName: identity.name, "已更新凭据信息，未取用", notify: false)
            }
        }
    }
    func deleteCredential(_ identity: VaultIdentity, credentialID: String) throws {
        try locked { entries in
            guard let appIndex = entries.firstIndex(where: { $0.identity == identity }),
                  let credIndex = entries[appIndex].credentials.firstIndex(where: { $0.id == credentialID }) else {
                throw Failure("凭据已变化")
            }
            try VaultKey(identity, credentialID: credentialID, drillID: drillID).remove()
            try VaultCredentialMetaKey(identity, credentialID: credentialID, drillID: drillID).remove()
            let existing = entries[appIndex].credentials[credIndex]
            if entries[appIndex].credentials.count == 1 || !existing.pending.isEmpty {
                entries[appIndex].credentials[credIndex] = VaultCredential(
                    id: existing.id,
                    label: existing.label,
                    pending: existing.pending
                )
            } else {
                entries[appIndex].credentials.remove(at: credIndex)
            }
            try save(entries)
        }
    }
    func delete(_ identity: VaultIdentity) throws {
        try locked { entries in
            guard let index = entries.firstIndex(where: { $0.identity == identity }) else { throw Failure("条目已变化") }
            for cred in entries[index].credentials {
                try VaultKey(identity, credentialID: cred.id, drillID: drillID).remove()
                try VaultCredentialMetaKey(identity, credentialID: cred.id, drillID: drillID).remove()
            }
            let pendingCreds = entries[index].credentials.compactMap { cred -> VaultCredential? in
                guard !cred.pending.isEmpty else { return nil }
                return VaultCredential(id: cred.id, label: cred.label, pending: cred.pending)
            }
            if identity == .eastmoney || !pendingCreds.isEmpty {
                // Pending notices must never prevent revocation, even while offline.
                entries[index] = VaultEntry(
                    identity: identity,
                    credentials: pendingCreds.isEmpty ? [VaultCredential()] : pendingCreds
                )
            } else {
                entries.remove(at: index)
            }
            try save(entries)
        }
    }

    func loadNotifyConfig(orcaInstalled: Bool = VaultNotifier.isOrcaInstalled) -> VaultNotifyConfig {
        guard fm.fileExists(atPath: notifyConfigFile.path),
              let data = try? Data(contentsOf: notifyConfigFile),
              let config = try? JSONDecoder().decode(VaultNotifyConfig.self, from: data) else {
            return .defaultConfig(orcaInstalled: orcaInstalled)
        }
        return config
    }

    func saveNotifyConfig(_ config: VaultNotifyConfig) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(config).write(to: notifyConfigFile, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: notifyConfigFile.path)
    }

    func feishuWebhookStatus() -> VaultFeishuWebhookStatus {
        VaultFeishuWebhookStatus(
            hasWebhookURL: VaultNotifySecretKey(.feishuWebhookURL, drillID: drillID).exists(),
            hasSecret: VaultNotifySecretKey(.feishuWebhookSecret, drillID: drillID).exists()
        )
    }

    func saveFeishuWebhook(urlBytes: Data, secretBytes: Data?, clearSecret: Bool = false) throws {
        let urlText = String(decoding: urlBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !urlText.isEmpty {
            guard VaultFeishuWebhook.validateURL(urlText) != nil else {
                throw Failure("请输入有效的 https:// 飞书 Webhook 地址")
            }
            var cleanURL = Data(urlText.utf8)
            defer { cleanURL.resetBytes(in: 0..<cleanURL.count) }
            try VaultNotifySecretKey(.feishuWebhookURL, drillID: drillID).put(cleanURL)
        } else if !VaultNotifySecretKey(.feishuWebhookURL, drillID: drillID).exists() {
            throw Failure("请输入有效的 https:// 飞书 Webhook 地址")
        }

        if clearSecret {
            try VaultNotifySecretKey(.feishuWebhookSecret, drillID: drillID).remove()
        } else if let secretBytes, !secretBytes.isEmpty {
            try VaultNotifySecretKey(.feishuWebhookSecret, drillID: drillID).put(secretBytes)
        }
    }

    func clearFeishuWebhook() throws {
        try VaultNotifySecretKey(.feishuWebhookURL, drillID: drillID).remove()
        try VaultNotifySecretKey(.feishuWebhookSecret, drillID: drillID).remove()
    }
}

struct VaultKey {
    let identity: VaultIdentity
    let credentialID: String
    let drillID: UUID?

    init(_ identity: VaultIdentity, credentialID: String = VaultCredential.defaultID, drillID: UUID? = nil) {
        self.identity = identity
        self.credentialID = credentialID
        self.drillID = drillID
    }

    var serviceName: String {
        let prefix = drillID.map { "local.luo.onebox.vault.drill.\($0.uuidString.lowercased())." }
            ?? "local.luo.onebox.vault."
        if credentialID == VaultCredential.defaultID {
            return prefix + identity.id
        }
        return prefix + identity.id + "." + credentialID
    }

    func query() throws -> [CFString:Any] {
        let service = serviceName
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let account = Data(SHA256.hash(data: try encoder.encode(identity))).base64EncodedString()
        var keychain: SecKeychain?
        try checked(SecKeychainOpen(fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path, &keychain))
        guard let keychain else { throw Failure("登录钥匙串不可用") }
        return [kSecClass:kSecClassGenericPassword, kSecAttrService:service,
                kSecAttrAccount:account, kSecAttrSynchronizable:false, kSecMatchSearchList:[keychain]]
    }
    func put(_ bytes: Data, replace: Bool) throws {
        let q = try query()
        try VaultKeychainUpsert.putGenericPassword(
            searchQuery: q,
            value: bytes,
            emptyMessage: "凭据为空",
            recreate: replace
        )
    }
    func remove() throws {
        let q = try query() as CFDictionary
        let code = SecItemDelete(q)
        if code != errSecItemNotFound { try checked(code) }
        try ensure(SecItemCopyMatching(q, nil) == errSecItemNotFound, "删除未确认")
    }
    func read() throws -> Data {
        var q = try query(), item: CFTypeRef?
        q[kSecReturnData] = true
        try checked(SecItemCopyMatching(q as CFDictionary, &item))
        guard let bytes = item as? Data, !bytes.isEmpty else { throw Failure("凭据为空") }
        return bytes
    }
}

struct VaultCredentialMetaKey {
    let identity: VaultIdentity
    let credentialID: String
    let drillID: UUID?

    init(_ identity: VaultIdentity, credentialID: String = VaultCredential.defaultID, drillID: UUID? = nil) {
        self.identity = identity
        self.credentialID = credentialID
        self.drillID = drillID
    }

    var serviceName: String {
        let prefix = drillID.map { "local.luo.onebox.vault.meta.drill.\($0.uuidString.lowercased())." }
            ?? "local.luo.onebox.vault.meta."
        return prefix + identity.id + "." + credentialID
    }

    func query() throws -> [CFString: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let account = Data(SHA256.hash(data: try encoder.encode(identity))).base64EncodedString()
        var keychain: SecKeychain?
        try checked(SecKeychainOpen(
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path,
            &keychain
        ))
        guard let keychain else { throw Failure("登录钥匙串不可用") }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: false,
            kSecMatchSearchList: [keychain]
        ]
    }

    func put(_ meta: VaultCredentialMeta) throws {
        var bytes = try JSONEncoder().encode(meta)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let q = try query()
        try VaultKeychainUpsert.putGenericPassword(
            searchQuery: q,
            value: bytes,
            emptyMessage: "凭据元数据为空",
            recreate: true
        )
    }

    func remove() throws {
        let q = try query() as CFDictionary
        let code = SecItemDelete(q)
        if code != errSecItemNotFound { try checked(code) }
    }

    func read() throws -> VaultCredentialMeta? {
        var q = try query()
        var item: CFTypeRef?
        q[kSecReturnData] = true
        let code = SecItemCopyMatching(q as CFDictionary, &item)
        if code == errSecItemNotFound { return nil }
        try checked(code)
        guard var data = item as? Data, !data.isEmpty else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        return try JSONDecoder().decode(VaultCredentialMeta.self, from: data)
    }
}
