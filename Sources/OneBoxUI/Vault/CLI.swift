import Cocoa

struct VaultTargetLocator: Equatable {
    let appID: String
    let credentialID: String?

    static func parse(id: String, credential: String?) throws -> VaultTargetLocator {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCred = credential?.trimmingCharacters(in: .whitespacesAndNewlines)
        try ensure(!trimmedID.isEmpty, "参数错误")
        if let slash = trimmedID.firstIndex(of: "/") {
            try ensure(trimmedCred == nil || trimmedCred?.isEmpty == true, "请勿同时使用 app/credential 和 --credential")
            let app = String(trimmedID[..<slash])
            let cred = String(trimmedID[trimmedID.index(after: slash)...])
            try ensure(!app.isEmpty && !cred.isEmpty && !cred.contains("/"), "参数错误")
            return VaultTargetLocator(appID: app, credentialID: cred)
        }
        if let trimmedCred, !trimmedCred.isEmpty {
            return VaultTargetLocator(appID: trimmedID, credentialID: trimmedCred)
        }
        return VaultTargetLocator(appID: trimmedID, credentialID: nil)
    }
}

extension VaultStore {
    static func resolveCredential(
        in entries: [VaultEntry],
        id: String,
        credentialID: String? = nil
    ) throws -> (appIndex: Int, credIndex: Int) {
        let locator = try VaultTargetLocator.parse(id: id, credential: credentialID)
        guard let appIndex = entries.firstIndex(where: { $0.id == locator.appID }) else {
            throw Failure("条目不存在")
        }
        let creds = entries[appIndex].credentials
        if let requestedCred = locator.credentialID {
            guard let credIndex = creds.firstIndex(where: { $0.id == requestedCred }) else {
                throw Failure("凭据不存在")
            }
            return (appIndex, credIndex)
        }
        try ensure(creds.count == 1, "该应用包含多个凭据，请使用 --credential 指定凭据 ID")
        return (appIndex, 0)
    }

    func notify(_ id: String, credentialID: String? = nil, test: Bool, deliver: ((String) -> Bool)? = nil) throws -> Bool {
        let send: (String) -> Bool = deliver ?? { message in
            VaultNotifier(store: self).deliver(message, config: self.loadNotifyConfig())
        }
        let resolved: (identity: VaultIdentity, credID: String) = try locked { entries in
            let (appIndex, credIndex) = try Self.resolveCredential(in: entries, id: id, credentialID: credentialID)
            let appName = entries[appIndex].identity.name
            if test {
                entries[appIndex].credentials[credIndex].record(appName: appName, "来源：本人 目的：测试提醒 结果：未取用")
                try save(entries)
            }
            return (entries[appIndex].identity, entries[appIndex].credentials[credIndex].id)
        }
        // Network waits must not block disabling or removing credentials.
        let lockFile = "notify-" + resolved.identity.id + "-" + resolved.credID
        let fd = open(dir.appendingPathComponent(lockFile).path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try ensure(fd >= 0, "通知队列不可用")
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        while true {
            let batch = try locked { entries in
                let cred = entries.first(where: { $0.identity == resolved.identity })?.credential(id: resolved.credID)
                return Array(cred?.pending.prefix(12) ?? [])
            }
            if batch.isEmpty { return true }
            guard send("凭据提醒\n" + batch.joined(separator: "\n")) else { return false }
            try updateCredential(resolved.identity, credentialID: resolved.credID) { cred in
                try ensure(cred.pending.starts(with: batch), "通知队列已变化")
                cred.pending.removeFirst(batch.count)
            }
        }
    }

    func unlock(id: String, credentialID: String? = nil, caller: String, purpose: String, dry: Bool) throws -> Int32 {
        let source = ["Agent","脚本","珍珠","Orca","orca","本人","eastmoney","隔离演练"].contains(caller) ? caller : "其他来源（脱敏）"
        let goal = ["读取持仓","查询持仓","查询资金","查询委托","查询成交","隔离演练","状态检查","应用解锁"].contains(purpose) ? purpose : "其他用途（脱敏）"
        let prefix = "来源：\(source) 目的：\(goal) 结果："
        var resolvedAppID = ""
        var resolvedCredID = ""
        let status: Int32 = try locked { entries in
            let (appIndex, credIndex) = try Self.resolveCredential(in: entries, id: id, credentialID: credentialID)
            let identity = entries[appIndex].identity
            let credID = entries[appIndex].credentials[credIndex].id
            resolvedAppID = identity.id
            resolvedCredID = credID
            if let drillID { try ensure(identity == fixtureIdentity(drillID), "演练身份不符") }
            if dry {
                _ = try VaultTarget(identity, test: false)
                let cred = entries[appIndex].credentials[credIndex]
                print("匹配解锁框，未取用。凭据=\(cred.id) 启用=\(cred.enabled) 熔断=\(cred.fused)")
                return 0
            }
            var result: String, code: Int32 = 2
            let currentCred = entries[appIndex].credentials[credIndex]
            if currentCred.fused { result = "熔断拦截" }
            else if !currentCred.enabled || !currentCred.configured { result = "停用拦截" }
            else {
                // Persist before any target or keychain access. A crash must not permit a retry.
                entries[appIndex].credentials[credIndex].enabled = false
                entries[appIndex].credentials[credIndex].fused = true
                let original = entries[appIndex].credentials[credIndex]
                entries[appIndex].credentials[credIndex].record(appName: identity.name, prefix + "取用中断，已熔断")
                try save(entries)
                entries[appIndex].credentials[credIndex] = original
                do {
                    let target = try VaultTarget(identity, test: drillID != nil)
                    let completion = try target.submit(VaultKey(identity, credentialID: credID, drillID: drillID))
                    entries[appIndex].credentials[credIndex].enabled = true
                    entries[appIndex].credentials[credIndex].fused = false
                    result = completion == .inPlace ? "已原位解锁" : "解锁框已关闭"
                    code = 0
                } catch { result = reason(error) + "，已停用并熔断" }
            }
            entries[appIndex].credentials[credIndex].record(appName: identity.name, prefix + result)
            try save(entries)
            print(result)
            return code
        }
        if !dry && drillID == nil {
            print((try? notify(resolvedAppID, credentialID: resolvedCredID, test: false)) == true ? "通知 ok: true" : "通知待补投")
        }
        return status
    }
}

private struct CredentialSummary: Encodable {
    let id, label: String
    let configured, hasAccount, hasNote, enabled, fused: Bool
    let pending: Int

    init(_ cred: VaultCredential) {
        id = cred.id
        label = cred.label
        configured = cred.configured
        hasAccount = cred.hasAccount
        hasNote = cred.hasNote
        enabled = cred.enabled
        fused = cred.fused
        pending = cred.pending.count
    }
}

private struct CredentialStatusSummary: Encodable {
    let appId, appName, id, label: String
    let configured, hasAccount, hasNote, enabled, fused: Bool
    let pending: Int

    init(entry: VaultEntry, credential: VaultCredential) {
        appId = entry.id
        appName = entry.identity.name
        id = credential.id
        label = credential.label
        configured = credential.configured
        hasAccount = credential.hasAccount
        hasNote = credential.hasNote
        enabled = credential.enabled
        fused = credential.fused
        pending = credential.pending.count
    }
}

private struct AppSummary: Encodable {
    let id, name: String
    let configured, enabled, fused: Bool
    let pending: Int
    let credentials: [CredentialSummary]

    init(_ entry: VaultEntry) {
        id = entry.id
        name = entry.identity.name
        configured = entry.configured
        enabled = entry.enabled
        fused = entry.fused
        pending = entry.totalPendingCount
        credentials = entry.credentials.map(CredentialSummary.init)
    }
}

public func runVault(_ args: [String]) -> Int32 {
    umask(0o077)
    var limits = rlimit(rlim_cur: 0, rlim_max: 0)
    setrlimit(RLIMIT_CORE, &limits)
    do {
        try checked(SecKeychainSetUserInteractionAllowed(false))
        let store = VaultStore.live
        var input = args[...]
        let command = input.popFirst()
        if command == "drill", input.isEmpty { try drill(); return 0 }
        if command == "drill-child", input.count == 1, let uuid = UUID(uuidString: input.first!) {
            return try VaultStore(drillID: uuid).unlock(id: fixtureIdentity(uuid).id, caller: "隔离演练", purpose: "隔离演练", dry: false)
        }
        var options = [String:String]()
        while let key = input.popFirst() {
            guard options[key] == nil else { throw Failure("参数重复") }
            if ["--dry-run","--json"].contains(key) { options[key] = ""; continue }
            guard ["--purpose","--caller","--id","--credential"].contains(key), let value = input.popFirst(),
                  !value.isEmpty, !value.hasPrefix("--") else { throw Failure("参数错误") }
            options[key] = value
        }
        let id = options["--id"] ?? ""
        let credential = options["--credential"]
        let keys = Set(options.keys)
        switch command {
        case "list" where keys == ["--json"]:
            let rows = try store.locked { $0.map(AppSummary.init) }
            let data = try JSONEncoder().encode(rows)
            print(String(decoding: data, as: UTF8.self))
        case "status" where keys == ["--json","--id"] || keys == ["--json","--id","--credential"]:
            let locator = try VaultTargetLocator.parse(id: id, credential: credential)
            let data: Data = try store.locked { entries in
                guard let entry = entries.first(where: { $0.id == locator.appID }) else {
                    throw Failure("条目不存在")
                }
                if let credID = locator.credentialID {
                    guard let cred = entry.credential(id: credID) else {
                        throw Failure("凭据不存在")
                    }
                    return try JSONEncoder().encode(CredentialStatusSummary(entry: entry, credential: cred))
                }
                return try JSONEncoder().encode(AppSummary(entry))
            }
            print(String(decoding: data, as: UTF8.self))
        case "test-notify" where keys == ["--id"] || keys == ["--id","--credential"]:
            try ensure(try store.notify(id, credentialID: credential, test: true), "通知待补投")
            print("ok: true")
        case "unlock" where !id.isEmpty && !keys.contains("--json"):
            guard let caller = options["--caller"], let purpose = options["--purpose"] else { throw Failure("需指定来源和用途") }
            return try store.unlock(id: id, credentialID: credential, caller: caller, purpose: purpose, dry: keys.contains("--dry-run"))
        default: throw Failure("参数错误")
        }
        return 0
    } catch { print(reason(error)); return 1 }
}
