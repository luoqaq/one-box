import Foundation

// Only the MT process is shared. The two slots let captions proceed during a long selection.
final class HyMTServer {
    private let processes = InferenceProcesses()
    private let startup = NSLock()
    private var server: Process?
    private var loading: Process?
    let model: URL

    init(_ paths: ModelPaths) { model = paths.translation }
    var running: Bool { startup.withLock { server?.isRunning == true } }
    func stop() { processes.stop() }

    func prepare(_ paths: ModelPaths, owner: InferenceProcesses?) throws {
        while !startup.try() {
            if owner?.stopped == true { throw CancellationError() }
            Thread.sleep(forTimeInterval: 0.02)
        }
        defer { startup.unlock() }
        if owner?.stopped == true { throw CancellationError() }
        if let server {
            guard server.isRunning else { throw CaptionError.models }
            return
        }
        try paths.validateTranslation()
        if loading == nil {
            try processes.createDirectory()
            loading = try processes.launch(paths.server, ["-m", model.path, "--host", "./hy.sock", "--offline", "--no-ui",
                "--no-agent", "--no-mmproj", "--jinja", "--reasoning", "off", "--no-cache-prompt",
                "--cache-ram", "0", "-np", "2", "-ngl", "99", "-c", "6144", "--log-disable"])
        }
        guard let child = loading else { throw CaptionError.models }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while !processes.stopped && child.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            // Leave a shared load available to the next waiter. With no other
            // client the pool's weak reference lets the process go immediately.
            if owner?.stopped == true { throw CancellationError() }
            if FileManager.default.fileExists(atPath: processes.directory.appendingPathComponent("hy.sock").path),
               let response = try? processes.request("health", timeout: 2), response["status"] as? String == "ok" {
                loading = nil
                server = child
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        stop()
        throw CaptionError.models
    }

    func translate(_ text: String, target: String, selection: Bool, owner: InferenceProcesses? = nil) throws -> String {
        let prompt = "将以下文本翻译为\(target)，注意只需要输出翻译后的结果，不要额外解释：\n\n" + text
        let payload: [String: Any] = ["messages": [["role": "user", "content": prompt]], "temperature": 0,
                                      "seed": 42, "max_tokens": selection ? 1024 : 128, "stream": false, "cache_prompt": false,
                                      "chat_template_kwargs": ["enable_thinking": false]]
        let json = try processes.request("v1/chat/completions", body: JSONSerialization.data(withJSONObject: payload),
                                         timeout: selection ? 35 : 6, owner: owner)
        guard let choice = (json["choices"] as? [[String: Any]])?.first, choice["finish_reason"] as? String == "stop",
              let message = choice["message"] as? [String: Any], let raw = message["content"] as? String,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptionError.translation }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

/// Captions hold a strong reference until stopped; selections keep the same server warm briefly.
final class TranslationPool {
    static let shared = TranslationPool()
    private let lock = NSLock()
    private weak var current: HyMTServer?
    private var warm: HyMTServer?
    private var generation = 0
    private var closed = false

    func acquire(_ paths: ModelPaths, owner: InferenceProcesses? = nil) throws -> HyMTServer {
        let instance = try lock.withLock { () throws -> HyMTServer in
            guard !closed else { throw CaptionError.models }
            if let current, current.model == paths.translation { return current }
            let fresh = HyMTServer(paths)
            current = fresh
            return fresh
        }
        do {
            try instance.prepare(paths, owner: owner)
            return instance
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            instance.stop()
            lock.withLock {
                if current === instance { current = nil }
                if warm === instance { warm = nil }
            }
            throw error
        }
    }

    func keepWarm(_ instance: HyMTServer) {
        lock.withLock {
            guard !closed, current === instance else { return }
            generation &+= 1
            warm = instance
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [weak self, ticket = generation] in
                guard let self else { return }
                self.lock.withLock { if ticket == self.generation { self.warm = nil } }
            }
        }
    }

    func releaseWarm() { lock.withLock { warm = nil } }

    func shutdown() {
        lock.withLock {
            closed = true
            current?.stop()
            warm = nil
        }
    }
}

/// Serialize selection requests off the main actor, leaving the second slot for audio captions.
public actor LocalTranslation {
    public static let shared = LocalTranslation()
    public static var available: Bool { (try? ModelPaths().validateTranslation()) != nil }
    public static func releaseIdleModel() { TranslationPool.shared.releaseWarm() }
    public static func shutdown() { TranslationPool.shared.shutdown() }

    public func translate(_ text: String) throws -> String {
        try Task.checkCancellation()
        let server = try TranslationPool.shared.acquire(ModelPaths())
        try Task.checkCancellation()
        let result = try server.translate(text, target: "简体中文", selection: true)
        try Task.checkCancellation()
        TranslationPool.shared.keepWarm(server)
        guard Self.isTranslation(result, of: text) else { throw CaptionError.translation }
        return result
    }

    static func isTranslation(_ output: String, of input: String) -> Bool {
        output.range(of: #"\p{Han}"#, options: .regularExpression) != nil &&
            output.compare(input, options: [.caseInsensitive, .widthInsensitive]) != .orderedSame
    }
}
