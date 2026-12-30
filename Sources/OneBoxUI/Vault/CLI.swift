import Cocoa

extension VaultStore {
    func notify(_ id: String, test: Bool, deliver: ((String) -> Bool)? = nil) throws -> Bool {
        let send: (String) -> Bool = deliver ?? { message in
            VaultNotifier(store: self).deliver(message, config: self.loadNotifyConfig())
        }
        let identity = try locked { entries in
            guard let i = entries.firstIndex(where: { $0.id == id }) else { throw Failure("条目不存在") }
            if test {
                entries[i].record("来源：本人 目的：测试提醒 结果：未取用")
                try save(entries)
            }
            return entries[i].identity
        }
        // Network waits must not block disabling or removing credentials.
        let fd = open(dir.appendingPathComponent("notify-" + id).path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try ensure(fd >= 0, "通知队列不可用")
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        while true {
            let batch = try locked { entries in
                Array(entries.first(where: { $0.identity == identity })?.pending.prefix(12) ?? [])
            }
            if batch.isEmpty { return true }
            guard send("凭据提醒\n" + batch.joined(separator: "\n")) else { return false }
            try update(identity) { entry in
                try ensure(entry.pending.starts(with: batch), "通知队列已变化")
                entry.pending.removeFirst(batch.count)
            }
        }
    }

    func unlock(id: String, caller: String, purpose: String, dry: Bool) throws -> Int32 {
        let source = ["Agent","脚本","珍珠","Orca","orca","本人","eastmoney","隔离演练"].contains(caller) ? caller : "其他来源（脱敏）"
        let goal = ["读取持仓","查询持仓","查询资金","查询委托","查询成交","隔离演练","状态检查","应用解锁"].contains(purpose) ? purpose : "其他用途（脱敏）"
        let prefix = "来源：\(source) 目的：\(goal) 结果："
        let status: Int32 = try locked { entries in
            guard let i = entries.firstIndex(where: { $0.id == id }) else { throw Failure("条目不存在") }
            let identity = entries[i].identity
            if let drillID { try ensure(identity == fixtureIdentity(drillID), "演练身份不符") }
            if dry {
                _ = try VaultTarget(identity, test: false)
                print("匹配解锁框，未取用。启用=\(entries[i].enabled) 熔断=\(entries[i].fused)")
                return 0
            }
            var result: String, code: Int32 = 2
            if entries[i].fused { result = "熔断拦截" }
            else if !entries[i].enabled || !entries[i].configured { result = "停用拦截" }
            else {
                // Persist before any target or keychain access. A crash must not permit a retry.
                entries[i].enabled = false
                entries[i].fused = true
                let original = entries[i]
                entries[i].record(prefix + "取用中断，已熔断")
                try save(entries)
                entries[i] = original
                do {
                    let target = try VaultTarget(identity, test: drillID != nil)
                    let completion = try target.submit(VaultKey(identity))
                    entries[i].enabled = true
                    entries[i].fused = false
                    result = completion == .inPlace ? "已原位解锁" : "解锁框已关闭"
                    code = 0
                } catch { result = reason(error) + "，已停用并熔断" }
            }
            entries[i].record(prefix + result)
            try save(entries)
            print(result)
            return code
        }
        if !dry && drillID == nil {
            print((try? notify(id, test: false)) == true ? "通知 ok: true" : "通知待补投")
        }
        return status
    }
}

private struct Summary: Encodable {
    let id, name: String
    let configured, enabled, fused: Bool
    let pending: Int
    init(_ entry: VaultEntry) {
        id = entry.id
        name = entry.identity.name
        configured = entry.configured
        enabled = entry.enabled
        fused = entry.fused
        pending = entry.pending.count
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
            guard ["--purpose","--caller","--id"].contains(key), let value = input.popFirst(),
                  !value.isEmpty, !value.hasPrefix("--") else { throw Failure("参数错误") }
            options[key] = value
        }
        let id = options["--id"] ?? ""
        let keys = Set(options.keys)
        switch command {
        case "list" where keys == ["--json"], "status" where keys == ["--json","--id"]:
            let rows = try store.locked { $0.map(Summary.init) }
            let data: Data
            if command == "list" { data = try JSONEncoder().encode(rows) }
            else {
                guard let row = rows.first(where: { $0.id == id }) else { throw Failure("条目不存在") }
                data = try JSONEncoder().encode(row)
            }
            print(String(decoding: data, as: UTF8.self))
        case "test-notify" where keys == ["--id"]:
            try ensure(try store.notify(id, test: true), "通知待补投")
            print("ok: true")
        case "unlock" where !id.isEmpty && !keys.contains("--json"):
            guard let caller = options["--caller"], let purpose = options["--purpose"] else { throw Failure("需指定来源和用途") }
            return try store.unlock(id: id, caller: caller, purpose: purpose, dry: keys.contains("--dry-run"))
        default: throw Failure("参数错误")
        }
        return 0
    } catch { print(reason(error)); return 1 }
}
