import Foundation

/// WebSocket client for OpenAI's Realtime Translation API.
///
/// Endpoint: wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate
///
/// Protocol summary (per https://developers.openai.com/api/docs/guides/realtime-translation):
///  - Client sends `session.update` with `session.audio.output.language` = target ISO code.
///  - Client streams audio chunks with `session.input_audio_buffer.append` (base64 PCM16, 24 kHz mono).
///  - Server emits delta events:
///      * `session.input_transcript.delta`   → source-language text
///      * `session.output_transcript.delta`  → translated text (target language)
///      * `session.output_audio.delta`       → translated TTS audio (we ignore — we only want text)
///  - `session.close` flushes pending output; server replies with `session.closed`.
///
/// Translation is continuous: there are no item_ids or per-turn completion events.
/// Turn boundaries are handled in the view model via a silence timer.
final class RealtimeClient: NSObject, URLSessionWebSocketDelegate, AudioSink {
    enum ConnectionState {
        case disconnected, connecting, connected, failed(String)
    }

    private let apiKey: String
    private let model: String
    /// Source-language transcription model run inside this session, or nil for none. The
    /// translation endpoint accepts only `model` here (`delay`, `language` and `prompt` are
    /// rejected, and a rejected field voids the whole session.update).
    private let inputTranscriptionModel: String?

    /// Guards `targetLanguage`, `task` and `isReceiving`: they are read on the URLSession
    /// delegate queue (session.created, receive callbacks) and written on the main actor
    /// (connect, disconnect, mid-session language switch).
    private let lock = NSLock()
    private var _targetLanguage: String
    private var targetLanguage: String {
        get { lock.lock(); defer { lock.unlock() }; return _targetLanguage }
        set { lock.lock(); _targetLanguage = newValue; lock.unlock() }
    }

    private var session: URLSession?
    private var _task: URLSessionWebSocketTask?
    private var task: URLSessionWebSocketTask? {
        get { lock.lock(); defer { lock.unlock() }; return _task }
        set { lock.lock(); _task = newValue; lock.unlock() }
    }
    private var _isReceiving = false

    var onState: ((ConnectionState) -> Void)?
    var onSourceDelta: ((String) -> Void)?      // source-language transcript delta
    var onTargetDelta: ((String) -> Void)?      // translated transcript delta (target language)
    var onError: ((String) -> Void)?
    /// Fires for EVERY incoming event with its type. For diagnostics — lets the UI surface
    /// what the server is actually emitting so we can verify our handlers match.
    var onAnyEvent: ((String) -> Void)?
    /// Debug capture (see SessionRecorder) and this socket's name in it.
    var recorder: SessionRecorder?
    var recorderTag = ""

    init(apiKey: String, model: String, targetLanguage: String, inputTranscriptionModel: String? = nil) {
        self.apiKey = apiKey
        self.model = model
        self._targetLanguage = targetLanguage
        self.inputTranscriptionModel = inputTranscriptionModel
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func connect() {
        onState?(.connecting)

        var components = URLComponents(string: "wss://api.openai.com/v1/realtime/translations")!
        components.queryItems = [URLQueryItem(name: "model", value: model)]
        guard let url = components.url else {
            onState?(.failed("Invalid URL"))
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        task = session?.webSocketTask(with: request)
        task?.resume()
        startReceiving()
    }

    func disconnect() {
        // Detach the task right away so no further audio is sent, but keep receiving on it
        // (the receive loop holds its own reference) so the deltas the server flushes in
        // response to `session.close` still arrive.
        // Swap under the lock so a concurrent disconnect (stop racing a retire) closes once.
        lock.lock()
        let detached = _task
        _task = nil
        lock.unlock()
        guard let t = detached else { return }
        sendJSON(["type": "session.close"], on: t)
        // Give the server a brief moment to emit final deltas, then close. Invalidating the
        // session releases its strong reference to us (its delegate); without it every
        // client, including each one a reconnect replaces, would leak.
        let session = self.session
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { [weak self] in
            t.cancel(with: .goingAway, reason: nil)
            session?.finishTasksAndInvalidate()
            self?.onState?(.disconnected)
        }
    }

    /// Switch the output language without reconnecting. The server acks in ~70 ms and new-
    /// language output starts ~1.3 s later; whatever it was translating at that moment is
    /// dropped.
    func setTargetLanguage(_ code: String) {
        targetLanguage = code
        configureSession()
    }

    /// Turn input transcription off and on again. The transcription locks onto the first
    /// language it hears and then silently drops speech in the other one; this clears the
    /// lock. Call it in a pause: a reset mid-sentence garbles that sentence.
    func resetInputTranscription() {
        guard let task, let inputTranscriptionModel else { return }
        let output: [String: Any] = ["language": targetLanguage]
        sendJSON(["type": "session.update",
                  "session": ["audio": ["input": ["transcription": NSNull()], "output": output]]], on: task)
        sendJSON(["type": "session.update",
                  "session": ["audio": ["input": ["transcription": ["model": inputTranscriptionModel]],
                                        "output": output]]], on: task)
    }

    func sendAudio(base64: String, byteCount: Int) {
        guard let task else { return }
        let payload: [String: Any] = [
            "type": "session.input_audio_buffer.append",
            "audio": base64
        ]
        sendJSON(payload, on: task)
    }

    // MARK: - Internal

    private func sendJSON(_ obj: [String: Any], on task: URLSessionWebSocketTask) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return }
        task.send(.string(str)) { [weak self] error in
            if let error {
                self?.onError?("Send failed: \(error.localizedDescription)")
            }
        }
    }

    private func configureSession() {
        guard let task else { return }
        // The translation endpoint accepts only `audio.output.language` here. Adding
        // `audio.input.format` (which the transcription endpoint accepts) is rejected with
        // "Unknown parameter: 'session.audio.input.format'", which fails the whole update —
        // leaving the server with no translation target and no proper output stream.
        var audio: [String: Any] = ["output": ["language": targetLanguage]]
        if let inputTranscriptionModel {
            audio["input"] = ["transcription": ["model": inputTranscriptionModel]]
        }
        let payload: [String: Any] = [
            "type": "session.update",
            "session": ["audio": audio]
        ]
        sendJSON(payload, on: task)
    }

    private func startReceiving() {
        lock.lock()
        guard !_isReceiving, let task = _task else { lock.unlock(); return }
        _isReceiving = true
        lock.unlock()
        receiveLoop(on: task)
    }

    private func receiveLoop(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop(on: task)
            case .failure(let error):
                self.lock.lock(); self._isReceiving = false; self.lock.unlock()
                // A failure after we closed the socket ourselves is expected, not an error.
                guard self.task === task else { return }
                self.onState?(.failed(error.localizedDescription))
                self.onError?("Connection error: \(error.localizedDescription)")
            }
        }
    }

    private func handleMessage(_ text: String) {
        // Fast-path: the translation endpoint streams translated TTS audio we never use.
        // Skip the expensive JSON parse + base64 decode for those frames. `type` is always
        // at the start of the event, so a short prefix check avoids scanning the huge blob.
        if text.prefix(120).contains("\"session.output_audio.delta\"") { return }

        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        // Diagnostics: surface every received event type up to the view model.
        onAnyEvent?(type)
        if let recorder {
            let delta = json["delta"] as? String
            if type.contains("transcript"), type.contains("delta"), let delta {
                recorder.log(stream: recorderTag,
                             kind: type.contains("input") ? "source" : "target", text: delta)
            } else {
                // Everything else (session.updated, errors, *.done, unknown types) with its
                // payload minus audio, so unexpected event shapes show up.
                var j = json
                j.removeValue(forKey: "audio")
                let body = (try? JSONSerialization.data(withJSONObject: j))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                recorder.log(stream: recorderTag, kind: type, text: String(body.prefix(2000)))
            }
        }

        switch type {
        case "session.created", "session.updated":
            if type == "session.created" {
                configureSession()
                onState?(.connected)
            }

        // Translated target-language transcript deltas.
        // (Spelling has varied across API revisions; accept the common shapes.)
        case "session.output_transcript.delta",
             "output_transcript.delta",
             "response.output_transcript.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                onTargetDelta?(delta)
            }

        // Source-language input transcript deltas. Several known event-name variants;
        // we accept any of them so language detection works regardless of which the
        // server happens to emit on this endpoint.
        case "session.input_transcript.delta",
             "input_transcript.delta",
             "input_audio.transcript.delta",
             "conversation.item.input_audio_transcription.delta",
             "response.input_transcript.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                onSourceDelta?(delta)
            }

        case "session.output_audio.delta", "output_audio.delta":
            // We don't need translated TTS audio for this app.
            break

        case "session.closed":
            onState?(.disconnected)

        case "error":
            let msg = (json["error"] as? [String: Any])?["message"] as? String
                ?? (json["message"] as? String)
                ?? "Unknown error"
            onError?(msg)

        default:
            // Last-ditch fallback: any event with a `delta: String` field and "transcript"
            // somewhere in its type that we didn't match above gets routed to source. This
            // lets new event-name spellings still feed the language detector instead of
            // being silently dropped.
            if type.contains("transcript"), type.contains("delta"),
               let delta = json["delta"] as? String, !delta.isEmpty {
                if type.contains("output") || type.contains("response") {
                    onTargetDelta?(delta)
                } else {
                    onSourceDelta?(delta)
                }
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocolName: String?) {
        // Wait for `session.created` before sending session.update.
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if closeCode != .normalClosure && closeCode != .goingAway {
            onState?(.failed("WebSocket closed (code \(closeCode.rawValue)): \(reasonStr)"))
        } else {
            onState?(.disconnected)
        }
    }
}
