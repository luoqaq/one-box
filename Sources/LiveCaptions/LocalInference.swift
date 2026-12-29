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

    func validateTranslation() throws {
        guard FileManager.default.isExecutableFile(atPath: server.path),
              (try? translation.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 1908528448 else { throw CaptionError.models }
    }

    func validate() throws {
        try validateTranslation()
        let files = FileManager.default
        guard files.isExecutableFile(atPath: helper.path),
              try acoustic.resourceValues(forKeys: [.fileSizeKey]).fileSize == 742090464 else { throw CaptionError.models }
    }
}

final class LocalInference {
    private let paths: ModelPaths
    private let processes: InferenceProcesses
    private let lock = NSLock()
    private var translator: HyMTServer?
    private var language = CaptionLanguage.english
    private let input = Pipe(), output = Pipe()
    private var recognizer: Process?

    init(paths: ModelPaths = ModelPaths(), temporary: URL = FileManager.default.temporaryDirectory) {
        self.paths = paths
        processes = InferenceProcesses(temporary: temporary)
    }

    var stopped: Bool { processes.stopped }
    var running: Bool { recognizer?.isRunning == true && lock.withLock { translator?.running == true } }

    func prepare(_ language: CaptionLanguage) throws {
        try paths.validate()
        self.language = language
        try processes.createDirectory()
        let server = try TranslationPool.shared.acquire(paths, owner: processes)
        try lock.withLock {
            guard !stopped else { throw CaptionError.models }
            translator = server
        }
        recognizer = try processes.launch(paths.helper, [paths.acoustic.path, language.rawValue], stdin: input, stdout: output)
        guard output.fileHandleForReading.availableData == Data("ready\n".utf8) else { throw CaptionError.models }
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

    static func translationTarget(for language: CaptionLanguage) -> String {
        language == .english ? "简体中文" : "英语"
    }

    func translate(_ text: String, owner: InferenceProcesses) throws -> String {
        guard let server = lock.withLock({ translator }) else { throw CaptionError.models }
        return try server.translate(text, target: Self.translationTarget(for: language), selection: false, owner: owner)
    }

    func stop() {
        processes.stop()
        lock.withLock { translator = nil }
    }
}
