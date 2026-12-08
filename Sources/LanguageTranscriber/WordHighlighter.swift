import Foundation
import SwiftUI

/// Learning mode. For each finished row, asks a small chat model to pick the key words of
/// the sentence and pair each with its equivalent in the other language. The UI then gives
/// each pair one color in both columns, so the eye can match "llaves" to "keys".
///
/// On-device NaturalLanguage can tag nouns and verbs in each language, but it cannot say
/// which Spanish word goes with which English one, so the alignment comes from the model.
final class WordHighlighter: @unchecked Sendable {
    private let apiKey: String
    private let model: String
    private let session: URLSession

    /// Pairs past this many would reuse colors, so the model is asked for at most this many.
    static let maxPairs = 6

    init(apiKey: String, model: String) {
        self.apiKey = apiKey
        self.model = model
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: cfg)
    }

    private static let systemPrompt = """
    You help a language learner. Given one sentence in English and its translation in %@, \
    pick the 2 to %d most useful vocabulary words to learn (nouns, main verbs, adjectives, \
    adverbs) and pair each with its equivalent in the other sentence. Prefer single words. \
    Use a phrase of at most 3 words only when no single word maps, for example an idiom or \
    a reflexive verb ("se me cayó" = "I dropped"); never pair a whole clause. Skip articles, \
    pronouns, demonstratives, prepositions, conjunctions, auxiliaries, greetings and fillers, \
    and cognates spelled the same in both. Copy each word or phrase exactly as it appears in \
    its sentence, with the same spelling and accents. Order pairs by where they appear in \
    the English sentence. Return no pairs if nothing qualifies or the sentences are not \
    translations of each other.
    """

    func align(english: String, other: String, otherLanguageName: String) async throws -> [WordPair] {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "pairs": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "english": ["type": "string"],
                            "other": ["type": "string"]
                        ],
                        "required": ["english", "other"],
                        "additionalProperties": false
                    ]
                ]
            ],
            "required": ["pairs"],
            "additionalProperties": false
        ]
        let user = try JSONSerialization.data(withJSONObject: ["english": english, "other": other])
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system",
                 "content": String(format: Self.systemPrompt, otherLanguageName, Self.maxPairs)],
                ["role": "user", "content": String(decoding: user, as: UTF8.self)]
            ],
            "response_format": [
                "type": "json_schema",
                "json_schema": ["name": "word_pairs", "strict": true, "schema": schema]
            ]
        ]
        // Reasoning models reject temperature.
        if !model.hasPrefix("gpt-5") && !model.hasPrefix("o") { body["temperature"] = 0 }

        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let snippet = String(decoding: data.prefix(300), as: UTF8.self)
            throw NSError(domain: "WordHighlighter", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(snippet)"])
        }

        struct Completion: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message }
            let choices: [Choice]
        }
        struct Pairs: Decodable { let pairs: [WordPair] }
        let completion = try JSONDecoder().decode(Completion.self, from: data)
        guard let content = completion.choices.first?.message.content else { return [] }
        let pairs = try JSONDecoder().decode(Pairs.self, from: Data(content.utf8)).pairs
        // Keep only pairs whose words really appear in their sentence, so a mangled or
        // invented word never takes a color in one column only.
        return pairs
            .filter { Self.find($0.english, in: english) != nil && Self.find($0.other, in: other) != nil }
            .prefix(Self.maxPairs)
            .map { $0 }
    }

    /// Rate limits, server errors and network failures are worth one more try; a bad
    /// request or bad key is not.
    static func isRetryable(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == "WordHighlighter" { return e.code == 429 || e.code >= 500 }
        return e.domain == NSURLErrorDomain
    }

    // MARK: - Rendering

    /// Distinct colors, in order: pair 1 is always red, pair 2 always blue, and so on.
    /// Orange and teal are left out because the row tint uses them for You / Them.
    static let palette: [Color] = [.red, .blue, .green, .purple, .pink, .brown]

    static func color(_ index: Int) -> Color { palette[index % palette.count] }

    /// `text` with each highlighted word colored and underlined. `side` picks the English
    /// or other-language word of each pair.
    static func attributed(_ text: String, pairs: [WordPair], side: KeyPath<WordPair, String>) -> AttributedString {
        var out = AttributedString(text)
        var taken: [Range<String.Index>] = []
        for (i, pair) in pairs.enumerated() {
            guard let r = find(pair[keyPath: side], in: text, avoiding: taken),
                  let ar = Range(r, in: out) else { continue }
            taken.append(r)
            out[ar].foregroundColor = color(i)
            out[ar].underlineStyle = .single
        }
        return out
    }

    /// First case-insensitive, whole-word occurrence of `word` in `text` that does not
    /// overlap a range already used.
    static func find(_ word: String, in text: String,
                     avoiding taken: [Range<String.Index>] = []) -> Range<String.Index>? {
        let needle = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        var start = text.startIndex
        while let r = text.range(of: needle, options: [.caseInsensitive], range: start..<text.endIndex) {
            let beforeOK = r.lowerBound == text.startIndex
                || !text[text.index(before: r.lowerBound)].isLetter
            let afterOK = r.upperBound == text.endIndex || !text[r.upperBound].isLetter
            let free = !taken.contains { $0.overlaps(r) }
            if beforeOK && afterOK && free { return r }
            start = text.index(after: r.lowerBound)
        }
        return nil
    }
}
