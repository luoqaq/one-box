import Foundation

// Independent lifetimes for the audio helper and the shared offline translation server.
final class InferenceProcesses: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var children: [Process] = []
    private var cancelled = false
    private var ownsDirectory = false

    init(temporary: URL = FileManager.default.temporaryDirectory) {
        directory = temporary.appendingPathComponent("OneBox-\(UUID().uuidString)", isDirectory: true)
    }

    var stopped: Bool { lock.withLock { cancelled } }

    func createDirectory() throws {
        try lock.withLock {
            guard !cancelled else { throw CaptionError.models }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            ownsDirectory = true
        }
    }

    func launch(_ file: URL, _ arguments: [String], stdin: Pipe? = nil, stdout: Pipe? = nil, workingDirectory: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = file
        process.arguments = arguments
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": (workingDirectory ?? directory).path]
        process.currentDirectoryURL = workingDirectory ?? directory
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

    func request(_ endpoint: String, body: Data? = nil, timeout: Int = 6, owner: InferenceProcesses? = nil) throws -> [String: Any] {
        let source = Pipe(), sink = Pipe()
        var args = ["-q", "--silent", "--fail", "--max-time", String(timeout), "--noproxy", "*", "--unix-socket", "./hy.sock",
                    "http://localhost/" + endpoint]
        if body != nil { args += ["-H", "Content-Type: application/json", "--data-binary", "@-"] }
        // The socket belongs to the pool. The client belongs to the requesting run.
        let client = owner ?? self
        let curl = try client.launch(URL(fileURLWithPath: "/usr/bin/curl"), args, stdin: source, stdout: sink, workingDirectory: directory)
        defer {
            client.lock.withLock {
                if curl.isRunning { curl.terminate() }
                client.children.removeAll { $0 === curl }
            }
        }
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
        for child in children where child.isRunning {
            if child.executableURL?.path == "/usr/bin/curl" { child.terminate() }
            else { kill(child.processIdentifier, SIGKILL) }
        }
        children.removeAll()
        lock.unlock()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }
    deinit { stop() }
}
