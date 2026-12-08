import XCTest
import SwiftUI
@testable import LanguageTranscriber

final class WordHighlighterTests: XCTestCase {
    private func found(_ word: String, in text: String) -> String? {
        WordHighlighter.find(word, in: text).map { String(text[$0]) }
    }

    func testFindMatchesWholeWordsOnly() {
        XCTAssertEqual(found("cat", in: "The cat sat"), "cat")
        XCTAssertNil(found("cat", in: "concatenate"))
        XCTAssertNil(found("at", in: "The cat sat"))
        // Skips a partial match and keeps looking.
        XCTAssertEqual(found("son", in: "Person and son"), "son")
    }

    func testFindIsCaseInsensitiveButKeepsAccents() {
        XCTAssertEqual(found("llaves", in: "Las Llaves están aquí"), "Llaves")
        XCTAssertEqual(found("olvidó", in: "Se me olvidó traer"), "olvidó")
        XCTAssertNil(found("olvido", in: "Se me olvidó traer"))
    }

    func testFindMatchesPhrasesAndPunctuationBoundaries() {
        XCTAssertEqual(found("se me cayó", in: "Ups, se me cayó la manzana."), "se me cayó")
        XCTAssertEqual(found("manzana", in: "Ups, se me cayó la manzana."), "manzana")
        XCTAssertEqual(found("hola", in: "¡hola!"), "hola")
    }

    func testFindRejectsEmptyAndAvoidsTakenRanges() {
        XCTAssertNil(WordHighlighter.find("  ", in: "anything"))
        let text = "very very good"
        let first = WordHighlighter.find("very", in: text)!
        let second = WordHighlighter.find("very", in: text, avoiding: [first])!
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(text.distance(from: text.startIndex, to: second.lowerBound), 5)
    }

    func testAttributedColorsEachPairInOrder() {
        let pairs = [WordPair(english: "keys", other: "llaves"),
                     WordPair(english: "apple", other: "manzana")]
        let es = WordHighlighter.attributed("Las llaves y la manzana", pairs: pairs, side: \.other)
        let colored = es.runs.compactMap { run -> (String, Color)? in
            guard let c = run.foregroundColor else { return nil }
            return (String(es[run.range].characters), c)
        }
        XCTAssertEqual(colored.map(\.0), ["llaves", "manzana"])
        XCTAssertEqual(colored.map(\.1), [WordHighlighter.color(0), WordHighlighter.color(1)])
        // The plain text is unchanged.
        XCTAssertEqual(String(es.characters), "Las llaves y la manzana")
    }

    func testAttributedSkipsWordsNotInText() {
        let pairs = [WordPair(english: "dog", other: "perro")]
        let a = WordHighlighter.attributed("No animals here", pairs: pairs, side: \.english)
        XCTAssertTrue(a.runs.allSatisfy { $0.foregroundColor == nil })
    }

    func testPaletteWrapsAndAvoidsSpeakerColors() {
        XCTAssertEqual(WordHighlighter.color(WordHighlighter.palette.count), WordHighlighter.color(0))
        XCTAssertFalse(WordHighlighter.palette.contains(.orange))
        XCTAssertFalse(WordHighlighter.palette.contains(.teal))
    }

    func testRetryableErrors() {
        func http(_ code: Int) -> Error { NSError(domain: "WordHighlighter", code: code) }
        XCTAssertTrue(WordHighlighter.isRetryable(http(429)))
        XCTAssertTrue(WordHighlighter.isRetryable(http(503)))
        XCTAssertFalse(WordHighlighter.isRetryable(http(400)))
        XCTAssertFalse(WordHighlighter.isRetryable(http(401)))
        XCTAssertTrue(WordHighlighter.isRetryable(URLError(.timedOut)))
        XCTAssertFalse(WordHighlighter.isRetryable(DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "bad"))))
    }
}
