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
    private var recorder: SessionRecorder?

    func setRecorder(_ r: SessionRecorder?) {
        lock.lock(); defer { lock.unlock() }
        recorder = r
    }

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
        gain = AutoGain()
        bytesSent = 0
        lastAudioAt = nil
    }

    func snapshot() -> (bytesSent: Int64, lastAudioAt: Date?) {
        lock.lock(); defer { lock.unlock() }
        return (bytesSent, lastAudioAt)
    }

    private var gain = AutoGain()

    func send(_ input: Data) {
        guard !input.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard !sinks.isEmpty else { return }
        let pcm16 = gain.process(input)
        let b64 = pcm16.base64EncodedString()
        bytesSent &+= Int64(pcm16.count)
        lastAudioAt = Date()
        recorder?.writeAudio(pcm16)
        for sink in sinks.values {
            sink.sendAudio(base64: b64, byteCount: pcm16.count)
        }
    }
}

/// Automatic gain for the outgoing audio (24 kHz mono PCM16).
///
/// The source transcription drops speech that arrives quiet: a video playing through the
/// speakers and picked up by the mic came in at -55 to -60 dBFS, and the transcript skipped
/// all of it while still transcribing the (louder) voice at the mic. The translation model
/// copes, the transcription doesn't. Raising quiet speech toward -26 dBFS fixed it in
/// replay tests.
///
/// - Gate: chunks below -62 dBFS (room noise, silence) don't change the gain, so noise is
///   not pumped up between words.
/// - Gain rises slowly (1 s) and falls fast (0.1 s), capped at +24 dB.
/// - Never clips: gain is limited so each chunk's peak stays under full scale.
struct AutoGain {
    private static let target = 32768 * pow(10, -26.0 / 20)
    private static let gate = 32768 * pow(10, -62.0 / 20)
    private static let maxGain = pow(10, 24.0 / 20)
    private static let riseSec = 1.0
    private static let fallSec = 0.1
    private static let sampleRate = 24_000.0

    private var g = 1.0

    mutating func process(_ data: Data) -> Data {
        let n = data.count / 2
        guard n > 0 else { return data }
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }

        var sumSq = 0.0
        var peak: Int32 = 1
        for v in samples {
            let d = Double(v)
            sumSq += d * d
            peak = max(peak, abs(Int32(v)))
        }
        let rms = (sumSq / Double(n)).squareRoot()
        if rms > Self.gate {
            let want = min(Self.target / rms, Self.maxGain)
            let tau = want < g ? Self.fallSec : Self.riseSec
            let dur = Double(n) / Self.sampleRate
            g += (want - g) * (1 - exp(-dur / tau))
        }
        g = min(g, 32_000 / Double(peak))
        if abs(g - 1) < 0.01 { return data }

        for i in 0..<n {
            let v = (Double(samples[i]) * g).rounded()
            samples[i] = Int16(max(-32_768, min(32_767, v)))
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}
