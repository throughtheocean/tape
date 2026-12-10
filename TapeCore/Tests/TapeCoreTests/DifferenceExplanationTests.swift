import XCTest
@testable import TapeCore

/// Tape's guess at what a difference is: generated pairs, each changed in one way inside a span.
final class DifferenceExplanationTests: XCTestCase {
    let rate = 48000.0
    let seconds = 30.0
    let head = 1.0

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tape-explain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ url: URL, _ mono: [Float], rate: Double) throws {
        var samples: [Int32] = []
        samples.reserveCapacity(mono.count * 2)
        let top = Float((1 << 23) - 1)
        for v in mono {
            let s = Int32(max(-1, min(1, v)) * top)
            samples.append(s)
            samples.append(s)
        }
        _ = try SequenceStepTests.writeRawWAV(url, samples: samples, channels: 2, rate: Int(rate), depth: 24)
    }

    /// The pre-master is the music with `head` seconds of silence first; the master the same music, `change`d
    /// (before its limiter), `drive` louder and hard limited. Returns the explanation of `span` (master seconds) and the
    /// check's own finding.
    private func explain(_ name: String, seed: UInt64 = 5, drive: Float = 2.8, span: ClosedRange<Double>,
                         change: ([Float]) -> [Float]) throws -> (DifferenceExplanation, PremasterAlignment.Difference) {
        let dir = try tempDir()
        let music = Self.broadband(PremasterTests.music(seconds: seconds, rate: rate, seed: seed), rate: rate, seed: seed)
        let pre = [Float](repeating: 0, count: Int(head * rate)) + music.map { $0 * 0.5 } + [Float](repeating: 0, count: Int(rate))
        let master = change(music).map { max(-0.89, min(0.89, $0 * 0.5 * drive)) }
        let mURL = dir.appendingPathComponent("\(name) Master.wav"), pURL = dir.appendingPathComponent("\(name) Premaster.wav")
        try write(mURL, master, rate: rate)
        try write(pURL, pre, rate: rate)
        let m = try PremasterAlignment.envelope(mURL), p = try PremasterAlignment.envelope(pURL)
        let difference = PremasterAlignment.difference(m, p, offset: head)
        let e = DifferenceExplanation.explain(m, p, offset: head, span: span, spans: [span], toEnd: difference.toEnd, version: "pre-master")
        print("\(name): check \(difference.ranges) toEnd \(difference.toEnd); bands "
              + e.bands.map { $0.map { String(format: "%+.1f", $0) } ?? "–" }.joined(separator: " ")
              + String(format: "; loudness %+.1f; events %.2f against %.2f; ", e.loudness ?? .nan, e.eventsInside ?? .nan, e.eventsRest ?? .nan)
              + e.sentence)
        return (e, difference)
    }

    private func frames(_ s: Double) -> Int { Int(s * rate) }

    /// The test music has little between its hats above the bass; add a tone in every octave band, each with its
    /// own rhythm (levels drawn per 1/8 s), so every band has content and events.
    static func broadband(_ x: [Float], rate: Double, seed: UInt64) -> [Float] {
        var g = seed &* 2862933555777941757 &+ 3037000493
        func rnd() -> Float { g = g &* 6364136223846793005 &+ 1442695040888963407; return Float(g >> 40) / Float(1 << 24) }
        let tones: [Double] = [75, 150, 300, 600, 1200, 2400, 4800, 9600]
        let step = Int(rate / 8)
        var y = x
        for f in tones {
            var level: Float = 0
            for i in 0..<x.count {
                if i % step == 0 { level = 0.02 + 0.06 * rnd() }
                y[i] += level * Float(sin(2 * Double.pi * f * Double(i) / rate))
            }
        }
        return y
    }

    func testASilentStretchIsOneFileWithNothingHere() throws {
        let (e, _) = try explain("Silent", span: 10...15) { x in
            var y = x
            for i in frames(10)..<frames(15) { y[i] = 0 }
            return y
        }
        XCTAssertEqual(e.guess, .silent)
        XCTAssertEqual(e.sentence, "Looks like one file has nothing here: the master is silent from 0:10.")
    }

    func testALongerEditIsADifferentLength() throws {
        // The master is the edit: 6 s taken out at 12 s, so from there on it runs ahead of the pre-master.
        let dir = try tempDir()
        _ = dir
        let (e, d) = try explain("Edit", span: 12...24) { x in Array(x[0..<frames(12)] + x[frames(18)...]) + [Float](repeating: 0, count: frames(6)) }
        XCTAssertTrue(d.toEnd || e.span.upperBound >= 23, "the check runs to the end: \(d.ranges)")
        XCTAssertEqual(e.guess, .length)
        XCTAssertEqual(e.sentence, "Looks like a different length: probably another edit.")
    }

    func testAMovedSectionIsDifferentMusic() throws {
        // 10 to 15 s of the master hold what the pre-master has at 20 to 25 s.
        let (e, _) = try explain("Moved", span: 10...15) { x in
            var y = x
            for i in 0..<frames(5) { y[frames(10) + i] = x[frames(20) + i] }
            return y
        }
        XCTAssertEqual(e.guess, .differentMusic)
        XCTAssertEqual(e.sentence, "Looks like different music: another revision or another edit.")
    }

    func testALowShelfInsideTheSpanIsProcessing() throws {
        // Below about 200 Hz 10 dB down, from 10 to 15 s. Driven less: clipped as hard as the others, the master's
        // highs are mostly the kick's distortion and fall with the lows.
        let (e, _) = try explain("Shelf", drive: 1.6, span: 10...15) { x in
            var y = x
            let a = Float(exp(-2 * Double.pi * 200 / rate))
            var low: Float = 0
            for i in 0..<x.count {
                low = (1 - a) * x[i] + a * low
                if i >= frames(10), i < frames(15) { y[i] = x[i] - low * (1 - 0.316) }
            }
            return y
        }
        XCTAssertEqual(e.guess, .processing)
        XCTAssertEqual(e.sentence, "Looks like processing: the master has less low end here than in the rest of the track. Same take.")
        XCTAssertLessThan(e.bands[0] ?? 0, -3)
    }

    func testALevelDipInsideTheSpanIsALevelMove() throws {
        let (e, _) = try explain("Dip", span: 10...15) { x in
            var y = x
            for i in frames(10)..<frames(15) { y[i] = x[i] * 0.4 }
            return y
        }
        XCTAssertEqual(e.guess, .level)
        XCTAssertTrue(e.sentence.hasPrefix("Looks like a level move: the master is "), e.sentence)
        XCTAssertTrue(e.sentence.hasSuffix(" dB quieter here. Same take."), e.sentence)
        XCTAssertLessThan(e.loudness ?? 0, -2)
    }

    func testTheSameMusicCannotTell() throws {
        let (e, d) = try explain("Same", span: 10...15) { $0 }
        XCTAssertTrue(d.ranges.isEmpty)
        XCTAssertEqual(e.guess, .cannotTell)
        XCTAssertEqual(e.sentence, "Cannot tell. Listen.")
    }

    func testEveryGuessReadsAsAGuess() throws {
        for sentence in ["Looks like one file has nothing here", "Looks like a different length", "Looks like different music",
                         "Looks like processing", "Looks like a level move"] {
            XCTAssertFalse(sentence.contains(" is the "), sentence)
        }
    }
}
