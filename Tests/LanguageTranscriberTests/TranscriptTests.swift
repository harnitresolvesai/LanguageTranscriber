import XCTest
@testable import LanguageTranscriber

final class TranscriptMarkdownTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func pair(_ en: String, _ other: String, _ original: OriginalLanguage,
                      speaker: SpeakerLabel? = nil, highlights: [WordPair] = []) -> UtterancePair {
        var p = UtterancePair(id: UUID().uuidString, english: en, other: other,
                              originalLanguage: original, startedAt: start,
                              otherLanguage: "es", speaker: speaker)
        p.highlights = highlights
        return p
    }

    func testEmptyTranscriptRendersNothing() {
        XCTAssertEqual(TranscriptMarkdown.render([]), "")
    }

    func testRowBoldsSpokenSideAndShowsSpeaker() {
        let md = TranscriptMarkdown.render([pair("I forgot the keys", "Se me olvidaron las llaves",
                                                 .other, speaker: .them)])
        XCTAssertTrue(md.contains("Them · spoken in Spanish"))
        XCTAssertTrue(md.contains("- EN: I forgot the keys\n"))
        XCTAssertTrue(md.contains("- ES: **Se me olvidaron las llaves**\n"))
    }

    func testEmptyCellAndUnknownLanguage() {
        let md = TranscriptMarkdown.render([pair("Hello", "", .unknown)])
        XCTAssertTrue(md.contains("- ES: (none)\n"))
        XCTAssertFalse(md.contains("spoken in"))
    }

    func testWordsLineListsHighlights() {
        let md = TranscriptMarkdown.render([pair("the keys and the apple", "las llaves y la manzana", .other,
                                                 highlights: [WordPair(english: "keys", other: "llaves"),
                                                              WordPair(english: "apple", other: "manzana")])])
        XCTAssertTrue(md.contains("- Words: llaves = keys, manzana = apple\n"))
    }

    func testNoWordsLineWithoutHighlights() {
        XCTAssertFalse(TranscriptMarkdown.render([pair("a", "b", .english)]).contains("Words:"))
    }

    func testFileNameUsesFirstRowTime() {
        let name = TranscriptMarkdown.suggestedFileName(for: [pair("a", "b", .english)])
        XCTAssertTrue(name.hasPrefix("Transcript "))
        XCTAssertTrue(name.hasSuffix(".md"))
    }
}

@MainActor
final class TranscriptStoreTests: XCTestCase {
    private func pair(_ id: String) -> UtterancePair {
        UtterancePair(id: id, english: "en", other: "es", originalLanguage: .english,
                      startedAt: Date(), otherLanguage: "es", speaker: nil)
    }

    func testEveryChangeBumpsRevision() {
        let store = TranscriptStore()
        XCTAssertEqual(store.revision, 0)
        store.append(pair("a"))
        XCTAssertEqual(store.revision, 1)
        XCTAssertTrue(store.update(id: "a") { $0.highlights = [WordPair(english: "x", other: "y")] })
        XCTAssertEqual(store.revision, 2)
        XCTAssertEqual(store.pairs[0].highlights.count, 1)
        store.removeAll()
        XCTAssertEqual(store.revision, 3)
        XCTAssertTrue(store.pairs.isEmpty)
    }

    func testUpdatingAMissingRowChangesNothing() {
        let store = TranscriptStore()
        store.append(pair("a"))
        XCTAssertFalse(store.update(id: "gone") { $0.english = "changed" })
        XCTAssertEqual(store.revision, 1)
        XCTAssertEqual(store.pairs[0].english, "en")
    }
}
