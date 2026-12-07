import Foundation

/// Which language the speaker actually used for this utterance. Determined by running a
/// third (transcription-only) realtime session in parallel with the two translation
/// sessions and feeding its source-language transcript through `NLLanguageRecognizer`.
/// That transcript also fills the spoken-language cell when the translation model returns
/// nothing for same-language speech.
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
    /// What was actually said, from the source-language transcription stream.
    var source: String = ""
}
