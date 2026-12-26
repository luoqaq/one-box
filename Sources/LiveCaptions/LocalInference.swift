import Foundation

struct ModelPaths {
    let helper, acoustic, server, translation: URL

    init(lab: URL = ProcessInfo.processInfo.environment["ONEBOX_CAPTIONS_LAB"].map { URL(fileURLWithPath: $0) }
         ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/local-model-lab"),
         helper: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/CaptionASR")) {
        self.helper = helper
        acoustic = lab.appendingPathComponent("asr-2026-12-21/nemotron/model.gguf")
        server = lab.appendingPathComponent("mt-1221/llama-b13566/llama-server")
        translation = lab.appendingPathComponent("mt-1221/Hy-MT3-1.8B-Q8_0.gguf")
    }

    func validate() throws {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: helper.path),
              try acoustic.resourceValues(forKeys: [.fileSizeKey]).fileSize == 742090464,
              files.isExecutableFile(atPath: server.path),
              try translation.resourceValues(forKeys: [.fileSizeKey]).fileSize == 1908528448 else { throw CaptionError.models }
    }
}

// The two releases use incompatible ggml versions. Keep both outside the host process.
// Private working directory + relative Unix socket avoids both TCP and sockaddr_un path limits.
final class LocalInference {
    let paths: ModelPaths
    let directory: URL
    private let lock = NSLock()
    private var children: [Process] = []
    private var cancelled = false
    private var ownsDirectory = false
    private var language = CaptionLanguage.english
    private let input = Pipe(), output = Pipe()
    private var server: Process?
    private var recognizer: Process?

    init(paths: ModelPaths = ModelPaths(), temporary: URL = FileManager.default.temporaryDirectory) {
        self.paths = paths
        directory = temporary.appendingPathComponent("OneBox-\(UUID().uuidString)", isDirectory: true)
    }

    var stopped: Bool { lock.withLock { cancelled } }
    var running: Bool { recognizer?.isRunning == true && server?.isRunning == true }

    private func launch(_ file: URL, _ arguments: [String], stdin: Pipe? = nil, stdout: Pipe? = nil) throws -> Process {
        let process = Process()
        process.executableURL = file
        process.arguments = arguments
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": directory.path]
        process.currentDirectoryURL = directory
        process.standardInput = stdin ?? FileHandle.nullDevice
        process.standardOutput = stdout ?? FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let stdin { _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }
        try lock.withLock {
            guard !cancelled else { throw CaptionError.models }
            try process.run()
            children.append(process)
        }
        return process
    }

    func prepare(_ language: CaptionLanguage) throws {
        try paths.validate()
        self.language = language
        try lock.withLock {
            guard !cancelled else { throw CaptionError.models }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            ownsDirectory = true
        }
        server = try launch(paths.server, ["-m", paths.translation.path, "--host", "./hy.sock", "--offline", "--no-ui",
                                           "--no-agent", "--no-mmproj", "--jinja", "--reasoning", "off", "--no-cache-prompt",
                                           "--cache-ram", "0", "-np", "1", "-ngl", "99", "-c", "2048", "--log-disable"])
        recognizer = try launch(paths.helper, [paths.acoustic.path, language.rawValue], stdin: input, stdout: output)
        guard output.fileHandleForReading.availableData == Data("ready\n".utf8) else { throw CaptionError.models }
        while !stopped && running {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("hy.sock").path),
               let response = try? request("health"), response["status"] as? String == "ok" { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
        throw CaptionError.models
    }

    // Binary little-endian native rate followed by 20 ms Float32, or zero to drain and reset.
    func push(_ samples: [Float], result: (String, Bool) -> Void) throws {
        var rate = UInt32(samples.count * 50)
        var packet = Data(bytes: &rate, count: 4)
        samples.withUnsafeBytes { packet.append(contentsOf: $0) }
        try input.fileHandleForWriting.write(contentsOf: packet)
        var reply = Data()
        repeat {
            // The capture worker runs one long dispatch block. Drain FileHandle’s 16 KiB
            // autoreleased read buffer here, even for a one-byte acknowledgement.
            try autoreleasepool {
                let bytes = output.fileHandleForReading.availableData
                guard !bytes.isEmpty, reply.count < 65536 else { throw CaptionError.models }
                reply.append(bytes)
            }
        } while reply != Data([10]) && reply.suffix(2) != Data([10, 10])
        for line in String(decoding: reply, as: UTF8.self).split(separator: "\n") {
            result(String(line.dropFirst()), line.first == "F")
        }
    }

    func translate(_ text: String) throws -> String {
        let target = language == .english ? "中文" : "英语"
        let prompt = "将以下文本翻译为\(target)，注意只需要输出翻译后的结果，不要额外解释：\n\n" + text
        let payload: [String: Any] = ["messages": [["role": "user", "content": prompt]], "temperature": 0,
                                      "seed": 42, "max_tokens": 128, "stream": false, "cache_prompt": false,
                                      "chat_template_kwargs": ["enable_thinking": false]]
        let json = try request("v1/chat/completions", body: JSONSerialization.data(withJSONObject: payload))
        guard let choice = (json["choices"] as? [[String: Any]])?.first, choice["finish_reason"] as? String == "stop",
              let message = choice["message"] as? [String: Any], let raw = message["content"] as? String,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptionError.translation }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func request(_ endpoint: String, body: Data? = nil) throws -> [String: Any] {
        let source = Pipe(), sink = Pipe()
        var args = ["-q", "--silent", "--fail", "--max-time", "6", "--noproxy", "*", "--unix-socket", "./hy.sock",
                    "http://localhost/" + endpoint]
        if body != nil { args += ["-H", "Content-Type: application/json", "--data-binary", "@-"] }
        let curl = try launch(URL(fileURLWithPath: "/usr/bin/curl"), args, stdin: source, stdout: sink)
        defer { lock.withLock { children.removeAll { $0 === curl } } }
        if let body { try source.fileHandleForWriting.write(contentsOf: body) }
        try source.fileHandleForWriting.close()
        let data = try sink.fileHandleForReading.readToEnd() ?? Data()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw CaptionError.translation }
        return json
    }

    func stop() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        // These are disposable, session-owned processes. Interrupt even a blocked GPU load or pipe read.
        for child in children where child.isRunning { kill(child.processIdentifier, SIGKILL) }
        children.removeAll()
        lock.unlock()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }
    deinit { stop() }
}
