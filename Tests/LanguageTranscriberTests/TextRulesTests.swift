import XCTest
@testable import LanguageTranscriber

final class TextRulesTests: XCTestCase {
    // MARK: - Basics

    func testEndsSentence() {
        XCTAssertTrue(TextRules.endsSentence("Hola, ¿cómo estás?"))
        XCTAssertTrue(TextRules.endsSentence("Done.  "))
        XCTAssertTrue(TextRules.endsSentence("你好。"))
        XCTAssertTrue(TextRules.endsSentence("नमस्ते।"))
        XCTAssertFalse(TextRules.endsSentence("and then we"))
        XCTAssertFalse(TextRules.endsSentence(""))
        XCTAssertFalse(TextRules.endsSentence("Wait,"))
    }

    func testTrimSourceDropsLeadingTerminatorsButKeepsOpeningMarks() {
        XCTAssertEqual(TextRules.trimSource(". How are you"), "How are you")
        XCTAssertEqual(TextRules.trimSource("  ?, ok"), "ok")
        XCTAssertEqual(TextRules.trimSource("¿Qué tal?"), "¿Qué tal?")
        XCTAssertEqual(TextRules.trimSource("¡Hola!"), "¡Hola!")
    }

    func testHasWords() {
        XCTAssertTrue(TextRules.hasWords("ok"))
        XCTAssertTrue(TextRules.hasWords("你好"))
        XCTAssertFalse(TextRules.hasWords(" . , ¿? "))
        XCTAssertFalse(TextRules.hasWords(""))
    }

    func testBaseLanguage() {
        XCTAssertEqual(TextRules.baseLanguage("pt-BR"), "pt")
        XCTAssertEqual(TextRules.baseLanguage("zh-Hans"), "zh")
        XCTAssertEqual(TextRules.baseLanguage("ES"), "es")
    }

    // MARK: - Source split

    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func chunk(_ sec: Double, _ text: String) -> SourceChunk {
        SourceChunk(at: t0.addingTimeInterval(sec), text: text)
    }

    func testSplitWithoutCutoffKeepsEverything() {
        let chunks = [chunk(0, "Hola "), chunk(1, "amigo")]
        let (own, carry) = TextRules.splitSource(chunks, cutoff: nil)
        XCTAssertEqual(own, "Hola amigo")
        XCTAssertTrue(carry.isEmpty)
    }

    func testSplitCarriesLaterChunksToNextRow() {
        let chunks = [chunk(0, "Hola amigo"), chunk(5, ". How are"), chunk(6, " you")]
        let (own, carry) = TextRules.splitSource(chunks, cutoff: t0.addingTimeInterval(2))
        // The period closes this row's sentence, so it stays here.
        XCTAssertEqual(own, "Hola amigo. ")
        XCTAssertEqual(carry.map(\.text), ["How are", " you"])
    }

    func testSplitMergesBackACarryWithNoWords() {
        let chunks = [chunk(0, "Hola amigo"), chunk(5, " ?")]
        let (own, carry) = TextRules.splitSource(chunks, cutoff: t0.addingTimeInterval(2))
        XCTAssertEqual(own, "Hola amigo ?")
        XCTAssertTrue(carry.isEmpty)
    }

    func testSplitWhenNothingIsLate() {
        let chunks = [chunk(0, "Hola"), chunk(1, " amigo")]
        let (own, carry) = TextRules.splitSource(chunks, cutoff: t0.addingTimeInterval(9))
        XCTAssertEqual(own, "Hola amigo")
        XCTAssertTrue(carry.isEmpty)
    }

    // MARK: - Spoken language

    func testSourceTranscriptDecidesTheLanguage() {
        // Source is clearly Spanish even though only the English stream returned text.
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "I don't think Gustavo will show up on the call",
            otherOut: "",
            source: "No creo que Gustavo vaya a aparecer en la llamada",
            otherLanguage: "es"), .other)
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "",
            otherOut: "No creo que Gustavo venga a la llamada",
            source: "I don't think Gustavo is going to join the call today",
            otherLanguage: "es"), .english)
    }

    func testThirdLanguageSourceFallsBackToLength() {
        // Portuguese selected but the source is English: classified as English.
        XCTAssertEqual(TextRules.classifySourceLanguage(
            "I don't think he is coming to the meeting", otherLanguage: "pt"), .english)
        // Spanish spoken while Portuguese is selected is neither side.
        XCTAssertEqual(TextRules.classifySourceLanguage(
            "No creo que Gustavo vaya a aparecer en la llamada de hoy", otherLanguage: "pt"), .unknown)
    }

    func testLengthFallbackWithoutSource() {
        // Long English translation, almost nothing on the other side: the other was spoken.
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "We need to finish the integration this week",
            otherOut: "", source: "", otherLanguage: "es"), .other)
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "", otherOut: "Necesitamos terminar la integración esta semana",
            source: "", otherLanguage: "es"), .english)
        // Both sides full: can't tell.
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "We need to finish this week",
            otherOut: "Necesitamos terminar esta semana",
            source: "", otherLanguage: "es"), .unknown)
        // Too short to judge.
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "Yes", otherOut: "", source: "", otherLanguage: "es"), .unknown)
    }

    func testLengthFallbackScalesDenseScripts() {
        // 6 Chinese characters carry about as much as ~18 Latin letters.
        XCTAssertEqual(TextRules.resolveOriginal(
            englishOut: "See you tomorrow", otherOut: "明天见朋友们", source: "",
            otherLanguage: "zh"), .unknown)
    }

    func testShortSourceIsNotClassified() {
        XCTAssertEqual(TextRules.classifySourceLanguage("Sí", otherLanguage: "es"), .unknown)
    }

    // MARK: - Cells

    func testSpokenCellUsesSourceWhenPassthroughIsMissingOrShort() {
        let source = "No creo que Gustavo vaya a aparecer en la llamada"
        XCTAssertEqual(TextRules.spokenText(passthrough: "", source: source), source)
        XCTAssertEqual(TextRules.spokenText(passthrough: "No creo", source: source), source)
        // A full echo is kept.
        let echo = "No creo que Gustavo vaya a aparecer en la llamada."
        XCTAssertEqual(TextRules.spokenText(passthrough: echo, source: source), echo)
        // No source: whatever the stream returned.
        XCTAssertEqual(TextRules.spokenText(passthrough: " hola ", source: ""), "hola")
    }

    func testCellsFillOnlyTheSpokenSide() {
        let (en, other) = TextRules.cells(englishOut: "I forgot the keys", otherOut: "",
                                          source: "Se me olvidaron las llaves", original: .other)
        XCTAssertEqual(en, "I forgot the keys")
        XCTAssertEqual(other, "Se me olvidaron las llaves")

        let (en2, other2) = TextRules.cells(englishOut: "", otherOut: "x",
                                            source: "anything", original: .unknown)
        XCTAssertEqual(en2, "")
        XCTAssertEqual(other2, "x")
    }

    // MARK: - Source filter

    func testPlausibleSourceRejectsUnrelatedScripts() {
        XCTAssertTrue(TextRules.isPlausibleSource("Hola, ¿qué tal?", otherLanguage: "es"))
        XCTAssertTrue(TextRules.isPlausibleSource("Hello there", otherLanguage: "es"))
        XCTAssertFalse(TextRules.isPlausibleSource("สวัสดี", otherLanguage: "es"))
        XCTAssertFalse(TextRules.isPlausibleSource("안녕하세요", otherLanguage: "pt"))
        XCTAssertTrue(TextRules.isPlausibleSource("Привет", otherLanguage: "ru"))
        XCTAssertTrue(TextRules.isPlausibleSource("안녕하세요", otherLanguage: "ko"))
        // Punctuation or digits alone are let through.
        XCTAssertTrue(TextRules.isPlausibleSource(" 42. ", otherLanguage: "es"))
    }

    // MARK: - Language switch

    func testRowLanguageAroundASwitch() {
        let switchAt = t0
        let sw = (from: "pt", at: switchAt)
        // Started before the switch: old language, switch still pending.
        var r = TextRules.rowLanguage(startedAt: switchAt.addingTimeInterval(-3), current: "es", lastSwitch: sw)
        XCTAssertEqual(r.code, "pt"); XCTAssertFalse(r.switchDone)
        // Inside the grace window: translations still in the old language.
        r = TextRules.rowLanguage(startedAt: switchAt.addingTimeInterval(1.5), current: "es", lastSwitch: sw)
        XCTAssertEqual(r.code, "pt")
        // After it: new language, switch done.
        r = TextRules.rowLanguage(startedAt: switchAt.addingTimeInterval(2.5), current: "es", lastSwitch: sw)
        XCTAssertEqual(r.code, "es"); XCTAssertTrue(r.switchDone)
        // No switch at all.
        r = TextRules.rowLanguage(startedAt: switchAt, current: "es", lastSwitch: nil)
        XCTAssertEqual(r.code, "es"); XCTAssertTrue(r.switchDone)
    }

    // MARK: - Dedup

    private func pair(_ en: String, _ other: String) -> UtterancePair {
        UtterancePair(id: UUID().uuidString, english: en, other: other, originalLanguage: .english,
                      startedAt: t0, otherLanguage: "es", speaker: nil)
    }

    func testDuplicateWithinWindow() {
        let recent = [pair("We should finish the integration this week", "x")]
        XCTAssertTrue(TextRules.isDuplicate(
            en: "We should finish the integration this week.", other: "",
            recent: recent, lastFlushAt: t0, now: t0.addingTimeInterval(2)))
    }

    func testNotDuplicateOutsideWindow() {
        let recent = [pair("We should finish the integration this week", "x")]
        XCTAssertFalse(TextRules.isDuplicate(
            en: "We should finish the integration this week", other: "",
            recent: recent, lastFlushAt: t0, now: t0.addingTimeInterval(7)))
    }

    func testShortRepliesAreNeverDuplicates() {
        let recent = [pair("Yes, okay.", "Sí, vale.")]
        XCTAssertFalse(TextRules.isDuplicate(
            en: "Yes, okay.", other: "Sí, vale.",
            recent: recent, lastFlushAt: t0, now: t0.addingTimeInterval(1)))
    }

    func testDifferentSentencesAreNotDuplicates() {
        let recent = [pair("We should finish the integration this week", "x")]
        XCTAssertFalse(TextRules.isDuplicate(
            en: "Can you send me the dashboard link later today", other: "",
            recent: recent, lastFlushAt: t0, now: t0.addingTimeInterval(1)))
    }

    func testJaccard() {
        XCTAssertEqual(TextRules.jaccardSimilarity("a b c", "A, b. c!"), 1.0)
        XCTAssertEqual(TextRules.jaccardSimilarity("a b", "c d"), 0.0)
        XCTAssertEqual(TextRules.jaccardSimilarity("", "a"), 0.0)
    }
}
