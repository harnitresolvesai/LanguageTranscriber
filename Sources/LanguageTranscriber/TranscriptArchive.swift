import Foundation

/// Renders a transcript as Markdown. Used by both the autosave and the Export command.
enum TranscriptMarkdown {
    static func render(_ pairs: [UtterancePair]) -> String {
        guard let first = pairs.first else { return "" }
        var out = "# Language Transcriber transcript\n\n"
        out += "Started \(first.startedAt.formatted(date: .long, time: .standard))\n\n---\n"
        for p in pairs {
            let otherName = Languages.find(p.otherLanguage).displayName
            var meta = ["**\(p.startedAt.formatted(date: .omitted, time: .standard))**"]
            if let speaker = p.speaker { meta.append(speaker.displayName) }
            switch p.originalLanguage {
            case .english: meta.append("spoken in English")
            case .other:   meta.append("spoken in \(otherName)")
            case .unknown: break
            }
            out += "\n" + meta.joined(separator: " · ") + "\n\n"
            // The spoken language is in bold, matching the app.
            func line(_ code: String, _ text: String, spoken: Bool) -> String {
                let body = text.isEmpty ? "(none)" : (spoken ? "**\(text)**" : text)
                return "- \(code): \(body)\n"
            }
            out += line("EN", p.english, spoken: p.originalLanguage == .english)
            out += line(p.otherLanguage.uppercased(), p.other, spoken: p.originalLanguage == .other)
            if !p.highlights.isEmpty {
                let words = p.highlights.map { "\($0.other) = \($0.english)" }
                out += "- Words: \(words.joined(separator: ", "))\n"
            }
        }
        return out
    }

    static func suggestedFileName(for pairs: [UtterancePair]) -> String {
        let start = pairs.first?.startedAt ?? Date()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return "Transcript \(f.string(from: start)).md"
    }
}

/// Keeps a Markdown copy of the transcript on disk, rewritten after every new row, so
/// quitting or a crash never loses a call. One file per transcript: Clear (or relaunching
/// the app) starts a new file; Stop/Start keeps writing to the same one.
///
/// Lives in Application Support rather than Documents, because touching ~/Documents makes
/// macOS show a folder-access permission prompt.
@MainActor
final class TranscriptArchive {
    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LanguageTranscriber/Transcripts", isDirectory: true)
    }

    /// The file the current transcript is being written to, once it has a first row.
    private(set) var currentFile: URL?
    private let queue = DispatchQueue(label: "com.languagetranscriber.archive", qos: .utility)

    /// Start a fresh file for the next row (after Clear).
    func startNewFile() {
        currentFile = nil
    }

    /// Block until queued writes finish. Used at quit, so the last save isn't lost.
    func flushPendingWrites() {
        queue.sync {}
    }

    /// Rewrite the current file with the full transcript. Rendering and the write both
    /// happen off the main actor; the serial queue keeps writes in order.
    func save(_ pairs: [UtterancePair]) {
        guard !pairs.isEmpty else { return }
        let url = currentFile ?? Self.directory.appendingPathComponent(
            TranscriptMarkdown.suggestedFileName(for: pairs))
        currentFile = url
        let dir = Self.directory
        queue.async {
            do {
                try FileManager.default.createDirectory(at: dir,
                                                        withIntermediateDirectories: true)
                try TranscriptMarkdown.render(pairs).write(to: url, atomically: true, encoding: .utf8)
            } catch {
                NSLog("[LanguageTranscriber] autosave failed: %{public}@", "\(error)")
            }
        }
    }
}
