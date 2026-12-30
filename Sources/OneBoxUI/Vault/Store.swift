import Cocoa
import Security
import CryptoKit

struct Failure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}
func ensure(_ valid: Bool, _ message: String) throws {
    if !valid { throw Failure(message) }
}
func checked(_ code: OSStatus) throws {
    try ensure(code == 0, "钥匙串错误 \(code)")
}
func reason(_ error: Error) -> String { (error as? Failure)?.reason ?? "本机状态异常" }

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

struct VaultEntry: Codable, Identifiable {
    let identity: VaultIdentity
    var id: String { identity.id }
    var configured = false
    var enabled = false
    var fused = false
    var log: [String] = []
    var pending: [String] = []
    mutating func record(_ text: String, notify: Bool = true) {
        let line = ISO8601DateFormatter().string(from: Date()) + " " + identity.name + " · " + text
        log = Array((log + [line]).suffix(200))
        if notify { pending.append(line) }
    }
}

private let fm = FileManager.default
struct VaultStore {
    let drillID: UUID?
    static let live = VaultStore(drillID: nil)
    var dir: URL {
        if let drillID { return fm.temporaryDirectory.appendingPathComponent("OneBox-" + drillID.uuidString) }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OneBox/Vault")
    }
    var file: URL { dir.appendingPathComponent("entries.json") }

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
    func put(_ identity: VaultIdentity, bytes: Data) throws {
        try update(identity) { entry in
            try VaultKey(identity).put(bytes, replace: entry.configured)
            entry.configured = true
            entry.enabled = true
            entry.fused = false
            entry.record("已保存并启用，未取用", notify: false)
        }
    }
    func delete(_ identity: VaultIdentity) throws {
        try locked { entries in
            guard let index = entries.firstIndex(where: { $0.identity == identity }) else { throw Failure("条目已变化") }
            try VaultKey(identity).remove()
            if identity == .eastmoney || !entries[index].pending.isEmpty {
                // Pending notices must never prevent revocation, even while offline.
                entries[index] = VaultEntry(identity: identity, pending: entries[index].pending)
            } else { entries.remove(at: index) }
            try save(entries)
        }
    }
}

struct VaultKey {
    let identity: VaultIdentity
    init(_ identity: VaultIdentity) { self.identity = identity }
    func query() throws -> [CFString:Any] {
        let service = "local.luo.onebox.vault." + identity.id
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
        var q = try query()
        if replace {
            let result = SecItemUpdate(q as CFDictionary, [kSecValueData:bytes] as CFDictionary)
            if result != errSecItemNotFound { return try checked(result) }
        }
        q[kSecUseKeychain] = (q.removeValue(forKey: kSecMatchSearchList) as! [SecKeychain])[0]
        q[kSecValueData] = bytes
        try checked(SecItemAdd(q as CFDictionary, nil))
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
func post(_ message: String) -> Bool {
    let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: url) }
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath:"/Applications/Orca.app/Contents/Resources/bin/orca")
    task.arguments = ["bot","post","--to","owner","--bot","珍珠","--text-file",url.path,"--environment","local","--json"]
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    task.standardInput = FileHandle.nullDevice
    do {
        try Data(message.utf8).write(to:url, options:.withoutOverwriting)
        try task.run()
        DispatchQueue.global().asyncAfter(deadline:.now()+20) { if task.isRunning { task.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let response = try JSONSerialization.jsonObject(with:data) as? [String:Any]
        return task.terminationStatus == 0 && response?["ok"] as? Bool == true
    } catch { return false }
}
