import Foundation
import Testing
@testable import LiveCaptions

private final class StubRun: CaptionRun {
    var emit: (CaptionEvent) -> Void = { _ in }
    var language: CaptionLanguage?
    var submitted: [CaptionSegment] = []
    var stops = 0, cancellations = 0
    func cancelTranslation() { cancellations += 1 }
    func start(language: CaptionLanguage, send: @escaping (CaptionEvent) -> Void) {
        self.language = language
        emit = send
        emit(.ready)
    }
    func translate(_ segment: CaptionSegment) { submitted.append(segment) }
    func stop() { stops += 1 }
}

@MainActor
private final class Rig {
    var runs: [StubRun] = []
    private let suite = "captions-" + UUID().uuidString
    lazy var defaults = UserDefaults(suiteName: suite)!

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    lazy var session = CaptionSession(defaults: defaults) { [unowned self] in
        let run = StubRun()
        self.runs.append(run)
        return run
    }
    func drain() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}

@MainActor
struct CaptionSessionTests {
    @Test func ignoresLegacyChineseDirection() async throws {
        let rig = Rig()
        rig.defaults.set("zh-CN", forKey: "captions.language")
        rig.defaults.set(false, forKey: "captions.originals")
        let session = rig.session
        #expect(session.language == .english && !session.originals)
        session.play()
        await rig.drain()
        #expect(rig.runs.first?.language == .english)
        session.pause()
        session.play()
        #expect(rig.runs.last?.language == .english)
        session.stop()
    }

    @Test func pauseResumeAndLateWork() async throws {
        let rig = Rig(), session = rig.session
        #expect(session.language == .english && session.originals && !session.active)
        #expect(rig.runs.isEmpty)
        session.play()
        session.play()
        #expect(rig.runs.count == 1)
        let first = try #require(rig.runs.first)
        first.emit(.hypothesis("Yes! Hel", 1, false))
        await rig.drain()
        #expect(session.status == "翻译中")
        #expect(session.draft.contains("Hel") && session.frozen == "Yes!")
        session.originals = false
        #expect(session.draft.isEmpty && session.frozen.isEmpty)
        #expect(session.status == "翻译中" && first.submitted.count == 1)
        first.emit(.translated(12345, "不匹配"))
        await rig.drain()
        #expect(session.pairs.isEmpty)
        first.emit(.translated(1, "是！"))
        await rig.drain()
        #expect(session.status == "识别中" && session.pairs.first?.translation == "是！")
        session.originals = true
        #expect(session.draft.contains("Hel") && session.pairs.first?.source == "Yes!")
        first.emit(.hypothesis("Yes! Hello.", 2, true))
        await rig.drain()
        let snapshot = session.groups
        session.pause()
        #expect(session.groups == snapshot && session.reading.current?.source == "Hello.")
        #expect(first.stops == 1 && session.draft.isEmpty && session.pairs.count == 1)
        first.emit(.translated(2, "迟到"))
        #expect(session.phase == .paused && rig.runs.count == 1)
        session.play()
        let second = try #require(rig.runs.last)
        await rig.drain()
        #expect(second.language == .english && second.submitted.isEmpty)
        second.emit(.fade)
        await rig.drain()
        #expect(session.groups == snapshot)
        #expect(session.pairs.count == 1 && session.pairs.last?.translation == "是！")
        #expect(session.language == .english && session.phase == .running)
        session.stop()
        rig.runs.last?.emit(.failure(.disconnected))
        await rig.drain()
        #expect(session.phase == .stopped && session.pairs.isEmpty)
        #expect(rig.runs.allSatisfy { $0.stops == 1 })
    }

    @Test func readingKeepsNewestGroupInPlaceWhileEarlierTranslationsArrive() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("One! Two! Three! New", 1, false))
        await rig.drain()
        #expect(session.reading.current?.source == "New" && session.reading.previous?.source == "Three!")
        let id = session.reading.previous?.id
        session.originals = false
        for i in 1...3 {
            run.emit(.translated(i, String(i)))
            await rig.drain()
            #expect(session.reading.previous?.id == id && session.reading.current?.translation == "")
        }
        #expect(session.reading.previous?.translation == "3")
        session.originals = true
        run.emit(.hypothesis("One! Two! Three! New sentence.", 2, true))
        await rig.drain()
        #expect(session.reading.previous?.id == id && session.reading.current?.source == "New sentence.")
        run.emit(.translated(4, "新句子。"))
        await rig.drain()
        #expect(session.reading.previous?.id == id && session.reading.current?.translation == "新句子。")
        session.stop()
        #expect(session.reading.current == nil && session.reading.previous == nil)
    }

    @Test func completePairsInOrderAndClearOnLock() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("One! Two! Three!", 1, true))
        await rig.drain()
        #expect(run.submitted.count == 1)
        for id in 1...3 {
            run.emit(.translated(id, String(id)))
            await rig.drain()
        }
        #expect(session.pairs.map(\.source) == ["One!", "Two!", "Three!"])
        #expect(session.pairs.map(\.translation) == ["1", "2", "3"])
        session.pause(clear: true)
        #expect(session.pairs.isEmpty && session.phase == .paused && run.stops == 1)
    }

    @Test(arguments: [CaptionError.permission, .disconnected])
    func captureLossDiscardsQueuedWorkUntilManualRestart(_ error: CaptionError) async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("One! Two! Three! More", 1, false))
        run.emit(.translated(1, "一"))
        await rig.drain()
        #expect(run.submitted.count == 2 && session.pairs.count == 1)
        #expect(!session.frozen.isEmpty && !session.draft.isEmpty)
        run.emit(.failure(error))
        run.emit(.translated(2, "二"))
        run.emit(.hypothesis("Late!", 2, true))
        await rig.drain()
        #expect(session.phase == .error(error) && !session.active && run.stops == 1)
        #expect(session.pairs.isEmpty && session.draft.isEmpty && session.frozen.isEmpty)
        #expect(run.submitted.count == 2 && rig.runs.count == 1)
        session.play()
        let fresh = try #require(rig.runs.last)
        run.emit(.failure(error))
        fresh.emit(.hypothesis("Fresh!", 1, true))
        await rig.drain()
        #expect(session.phase == .running && fresh.language == .english)
        #expect(fresh.submitted.map(\.source) == ["Fresh!"])
        session.stop()
    }

    @Test func errorsAreRetryableAndBacklogBounded() async {
        let rig = Rig(), session = rig.session
        session.play()
        rig.runs.last?.emit(.failure(.permission))
        await rig.drain()
        #expect(session.phase == .error(.permission))
        session.play()
        rig.runs.last?.emit(.hypothesis("A! B! C! D! E!", 1, true))
        await rig.drain()
        #expect(session.phase == .error(.overloaded))
        #expect(rig.runs.allSatisfy { $0.stops == 1 })
    }

    @Test func authorizationTimeoutDoesNotImplyDisconnectionOrStartOnLateGrant() async {
        let first = StubRun(), second = StubRun()
        var queue = [first, second]
        let suite = "captions-" + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let session = CaptionSession(defaults: UserDefaults(suiteName: suite)!, connectionWait: 0) {
            queue.removeFirst()
        }
        session.play()
        first.emit(.authorizing)
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        #expect(session.status == "等待超时")
        #expect(first.stops == 1 && !session.active)
        first.emit(.ready)
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        #expect(!session.active)
        session.play()
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        #expect(session.phase == .running && second.stops == 0)
        session.stop()
    }

    @Test func cancelDuringAuthorization() async {
        let rig = Rig(), session = rig.session
        session.play()
        rig.runs.first?.emit(.authorizing)
        await rig.drain()
        #expect(session.phase == .authorizing)
        session.stop()
        rig.runs.first?.emit(.ready)
        rig.runs.first?.emit(.hypothesis("Late!", 0, true))
        await rig.drain()
        #expect(session.phase == .stopped && session.pairs.isEmpty)
        #expect(rig.runs.first?.stops == 1)
    }

    @Test func followsStablePhrasesThenFreezesWholeSentence() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("To get together with friends", 0, false))
        run.emit(.hypothesis("To get together with friends and", 1.3, false))
        await rig.drain()
        #expect(run.submitted.map(\.source) == ["To get together with friends"])
        run.emit(.translated(1, "与朋友相聚"))
        run.emit(.hypothesis("To get together with friends and share our favorite food", 2, false))
        run.emit(.hypothesis("To get together with friends and share our favorite food before", 2.3, false))
        await rig.drain()
        #expect(session.pairs.isEmpty && session.draftTranslation == "与朋友相聚")
        #expect(run.submitted.last?.source == "To get together with friends and share our favorite food")
        run.emit(.translated(2, "与朋友相聚，分享美食"))
        await rig.drain()
        session.originals = false
        #expect(session.draft.isEmpty && session.draftTranslation == "与朋友相聚，分享美食")
        run.emit(.hypothesis("To get together with friends and share our favorite food before class.", 3, true))
        await rig.drain()
        #expect(session.finalizingTranslation == "与朋友相聚，分享美食" && session.frozen.isEmpty)
        run.emit(.translated(3, "课前和朋友相聚，分享美食。"))
        run.emit(.translated(1, "旧译文"))
        await rig.drain()
        #expect(session.pairs.map(\.translation) == ["课前和朋友相聚，分享美食。"])
        #expect(session.draftTranslation.isEmpty && session.finalizingTranslation.isEmpty)
        session.stop()
    }

    @Test func correctedPrefixAndLatePreviewCannotReplaceFinalOrNextSentence() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("We are learning computer science", 0, false))
        run.emit(.hypothesis("We are learning computer science today", 2, false))
        run.emit(.hypothesis("We are teaching computer science today. New", 3, false))
        await rig.drain()
        #expect(run.submitted.count == 2 && run.cancellations == 1)
        run.emit(.translated(1, "旧稿"))
        await rig.drain()
        #expect(session.draftTranslation.isEmpty && session.finalizingTranslation.isEmpty)
        #expect(run.submitted.count == 2 && session.draft == "New")
        run.emit(.translated(2, "今天我们教授计算机科学。"))
        await rig.drain()
        #expect(session.pairs.count == 1 && session.draft == "New")
        session.pause(clear: true)
        #expect(session.draftTranslation.isEmpty && session.pairs.isEmpty)
    }

    @Test func preservesNegationWithSubjectAtLongBoundary() {
        var split = Segmenter()
        let start = "We want to send the message that computer science itself is not about programming"
        let parts = split.update(start + " it's not about Python", at: 1, final: false)
        #expect(parts == [start])
        #expect(split.draft.trimmingCharacters(in: .whitespaces) == "it's not about Python")
    }

    @Test func avoidsUnsafePrefixes() {
        for text in ["We know this is not true", "You will need 32 bits here", "If you look very carefully at", "Even now, if you have the answer already", "We are learning computer science"] {
            var split = Segmenter()
            _ = split.update(text, at: 0, final: false)
            #expect(split.preview(after: "", previous: text, at: 2) == nil)
        }
    }

    @Test func stableClauseAndRevisionRollback() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        let prefix = "We wonder whether the new computer system"
        run.emit(.hypothesis(prefix, 0, false))
        run.emit(.hypothesis(prefix + " will actually", 1.5, false))
        await rig.drain()
        let original = try #require(session.reading.current)
        #expect(original.id > 0 && run.submitted.map(\.source) == [prefix])
        run.emit(.hypothesis("We wonder whether the old computer system", 1.6, false))
        run.emit(.hypothesis(prefix, 1.7, false))
        run.emit(.hypothesis(prefix + " will", 1.8, false))
        run.emit(.translated(1, "旧译"))
        await rig.drain()
        #expect(session.reading.current?.revision == original.revision + 1)
        #expect(session.draftTranslation.isEmpty && run.submitted.count == 2)
        run.emit(.translated(2, "我们想知道新计算机系统"))
        run.emit(.hypothesis(prefix + " will work. Next", 3, false))
        await rig.drain()
        #expect(session.reading.previous?.id == original.id)
        #expect(session.reading.previous?.translation == "我们想知道新计算机系统")
        run.emit(.translated(3, "定稿"))
        run.emit(.translated(2, "过期"))
        await rig.drain()
        #expect(session.reading.previous?.translation == "定稿" && session.reading.current?.source == "Next")
        session.stop()
    }

    @Test func punctuationConfirmsShortSentenceBeforeFocusSwitch() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("We have to wait", 0, false))
        run.emit(.hypothesis("We have to wait.", 0.6, false))
        await rig.drain()
        #expect(run.submitted.map(\.source) == ["We have to wait"])
        run.emit(.translated(1, "我们必须等"))
        await rig.drain()
        #expect(session.reading.current?.translation == "我们必须等")
        run.emit(.hypothesis("We have to wait. I", 0.8, false))
        await rig.drain()
        #expect(session.reading.previous?.translation == "我们必须等")
        #expect(run.submitted.last?.source == "We have to wait.")
        session.stop()
    }

    @Test func oldExtensionCannotOverwriteRestoredPrefix() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        let first = "To get together with friends"
        let longer = first + " and share our favorite food"
        run.emit(.hypothesis(first, 0, false))
        run.emit(.hypothesis(first + " and", 1, false))
        run.emit(.translated(1, "与朋友相聚"))
        run.emit(.hypothesis(longer, 2, false))
        run.emit(.hypothesis(longer + " before", 2.3, false))
        await rig.drain()
        #expect(run.submitted.last?.source == longer)
        run.emit(.hypothesis("To work together with friends", 2.4, false))
        run.emit(.hypothesis(longer + " before class", 2.5, false))
        run.emit(.translated(2, "分享美食"))
        await rig.drain()
        #expect(session.reading.current?.translation.isEmpty == true)
        #expect(session.reading.current?.revision == 1)
        session.pause()
        let frozen = session.groups
        session.play()
        rig.runs.last?.emit(.fade)
        await rig.drain()
        #expect(session.groups == frozen && !frozen.isEmpty)
        session.stop()
    }

    @Test func correctedSealedLengthDoesNotShiftNextGroup() {
        var split = Segmenter()
        #expect(split.update("It works. Next", at: 0, final: false) == ["It works."])
        #expect(split.revisesSeals("It actually works. Next line."))
        #expect(split.update("It actually works. Next line.", at: 1, final: true) == ["It actually works.", "Next line."])
    }

    @Test func realignsCommittedWordsAcrossPunctuationChanges() {
        var split = Segmenter()
        #expect(split.update("It works. Next", at: 0, final: false) == ["It works."])
        for text in ["It works next", "It. Works next", "It worked. Next", "It really works. Next", "It works. Next"] {
            let complete = split.update(text, at: 1, final: false)
            let words = (complete + [split.draft]).joined(separator: " ").split(separator: " ")
            #expect(words.joined(separator: " ") == text)
            #expect(split.draft.lowercased().hasSuffix("next"))
        }
        #expect(split.update("It works next week.", at: 2, final: true) == ["It works next week."])
        #expect(split.update("One! Two! More", at: 3, final: false) == ["One!", "Two!"])
        #expect(split.update("One two more words.", at: 4, final: true) == ["One two more words."])
    }

    @Test func noPartialAssertionsAcrossNegationOrAmounts() {
        for (prefix, tail) in [("I think we should", "not"), ("We need twenty", "five"),
                               ("We need two hundred", "and twenty"), ("We recommend buying", "nothing"),
                               ("I think they could", "never"), ("Our new plan costs", "25 dollars")] {
            var split = Segmenter()
            _ = split.update(prefix, at: 0, final: false)
            _ = split.update(prefix + " " + tail, at: 1, final: false)
            #expect(split.preview(after: "", previous: prefix, at: 1) == nil, "\(prefix) | \(tail)")
        }
    }

    @Test func retractsUnsafePreviewBeforeCallbackAndRecovers() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        let base = "We recommend buying"
        run.emit(.hypothesis(base, 0, false))
        run.emit(.hypothesis(base + " supplies", 1, false))
        await rig.drain()
        #expect(run.submitted.first?.source == base)
        run.emit(.hypothesis(base + " nothing", 1.2, false))
        run.emit(.translated(1, "我们建议购买"))
        await rig.drain()
        #expect(session.draftTranslation.isEmpty)
        let corrected = "We should not buy twenty five new computers"
        run.emit(.hypothesis(corrected, 2, false))
        run.emit(.hypothesis(corrected + " today", 3, false))
        await rig.drain()
        let request = try #require(run.submitted.last)
        #expect(request.source == corrected)
        run.emit(.translated(request.id, "我们不该购买二十五台新电脑"))
        await rig.drain()
        #expect(session.draftTranslation == "我们不该购买二十五台新电脑")
        session.stop()
    }

    @Test func amountRevisionRetractsAlreadyVisibleTranslation() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("We purchased twenty five new computers", 0, false))
        run.emit(.hypothesis("We purchased twenty five new computers today", 1, false))
        run.emit(.translated(1, "买了二十五台新电脑"))
        await rig.drain()
        #expect(session.draftTranslation == "买了二十五台新电脑")
        run.emit(.hypothesis("We purchased twenty six", 2, false))
        await rig.drain()
        #expect(session.draftTranslation.isEmpty)
        run.emit(.hypothesis("We purchased twenty six new computers.", 3, true))
        run.emit(.translated(2, "买了二十六台新电脑"))
        await rig.drain()
        #expect(session.reading.current?.translation == "买了二十六台新电脑")
        session.stop()
    }

    @Test func finalPreemptsStalledPreview() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("We recommend buying", 0, false))
        run.emit(.hypothesis("We recommend buying supplies", 1, false))
        run.emit(.hypothesis("We recommend buying supplies.", 2, true))
        await rig.drain()
        #expect(run.submitted.map(\.source) == ["We recommend buying", "We recommend buying supplies."])
        #expect(run.cancellations == 1)
        run.emit(.translated(2, "定稿"))
        run.emit(.translated(1, "草稿"))
        await rig.drain()
        #expect(session.pairs.last?.translation == "定稿")
        session.stop()
    }

    @Test func noSilentEvictionWhenReadingIsBlocked() async throws {
        let rig = Rig(), session = rig.session
        session.canClear = { false }
        session.play()
        let run = try #require(rig.runs.first)
        for id in 1...33 {
            run.emit(.hypothesis("Line \(id)!", Double(id), true))
            run.emit(.translated(id, "字幕\(id)"))
            await rig.drain()
        }
        #expect(session.groups.first?.translation == "字幕1")
        #expect(session.phase == .error(.overloaded) || session.groups.count == 33)
        session.stop()
    }

    @Test(arguments: [false, true])
    func revisedSealReplacesWholeGroup(alreadyVisible: Bool) async throws {
        for (partial, corrected, old, replacement) in [
            ("It is safe. Not", "It is not safe today.", "安全", "今天不安全"),
            ("It costs 25. Dollars", "It costs 26 dollars.", "25 美元", "26 美元"),
            ("It costs 25. Dollars", "It costs 25.50 dollars.", "25 美元", "25.50 美元"),
            ("Pay $30. Next", "Pay €30 instead.", "30 美元", "改付 30 欧元"),
            ("The door is open. We", "The door is closed today.", "开门", "今天关门")
        ] {
            let rig = Rig(), session = rig.session
            session.play()
            let run = try #require(rig.runs.first)
            run.emit(.hypothesis(partial, 1, false))
            await rig.drain()
            let original = try #require(session.groups.first)
            if alreadyVisible {
                run.emit(.translated(1, old))
                await rig.drain()
                #expect(session.pairs.first?.translation == old)
            }
            run.emit(.hypothesis(corrected, 2, true))
            await rig.drain()
            #expect(run.submitted.map(\.source).last == corrected)
            #expect(session.groups.count == 1 && session.reading.current?.id == original.id)
            #expect(session.reading.current?.revision == original.revision + 1)
            #expect(session.pairs.isEmpty && session.reading.current?.translation == "")
            #expect(run.cancellations == (alreadyVisible ? 0 : 1))
            run.emit(.translated(1, old))
            run.emit(.translated(2, replacement))
            run.emit(.translated(1, old))
            await rig.drain()
            #expect(session.pairs.map(\.translation) == [replacement])
            session.stop()
        }
    }

    @Test func correctedMiddleSealPreservesNeighborsAndRejectsRollback() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        let a = "Hello! It is safe. Wait! Next"
        let b = "Hello! It is not safe today. Wait! Next"
        run.emit(.hypothesis(a, 1, false))
        run.emit(.translated(1, "你好"))
        run.emit(.translated(2, "安全"))
        run.emit(.translated(3, "等等"))
        await rig.drain()
        let before = session.groups
        run.emit(.hypothesis(b, 2, false))
        run.emit(.hypothesis(b, 2.1, false))
        await rig.drain()
        #expect(run.submitted.count == 4 && run.submitted.last?.source == "It is not safe today.")
        #expect(session.groups.map(\.id) == before.map(\.id))
        #expect(session.groups.map(\.translation) == ["你好", "", "等等", ""])
        run.emit(.hypothesis(a, 3, false))
        run.emit(.translated(2, "旧肯定"))
        run.emit(.translated(4, "旧否定"))
        await rig.drain()
        #expect(run.submitted.count == 5 && run.submitted.last?.source == "It is safe.")
        #expect(session.groups.first(where: { $0.id == before[1].id })?.revision == 2)
        #expect(session.groups.map(\.translation) == ["你好", "", "等等", ""])
        run.emit(.translated(5, "新肯定"))
        run.emit(.translated(4, "迟到"))
        await rig.drain()
        #expect(session.groups.map(\.translation) == ["你好", "新肯定", "等等", ""])
        session.stop()
    }

    @Test(arguments: [false, true])
    func overloadPreservesUnreadSnapshot(workerFailure: Bool) async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("Before!", 1, true))
        run.emit(.translated(1, "未读"))
        await rig.drain()
        run.emit(workerFailure ? .failure(.overloaded) : .hypothesis("A! B! C! D! E!", 2, true))
        await rig.drain()
        #expect(session.phase == .error(.overloaded) && !session.active)
        #expect(session.groups.first?.translation == "未读" && session.groups.count <= 32)
        session.pause(clear: true)
        #expect(session.groups.isEmpty)
    }

    @Test(arguments: [false, true])
    func stalledFinalsKeepUnreadAndAllowRestart(batched: Bool) async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("Before!", 1, true))
        run.emit(.translated(1, "未读"))
        await rig.drain()
        let unread = try #require(session.groups.first)
        run.emit(.hypothesis("Blocked!", 2, true))
        await rig.drain()
        #expect(run.submitted.last?.source == "Blocked!")
        let sources = ["A!", "B!", "C!", "D!", "E!"]
        for text in batched ? [sources.joined(separator: " ")] : sources {
            run.emit(.hypothesis(text, 3, true))
            await rig.drain()
        }
        #expect(session.phase == .error(.overloaded) && run.stops == 1)
        #expect(session.groups.first == unread && session.groups.count <= 32)
        session.play()
        let resumed = try #require(rig.runs.last)
        run.emit(.translated(2, "过期"))
        resumed.emit(.hypothesis("Fresh!", 1, true))
        await rig.drain()
        let fresh = try #require(resumed.submitted.first)
        resumed.emit(.translated(fresh.id, "新的"))
        await rig.drain()
        #expect(session.phase == .running && session.pairs.map(\.translation) == ["未读", "新的"])
        session.stop()
    }

    @Test func correctionAndTailGrowthPreserveInterveningFinals() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("It costs 25. Wait! Wait! Go", 1, false))
        for i in 1...3 { run.emit(.translated(i, "译文\(i)")) }
        await rig.drain()
        let original = session.groups
        run.emit(.hypothesis("It costs 26 dollars. Wait! Wait! Go now.", 2, true))
        await rig.drain()
        #expect(session.groups.map(\.id) == original.map(\.id))
        #expect(session.groups.map(\.translation) == ["", "译文2", "译文3", ""])
        run.emit(.translated(4, "26 美元"))
        run.emit(.translated(5, "现在走"))
        await rig.drain()
        #expect(run.submitted.suffix(2).map(\.source) == ["It costs 26 dollars.", "Go now."])
        #expect(session.pairs.map(\.translation) == ["26 美元", "译文2", "译文3", "现在走"])
        run.emit(.hypothesis("It costs 25.", 3, true))
        await rig.drain()
        #expect(session.groups.count == 5 && session.groups.first == session.pairs.first)
        session.stop()
    }

    @Test func retractsSealedPreviewWhenTheAsrChangesMeaning() async throws {
        let rig = Rig(), session = rig.session
        session.play()
        let run = try #require(rig.runs.first)
        run.emit(.hypothesis("It is safe", 0, false))
        run.emit(.hypothesis("It is safe.", 1, false))
        run.emit(.translated(1, "安全"))
        run.emit(.hypothesis("It is safe. Not", 2, false))
        await rig.drain()
        let original = try #require(session.reading.previous)
        #expect(original.translation == "安全" && !original.finalized)
        run.emit(.hypothesis("It is not safe today.", 3, true))
        run.emit(.translated(2, "仍然安全"))
        await rig.drain()
        #expect(session.reading.current?.id == original.id && session.reading.current?.translation == "")
        #expect(run.submitted.last?.source == "It is not safe today.")
        run.emit(.translated(3, "今天不安全"))
        await rig.drain()
        #expect(session.pairs.map(\.translation) == ["今天不安全"])
        session.stop()
    }

    @Test(arguments: [false, true])
    func insertingBeforeInflightSealNeverEvictsActiveDraft(hasReadHistory: Bool) async throws {
        let rig = Rig(), session = rig.session
        session.hasRead = { $0.translation.isEmpty || (hasReadHistory && $0.id == 1) }
        session.play()
        let run = try #require(rig.runs.first)
        for i in 1...30 {
            run.emit(.hypothesis("Line \(i)!", Double(i), true))
            run.emit(.translated(i, "字幕\(i)"))
            await rig.drain()
        }
        let history = session.pairs
        #expect(history.count == 30)
        run.emit(.hypothesis("Go! Tail", 31, false))
        await rig.drain()
        let go = try #require(session.reading.previous)
        let tail = try #require(session.reading.current)
        #expect(run.submitted.count == 31 && run.submitted.last?.source == "Go!")
        run.emit(.hypothesis("Wait! Go! Tail", 32, false))
        await rig.drain()
        #expect(session.reading.current == tail)
        #expect(session.groups.count <= 32 && session.groups.count == Set(session.groups.map(\.id)).count)
        if hasReadHistory {
            #expect(session.phase == .running && session.reading.previous == go)
        } else {
            #expect(session.phase == .error(.overloaded) && run.stops == 1)
            #expect(session.pairs == history)
        }
        run.emit(.translated(31, "走"))
        run.emit(.translated(32, "等待"))
        await rig.drain()
        #expect(session.groups.allSatisfy { $0.translation != "走" || $0.source == "Go!" })
        run.emit(.hypothesis("Wait! Go! Tail.", 33, true))
        await rig.drain()
        for id in 33...37 {
            run.emit(.translated(id, id == 33 ? "尾句" : "重复"))
            await rig.drain()
        }
        run.emit(.translated(31, "旧走"))
        run.emit(.translated(32, "旧等待"))
        run.emit(.translated(33, "旧尾句"))
        await rig.drain()
        #expect(run.submitted.count == (hasReadHistory ? 33 : 31))
        if hasReadHistory {
            #expect(run.submitted.suffix(3).map(\.source) == ["Go!", "Wait!", "Tail."])
            #expect(session.pairs.suffix(3).map(\.source) == ["Wait!", "Go!", "Tail."])
            #expect(session.pairs.suffix(3).map(\.translation) == ["等待", "走", "尾句"])
            #expect(session.reading.previous?.id == go.id && session.reading.current?.id == tail.id)
            #expect(Array(session.pairs.prefix(29)) == Array(history.dropFirst()))
        } else {
            #expect(session.pairs == history && session.reading.current == tail)
            session.hasRead = { $0.id == 1 }
            session.play()
            let resumed = try #require(rig.runs.last)
            run.emit(.translated(31, "过期"))
            resumed.emit(.hypothesis("Fresh!", 1, true))
            await rig.drain()
            let fresh = try #require(resumed.submitted.first)
            resumed.emit(.translated(fresh.id, "新句"))
            await rig.drain()
            #expect(session.phase == .running && session.reading.current?.translation == "新句")
            #expect(session.pairs.dropLast() == history[...])
            #expect(resumed.submitted.count == 1)
        }
        session.stop()
    }

    @Test func callbacksBelongToOneStartEvenWhenRunObjectIsReused() async throws {
        let rig = Rig(), run = StubRun()
        let session = CaptionSession(defaults: rig.defaults) { run }
        session.play()
        let old = run.emit
        run.emit(.hypothesis("First!", 0, true))
        await rig.drain()
        session.pause()
        session.play()
        run.emit(.hypothesis("Second!", 0, true))
        old(.hypothesis("Unrelated!", 2, true))
        old(.translated(2, "旧代"))
        run.emit(.translated(2, "第二句"))
        await rig.drain()
        #expect(session.groups.map(\.source) == ["First!", "Second!"])
        #expect(session.pairs.map(\.translation) == ["第二句"])
        #expect(run.submitted.count == 2)
        session.stop()
    }

    @Test func segmentation() {
        var split = Segmenter()
        #expect(split.update("It costs 3.14 dollars. Do", at: 1, final: false) == ["It costs 3.14 dollars."])
        #expect(split.update("It costs 3.14 dollars. Don't", at: 2, final: true) == ["Don't"])
        #expect(split.update("请打开 PS, 然后检查 API", at: 3, final: false).isEmpty)
        #expect(split.update("请打开 PS, 然后检查 API 再运行 DOC", at: 8, final: true) == ["请打开 PS, 然后检查 API 再运行 DOC"])
        #expect(split.update("Computer science", at: 1, final: false).isEmpty)
        let sentences = split.update("Computer science itself is not about prog", at: 5, final: false)
        #expect(sentences.isEmpty && split.draft.contains("is not about"))
        #expect(split.preview(after: "", previous: split.draft, at: 5) == nil)
    }
}
