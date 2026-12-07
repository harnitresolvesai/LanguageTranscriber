import Foundation

/// Anything that can take a chunk of 24 kHz mono PCM16 audio, already base64-encoded.
protocol AudioSink: AnyObject {
    func sendAudio(base64: String, byteCount: Int)
}

/// Thread-safe fan-out from the capture threads to whichever sockets are currently live.
///
/// Capture callbacks (mic tap, ScreenCaptureKit queue, mixer timer) run off the main actor,
/// while sockets are attached and detached on the main actor during start, stop and
/// reconnect. Keeping the sink table behind a lock means a reconnect can swap a socket
/// without racing the audio threads. It also lets us base64-encode each chunk once instead
/// of once per socket, and keep the byte counters without hopping to the main actor per chunk.
///
/// Ordering contract with the sinks: attach a sink only AFTER its socket is created, and
/// detach it BEFORE tearing the socket down. Sinks are called under the lock, so once
/// `setSink(nil, ...)` returns, that sink will not be called again.
final class AudioRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [String: AudioSink] = [:]
    private var bytesSent: Int64 = 0
    private var lastAudioAt: Date?

    func setSink(_ sink: AudioSink?, for key: String) {
        lock.lock(); defer { lock.unlock() }
        sinks[key] = sink
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        sinks.removeAll()
    }

    func resetCounters() {
        lock.lock(); defer { lock.unlock() }
        bytesSent = 0
        lastAudioAt = nil
    }

    func snapshot() -> (bytesSent: Int64, lastAudioAt: Date?) {
        lock.lock(); defer { lock.unlock() }
        return (bytesSent, lastAudioAt)
    }

    func send(_ pcm16: Data) {
        guard !pcm16.isEmpty else { return }
        let b64 = pcm16.base64EncodedString()
        lock.lock(); defer { lock.unlock() }
        guard !sinks.isEmpty else { return }
        bytesSent &+= Int64(pcm16.count)
        lastAudioAt = Date()
        for sink in sinks.values {
            sink.sendAudio(base64: b64, byteCount: pcm16.count)
        }
    }
}
