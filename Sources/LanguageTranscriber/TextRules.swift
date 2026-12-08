import Foundation
import NaturalLanguage

/// A piece of the source transcript with when it arrived.
struct SourceChunk: Equatable {
    let at: Date
    let text: String
}

/// The pure text rules behind each row: where a row ends, which language was spoken, what
/// fills each cell, and what counts as a duplicate. No state, so they are unit-tested
/// directly; the view model passes in the session's other language.
enum TextRules {
    // MARK: - Basics

    static func hasWords(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    static func letterCount(_ text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
    }

    /// "pt-BR" -> "pt", "zh-Hans" -> "zh".
    static func baseLanguage(_ code: String) -> String {
        String(code.split(separator: "-").first ?? Substring(code)).lowercased()
    }

    /// True when the trimmed text ends on a sentence terminator. Covers Latin (. ! ? …),
    /// CJK (。！？), and Devanagari (।) so it works across the supported languages.
    static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else {
            return false
        }
        return ".!?…。！？।".contains(last)
    }

    /// Trim whitespace plus the stray terminator the transcript sometimes opens a row with
    /// (". How are you"). Opening ¿ / ¡ are part of the sentence and stay.
    static func trimSource(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.drop { ".,;:!?…".contains($0) || $0.isWhitespace })
    }

    // MARK: - Source split

    /// Split the live source into this row's text and the chunks that belong to the next
    /// row (arrived after `cutoff`). Punctuation that opens the carried text (". How are")
    /// closes this row's sentence, so it stays here. A carry with no words merges back.
    static func splitSource(_ chunks: [SourceChunk], cutoff: Date?) -> (own: String, carry: [SourceChunk]) {
        guard let cutoff, let i = chunks.firstIndex(where: { $0.at > cutoff }) else {
            return (chunks.map(\.text).joined(), [])
        }
        var own = chunks[..<i].map(\.text).joined()
        var carry = Array(chunks[i...])
        let head = carry[0].text
        let lead = head.prefix { $0.isPunctuation || $0.isWhitespace }
        own += lead
        carry[0] = SourceChunk(at: carry[0].at, text: String(head.dropFirst(lead.count)))
        if !carry.contains(where: { hasWords($0.text) }) { return (own + carry.map(\.text).joined(), []) }
        return (own, carry)
    }

    // MARK: - Spoken language

    /// Minimum source length, and recognizer confidence, to trust the source transcript's
    /// language over the length heuristic.
    static let minClassifyChars = 5
    static let minClassifyConfidence = 0.6
    /// Fallback: one translation must be this many times longer, and at least this many
    /// letters, to say the other side was spoken.
    static let lengthSkew = 2.5
    static let minSkewLetters = 8.0

    /// Which language was spoken in this row.
    ///
    /// The source transcript decides when it's long enough to classify: it comes from the
    /// same socket as the translations, so it matches the row. Without it, fall back to which
    /// stream did the translating: the stream for the spoken language returns nothing or an
    /// echo, the other a full translation, so the clearly longer side is usually the
    /// translation. That guess fails when one stream echoes and the other stays silent,
    /// which is why it's only the fallback.
    static func resolveOriginal(englishOut: String, otherOut: String, source: String,
                                otherLanguage: String) -> OriginalLanguage {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromSource = classifySourceLanguage(s, otherLanguage: otherLanguage)
        if fromSource != .unknown { return fromSource }
        let enLen = Double(letterCount(englishOut))
        // Scale scripts that pack more meaning per character, so a full translation in
        // either direction comes out about the same length.
        let otherLen = Double(letterCount(otherOut)) * scriptDensity(otherLanguage)
        if enLen >= minSkewLetters, enLen >= lengthSkew * otherLen { return .other }
        if otherLen >= minSkewLetters, otherLen >= lengthSkew * enLen { return .english }
        return .unknown
    }

    static func scriptDensity(_ code: String) -> Double {
        switch baseLanguage(code) {
        case "zh", "ja": return 3.0
        case "ko":       return 2.0
        default:         return 1.0
        }
    }

    /// English -> `.english`, the session's other language -> `.other`, anything else
    /// (including too short or low confidence) -> `.unknown`.
    static func classifySourceLanguage(_ text: String, otherLanguage: String) -> OriginalLanguage {
        guard text.count >= minClassifyChars, let (code, p) = detectLanguage(text),
              p >= minClassifyConfidence else { return .unknown }
        if code == "en" { return .english }
        if code == baseLanguage(otherLanguage) { return .other }
        return .unknown
    }

    /// Dominant language of `text` as a base ISO 639-1 code, with its probability.
    static func detectLanguage(_ text: String) -> (code: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (lang, p) = recognizer.languageHypotheses(withMaximum: 1).first else { return nil }
        return (baseLanguage(lang.rawValue), p)
    }

    // MARK: - Cells

    /// The source transcript replaces the spoken-language pass-through when the pass-through
    /// is shorter than this share of it.
    static let passthroughShare = 0.6

    /// The translation model returns nothing, or only part of it, when the speaker already
    /// uses the target language. So the spoken-language cell comes from the source transcript
    /// whenever the stream's own pass-through is missing or clearly shorter.
    static func cells(englishOut: String, otherOut: String, source: String,
                      original: OriginalLanguage) -> (english: String, other: String) {
        switch original {
        case .english: return (spokenText(passthrough: englishOut, source: source), otherOut)
        case .other:   return (englishOut, spokenText(passthrough: otherOut, source: source))
        case .unknown: return (englishOut, otherOut)
        }
    }

    static func spokenText(passthrough: String, source: String) -> String {
        let p = passthrough.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return p }
        // Characters, not words, so it also works for scripts without spaces (zh, ja, th).
        let pLen = p.filter { !$0.isWhitespace }.count
        let sLen = s.filter { !$0.isWhitespace }.count
        return Double(pLen) < passthroughShare * Double(sLen) ? s : p
    }

    // MARK: - Source filter

    /// Right after a reset the transcription sometimes renders noise as a word in an
    /// unrelated script (Thai, Korean during an English/Spanish call). Keep text whose
    /// letters are Latin (below U+0250, which covers English and accented Latin) or in the
    /// other language's script.
    static func isPlausibleSource(_ text: String, otherLanguage: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return true }
        let allowed = scriptRanges(for: baseLanguage(otherLanguage))
        return letters.contains { s in
            s.value < 0x0250 || allowed.contains { $0.contains(s.value) }
        }
    }

    /// Unicode blocks for the non-Latin scripts the dropdown offers.
    static func scriptRanges(for code: String) -> [ClosedRange<UInt32>] {
        switch code {
        case "ru", "uk": return [0x0400...0x04FF]
        case "el":       return [0x0370...0x03FF, 0x1F00...0x1FFF]
        case "he":       return [0x0590...0x05FF]
        case "ar":       return [0x0600...0x06FF, 0x0750...0x077F]
        case "hi":       return [0x0900...0x097F]
        case "th":       return [0x0E00...0x0E7F]
        case "ko":       return [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF]
        case "ja":       return [0x3040...0x30FF, 0x4E00...0x9FFF, 0x3400...0x4DBF]
        case "zh":       return [0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3000...0x303F]
        case "vi":       return [0x1E00...0x1EFF]
        default:         return []
        }
    }

    // MARK: - Language switch

    /// Translations trail speech by about 2 s, so a row that started before a mid-session
    /// switch, or within this long after it, is still in the old language.
    static let languageSwitchGraceSec = 2.0

    /// The language label for a row, and whether the pending switch is now fully applied
    /// (so the caller can forget it).
    static func rowLanguage(startedAt: Date, current: String,
                            lastSwitch: (from: String, at: Date)?) -> (code: String, switchDone: Bool) {
        if let sw = lastSwitch, startedAt < sw.at.addingTimeInterval(languageSwitchGraceSec) {
            return (sw.from, false)
        }
        return (current, true)
    }

    // MARK: - Dedup

    /// Rows closer together than this can be duplicates (speaker bleed).
    static let dedupWindowSec = 6.0
    /// Short utterances ("Yes.", "Okay") repeat legitimately, so only rows with at least
    /// this many words are compared.
    static let dedupMinWords = 4
    static let dedupSimilarity = 0.82
    static let dedupLookback = 3

    /// Near-identical text landing right after recent rows. Catches speaker bleed (Both mode
    /// without headphones) producing two transcripts of the same utterance.
    static func isDuplicate(en: String, other: String, recent: [UtterancePair],
                            lastFlushAt: Date?, now: Date = Date()) -> Bool {
        guard let lastFlushAt, now.timeIntervalSince(lastFlushAt) < dedupWindowSec else { return false }
        let enWords = normalizeForCompare(en).count
        let otherWords = normalizeForCompare(other).count
        guard enWords >= dedupMinWords || otherWords >= dedupMinWords else { return false }
        for p in recent.suffix(dedupLookback) {
            if enWords >= dedupMinWords && jaccardSimilarity(en, p.english) >= dedupSimilarity { return true }
            if otherWords >= dedupMinWords && jaccardSimilarity(other, p.other) >= dedupSimilarity { return true }
        }
        return false
    }

    static func jaccardSimilarity(_ a: String, _ b: String) -> Double {
        let setA = normalizeForCompare(a)
        let setB = normalizeForCompare(b)
        guard !setA.isEmpty, !setB.isEmpty else { return 0 }
        return Double(setA.intersection(setB).count) / Double(setA.union(setB).count)
    }

    static func normalizeForCompare(_ text: String) -> Set<String> {
        let scalars = text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " "
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        return Set(cleaned.split(separator: " ", omittingEmptySubsequences: true).map(String.init))
    }
}
