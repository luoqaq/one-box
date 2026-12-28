import Foundation
import Testing
@testable import LiveCaptions

private final class PacketSource: CaptionAudioSource {
    let rate = 16000
    let ring: AudioRing? = AudioRing(capacity: 3200)
    private let lock = NSLock()
    private var cancelled = 0, stopped = 0
    var counts: [Int] { lock.withLock { [cancelled, stopped] } }
    func start() throws {}
    func checkOutput() throws {}
    func emit(_ sample: Float) { Array(repeating: sample, count: 320).withUnsafeBufferPointer { ring?.write($0) } }
    func cancel() { ring?.close(); lock.withLock { cancelled += 1 } }
    func stop() { lock.withLock { stopped += 1 } }
}

private final class BlockingInference: CaptionInference {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var cancelled = false, submitted = 0, finished = 0
    private var inputs: [Float] = []
    var frames: [Float] { lock.withLock { inputs } }
    var counts: [Int] { lock.withLock { [submitted, finished] } }
    var stopped: Bool { lock.withLock { cancelled } }
    var running: Bool { !stopped }
    func prepare(_ language: CaptionLanguage) throws {}
    func push(_ samples: [Float], result: (String, Bool) -> Void) throws {
        guard let first = samples.first else { return }
        lock.withLock { inputs.append(first) }
        result(first == 1 ? "Alpha! Next" : "Charlie! New", false)
    }
    func translate(_ text: String, owner: InferenceProcesses) throws -> String {
        lock.withLock { submitted += 1 }
        if text == "preview" {
            let deadline = Date(timeIntervalSinceNow: 4)
            while !owner.stopped && !stopped && Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
        } else if text != "final" { _ = gate.wait(timeout: .now() + 4) }
        lock.withLock { finished += 1 }
        return "过期"
    }
    func stop() {
        lock.withLock {
            if !cancelled { cancelled = true; gate.signal() }
        }
    }
}

@MainActor
struct CaptionLifecycleTests {
    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func cancellingPreviewUnblocksSerialTranslatorWithoutStoppingCapture() async throws {
        let model = BlockingInference(), audio = PacketSource()
        let run = LiveRun(audio: audio, inference: model)
        defer { run.stop() }
        run.start(language: .english) { _ in }
        run.translate(CaptionSegment(id: 1, source: "preview"))
        try await wait { model.counts == [1, 0] }
        run.cancelTranslation()
        run.translate(CaptionSegment(id: 2, source: "final"))
        try await wait { model.counts == [2, 2] }
        #expect(model.running && audio.counts == [0, 0])
    }

    @Test func pauseInterruptsTranslationAndStartsWithFreshPackets() async throws {
        let suite = "captions-" + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var sources = [PacketSource](), models = [BlockingInference]()
        let session = CaptionSession(defaults: UserDefaults(suiteName: suite)!) {
            let audio = PacketSource(), inference = BlockingInference()
            sources.append(audio)
            models.append(inference)
            return LiveRun(audio: audio, inference: inference)
        }
        defer { session.stop() }
        for round in 0..<4 {
            let snapshot = session.groups
            session.play()
            try await wait { session.phase == .running }
            #expect(session.groups == snapshot)
            let audio = sources[round], model = models[round]
            let sample: Float = round == 0 ? 1 : 3
            audio.emit(sample)
            try await wait { model.counts == [1, 0] }
            let visible = session.groups
            #expect(visible.last?.source == (round == 0 ? "Next" : "New"))
            session.pause()
            audio.emit(2)
            try await wait { audio.counts == [1, 1] && model.counts == [1, 1] }
            #expect(session.groups == visible && model.frames == [sample])
            #expect(session.groups.allSatisfy { $0.translation.isEmpty })
            if round > 0 { session.stop(); session.stop(); #expect(session.groups.isEmpty) }
        }
        #expect(sources.allSatisfy { $0.counts == [1, 1] })
    }
}
