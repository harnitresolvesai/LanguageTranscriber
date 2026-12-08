import Foundation

/// Debug capture for diagnosing transcription problems. Off unless enabled with
/// `defaults write com.harnit.LanguageTranscriber debug.recordSessions -bool true`.
///
/// Per session it writes to ~/Library/Logs/LanguageTranscriber/:
///  - `<stamp>.pcm`: the exact audio sent to the sockets (24 kHz mono PCM16), so a session
///    can be replayed against the API offline.
///  - `<stamp>.jsonl`: one line per transcript delta and per non-audio server event, with a
///    time offset from session start and which socket it came from.
final class SessionRecorder: @unchecked Sendable {
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "debug.recordSessions")
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LanguageTranscriber", isDirectory: true)
    }

    private let queue = DispatchQueue(label: "com.languagetranscriber.recorder")
    private let start = Date()
    private var audio: FileHandle?
    private var events: FileHandle?

    init?() {
        guard Self.isEnabled else { return nil }
        let dir = Self.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        // Milliseconds, so two sessions started in the same second don't share files.
        f.dateFormat = "yyyy-MM-dd HH-mm-ss-SSS"
        let stamp = f.string(from: start)
        let pcm = dir.appendingPathComponent("\(stamp).pcm")
        let log = dir.appendingPathComponent("\(stamp).jsonl")
        FileManager.default.createFile(atPath: pcm.path, contents: nil)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        audio = try? FileHandle(forWritingTo: pcm)
        events = try? FileHandle(forWritingTo: log)
    }

    func writeAudio(_ pcm16: Data) {
        // The throwing API: the legacy write(_:) raises an Objective-C exception on an I/O
        // error (disk full), which would crash the app over a debug log.
        queue.async { try? self.audio?.write(contentsOf: pcm16) }
    }

    /// `stream` is "en" / "other"; `kind` is "source", "target" or an event type.
    func log(stream: String, kind: String, text: String? = nil) {
        let t = Date().timeIntervalSince(start)
        queue.async {
            var obj: [String: Any] = ["t": (t * 1000).rounded() / 1000, "s": stream, "k": kind]
            if let text { obj["d"] = text }
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
            try? self.events?.write(contentsOf: data + Data("\n".utf8))
        }
    }

    func close() {
        queue.async {
            try? self.audio?.close()
            try? self.events?.close()
            self.audio = nil
            self.events = nil
        }
    }
}
