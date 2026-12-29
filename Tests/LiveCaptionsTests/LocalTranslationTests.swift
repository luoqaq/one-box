import Foundation
import Testing
@testable import LiveCaptions

@Test func selectionMustReturnChinese() {
    let text = "Chris Hemsworth e Anthony Mackie trocando de lugar."
    #expect(LocalTranslation.isTranslation("克里斯和安东尼互换位置。", of: text))
    #expect(!LocalTranslation.isTranslation(text, of: text))
    #expect(!LocalTranslation.isTranslation("They are swapping places.", of: text))
    #expect(!LocalTranslation.isTranslation("Hello 你好", of: "Hello 你好"))
}

@Test func missingTranslationRuntime() {
    let missing = URL(fileURLWithPath: "/missing-hymt")
    let paths = ModelPaths(lab: missing, helper: missing)
    #expect(throws: CaptionError.models) { try paths.validateTranslation() }
}

private final class SignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var signalled: Bool { lock.withLock { value } }
    func signal() { lock.withLock { value = true } }
}

@Test func ownedInferenceCancellationInterruptsWaitWithoutAffectingNextOwner() async throws {
    let started = SignalBox()
    let task = Task<String, Error> {
        try await runOwnedInference { owner in
            started.signal()
            let deadline = Date().addingTimeInterval(1.6)
            while !owner.stopped && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            guard !owner.stopped else { throw CancellationError() }
            return "finished"
        }
    }
    for _ in 0..<400 where !started.signalled { try await Task.sleep(for: .milliseconds(5)) }
    #expect(started.signalled)
    let clock = ContinuousClock()
    let begin = clock.now
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("cancelled owned inference returned a result")
    } catch is CancellationError {
        // expected
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    #expect((clock.now - begin) < .seconds(1), "cancellation did not interrupt the owned wait promptly")
    let next = try await runOwnedInference { _ in "next-owner-ok" }
    #expect(next == "next-owner-ok")
}

private struct FakeLab {
    let root: URL
    let paths: ModelPaths

    init(startupDelay: Double, slowSeconds: Double, markerName: String) throws {
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("obmt-lab-\(String(UUID().uuidString.prefix(8)))")
        let binDir = root.appendingPathComponent("mt-1221/llama-b13566")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let serverURL = binDir.appendingPathComponent("llama-server")
        let modelURL = root.appendingPathComponent("mt-1221/Hy-MT3-1.8B-Q8_0.gguf")
        let script = """
        #!/usr/bin/python3
        import socket, os, json, threading, time
        time.sleep(\(startupDelay))
        path = os.path.join(os.getcwd(), 'hy.sock')
        if os.path.exists(path): os.unlink(path)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(path)
        s.listen(64)
        def handle(c):
            try:
                data = b''
                while b'\\r\\n\\r\\n' not in data:
                    chunk = c.recv(4096)
                    if not chunk: return
                    data += chunk
                head, rest = data.split(b'\\r\\n\\r\\n', 1)
                lines = head.decode().split('\\r\\n')
                route = lines[0].split()[1]
                length = 0
                for line in lines[1:]:
                    if line.lower().startswith('content-length:'): length = int(line.split(':', 1)[1])
                body = rest
                while len(body) < length:
                    chunk = c.recv(4096)
                    if not chunk: break
                    body += chunk
                if route == '/health':
                    payload = b'{"status":"ok"}'
                else:
                    prompt = json.loads(body.decode('utf-8'))['messages'][0]['content']
                    if 'slow request' in prompt:
                        open(os.path.join(os.getcwd(), '\(markerName)'), 'w').close()
                        time.sleep(\(slowSeconds))
                    payload = json.dumps({'choices': [{'finish_reason': 'stop', 'message': {'content': '已译为简体中文'}}]}, ensure_ascii=False).encode('utf-8')
                c.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: ' + str(len(payload)).encode() + b'\\r\\nConnection: close\\r\\n\\r\\n' + payload)
            except Exception:
                pass
            finally:
                c.close()
        while True:
            conn, _ = s.accept()
            threading.Thread(target=handle, args=(conn,), daemon=True).start()
        """
        try script.write(to: serverURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: serverURL.path)
        try Data().write(to: modelURL)
        let handle = try FileHandle(forWritingTo: modelURL)
        try handle.truncate(atOffset: 1_908_528_448)
        try handle.close()
        paths = ModelPaths(lab: root, helper: serverURL)
        try paths.validateTranslation()
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func findMarker(_ name: String, in temporary: String) -> String? {
    let dirs = (try? FileManager.default.contentsOfDirectory(atPath: temporary)) ?? []
    for dir in dirs where dir.hasPrefix("OneBox-") {
        let candidate = (temporary as NSString).appendingPathComponent("\(dir)/\(name)")
        if FileManager.default.fileExists(atPath: candidate) { return candidate }
    }
    return nil
}

@Test func cancellingOneSelectionDuringSharedLoadDoesNotHurtOtherWaiter() async throws {
    let marker = "slow-load-\(UUID().uuidString)"
    let lab = try FakeLab(startupDelay: 1.0, slowSeconds: 4, markerName: marker)
    defer { lab.cleanup() }
    let shortTemp = URL(fileURLWithPath: "/tmp").appendingPathComponent("obmt-sock-\(String(UUID().uuidString.prefix(8)))")
    try FileManager.default.createDirectory(at: shortTemp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: shortTemp) }
    let pool = TranslationPool(temporary: shortTemp)
    defer { pool.shutdown() }
    let local = LocalTranslation()

    let otherWaiter = Task { try await local.translate("other caller", paths: lab.paths, pool: pool) }
    try await Task.sleep(for: .milliseconds(120))
    let clock = ContinuousClock()
    let begin = clock.now
    let cancelledCaller = Task { try await local.translate("cancelled caller", paths: lab.paths, pool: pool) }
    try await Task.sleep(for: .milliseconds(150))
    cancelledCaller.cancel()
    do {
        _ = try await cancelledCaller.value
        Issue.record("cancelled load waiter returned a translation")
    } catch is CancellationError {
        #expect((clock.now - begin) < .seconds(1.5), "cancelled load waiter blocked until model load finished")
    } catch {
        Issue.record("unexpected cancellation error: \(error)")
    }

    let otherResult = try await otherWaiter.value
    #expect(!otherResult.isEmpty)
    // Shared model server is still warm and usable after another caller's cancellation.
    let after = try await local.translate("follow-up selection", paths: lab.paths, pool: pool)
    #expect(!after.isEmpty)
}

@Test func closingSelectionCancelsSlowRequestButSharedServerRemainsAvailable() async throws {
    let marker = "slow-request-\(UUID().uuidString).flag"
    let lab = try FakeLab(startupDelay: 0.05, slowSeconds: 4.0, markerName: marker)
    defer { lab.cleanup() }
    let shortTemp = URL(fileURLWithPath: "/tmp").appendingPathComponent("obmt-sock-\(String(UUID().uuidString.prefix(8)))")
    try FileManager.default.createDirectory(at: shortTemp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: shortTemp) }
    let pool = TranslationPool(temporary: shortTemp)
    defer { pool.shutdown() }
    let local = LocalTranslation()

    let warm = try await local.translate("warm up", paths: lab.paths, pool: pool)
    #expect(!warm.isEmpty)

    let slowTask = Task { try await local.translate("slow request from selection", paths: lab.paths, pool: pool) }
    let temp = shortTemp.path
    for _ in 0..<300 where findMarker(marker, in: temp) == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(findMarker(marker, in: temp) != nil, "fake server never received the slow request")

    let clock = ContinuousClock()
    let begin = clock.now
    slowTask.cancel()
    do {
        _ = try await slowTask.value
        Issue.record("cancelled slow selection request still returned a result")
    } catch is CancellationError {
        #expect((clock.now - begin) < .seconds(2), "owner.stop() did not interrupt the in-flight curl request")
    } catch {
        Issue.record("unexpected error after closing selection: \(error)")
    }

    // Other selection / caption traffic on the same shared server is unaffected.
    let fast = try await local.translate("fast follow-up", paths: lab.paths, pool: pool)
    #expect(!fast.isEmpty)
}

@Test func translationTargetsSpecifySimplifiedChineseExplicitly() {
    #expect(LocalInference.translationTarget(for: .english) == "简体中文")
    #expect(LocalInference.translationTarget(for: .chinese) == "英语")
    #expect(HyMTServer.prompt(text: "Hello", target: "简体中文").hasPrefix("将以下文本翻译为简体中文，"))
}
