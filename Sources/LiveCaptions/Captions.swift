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

// A seal is provisional until the ASR stream ends. Never skip a changed
// prefix by guessing how many new words correspond to the old seal.
struct Segmenter {
    private var consumed = ""
    private var since: Double?
    private(set) var draft = ""

    func revisesSeals(_ text: String) -> Bool {
        guard !consumed.isEmpty else { return false }
        guard text.hasPrefix(consumed) else { return true }
        // A former sentence stop can become a decimal point (25. → 25.50).
        guard let next = text.dropFirst(consumed.count).first, !next.isWhitespace else { return false }
        return consumed.last == "." || consumed.last?.isLetter == true
    }

    mutating func update(_ text: String, at time: Double, final: Bool) -> [String] {
        if revisesSeals(text) { self = Segmenter() }
        var start = text.index(text.startIndex, offsetBy: consumed.count)
        draft = String(text[start...])
        if draft.allSatisfy(\.isWhitespace) { draft = ""; since = nil }
        var result: [String] = []
        while !draft.isEmpty {
            if since == nil { since = time }
            guard let end = boundary(final: final) else { break }
            let part = draft[..<end]
            start = text.index(start, offsetBy: part.count)
            consumed = String(text[..<start])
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
        "should", "could", "must", "might", "may", "shall", "did", "do", "does", "had", "were", "need",
        "not", "never", "no", "without", "cannot", "a", "the", "an", "and", "of", "or", "to", "is", "with", "in",
        "only", "about", "are", "this", "that", "some", "on", "for", "but", "it", "by", "as", "at", "from", "if",
        "which", "your", "we", "can", "will", "would", "has", "was", "be", "more", "than", "also", "really",
        "per", "each", "very", "either", "both", "it's", "it’s", "that's", "you're", "they're", "i'm", "we're",
        "doing", "going", "computer", "binary", "data", "machine", "artificial", "search", "creative", "open",
        "high", "problem", "algorithm", "greater", "less", "equal", "decimal", "technical", "such", "otherwise", "just", "so", "actually"
    ]
    private static let quantities: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "trillion", "dozen", "half", "quarter", "point", "minus", "plus"
    ]
    private static func sensitive(_ token: String) -> Bool {
        let word = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return word.contains(where: \.isNumber) || word.split(separator: "-").contains { quantities.contains(String($0)) }
            || word.hasSuffix("n't") || word.hasSuffix("n’t")
            || ["not", "never", "no", "none", "nothing", "neither", "nor", "without", "cannot", "nobody", "hardly"].contains(word)
    }

    // Recheck both sides of a candidate when its context changes.
    static func supports(_ prefix: String, in source: String) -> Bool {
        guard !prefix.isEmpty else { return true }
        guard source.hasPrefix(prefix) else { return false }
        let tail = source.dropFirst(prefix.count)
        if let next = tail.first, !next.isWhitespace && !".,!?;:".contains(next) { return false }
        let following = tail.split(whereSeparator: \.isWhitespace).prefix(2).map { $0.lowercased() }
        if let first = following.first, sensitive(first) { return false }
        if following.count == 2, ["really", "actually", "almost", "just", "only", "about"].contains(following[0]),
           sensitive(following[1]) { return false }
        return true
    }

    private static func safeEnd(_ token: String) -> Bool {
        let w = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return !w.isEmpty && !weakEnds.contains(w) && !sensitive(w)
    }

    // Translate the entire stable prefix. A later revision can change Chinese word order.
    func preview(after prefix: String, previous: String, at time: Double) -> String? {
        guard let since, time - since >= 0.45 else { return nil }
        let text = draft.trimmingCharacters(in: .whitespaces)
        let prior = previous.trimmingCharacters(in: .whitespaces)
        let open = ["if", "although", "unless", "when", "because", "while", "whether"]
        // Punctuation also confirms a complete last word before the next sentence starts.
        for end in text.indices.reversed() where text[end].isWhitespace || (text[end] == "." && text.index(after: end) == text.endIndex) {
            let part = String(text[..<end])
            guard part.count > prefix.count else { break }
            guard prior == part || prior.hasPrefix(part + " ") else { continue }
            let words = part.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 3, let last = words.last else { break }
            let next = text[text.index(after: end)...].lowercased()
            if words.suffix(2).contains(where: Self.sensitive) || !Self.supports(part, in: text) { return nil }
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
    func cancelTranslation()
    func stop()
}

@MainActor
public final class CaptionSession {
    public enum Phase: Equatable { case idle, preparing, authorizing, running, paused, stopped, error(CaptionError) }
    public private(set) var phase = Phase.idle
    // Older builds persisted a direction. Never restore it into this English-only preview.
    public let language: CaptionLanguage = .english
    public var originals: Bool { didSet { defaults.set(originals, forKey: "captions.originals"); changed() } }
    public var hasRead: ((CaptionSegment) -> Bool)?
    public var canClear: () -> Bool = { true }
    public var changed: () -> Void = {}
    public private(set) var groups: [CaptionSegment] = []
    // Overflow snapshots remain reviewable without competing for live translation destinations.
    public private(set) var snapshots: [CaptionSegment] = []
    public var pairs: [CaptionSegment] { groups.filter(\.finalized) }
    public var draft: String { originals ? splitter.draft.trimmingCharacters(in: .whitespaces) : "" }
    public var frozen: String { originals ? pending.first?.source ?? "" : "" }
    public var draftTranslation: String { activeDraft?.translation ?? "" }
    public var reading: (current: CaptionSegment?, previous: CaptionSegment?) {
        (groups.last, groups.dropLast().last)
    }
    public var finalizingTranslation: String { pending.first?.translation ?? "" }
    public var following: Bool { !pending.isEmpty || !splitter.draft.isEmpty }
    public var active: Bool { phase == .running || phase == .preparing || phase == .authorizing }
    public private(set) var quiet = false
    public private(set) var delayed = false
    private var splitter = Segmenter()
    // Only this cumulative ASR stream can be revised. A new stream may have
    // identical text, and must never inherit the previous stream's identity.
    private var seals: [CaptionSegment] = []
    private var pending: [CaptionSegment] = []
    private struct Request {
        let id: Int
        let group: CaptionSegment
        let final: Bool
    }
    private var flight: Request?
    private var candidate: CaptionSegment?
    private struct DraftKey {
        let generation: Int
        let id: Int
        var revision: Int
    }
    private var generation = 0
    private var draftKey: DraftKey?
    private var activeDraft: CaptionSegment? {
        guard run != nil, let key = draftKey, key.generation == generation,
              let last = groups.last, last.id == key.id, last.revision == key.revision,
              !last.finalized, !pending.contains(where: { $0.id == last.id }) else { return nil }
        return last
    }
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
        case .error(.overloaded): return "处理过载"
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
        generation += 1
        let ticket = generation
        run = next
        awaitingFreshAudio = !groups.isEmpty
        phase = .preparing
        changed()
        next.start(language: language) { [weak self, weak next] event in
            DispatchQueue.main.async { [weak self, weak next] in
                guard let self, let next, self.generation == ticket, self.run === next else { return }
                self.receive(event)
            }
        }
    }

    public func stop() { end(.stopped) }
    public func pause(clear: Bool = false) {
        if active || phase == .paused || clear && !groups.isEmpty { end(.paused, keep: !clear) }
    }

    private func end(_ state: Phase, keep: Bool = false) {
        connectionTimeout?.cancel()
        connectionTimeout = nil
        let old = run
        run = nil
        old?.stop()
        phase = state
        if state == .error(.overloaded) {
            // Discard queued placeholders, keeping unread translations in view.
            groups.removeAll { group in
                group.translation.isEmpty && pending.contains { $0.id == group.id }
            }
        } else if !keep { groups = []; snapshots = [] }
        seals = []
        pending = []
        flight = nil
        resetDraft()
        splitter = Segmenter()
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
            if !awaitingFreshAudio && pending.isEmpty && draftKey == nil && canClear() && ProcessInfo.processInfo.systemUptime - lastTranslation >= CaptionHighlight.readingTime { groups = []; snapshots = [] }
        case .failure(let error): return end(.error(error))
        case let .hypothesis(text, at, final):
            let revised = splitter.revisesSeals(text)
            let previous = splitter.draft
            let complete = splitter.update(text, at: at, final: final)
            if revised {
                guard replaceSeals(with: complete) else { return }
            } else {
                for source in complete {
                    guard pending.count < 4 else { return end(.error(.overloaded)) }
                    guard let group = updateDraft(source) else { return }
                    pending.append(group)
                    seals.append(group)
                    resetDraft()
                }
            }
            if final { seals = [] }
            let source = splitter.draft.trimmingCharacters(in: .whitespaces)
            if !source.isEmpty {
                guard var group = updateDraft(source) else { return }
                if !revised, complete.isEmpty, let prefix = splitter.preview(after: submitted, previous: previous, at: at),
                   at - submittedAt >= 0.4 || prefix.dropFirst(submitted.count).split(separator: " ").count >= 3 {
                    group.source = prefix
                    candidate = group
                }
            } else if draftKey != nil {
                guard activeDraft != nil else { return end(.error(.overloaded)) }
                groups.removeLast()
                resetDraft()
            }
            if let request = flight, !request.final,
               !pending.isEmpty || !supportsPreview(request.group) {
                flight = nil
                run?.cancelTranslation()
            }
            latestTime = at
            drain()
        case let .translated(id, text):
            guard let request = flight, request.id == id else { return }
            flight = nil
            let group = request.group
            if request.final {
                // Consume a matching queue entry even if its destination is gone.
                // A rejected callback must never resubmit the same final.
                if pending.first == group {
                    pending.removeFirst()
                    if let index = finalDestination(for: group) {
                        guard let text else { return end(.error(.translation)) }
                        groups[index].finalized = true
                        groups[index].translation = text
                        lastTranslation = ProcessInfo.processInfo.systemUptime
                    }
                }
            } else if let text, supportsPreview(group) {
                displayed = group.source
                groups[groups.count - 1].translation = text
                lastTranslation = ProcessInfo.processInfo.systemUptime
            }
            drain()
        }
        changed()
    }

    // On a changed seal, parse the full stream again. Keep unchanged neighbors,
    // and reuse the affected IDs in order, invalidating every old revision.
    private func replaceSeals(with complete: [String]) -> Bool {
        var old = seals
        if draftKey != nil {
            guard let draft = activeDraft else { end(.error(.overloaded)); return false }
            old.append(draft)
        }
        let tail = splitter.draft.trimmingCharacters(in: .whitespaces)
        let sources = complete + (tail.isEmpty ? [] : [tail])
        // Align whole sentences. Unchanged matches, including repeated short
        // sentences between two edits, retain their translations and requests.
        let diff = complete.difference(from: seals.map(\.source))
        var removed = Set<Int>(), inserted = Set<Int>()
        for edit in diff {
            switch edit {
            case let .remove(index, _, _): removed.insert(index)
            case let .insert(index, _, _): inserted.insert(index)
            }
        }
        var matches = Array(zip(seals.indices.filter { !removed.contains($0) },
                                complete.indices.filter { !inserted.contains($0) }))
        let retainDraft = draftKey != nil && !tail.isEmpty && old.last?.source == tail
        if retainDraft { matches.append((seals.count, complete.count)) }
        var anchors: [CaptionSegment] = []
        var invalid = Set<Int>(), replacements: [CaptionSegment] = []
        var start = 0
        for (oldEnd, newEnd) in matches + [(old.count, sources.count)] {
            let changed = old[start..<oldEnd]
            invalid.formUnion(changed.map(\.id))
            for (offset, source) in sources[anchors.count..<newEnd].enumerated() {
                let group: CaptionSegment
                if offset < changed.count {
                    let prior = old[start + offset]
                    group = CaptionSegment(id: prior.id, source: source, revision: prior.revision + 1)
                } else {
                    groupSequence += 1
                    group = CaptionSegment(id: groupSequence, source: source)
                }
                anchors.append(group)
                replacements.append(group)
            }
            if oldEnd < old.count { anchors.append(old[oldEnd]) }
            start = oldEnd + 1
        }
        pending.removeAll { invalid.contains($0.id) }
        if let request = flight, invalid.contains(request.group.id) {
            run?.cancelTranslation()
            flight = nil
        }
        snapshots.removeAll { invalid.contains($0.id) }
        groups.removeAll { invalid.contains($0.id) }
        if !retainDraft { resetDraft() }
        seals = Array(anchors.prefix(complete.count))
        if !tail.isEmpty, let draft = anchors.last {
            draftKey = DraftKey(generation: generation, id: draft.id, revision: draft.revision)
        }
        let order = Dictionary(uniqueKeysWithValues: anchors.enumerated().map { ($1.id, $0) })
        for group in replacements {
            if group.id != draftKey?.id && pending.count >= 4 { end(.error(.overloaded)); return false }
            if groups.count >= 32 && evictReadGroup() == nil { return false }
            let position = groups.firstIndex { order[$0.id, default: -1] > order[group.id, default: -1] } ?? groups.endIndex
            groups.insert(group, at: position)
            if group.id != draftKey?.id { pending.append(group) }
        }
        return true
    }

    private func resetDraft() {
        draftKey = nil
        submitted = ""
        displayed = ""
        submittedAt = -.infinity
        candidate = nil
    }

    private func evictReadGroup() -> Int? {
        var fallback: Int?
        for (index, group) in groups.enumerated() {
            guard group.id != draftKey?.id, group.id != flight?.group.id, group.id != candidate?.id,
                  !pending.contains(where: { $0.id == group.id }),
                  group.finalized || !seals.contains(where: { $0.id == group.id }) else { continue }
            if hasRead?(group) ?? canClear() {
                groups.remove(at: index)
                return index
            }
            if fallback == nil && group.finalized { fallback = index }
        }
        guard let index = fallback else {
            end(.error(.overloaded))
            return nil
        }
        snapshots.append(groups.remove(at: index))
        if snapshots.count > 32 { snapshots.removeFirst() }
        return index
    }

    private func updateDraft(_ source: String) -> CaptionSegment? {
        if draftKey == nil {
            if groups.count >= 32 && evictReadGroup() == nil { return nil }
            awaitingFreshAudio = false
            groupSequence += 1
            draftKey = DraftKey(generation: generation, id: groupSequence, revision: 0)
            groups.append(CaptionSegment(id: groupSequence, source: source))
        }
        guard var draft = activeDraft else { end(.error(.overloaded)); return nil }
        draft.source = source
        func valid(_ prefix: String) -> Bool { Segmenter.supports(prefix, in: source) }
        if !valid(submitted) {
            draft.revision += 1
            draftKey?.revision = draft.revision
            submitted = ""
            submittedAt = -.infinity
        }
        if !valid(displayed) { displayed = ""; draft.translation = "" }
        if let candidate, !valid(candidate.source) || candidate.revision != draft.revision { self.candidate = nil }
        groups[groups.count - 1] = draft
        return draft
    }

    private func supportsPreview(_ group: CaptionSegment) -> Bool {
        guard let draft = activeDraft, draft.id == group.id, draft.revision == group.revision else { return false }
        return Segmenter.supports(group.source, in: draft.source)
    }

    private func finalDestination(for group: CaptionSegment) -> Int? {
        groups.firstIndex {
            !$0.finalized && $0.id == group.id && $0.revision == group.revision && $0.source == group.source
        }
    }

    private func drain() {
        guard flight == nil else { return }
        while let first = pending.first, finalDestination(for: first) == nil { pending.removeFirst() }
        if let candidate, !supportsPreview(candidate) { self.candidate = nil }
        guard let group = pending.first ?? candidate else { return }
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
