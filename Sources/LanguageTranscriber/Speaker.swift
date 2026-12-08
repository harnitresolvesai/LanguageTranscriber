import Foundation

/// Which language the speaker actually used for this utterance. Decided first by running the
/// source transcript (input transcription on the English session) through
/// `NLLanguageRecognizer`, falling back to comparing how much each translation stream
/// returned. The transcript also fills the spoken-language cell when the translation model
/// returns nothing for same-language speech.
enum OriginalLanguage: String, Equatable {
    case english
    case other
    case unknown
}

/// Who was talking, from comparing microphone and system-audio activity. Only available in
/// "Both" mode, where the two sources are still separate before the mixer sums them.
enum SpeakerLabel: String, Equatable {
    case you
    case them
    case both

    var displayName: String {
        switch self {
        case .you:  return "You"
        case .them: return "Them"
        case .both: return "You + Them"
        }
    }
}

/// One row in the synchronized transcript. Both translations come from the same underlying
/// audio segment, so they're always aligned on the same row of the UI.
struct UtterancePair: Identifiable, Equatable {
    let id: String
    var english: String
    var other: String
    var originalLanguage: OriginalLanguage
    /// When the first text of this row arrived (translation lags speech by ~1.5-2 s).
    var startedAt: Date
    /// ISO code of the non-English column at the time this row was recorded.
    var otherLanguage: String
    var speaker: SpeakerLabel?
    /// What was actually said, from the English session's input transcription.
    var source: String = ""
    /// Learning mode: key words matched across the two columns, in display order. Pair i
    /// gets palette color i in both cells. Filled in after the row is saved.
    var highlights: [WordPair] = []
}

/// One key word or short phrase and its equivalent in the other column.
struct WordPair: Equatable, Codable {
    let english: String
    let other: String
}
