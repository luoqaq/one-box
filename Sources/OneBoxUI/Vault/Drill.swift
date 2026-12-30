import Cocoa

private let fixtureURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/VaultFixture.app")
func fixtureIdentity(_ uuid: UUID) -> VaultIdentity {
    VaultIdentity(id: "drill-" + uuid.uuidString.lowercased(), name: "隔离演练",
                  bundleId: "com.onebox.app.VaultFixture", appPath: fixtureURL.path)
}

func drill() throws {
    let uuid = UUID()
    let identity = fixtureIdentity(uuid)
    let store = VaultStore(drillID: uuid)
    let front = readLock()
    try ensure(front.state == "unlocked","会话不可用")
    var secret = Data(UUID().uuidString.utf8)
    defer { secret.resetBytes(in:0..<secret.count) }
    try store.add(identity)
    let control = VaultIdentity(id: "control-" + uuid.uuidString.lowercased(), name: "独立应用",
                                bundleId: "com.onebox.app.Control", appPath: "/Applications/Control.app")
    var cleaned = false
    defer {
        if !cleaned {
            do {
                try VaultKey(identity, drillID: uuid).remove()
                try VaultKey(control, drillID: uuid).remove()
                try FileManager.default.removeItem(at: store.dir)
            }
            catch { print("演练清理失败") }
        }
    }
    try store.add(control)
    let marker = Data(UUID().uuidString.utf8)
    try store.put(control, bytes: marker)
    try store.put(identity, bytes: Data(UUID().uuidString.utf8))
    try store.put(identity, bytes: secret)
    func request(_ code: Int32) throws {
        let child = Process()
        child.executableURL = Bundle.main.executableURL!
        child.arguments = ["vault","drill-child",uuid.uuidString]
        child.standardInput = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        try ensure(child.terminationStatus == code,"演练结果不符")
    }
    func attempt(_ fail: Bool) throws {
        let server = Process(), input = Pipe(), output = Pipe()
        server.executableURL = fixtureURL.appendingPathComponent("Contents/MacOS/VaultFixture")
        server.arguments = fail ? ["fail"] : []
        server.standardInput = input
        server.standardOutput = output
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        input.fileHandleForWriting.write(secret)
        input.fileHandleForWriting.closeFile()
        try ensure(output.fileHandleForReading.availableData == Data("ready\n".utf8),"窗口初始化失败")
        usleep(500000)
        try request(fail ? 2 : 0)
        if fail { try request(2) }
        server.terminate()
        server.waitUntilExit()
        try ensure(output.fileHandleForReading.readDataToEndOfFile() == Data("matched\n".utf8),"未验证一次匹配")
        try ensure(front.verified(with:readLock()).state == "unlocked","前台变化")
    }
    try attempt(false)
    try store.update(identity) { entry in
        try ensure(entry.enabled && !entry.fused, "成功状态不符")
        entry.enabled = false
    }
    try request(2)
    try store.update(identity) { entry in
        try ensure(entry.log.last?.contains("停用拦截") == true, "停用失效")
        entry.enabled = true
    }
    try attempt(true)
    try store.update(identity) { entry in
        try ensure(entry.fused && !entry.enabled && entry.pending.count == 4 &&
                   entry.log.last?.contains("熔断拦截") == true, "熔断失效")
    }
    try ensure(try !store.notify(identity.id, test: false) { _ in false }, "投递失败未保留")
    var delivered = 0
    try ensure(try store.notify(identity.id, test: false) { message in
        delivered = message.split(separator: "\n").count - 1
        return true
    } && delivered == 4, "通知补投失败")
    try store.locked { entries in
        try ensure(entries.allSatisfy { $0.pending.isEmpty }, "补投后队列未清空")
    }
    try store.delete(identity)
    try ensure(try VaultKey(control, drillID: uuid).read() == marker, "其他应用凭据变化")
    try store.update(control) { entry in
        try ensure(entry.enabled && !entry.fused && entry.pending.isEmpty, "其他应用状态变化")
    }
    try store.delete(control)
    print("多条目隔离、替换和删除通过")
    try store.locked { entries in
        try ensure(entries.count == 1 && !entries[0].configured && entries[0].log.isEmpty, "预置状态变化")
    }
    try FileManager.default.removeItem(at: store.dir)
    cleaned = true
    print("隔离演练通过，测试钥匙串项与状态已清理")
}
