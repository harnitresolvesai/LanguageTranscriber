import Foundation

/// Tracks how active the microphone and the system audio each are, in 100 ms frames, so a
/// transcript row can be labeled "You" (mic) or "Them" (call audio).
///
/// Fed from the mixer's queue in "Both" mode, where the two sources are still separate.
/// Raw loudness can't be compared directly (a quiet mic vs. loud call audio), so each
/// channel is normalized against its own noise floor and its own recent speech level.
/// That also keeps speaker echo (the call leaking into the mic) from reading as "You":
/// echo sits well below your own voice's level on the mic channel.
final class SpeakerActivityMeter: @unchecked Sendable {
    private struct Frame {
        let at: Date
        let mic: Double   // 0...1 activity
        let sys: Double
    }

    /// Per-channel noise floor and speech level, both adaptive.
    private struct LevelTracker {
        var floor: Double = 0
        var peak: Double = 0

        mutating func activity(_ rms: Double) -> Double {
            if floor == 0 { floor = max(rms, 1) }
            // The floor follows quiet moments down immediately and creeps up slowly, so
            // it settles on the background level rather than on speech.
            floor = rms < floor ? rms : floor * 1.002
            floor = max(floor, 1)
            // The speech level follows loud moments up immediately and decays over ~30 s.
            peak = max(rms, peak * 0.997)
            let lo = floor * 3
            let hi = max(peak, lo * 1.5)
            return min(max((rms - lo) / (hi - lo), 0), 1)
        }
    }

    private let lock = NSLock()
    private var frames: [Frame] = []
    private var micTracker = LevelTracker()
    private var sysTracker = LevelTracker()
    private var accMic = 0.0
    private var accSys = 0.0
    private var accSamples = 0

    private static let samplesPerFrame = 2400        // 100 ms at 24 kHz
    private static let maxFrames = 1800              // keep the last 3 minutes

    func reset() {
        lock.lock(); defer { lock.unlock() }
        frames.removeAll()
        micTracker = LevelTracker()
        sysTracker = LevelTracker()
        accMic = 0; accSys = 0; accSamples = 0
    }

    /// Add one mixer tick of equal-length mic and system samples.
    func add(mic: [Int16], sys: [Int16]) {
        var sm = 0.0, ss = 0.0
        for s in mic { let d = Double(s); sm += d * d }
        for s in sys { let d = Double(s); ss += d * d }

        lock.lock(); defer { lock.unlock() }
        accMic += sm
        accSys += ss
        accSamples += max(mic.count, sys.count)
        guard accSamples >= Self.samplesPerFrame else { return }

        let n = Double(accSamples)
        let micRMS = (accMic / n).squareRoot()
        let sysRMS = (accSys / n).squareRoot()
        frames.append(Frame(at: Date(),
                            mic: micTracker.activity(micRMS),
                            sys: sysTracker.activity(sysRMS)))
        if frames.count > Self.maxFrames {
            frames.removeFirst(frames.count - Self.maxFrames)
        }
        accMic = 0; accSys = 0; accSamples = 0
    }

    /// Who was talking between `from` and `to`, or nil when there wasn't enough speech to tell.
    func attribution(from: Date, to: Date) -> SpeakerLabel? {
        lock.lock(); defer { lock.unlock() }
        var mic = 0.0, sys = 0.0
        for f in frames where f.at >= from && f.at <= to {
            mic += f.mic
            sys += f.sys
        }
        let total = mic + sys
        guard total >= 1.0 else { return nil }     // under ~1 s of clear speech
        let micShare = mic / total
        if micShare >= 0.7 { return .you }
        if micShare <= 0.3 { return .them }
        return .both
    }
}
