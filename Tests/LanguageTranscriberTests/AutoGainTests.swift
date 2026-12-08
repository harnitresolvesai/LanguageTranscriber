import XCTest
@testable import LanguageTranscriber

final class AutoGainTests: XCTestCase {
    /// 20 ms of a 440 Hz sine at the given peak, as 24 kHz PCM16.
    private func tone(peak: Double, samples: Int = 480) -> Data {
        let s = (0..<samples).map { i -> Int16 in
            Int16((peak * sin(2 * .pi * 440 * Double(i) / 24_000)).rounded())
        }
        return s.withUnsafeBytes { Data($0) }
    }

    private func samples(_ d: Data) -> [Int16] {
        var out = [Int16](repeating: 0, count: d.count / 2)
        _ = out.withUnsafeMutableBytes { d.copyBytes(to: $0) }
        return out
    }

    private func rms(_ d: Data) -> Double {
        let s = samples(d)
        return (s.reduce(0) { $0 + Double($1) * Double($1) } / Double(s.count)).squareRoot()
    }

    func testEmptyInputPassesThrough() {
        var g = AutoGain()
        XCTAssertEqual(g.process(Data()), Data())
    }

    func testSilenceStaysSilentWithoutNaN() {
        var g = AutoGain()
        let silence = Data(count: 960)
        for _ in 0..<50 {
            XCTAssertEqual(g.process(silence), silence)
        }
    }

    func testQuietSpeechIsBoostedOverTime() {
        var g = AutoGain()
        let quiet = tone(peak: 300)            // about -44 dBFS RMS
        var out = quiet
        for _ in 0..<150 { out = g.process(quiet) }   // 3 s
        XCTAssertGreaterThan(rms(out), rms(quiet) * 4)
    }

    func testNeverClips() {
        var g = AutoGain()
        for _ in 0..<150 { _ = g.process(tone(peak: 300)) }   // gain wound up high
        let loud = g.process(tone(peak: 20_000))              // sudden loud chunk
        let peak = samples(loud).map { abs(Int32($0)) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 32_000)
    }

    func testNoiseBelowGateIsNotPumpedUp() {
        var g = AutoGain()
        let noise = tone(peak: 10)              // well under the -62 dBFS gate
        var out = noise
        for _ in 0..<150 { out = g.process(noise) }
        XCTAssertEqual(out, noise)
    }
}
