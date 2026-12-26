import Foundation

// Only the lower-level inference API retains experimental Mandarin support.
public enum CaptionLanguage: String {
    case english = "en-US", chinese = "zh-CN"
}

public enum CaptionError: Error, Equatable {
    case models, permission, connectionTimeout, disconnected, overloaded, translation

    public var message: String {
        switch self {
        case .models: return "本地模型未就绪，请检查识别程序、运行库与模型文件，再重试。"
        case .permission: return "未允许系统录音。请在「隐私与安全性 → 录屏与系统录音」允许仅录音，按系统提示重启后重试。"
        case .connectionTimeout: return "等待系统录音连接超时，本次已停止。如系统仍在询问，请核对申请方。允许后点 ▶ 重试。"
        case .disconnected: return "音频已断开。请检查系统录音权限和输出设备，点 ▶ 从现在重新开始。"
        case .overloaded: return "处理跟不上，已停止。请降低本机负载再重试。"
        case .translation: return "翻译暂不可用，请检查本地模型后重试。"
        }
    }
}

public struct CaptionSegment: Equatable {
    public let id: Int
    public let source: String
    public var translation = ""
}

// NeMo produces cumulative hypotheses. Never apply a revision to an already submitted pair.
struct Segmenter {
    private var consumed = 0
    private var since: Double?
    private(set) var draft = ""

    mutating func update(_ text: String, at time: Double, final: Bool) -> [String] {
        draft = String(text.dropFirst(consumed))
        if draft.allSatisfy(\.isWhitespace) { draft = ""; since = nil }
        var result: [String] = []
        while !draft.isEmpty {
            if since == nil { since = time }
            guard let end = boundary(final: final) else { break }
            let part = draft[..<end]
            consumed += part.count
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains(where: { $0.isLetter || $0.isNumber }) { result.append(trimmed) }
            draft = String(draft[end...])
            since = nil
        }
        if draft.allSatisfy(\.isWhitespace) { draft = ""; since = nil }
        if final { self = Segmenter() }
        return result
    }

    // A draft may change. Freeze only punctuation, ASR endpoints or a bounded long clause.
    private func boundary(final: Bool) -> String.Index? {
        var words = 0, word = ""
        var clause: String.Index?
        for i in draft.indices {
            let c = draft[i], next = draft.index(after: i)
            if "!?。？！；;".contains(c) { return next }
            if c == ".", (next < draft.endIndex && draft[next].isWhitespace || next == draft.endIndex && final),
               word.count > 1, !["mr", "dr", "mrs", "ms", "e.g", "i.e"].contains(word.lowercased()) { return next }
            if c.isWhitespace {
                if !word.isEmpty {
                    words += 1
                    if words >= 7, Self.safeEnd(word) {
                        let rest = draft[next...].lowercased()
                        if ["but ", "which ", "and also "].contains(where: rest.hasPrefix) { return i }
                        if words >= 12, ["it's not ", "it’s not ", "it is not "].contains(where: rest.hasPrefix) { return i }
                        if word.hasSuffix(",") { clause = i }
                    }
                    if words >= 18, let clause { return clause }
                    if words >= 25, Self.safeEnd(word), !word.lowercased().hasSuffix("programming"),
                       !draft[next...].lowercased().hasPrefix("not ") { return i }
                }
                word = ""
            } else { word.append(c) }
        }
        return final ? draft.endIndex : nil
    }

    private static let weakEnds: Set<String> = [
        "not", "never", "no", "without", "cannot", "a", "the", "an", "and", "of", "or", "to", "is", "with", "in",
        "only", "about", "are", "this", "that", "some", "on", "for", "but", "it", "by", "as", "at", "from", "if",
        "which", "your", "we", "can", "will", "would", "has", "was", "be", "more", "than", "also", "really",
        "per", "each", "very", "either", "both", "it's", "it’s", "that's", "you're", "they're", "i'm", "we're",
        "doing", "going", "computer", "binary", "data", "machine", "artificial", "search", "creative", "open",
        "high", "problem", "algorithm", "greater", "less", "equal", "decimal", "technical", "such", "otherwise", "just", "so", "actually"
    ]
    private static func safeEnd(_ token: String) -> Bool {
        let w = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return !w.isEmpty && !weakEnds.contains(w) && !w.hasSuffix("n't") && !w.hasSuffix("n’t") && !w.contains(where: \.isNumber)
    }

    // Wait for a following word and a second hypothesis. Never translate a partial token.
    func preview(after prefix: String, previous: String, at time: Double) -> String? {
        guard let since, time - since >= 0.95, draft.hasPrefix(prefix) else { return nil }
        let rest = draft.dropFirst(prefix.count)
        guard let boundary = rest.lastIndex(where: \.isWhitespace) else { return nil }
        let part = rest[..<boundary]
        let words = part.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= (prefix.isEmpty ? 4 : 5), let last = words.last, Self.safeEnd(last),
              previous.hasPrefix(prefix + part) else { return nil }
        if last == "programming", rest[rest.index(after: boundary)...].lowercased().hasPrefix("l") { return nil }
        let open = ["if", "although", "unless", "when", "because", "while", "whether"]
        if let index = words.lastIndex(where: open.contains), !words[index...].contains(where: { $0.hasSuffix(",") }) { return nil }
        // Don't append a fragment straddling a clause break to an unrelated prefix.
        if !prefix.isEmpty && part.dropLast().contains(",") { return nil }
        let tail = words.suffix(2)
        let sensitive = ["not", "never", "no", "cannot", "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        if tail.contains(where: { sensitive.contains($0) || $0.hasSuffix("n't") || $0.hasSuffix("n’t") || $0.contains(where: \.isNumber) }) { return nil }
        return prefix + part
    }
}

enum CaptionEvent {
    case authorizing, ready, quiet, sound, fade, delay(Bool), hypothesis(String, Double, Bool), translated(Int, String?), failure(CaptionError)
}

protocol CaptionRun: AnyObject {
    func start(language: CaptionLanguage, send: @escaping (CaptionEvent) -> Void)
    func translate(_ segment: CaptionSegment)
    func stop()
}

@MainActor
public final class CaptionSession {
    public enum Phase: Equatable { case idle, preparing, authorizing, running, paused, stopped, error(CaptionError) }
    public private(set) var phase = Phase.idle
    // Older builds persisted a direction. Never restore it into this English-only preview.
    public let language: CaptionLanguage = .english
    public var originals: Bool { didSet { defaults.set(originals, forKey: "captions.originals"); changed() } }
    public var changed: () -> Void = {}
    public private(set) var pairs: [CaptionSegment] = []
    public var draft: String { originals ? splitter.draft.trimmingCharacters(in: .whitespaces) : "" }
    public var frozen: String { originals ? pending.first?.source ?? "" : "" }
    public var draftTranslation: String { preview.translation }
    // Use the two newest groups, regardless of how many earlier translations are queued.
    // A pending group retains its ID when its final translation arrives.
    public var reading: (current: CaptionSegment?, previous: CaptionSegment?) {
        let groups = pairs + pending
        if !splitter.draft.trimmingCharacters(in: .whitespaces).isEmpty || !draftTranslation.isEmpty {
            return (CaptionSegment(id: 0, source: draft, translation: draftTranslation), groups.last)
        }
        return (groups.last, groups.dropLast().last)
    }
    public var finalizingTranslation: String { pending.first?.translation ?? "" }
    public var following: Bool { !pending.isEmpty || !splitter.draft.isEmpty }
    public var active: Bool { phase == .running || phase == .preparing || phase == .authorizing }
    public private(set) var quiet = false
    public private(set) var delayed = false
    private var splitter = Segmenter()
    private var pending: [CaptionSegment] = []
    private var preview = CaptionSegment(id: 0, source: "")
    private var previewRequest: CaptionSegment?
    private var sequence = 0
    private var run: CaptionRun?
    private var connectionTimeout: DispatchWorkItem?
    private let connectionWait: TimeInterval
    private let defaults: UserDefaults
    private let makeRun: () -> CaptionRun

    public convenience init() { self.init(defaults: .standard, makeRun: { LiveRun() }) }
    init(defaults: UserDefaults, connectionWait: TimeInterval = 60, makeRun: @escaping () -> CaptionRun) {
        self.connectionWait = connectionWait
        self.defaults = defaults
        self.makeRun = makeRun
        originals = defaults.object(forKey: "captions.originals") as? Bool ?? true
    }

    public var status: String {
        switch phase {
        case .idle: return "待开始"
        case .preparing: return "准备中"
        case .authorizing: return "连接中"
        case .paused: return "已暂停"
        case .stopped: return "已停止"
        case .error(.permission): return "未授权"
        case .error(.connectionTimeout): return "等待超时"
        case .error: return "已断开"
        case .running:
            if !pending.isEmpty { return "翻译中" }
            if !splitter.draft.trimmingCharacters(in: .whitespaces).isEmpty { return "识别中" }
            return quiet ? "静音" : "正在听"
        }
    }

    public func play() {
        guard !active else { return }
        let next = makeRun()
        run = next
        phase = .preparing
        changed()
        next.start(language: language) { [weak self, weak next] event in
            DispatchQueue.main.async { [weak self, weak next] in
                guard let self, let next, self.run === next else { return }
                self.receive(event)
            }
        }
    }

    public func stop() { end(.stopped) }
    public func pause(clear: Bool = false) {
        if active || phase == .paused { end(.paused, keep: !clear) }
    }

    private func end(_ state: Phase, keep: Bool = false) {
        connectionTimeout?.cancel()
        connectionTimeout = nil
        let old = run
        run = nil
        old?.stop()
        phase = state
        pending = []
        previewRequest = nil
        preview = CaptionSegment(id: 0, source: "")
        splitter = Segmenter()
        if !keep { pairs = [] }
        quiet = false
        delayed = false
        changed()
    }

    private func receive(_ event: CaptionEvent) {
        switch event {
        case .authorizing:
            phase = .authorizing
            let timeout = DispatchWorkItem { [weak self] in
                if self?.phase == .authorizing { self?.end(.error(.connectionTimeout)) }
            }
            connectionTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + connectionWait, execute: timeout)
        case .ready:
            connectionTimeout?.cancel()
            connectionTimeout = nil
            phase = .running
        case .quiet: quiet = true
        case .sound: quiet = false
        case .delay(let flag): delayed = flag
        case .fade: if pending.isEmpty && splitter.draft.isEmpty { pairs = [] }
        case .failure(let error): return end(.error(error))
        case let .hypothesis(text, at, final):
            let previous = splitter.draft
            let complete = splitter.update(text, at: at, final: final)
            for source in complete {
                guard pending.count < 4 else { return end(.error(.overloaded)) }
                sequence += 1
                var segment = CaptionSegment(id: sequence, source: source)
                if source.hasPrefix(preview.source.trimmingCharacters(in: .whitespaces)) {
                    segment.translation = preview.translation
                }
                preview = CaptionSegment(id: 0, source: "")
                pending.append(segment)
                if pending.count == 1 && previewRequest == nil { run?.translate(segment) }
            }
            if final || !splitter.draft.hasPrefix(preview.source) { preview = CaptionSegment(id: 0, source: "") }
            if pending.isEmpty, previewRequest == nil,
               let prefix = splitter.preview(after: preview.source, previous: previous, at: at) {
                sequence += 1
                previewRequest = CaptionSegment(id: sequence, source: prefix)
                let delta = prefix.dropFirst(preview.source.count).trimmingCharacters(in: .whitespaces)
                run?.translate(CaptionSegment(id: sequence, source: delta))
            }
        case let .translated(id, text):
            if let request = previewRequest, request.id == id {
                previewRequest = nil
                if let next = pending.first {
                    run?.translate(next)
                } else if let text, splitter.draft.hasPrefix(request.source), request.source.hasPrefix(preview.source) {
                    let join = preview.translation.isEmpty || preview.translation.last?.isPunctuation == true ? "" : "，"
                    preview = CaptionSegment(id: id, source: request.source, translation: preview.translation + join + text)
                }
            } else {
                guard previewRequest == nil, pending.first?.id == id else { return }
                guard let text else { return end(.error(.translation)) }
                var pair = pending.removeFirst()
                pair.translation = text
                pairs = Array(pairs.suffix(1)) + [pair]
                if let next = pending.first { run?.translate(next) }
            }
        }
        changed()
    }
}
