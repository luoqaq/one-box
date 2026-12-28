import Foundation

// Packet clocks advance only when audio arrives. The wall-clock watchdog handles missing callbacks.
struct AudioActivity {
    private var silence = 0
    private var streamFrames = 0
    private var quiet = false
    var flush = false
    var feed = false

    mutating func observe(_ frame: [Float], send: (CaptionEvent) -> Void) {
        let audible = frame.reduce(Float(0)) { $0 + $1 * $1 } > Float(frame.count) * 0.00000025
        silence = audible ? 0 : silence + 1
        if audible && quiet { quiet = false; send(.sound) }
        if silence == 150 { quiet = true; send(.quiet) }
        if silence >= 250 && silence % 50 == 0 { send(.fade) }
        feed = audible || streamFrames > 0
        if feed { streamFrames += 1 }
        flush = streamFrames > 0 && (silence >= 32 || streamFrames >= 1500)
        if flush { streamFrames = 0 }
    }
}

protocol CaptionInference: AnyObject {
    var running: Bool { get }
    var stopped: Bool { get }
    func prepare(_ language: CaptionLanguage) throws
    func push(_ samples: [Float], result: (String, Bool) -> Void) throws
    func translate(_ text: String, owner: InferenceProcesses) throws -> String
    func stop()
}

extension LocalInference: CaptionInference {}

final class LiveRun: CaptionRun {
    private let inference: CaptionInference
    private let audio: CaptionAudioSource
    private let heartbeat = NSLock()
    private var lastProgress = 0.0
    private let callbackLock = NSLock()
    private var callback: ((CaptionEvent) -> Void)?
    private func send(_ event: CaptionEvent) {
        callbackLock.withLock { callback }?(event)
    }
    private var timeout: DispatchWorkItem?
    private let worker = DispatchQueue(label: "OneBox.captions.audio", qos: .userInitiated)
    private var translation: InferenceProcesses?
    private let translations = DispatchQueue(label: "OneBox.captions.text", qos: .userInitiated)

    init(audio: CaptionAudioSource = SystemAudio(), inference: CaptionInference = LocalInference()) {
        self.audio = audio
        self.inference = inference
    }

    func start(language: CaptionLanguage, send: @escaping (CaptionEvent) -> Void) {
        callbackLock.withLock { callback = send }
        let deadline = DispatchWorkItem { [weak self] in self?.send(.failure(.models)) }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: deadline)
        worker.async { [self] in
            defer { audio.stop(); inference.stop() }
            do {
                try inference.prepare(language)
                deadline.cancel()
                guard !inference.stopped else { return }
                self.send(.authorizing)
                try audio.start()
                guard !inference.stopped else { return }
                self.send(.ready)
                try pump(audio)
            } catch {
                if !inference.stopped { self.send(.failure(error as? CaptionError ?? .models)) }
            }
        }
    }

    private func pump(_ audio: CaptionAudioSource) throws {
        guard let ring = audio.ring else { throw CaptionError.disconnected }
        // A blocked ASR pipe must not leave a tap running indefinitely.
        heartbeat.withLock { lastProgress = ProcessInfo.processInfo.systemUptime }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 3, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.inference.stopped else { return }
            if self.heartbeat.withLock({ ProcessInfo.processInfo.systemUptime - self.lastProgress > 3 }) {
                self.send(.failure(.overloaded))
                self.audio.cancel()
                self.inference.stop()
            }
        }
        timer.resume()
        defer { timer.cancel() }
        var frame = [Float](repeating: 0, count: audio.rate / 50)
        var activity = AudioActivity()
        var lastPacket = ProcessInfo.processInfo.systemUptime, checked = lastPacket
        var delayed = false
        var previous = ""
        var clock = 0.0
        func result(_ text: String, _ final: Bool) {
            guard final || text != previous else { return }
            send(.hypothesis(text, clock, final))
            previous = final ? "" : text
        }
        while !inference.stopped {
            let now = ProcessInfo.processInfo.systemUptime
            heartbeat.withLock { lastProgress = now }
            if now - checked >= 0.5 {
                try audio.checkOutput()
                guard inference.running else { throw CaptionError.models }
                checked = now
            }
            guard let backlog = try ring.read(into: &frame) else {
                guard now - lastPacket < 3 else { throw CaptionError.disconnected }
                Thread.sleep(forTimeInterval: 0.006)
                continue
            }
            lastPacket = now
            clock += 0.02
            if delayed != (backlog > audio.rate / 2) { delayed.toggle(); send(.delay(delayed)) }
            activity.observe(frame, send: send)
            if activity.feed { try inference.push(frame, result: result) }
            if activity.flush {
                try inference.push([], result: result)
                if !previous.isEmpty { result(previous, true) }
            }
        }
    }

    func translate(_ segment: CaptionSegment) {
        let owner = InferenceProcesses()
        translation = owner
        translations.async { [self] in
            guard !owner.stopped, !inference.stopped else { return }
            let text = try? inference.translate(segment.source, owner: owner)
            if !owner.stopped && !inference.stopped { send(.translated(segment.id, text)) }
        }
    }

    func cancelTranslation() {
        translation?.stop()
        translation = nil
    }

    func stop() {
        callbackLock.withLock { callback = nil }
        cancelTranslation()
        timeout?.cancel()
        timeout = nil
        audio.cancel()
        inference.stop()
    }
}
