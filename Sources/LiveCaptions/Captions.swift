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
    public var source: String
    public var revision = 0
    public var finalized = false
    public var translation = ""
}

// NeMo produces cumulative hypotheses. Never apply a revision to an already submitted pair.
struct Segmenter {
    private var consumed = ""
    private var sealedCount = 0
    private var since: Double?
    private(set) var draft = ""

    mutating func update(_ text: String, at time: Double, final: Bool) -> [String] {
        // A correction in an already sealed sentence can change its character count.
        // Re-find its boundary before slicing the cumulative hypothesis.
        if !text.hasPrefix(consumed) {
            draft = text
            for _ in 0..<sealedCount {
                guard let end = boundary(final: false) else {
                    draft = ""
                    if final { self = Segmenter() }
                    return []
                }
                draft = String(draft[end...])
            }
            consumed = String(text.dropLast(draft.count))
        } else {
            draft = String(text.dropFirst(consumed.count))
        }
        if draft.allSatisfy(\.isWhitespace) { draft = ""; since = nil }
        var result: [String] = []
        while !draft.isEmpty {
            if since == nil { since = time }
            guard let end = boundary(final: final) else { break }
            let part = draft[..<end]
            consumed += part
            sealedCount += 1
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

    // Translate the entire stable prefix. A later revision can change Chinese word order.
    func preview(after prefix: String, previous: String, at time: Double) -> String? {
        guard let since, time - since >= 0.45 else { return nil }
        let text = draft.trimmingCharacters(in: .whitespaces)
        let prior = previous.trimmingCharacters(in: .whitespaces)
        let open = ["if", "although", "unless", "when", "because", "while", "whether"]
        let sensitive = ["not", "never", "no", "cannot", "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        // Punctuation also confirms a complete last word before the next sentence starts.
        for end in text.indices.reversed() where text[end].isWhitespace || (text[end] == "." && text.index(after: end) == text.endIndex) {
            let part = String(text[..<end])
            guard part.count > prefix.count else { break }
            guard prior == part || prior.hasPrefix(part + " ") else { continue }
            let words = part.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 3, let last = words.last else { break }
            let next = text[text.index(after: end)...].lowercased()
            if words.suffix(2).contains(where: { sensitive.contains($0) || $0.hasSuffix("n't") || $0.hasSuffix("n’t") || $0.contains(where: \.isNumber) }) { return nil }
            if text[end] == "." && (last.count < 2 || ["mr", "dr", "mrs", "ms", "e.g", "i.e"].contains(last)) { return nil }
            if last == "computer" && next.hasPrefix("s") || last == "programming" && next.hasPrefix("l") { return nil }
            if !Self.safeEnd(last) || open.contains(last) || ["new", "all", "have", "you"].contains(last) { continue }
            if let i = words.lastIndex(where: open.contains), !words[i...].contains(where: { $0.hasSuffix(",") }),
               time - since < 1.3 || words.count - i < 5 || (i == 0 || words[i - 1].hasSuffix(",")) && words.count - i < 7 { continue }
            return part
        }
        return nil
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
    public var canClear: () -> Bool = { true }
    public var changed: () -> Void = {}
    public private(set) var groups: [CaptionSegment] = []
    public var pairs: [CaptionSegment] { groups.filter(\.finalized) }
    public var draft: String { originals ? splitter.draft.trimmingCharacters(in: .whitespaces) : "" }
    public var frozen: String { originals ? pending.first?.source ?? "" : "" }
    public var draftTranslation: String { draftID == nil ? "" : groups.last?.translation ?? "" }
    public var reading: (current: CaptionSegment?, previous: CaptionSegment?) {
        (groups.last, groups.dropLast().last)
    }
    public var finalizingTranslation: String { pending.first?.translation ?? "" }
    public var following: Bool { !pending.isEmpty || !splitter.draft.isEmpty }
    public var active: Bool { phase == .running || phase == .preparing || phase == .authorizing }
    public private(set) var quiet = false
    public private(set) var delayed = false
    private var splitter = Segmenter()
    private var pending: [CaptionSegment] = []
    private struct Request {
        let id: Int
        let group: CaptionSegment
        let final: Bool
    }
    private var flight: Request?
    private var candidate: CaptionSegment?
    private var draftID: Int?
    private var submitted = "", displayed = ""
    private var latestTime = 0.0
    private var submittedAt = -Double.infinity
    private var sequence = 0, groupSequence = 0
    private var lastTranslation = -Double.infinity
    private var awaitingFreshAudio = false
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
        awaitingFreshAudio = !groups.isEmpty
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
        flight = nil
        resetDraft()
        splitter = Segmenter()
        if !keep { groups = [] }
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
        case .fade:
            if !awaitingFreshAudio && pending.isEmpty && draftID == nil && canClear() && ProcessInfo.processInfo.systemUptime - lastTranslation >= 1.2 { groups = [] }
        case .failure(let error): return end(.error(error))
        case let .hypothesis(text, at, final):
            let previous = splitter.draft
            let complete = splitter.update(text, at: at, final: final)
            for source in complete {
                guard pending.count < 4 else { return end(.error(.overloaded)) }
                pending.append(updateDraft(source))
                resetDraft()
            }
            let source = splitter.draft.trimmingCharacters(in: .whitespaces)
            if !source.isEmpty {
                var group = updateDraft(source)
                if complete.isEmpty, let prefix = splitter.preview(after: submitted, previous: previous, at: at),
                   at - submittedAt >= 0.4 || prefix.dropFirst(submitted.count).split(separator: " ").count >= 3 {
                    group.source = prefix
                    candidate = group
                }
            } else if draftID != nil {
                groups.removeLast()
                resetDraft()
            }
            latestTime = at
            drain()
        case let .translated(id, text):
            guard let request = flight, request.id == id else { return }
            flight = nil
            let group = request.group
            if let index = groups.firstIndex(where: { $0.id == group.id && $0.revision == group.revision }),
               !groups[index].finalized, request.final || draftID == group.id {
                if request.final {
                    guard text != nil else { return end(.error(.translation)) }
                    pending.removeFirst()
                    groups[index].finalized = true
                } else if text != nil { displayed = group.source }
                if let text {
                    groups[index].translation = text
                    lastTranslation = ProcessInfo.processInfo.systemUptime
                }
            }
            drain()
        }
        changed()
    }

    private func resetDraft() {
        draftID = nil
        submitted = ""
        displayed = ""
        submittedAt = -.infinity
        candidate = nil
    }

    private func updateDraft(_ source: String) -> CaptionSegment {
        if draftID == nil {
            awaitingFreshAudio = false
            groupSequence += 1
            draftID = groupSequence
            if groups.count >= 32 { groups.removeFirst() }
            groups.append(CaptionSegment(id: groupSequence, source: source))
        }
        let i = groups.count - 1
        groups[i].source = source
        func valid(_ prefix: String) -> Bool {
            guard !prefix.isEmpty, source != prefix else { return true }
            guard source.hasPrefix(prefix), let next = source.dropFirst(prefix.count).first else { return false }
            return next.isWhitespace || ".,!?;:".contains(next)
        }
        if !valid(submitted) {
            groups[i].revision += 1
            submitted = ""
            submittedAt = -.infinity
        }
        if !valid(displayed) { displayed = ""; groups[i].translation = "" }
        if let candidate, !valid(candidate.source) || candidate.revision != groups[i].revision { self.candidate = nil }
        return groups[i]
    }

    private func drain() {
        guard flight == nil, let group = pending.first ?? candidate else { return }
        let final = !pending.isEmpty
        if !final {
            candidate = nil
            submitted = group.source
            submittedAt = latestTime
        }
        sequence += 1
        flight = Request(id: sequence, group: group, final: final)
        run?.translate(CaptionSegment(id: sequence, source: group.source))
    }
}
