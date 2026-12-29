import Foundation

// Only the MT process is shared. The two slots let captions proceed during a long selection.
final class HyMTServer: @unchecked Sendable {
    private let processes: InferenceProcesses
    private let startup = NSLock()
    private var server: Process?
    private var loading: Process?
    let model: URL

    init(_ paths: ModelPaths, temporary: URL? = nil) {
        model = paths.translation
        processes = InferenceProcesses(temporary: temporary ?? FileManager.default.temporaryDirectory)
    }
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

    static func prompt(text: String, target: String) -> String {
        "将以下文本翻译为\(target)，注意只需要输出翻译后的结果，不要额外解释：\n\n" + text
    }

    func translate(_ text: String, target: String, selection: Bool, owner: InferenceProcesses? = nil) throws -> String {
        let payload: [String: Any] = ["messages": [["role": "user", "content": Self.prompt(text: text, target: target)]], "temperature": 0,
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
final class TranslationPool: @unchecked Sendable {
    static let shared = TranslationPool()
    private let lock = NSLock()
    private weak var current: HyMTServer?
    private var warm: HyMTServer?
    private var generation = 0
    private var closed = false
    private let temporary: URL?

    init(temporary: URL? = nil) { self.temporary = temporary }

    func acquire(_ paths: ModelPaths, owner: InferenceProcesses? = nil) throws -> HyMTServer {
        let instance = try lock.withLock { () throws -> HyMTServer in
            guard !closed else { throw CaptionError.models }
            if let current, current.model == paths.translation { return current }
            let fresh = HyMTServer(paths, temporary: temporary)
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

/// Runs a blocking inference operation on a per-caller owner so Swift task cancellation stops its curl/load wait immediately.
func runOwnedInference<T: Sendable>(_ work: @escaping @Sendable (InferenceProcesses) throws -> T) async throws -> T {
    try Task.checkCancellation()
    let owner = InferenceProcesses()
    let value: T = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try work(owner) }
                let cancelled = owner.stopped
                owner.stop()
                switch result {
                case .success(let output):
                    if cancelled { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(returning: output) }
                case .failure(let error):
                    if cancelled { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(throwing: error) }
                }
            }
        }
    } onCancel: {
        owner.stop()
    }
    try Task.checkCancellation()
    return value
}

/// Serialize selection requests off the main actor, leaving the second slot for audio captions.
public actor LocalTranslation {
    public static let shared = LocalTranslation()
    public static var available: Bool { (try? ModelPaths().validateTranslation()) != nil }
    public static func releaseIdleModel() { TranslationPool.shared.releaseWarm() }
    public static func shutdown() { TranslationPool.shared.shutdown() }

    public func translate(_ text: String) async throws -> String {
        try await translate(text, paths: ModelPaths(), pool: .shared)
    }

    func translate(_ text: String, paths: ModelPaths, pool: TranslationPool) async throws -> String {
        try Task.checkCancellation()
        let result: String = try await runOwnedInference { owner in
            let server = try pool.acquire(paths, owner: owner)
            guard !owner.stopped else { throw CancellationError() }
            let output = try server.translate(text, target: "简体中文", selection: true, owner: owner)
            guard !owner.stopped else { throw CancellationError() }
            pool.keepWarm(server)
            return output
        }
        guard Self.isTranslation(result, of: text) else { throw CaptionError.translation }
        return result
    }

    static func isTranslation(_ output: String, of input: String) -> Bool {
        output.range(of: #"\p{Han}"#, options: .regularExpression) != nil &&
            output.compare(input, options: [.caseInsensitive, .widthInsensitive]) != .orderedSame
    }
}
