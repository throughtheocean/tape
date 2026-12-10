import AVFoundation
import Accelerate
import Foundation

/// What one version of a row plays, in frames of that version's file.
///
/// The master's played part (its first to last sample, narrowed by the row's trims) defines the range for both
/// versions: in the pre-master it is placed through the offset and keeps its length in time. What the pre-master holds
/// outside that range is left out of playback and export. Where the pre-master does not reach that far, `range` is
/// shorter than `span`: nothing is padded, and a fade lying where there is no file is not applied there.
public struct SequenceTake: Equatable, Sendable {
    public var entry: SequenceEntry
    public var version: SequenceVersion
    /// The file as it is now (a new bounce of a changed file).
    public var file: SequenceFile
    /// The row's range in this file. May start before 0 or end after the file.
    public var span: SampleRange
    /// The part of `span` the file holds: what is read, measured and written.
    public var range: SampleRange
    /// The row's fades in this file's frames, measured from the ends of `span`.
    public var fadeIn: Fade
    public var fadeOut: Fade

    /// The master as the row plays it.
    public static func master(_ entry: SequenceEntry, file: SequenceFile) -> SequenceTake {
        let r = entry.playedRange(frameCount: file.frameCount)
        return SequenceTake(entry: entry, version: .master, file: file, span: r, range: r, fadeIn: entry.fadeIn, fadeOut: entry.fadeOut)
    }

    /// The pre-master as the row plays it: the master's played part placed through `offset` (seconds).
    public static func premaster(_ entry: SequenceEntry, master: SequenceFile, premaster: SequenceFile, offset: Double) -> SequenceTake {
        aligned(.premaster, entry, master: master, file: premaster, offset: offset)
    }

    /// The pre-master or clean version `file` as the row plays it, as `premaster` places a pre-master.
    public static func aligned(_ version: SequenceVersion, _ entry: SequenceEntry, master: SequenceFile, file premaster: SequenceFile,
                               offset: Double) -> SequenceTake {
        let played = entry.playedRange(frameCount: master.frameCount)
        let ratio = premaster.sampleRate / max(master.sampleRate, 1)
        func scaled(_ f: Int64) -> Int64 { ratio == 1 ? f : Int64((Double(f) * ratio).rounded()) }
        let start = Int64((offset * premaster.sampleRate).rounded()) + scaled(played.start)
        let span = SampleRange(start: start, end: start + scaled(played.length))
        let lo = min(max(span.start, 0), premaster.frameCount)
        let range = SampleRange(start: lo, end: min(max(span.end, lo), premaster.frameCount))
        var fadeIn = entry.fadeIn, fadeOut = entry.fadeOut
        fadeIn.length = scaled(fadeIn.length)
        fadeOut.length = scaled(fadeOut.length)
        return SequenceTake(entry: entry, version: version, file: premaster, span: span, range: range, fadeIn: fadeIn, fadeOut: fadeOut)
    }

    /// Frames of the range before the file begins, and after it ends.
    public var missingAtStart: Int64 { range.start - span.start }
    public var missingAtEnd: Int64 { span.end - range.end }

    /// Fade lengths as playback uses them: scaled down together when they exceed the range.
    public var fadeLengths: (Int64, Int64) {
        let region = Region(name: "", sourceId: UUID(), sourceIn: 0, sourceOut: span.length, position: 0, fadeIn: fadeIn, fadeOut: fadeOut)
        return EditListRenderer.effectiveFadeLengths(region)
    }

    /// Coverage warnings: where the range reaches past this file, with the amount, and the fades that are lost there.
    public var coverageWarnings: [String] {
        guard version != .master else { return [] }
        let rate = max(file.sampleRate, 1)
        let (fi, fo) = fadeLengths
        var out: [String] = []
        if missingAtStart > 0 {
            var text = String(format: "%@ starts %.2f s after the trim start", version.title, Double(missingAtStart) / rate)
            if fi > 0 { text += missingAtStart >= fi ? ", fade in not applied" : ", fade in only partly applied" }
            out.append(text)
        }
        if missingAtEnd > 0 {
            var text = String(format: "%@ ends %.2f s before the trim end", version.title, Double(missingAtEnd) / rate)
            if fo > 0 { text += missingAtEnd >= fo ? ", fade out not applied" : ", fade out only partly applied" }
            out.append(text)
        }
        return out
    }
}

/// Finds where a master's first sample sits in its pre-master.
///
/// The master is a limited, processed copy, so samples are not compared. A limiter and a fade are both a gain over the
/// whole spectrum, so the coarse position comes from what they leave alone: per 10 ms the balance between octave bands
/// (each hop's band levels less their mean), correlated over every shift. Its best few places are then told apart by
/// the loudness, compared only where both files have music and outside the master's own fades (`usable`). Last, a fine
/// envelope (2 ms windows on a 0.1 ms grid) of a few busy passages outside those fades is correlated in a ±30 ms window
/// around it. Constant shift only; nothing is resampled.
public enum PremasterAlignment {
    /// Below this the match is weak: the row says "Not aligned" and the offset is not used.
    public static let clearConfidence = 0.5
    /// The largest shift looked for, seconds either way.
    public static let maxShift = 60.0
    static let hop = 0.01
    static let fineStep = 0.0001
    static let fineWindow = 0.001
    static let fineSearch = 0.03
    static let segmentSeconds = 2.0

    public struct Match: Equatable, Sendable {
        /// Seconds: where the master's first sample sits in the pre-master.
        public var offset: Double
        /// 0 to 1: how well the best place fits, lowered when another place fits almost as well.
        public var confidence: Double
        /// The fit at the best place (the mean of the band-shape and the loudness correlation), and at the best other
        /// place more than a second away.
        public var correlation: Double
        public var runnerUp: Double
        /// A close call: the match is not clear only because a second place, more than a second away, fits almost as
        /// well as this one (`offset`), and this one shows no difference. Seconds, as `offset`; nil otherwise.
        public var alternative: Double? = nil
        public var isClear: Bool { confidence >= PremasterAlignment.clearConfidence }
        public var isCloseCall: Bool { alternative != nil }
    }

    /// A file read once: its 10 ms loudness envelope, dB, floored 60 dB under its loudest hop, and per hop the
    /// spectral shape: the level of each of `bandEdges.count - 1` octave bands, dB, less the mean of the hop's bands.
    /// A gain on every band at once (a limiter, a fade) moves the loudness but leaves the shape where it is.
    public struct Envelope: Sendable {
        public let url: URL
        public let sampleRate: Double
        public let frameCount: Int64
        public let values: [Float]
        /// `values.count` × `bandCount`, hop after hop. Empty when not read from a file.
        public let bands: [Float]
        /// Per hop the mean the `bands` are taken from (dB): band `k` of hop `i` is `bands[i * bandCount + k] +
        /// bandMeans[i]` in absolute terms. Empty when not read from a file.
        public let bandMeans: [Float]
        /// The 95th percentile of `values`: the file's loud level.
        let loud: Float
        /// `bands` as the match compares them (`PremasterAlignment.shape`).
        let shape: [Float]
        /// Running sum of each hop's squared `shape`: the shape's energy over any run of hops.
        let shapeEnergy: [Double]
        public var seconds: Double { Double(frameCount) / max(sampleRate, 1) }

        public init(url: URL, sampleRate: Double, frameCount: Int64, values: [Float], bands: [Float] = [], bandMeans: [Float] = []) {
            self.url = url
            self.sampleRate = sampleRate
            self.frameCount = frameCount
            self.values = values
            self.bands = bands
            self.bandMeans = bandMeans
            loud = PremasterAlignment.loudLevel(values)
            shape = PremasterAlignment.shape(values: values, bands: bands, loud: loud)
            let b = PremasterAlignment.bandCount
            var energy = [Double](repeating: 0, count: shape.isEmpty ? 0 : values.count + 1)
            shape.withUnsafeBufferPointer { s in
                for i in 0..<max(0, energy.count - 1) {
                    var e: Float = 0
                    vDSP_svesq(s.baseAddress! + i * b, 1, &e, vDSP_Length(b))
                    energy[i + 1] = energy[i] + Double(e)
                }
            }
            shapeEnergy = energy
        }
    }

    static let bandEdges: [Double] = [50, 100, 200, 400, 800, 1600, 3200, 6400, 12800]
    static var bandCount: Int { bandEdges.count - 1 }
    /// Hops this far under the file's loud level (dB, the 95th percentile) have no shape worth comparing.
    static let shapeBelow: Float = 50

    public static func find(master: URL, premaster: URL, isCancelled: () -> Bool = { false }) throws -> Match {
        let m = try envelope(master, isCancelled: isCancelled)
        let p = try envelope(premaster, isCancelled: isCancelled)
        return try match(m, p, isCancelled: isCancelled)
    }

    public static func envelope(_ url: URL, isCancelled: () -> Bool = { false }) throws -> Envelope {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw TapeError.unreadable(url, error.localizedDescription)
        }
        let rate = file.processingFormat.sampleRate
        let channels = Int(file.processingFormat.channelCount)
        let block: AVAudioFrameCount = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block) else {
            throw TapeError.unreadable(url, "No buffer")
        }
        var values: [Float] = []
        values.reserveCapacity(Int(Double(file.length) / rate / hop) + 2)
        var hopIndex = 0
        var hopEnd = Int64((Double(1) * hop * rate).rounded())
        var sum = 0.0, count = 0
        var frame: Int64 = 0
        func close() {
            values.append(Float(10 * log10(sum / Double(max(count, 1)) + 1e-12)))
            hopIndex += 1
            hopEnd = Int64((Double(hopIndex + 1) * hop * rate).rounded())
            sum = 0
            count = 0
        }
        var mono = [Float](repeating: 0, count: Int(block))
        let spectra = BandLevels(rate: rate)
        while file.framePosition < file.length {
            if isCancelled() { throw CancellationError() }
            try file.read(into: buffer, frameCount: block)
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { break }
            mono.withUnsafeMutableBufferPointer { mb in
                let m = mb.baseAddress!
                var scale = 1 / Float(channels)
                vDSP_vsmul(data[0], 1, &scale, m, 1, vDSP_Length(n))
                for c in 1..<max(channels, 1) { vDSP_vsma(data[c], 1, &scale, m, 1, m, 1, vDSP_Length(n)) }
                var i = 0
                while i < n {
                    let take = Int(min(Int64(n - i), hopEnd - frame))
                    var sq: Float = 0
                    vDSP_svesq(m + i, 1, &sq, vDSP_Length(take))
                    sum += Double(sq)
                    count += take
                    frame += Int64(take)
                    i += take
                    if frame >= hopEnd { close() }
                }
            }
            spectra.append(mono, count: n)
        }
        if count > 0 { close() }
        let top = values.max() ?? 0
        let floor = top - 60
        for i in values.indices where values[i] < floor { values[i] = floor }
        let bands = spectra.finish(hops: values.count)
        return Envelope(url: url, sampleRate: rate, frameCount: file.length, values: values, bands: bands,
                        bandMeans: Array(spectra.means.prefix(values.count)))
    }

    /// Octave band levels of a mono stream, one window per 10 ms hop, centred on the hop. Each hop's levels are in dB
    /// less their own mean; a band more than 60 dB under the hop's total reads as 60 dB under it.
    final class BandLevels {
        let rate: Double
        let size: Int
        let log2n: vDSP_Length
        let setup: FFTSetup
        let window: [Float]
        let bins: [Range<Int>]
        /// Mono samples from frame `base` on.
        var pending: [Float] = []
        var base: Int64 = 0
        var read: Int64 = 0
        var out: [Float] = []
        /// Each hop's mean band level, dB, which `out` is taken from.
        var means: [Float] = []
        var hop = 0

        init(rate: Double) {
            self.rate = rate
            var n = 1024
            while Double(n) < 0.04 * rate { n *= 2 }
            size = n
            log2n = vDSP_Length(n.trailingZeroBitCount)
            setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
            var w = [Float](repeating: 0, count: n)
            vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_NORM))
            window = w
            let edges = PremasterAlignment.bandEdges.map { min(n / 2, max(1, Int(($0 * Double(n) / rate).rounded()))) }
            bins = (0..<(edges.count - 1)).map { edges[$0]..<max(edges[$0] + 1, edges[$0 + 1]) }
        }

        deinit { vDSP_destroy_fftsetup(setup) }

        func centre(_ h: Int) -> Int64 { Int64(((Double(h) + 0.5) * PremasterAlignment.hop * rate).rounded()) }

        func append(_ mono: [Float], count: Int) {
            pending.append(contentsOf: mono[0..<count])
            read += Int64(count)
            while centre(hop) + Int64(size / 2) <= read { analyse() }
            let keep = centre(hop) - Int64(size / 2) - base
            if keep > 1 << 16 {
                pending.removeFirst(Int(keep))
                base += keep
            }
        }

        func finish(hops: Int) -> [Float] {
            while hop < hops { analyse() }
            return Array(out.prefix(hops * PremasterAlignment.bandCount))
        }

        private lazy var frame = [Float](repeating: 0, count: size)
        private lazy var re = [Float](repeating: 0, count: size / 2)
        private lazy var im = [Float](repeating: 0, count: size / 2)
        private lazy var power = [Float](repeating: 0, count: size / 2)
        private lazy var levels = [Double](repeating: 0, count: bins.count)

        private func analyse() {
            let start = centre(hop) - Int64(size / 2) - base
            let lo = Int(max(0, -start)), hi = Int(min(Int64(size), Int64(pending.count) - start))
            let n = size
            frame.withUnsafeMutableBufferPointer { fb in
                let f = fb.baseAddress!
                vDSP_vclr(f, 1, vDSP_Length(n))
                if hi > lo {
                    pending.withUnsafeBufferPointer { pb in
                        (f + lo).update(from: pb.baseAddress! + Int(start) + lo, count: hi - lo)
                    }
                }
                vDSP_vmul(f, 1, window, 1, f, 1, vDSP_Length(n))
                re.withUnsafeMutableBufferPointer { rb in
                    im.withUnsafeMutableBufferPointer { ib in
                        var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                        f.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        ib[0] = 0
                        power.withUnsafeMutableBufferPointer { vDSP_zvmags(&split, 1, $0.baseAddress!, 1, vDSP_Length(n / 2)) }
                    }
                }
            }
            var total = 0.0
            power.withUnsafeBufferPointer { pb in
                for (k, r) in bins.enumerated() {
                    var s: Float = 0
                    vDSP_sve(pb.baseAddress! + r.lowerBound, 1, &s, vDSP_Length(r.count))
                    levels[k] = Double(s)
                    total += Double(s)
                }
            }
            let floor = total * 1e-6 + 1e-20
            var mean = 0.0
            for k in levels.indices { levels[k] = 10 * log10(levels[k] + floor); mean += levels[k] }
            mean /= Double(levels.count)
            for k in levels.indices { out.append(Float(levels[k] - mean)) }
            means.append(Float(mean))
            hop += 1
        }
    }

    /// Each band of `e` over the hops that have a shape (not `shapeBelow` under the file's loud level), less its mean
    /// and divided by its spread; zero elsewhere. A fixed EQ moves a band's mean and so drops out.
    static func shape(values: [Float], bands: [Float], loud: Float) -> [Float] {
        let b = bandCount
        let n = values.count
        guard bands.count == n * b, n > 0 else { return [] }
        let low = loud - shapeBelow
        var out = [Float](repeating: 0, count: n * b)
        values.withUnsafeBufferPointer { v in
            bands.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    for k in 0..<b {
                        var s = 0.0, ss = 0.0, c = 0.0
                        for i in 0..<n where v[i] >= low { let x = Double(src[i * b + k]); s += x; ss += x * x; c += 1 }
                        guard c > 1 else { continue }
                        let mean = s / c, sd = max((ss / c - mean * mean).squareRoot(), 1e-6)
                        for i in 0..<n where v[i] >= low { dst[i * b + k] = Float((Double(src[i * b + k]) - mean) / sd) }
                    }
                }
            }
        }
        return out
    }

    /// The coarse match of two envelopes, then the fine one on the files.
    public static func match(_ master: Envelope, _ pre: Envelope, isCancelled: () -> Bool = { false }) throws -> Match {
        let coarse = coarseMatch(master, pre)
        guard let best = coarse.lag else {
            return Match(offset: 0, confidence: 0, correlation: 0, runnerUp: 0)
        }
        if isCancelled() { throw CancellationError() }
        var offset = Double(best) * hop
        if let fine = try fineOffset(master, pre, around: offset, isCancelled: isCancelled) { offset = fine }
        let margin = coarse.best - coarse.runnerUp
        let confidence = max(0, min(1, coarse.best)) * min(1, max(0, margin) / 0.15)
        var match = Match(offset: offset, confidence: confidence, correlation: coarse.best, runnerUp: coarse.runnerUp)
        // Two places fitting almost equally, the better one well (no wrong pair fits this well) and without a
        // difference (an edit differs from its cut on): which one is right, only the ear can tell.
        if !match.isClear, coarse.best >= closeFit, let second = coarse.second,
           difference(master, pre, offset: offset).ranges.isEmpty {
            if isCancelled() { throw CancellationError() }
            var other = Double(second) * hop
            if let fine = try fineOffset(master, pre, around: other, isCancelled: isCancelled) { other = fine }
            match.alternative = other
        }
        return match
    }

    /// The fit (`Match.correlation`) a close call needs at its better place.
    public static let closeFit = 0.6

    /// A clean version matched against the master and, when the row has an aligned pre-master, against that too.
    public struct CleanMatch: Equatable, Sendable {
        /// The stronger of the two, with its offset (and a close call's other place) against the master.
        public var match: Match
        /// What it was matched against: `.master` or `.premaster`.
        public var against: SequenceVersion
        /// The confidence against the master, and against the pre-master when there was one.
        public var masterScore: Double
        public var premasterScore: Double?
    }

    /// Matches `clean` against `master` and against `premaster` (its envelope and its offset against the master),
    /// and keeps the stronger match, stored against the master: a place in the pre-master `q` seconds after its start
    /// is `offset + q` against the master. A tie goes to the master.
    public static func matchClean(_ master: Envelope, _ clean: Envelope, premaster: (envelope: Envelope, offset: Double)?,
                                  isCancelled: () -> Bool = { false }) throws -> CleanMatch {
        let m = try match(master, clean, isCancelled: isCancelled)
        guard let premaster else { return CleanMatch(match: m, against: .master, masterScore: m.confidence, premasterScore: nil) }
        var p = try match(premaster.envelope, clean, isCancelled: isCancelled)
        guard p.confidence > m.confidence else {
            return CleanMatch(match: m, against: .master, masterScore: m.confidence, premasterScore: p.confidence)
        }
        p.offset += premaster.offset
        p.alternative = p.alternative.map { $0 + premaster.offset }
        return CleanMatch(match: p, against: .premaster, masterScore: m.confidence, premasterScore: p.confidence)
    }

    /// The coarse match alone: offset (to 10 ms) and confidence. Cheap once the envelopes are read; for trying many
    /// files against many masters.
    public static func score(_ master: Envelope, _ pre: Envelope) -> (offset: Double, confidence: Double) {
        let coarse = coarseMatch(master, pre)
        guard let lag = coarse.lag else { return (0, 0) }
        let margin = coarse.best - coarse.runnerUp
        return (Double(lag) * hop, max(0, min(1, coarse.best)) * min(1, max(0, margin) / 0.15))
    }

    /// One stretch of the master and how its envelope correlates with the pre-master's at a given offset.
    public struct Section: Equatable, Sendable {
        public var start: Double
        public var end: Double
        /// Nil where it cannot tell: the master is nearly level there, or the pre-master has nothing.
        public var correlation: Double?
    }

    public static let sectionSeconds = 5.0
    /// A section correlating below this share of the pair's median section does not hold the same music there.
    public static let sectionAgreement = 0.6
    /// After the last differing part, sections below this share of the median do not count as the music coming back.
    public static let sectionClearlySame = 0.8
    /// A hop this far under its file's loud level (dB, the 95th percentile) is quiet; quiet in both, it says nothing.
    static let quietBelow: Float = 40
    /// A fade in the master: its level against the pre-master's falls by at least this much towards the file's edge
    /// (dB), never rising by more than `fallRise` on the way.
    static let fallDepth: Float = 10
    static let fallStart: Float = 1.5
    static let fallRise: Float = 2

    /// What the check of a pair says: where they differ (master seconds), whether the last part runs to the end of
    /// the master, the sections it is drawn from, and how much of each edge is the master's own fade (seconds).
    public struct Difference: Equatable, Sendable {
        public var ranges: [ClosedRange<Double>]
        public var toEnd: Bool
        public var sections: [Section]
        public var headFall: Double
        public var tailFall: Double
    }

    public static func difference(_ master: Envelope, _ pre: Envelope, offset: Double) -> Difference {
        let u = usable(master, pre, offset: offset)
        let secs = sections(master, pre, offset: offset, usable: u.use)
        var ranges = differences(secs)
        var toEnd = false
        if let last = ranges.last {
            let rs = secs.compactMap(\.correlation).sorted()
            let after = secs.filter { $0.start >= last.upperBound - 1e-9 }.compactMap(\.correlation)
            if rs.count >= 3, after.allSatisfy({ $0 < rs[rs.count / 2] * sectionClearlySame }) {
                toEnd = true
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, master.seconds)
            }
        }
        return Difference(ranges: ranges, toEnd: toEnd, sections: secs, headFall: Double(u.head) * hop, tailFall: Double(u.tail) * hop)
    }

    /// The 95th percentile of a file's hop levels.
    static func loudLevel(_ v: [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        var s = v
        vDSP_vsort(&s, vDSP_Length(s.count), 1)
        return s[min(s.count - 1, Int(Double(s.count) * 0.95))]
    }

    /// Master hops that can tell whether the music is the same: inside the pre-master, not quiet in both files, and
    /// not in a fade of the master's own (`head`, `tail`: hops of it at each edge).
    static func usable(_ master: Envelope, _ pre: Envelope, offset: Double) -> (use: [Bool], head: Int, tail: Int) {
        let m = master.values, p = pre.values
        let count = m.count
        let lag = Int((offset / hop).rounded())
        let mq = master.loud - quietBelow, pq = pre.loud - quietBelow
        var use = [Bool](repeating: false, count: count)
        // Where nothing is known: NaN.
        var d = [Float](repeating: .nan, count: count)
        var sd = [Float](repeating: .nan, count: count)
        var slope = 1.0, icept = 0.0, enough = false
        m.withUnsafeBufferPointer { m in
            p.withUnsafeBufferPointer { p in
                for i in 0..<count {
                    let j = i + lag
                    guard j >= 0, j < p.count else { continue }
                    use[i] = m[i] >= mq || p[j] >= pq
                }
                // The limiter lifts quiet passages more than loud ones, so the master's level is read as a line through
                // the pre-master's (fitted on the middle 80 %, where no fade is); what is left over is the master's own.
                var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, cnt = 0.0
                for i in (count / 10)..<max(count / 10, count - count / 10) {
                    let j = i + lag
                    guard j >= 0, j < p.count, p[j] >= pq, m[i] >= mq else { continue }
                    let x = Double(p[j]), y = Double(m[i])
                    sx += x; sy += y; sxx += x * x; sxy += x * y; cnt += 1
                }
                guard cnt > 100 else { return }
                enough = true
                let vx = sxx - sx * sx / cnt
                slope = vx > 1e-9 ? max(0.2, min(1.5, (sxy - sx * sy / cnt) / vx)) : 1
                icept = (sy - slope * sx) / cnt
                for i in 0..<count {
                    let j = i + lag
                    guard j >= 0, j < p.count, p[j] >= pq else { continue }
                    d[i] = m[i] - Float(slope * Double(p[j]) + icept)
                }
            }
        }
        guard enough else { return (use, 0, 0) }
        var known = d.filter { !$0.isNaN }
        guard known.count > 100 else { return (use, 0, 0) }
        vDSP_vsort(&known, vDSP_Length(known.count), 1)
        let usual = known[known.count / 2]
        // Smoothed over ±250 ms.
        d.withUnsafeBufferPointer { d in
            var sum: Float = 0, n = 0
            let w = 25
            for i in 0..<(count + w) {
                if i < count, !d[i].isNaN { sum += d[i]; n += 1 }
                if i - 2 * w - 1 >= 0, !d[i - 2 * w - 1].isNaN { sum -= d[i - 2 * w - 1]; n -= 1 }
                let c = i - w
                if c >= 0, c < count, !d[c].isNaN, n > 0 { sd[c] = sum / Float(n) }
            }
        }
        /// Hops from the edge inward that fall away towards it: a fade. `at(k)` is the k-th hop from that edge.
        func fall(_ at: (Int) -> Int) -> Int {
            // The first hop, coming from inside, from which on the level stays under the usual one.
            var edge = 0
            while edge < count, sd[at(edge)].isNaN { edge += 1 }
            guard edge < count else { return 0 }
            var k = edge
            while k < count, sd[at(k)].isNaN || sd[at(k)] < usual - fallStart { k += 1 }
            guard k > edge, k < count, k <= count / 2 else { return 0 }
            // From there towards the edge it must keep falling, and fall far enough.
            var low = Float.infinity, deepest = Float.infinity
            for idx in stride(from: k - 1, through: edge, by: -1) {
                let raw = d[at(idx)]
                if !raw.isNaN { deepest = min(deepest, raw) }
                let v = sd[at(idx)]
                guard !v.isNaN else { continue }
                if v > low + fallRise { return 0 }
                low = min(low, v)
            }
            guard deepest <= usual - fallDepth else { return 0 }
            return k
        }
        let tail = fall { count - 1 - $0 }
        let head = fall { $0 }
        for i in 0..<min(head, count) { use[i] = false }
        for i in max(0, count - tail)..<count { use[i] = false }
        return (use, head, tail)
    }

    /// Where the master and the pre-master differ at an offset: runs of sections well below the pair's own median,
    /// in master seconds. Empty when they line up throughout, or when too little can be told (under 3 sections).
    public static func differences(_ sections: [Section]) -> [ClosedRange<Double>] {
        let rs = sections.compactMap(\.correlation).sorted()
        guard rs.count >= 3 else { return [] }
        let limit = rs[rs.count / 2] * sectionAgreement
        var out: [ClosedRange<Double>] = []
        for s in sections {
            guard let r = s.correlation, r < limit else { continue }
            if let last = out.last, last.upperBound >= s.start - 1e-9 {
                out[out.count - 1] = last.lowerBound...s.end
            } else {
                out.append(s.start...s.end)
            }
        }
        return out
    }

    /// The master in `sectionSeconds` stretches, each correlated with the pre-master at `offset`: where an edit or a
    /// changed section is, the correlation falls there while the rest lines up.
    /// Silence in both files and the master's own fades at its edges are left out (`usable`); a section with less
    /// than half of it left says nothing.
    public static func sections(_ master: Envelope, _ pre: Envelope, offset: Double) -> [Section] {
        sections(master, pre, offset: offset, usable: usable(master, pre, offset: offset).use)
    }

    static func sections(_ master: Envelope, _ pre: Envelope, offset: Double, usable use: [Bool]) -> [Section] {
        let m = master.values, p = pre.values
        let lag = Int((offset / hop).rounded())
        let width = Int(sectionSeconds / hop)
        var out: [Section] = []
        var start = 0
        while start < m.count {
            let end = min(m.count, start + width)
            defer { start += width }
            guard end - start >= width / 2 else { break }
            var a: [Double] = [], b: [Double] = []
            for i in start..<end where use[i] && i + lag >= 0 && i + lag < p.count {
                a.append(Double(m[i]))
                b.append(Double(p[i + lag]))
            }
            var r: Double?
            if a.count >= width / 2 {
                let n = Double(a.count)
                let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
                var sab = 0.0, saa = 0.0, sbb = 0.0
                for k in a.indices {
                    sab += (a[k] - ma) * (b[k] - mb)
                    saa += (a[k] - ma) * (a[k] - ma)
                    sbb += (b[k] - mb) * (b[k] - mb)
                }
                // A level stretch (standard deviation under 1 dB) says nothing about where it belongs.
                if saa / n >= 1, sbb / n >= 1 { r = sab / (saa * sbb).squareRoot() }
            }
            out.append(Section(start: Double(start) * hop, end: Double(end) * hop, correlation: r))
        }
        return out
    }

    /// The shift (in 10 ms hops) at which the spectral shapes correlate best, the correlation there, and the best
    /// correlation more than a second away from it. Every hop of the master takes part: a fade of its own keeps the
    /// music's shape, and master music that meets silence or lies outside the pre-master file counts against a shift.
    /// How many places the spectral shape proposes, each more than a second from the others.
    static let candidates = 8

    static func coarseMatch(_ master: Envelope, _ pre: Envelope) -> (lag: Int?, best: Double, runnerUp: Double, second: Int?) {
        let ms = master.shape, ps = pre.shape
        guard !ms.isEmpty, !ps.isEmpty else { return loudnessMatch(master, pre) }
        let b = bandCount
        let nm = master.values.count, np = pre.values.count
        guard nm >= 50, np >= 50 else { return (nil, 0, 0, nil) }
        let maxLag = Int(maxShift / hop)
        let minOverlap = max(50, nm / 2)
        let me = master.shapeEnergy, pe = pre.shapeEnergy
        func norm(_ lag: Int) -> Double? {
            let i0 = max(0, -lag), i1 = min(nm, np - lag)
            guard i1 - i0 >= minOverlap else { return nil }
            let em = me[nm], ep = pe[i1 + lag] - pe[i0 + lag]
            guard em > 1e-9, ep > 1e-9 else { return nil }
            return (em * ep).squareRoot()
        }
        // Every shift at once (a scale that does not matter for ranking), then the best few, exactly.
        let dots = crossCorrelation(ms, ps, bands: b, masterCount: nm, preCount: np)
        var scores: [(lag: Int, r: Double)] = []
        scores.reserveCapacity(2 * maxLag + 1)
        me.withUnsafeBufferPointer { me in
            pe.withUnsafeBufferPointer { pe in
                for lag in max(-maxLag, -nm + 1)...min(maxLag, np - 1) {
                    let i0 = max(0, -lag), i1 = min(nm, np - lag)
                    guard i1 - i0 >= minOverlap else { continue }
                    let em = me[nm], ep = pe[i1 + lag] - pe[i0 + lag]
                    guard em > 1e-9, ep > 1e-9, let d = dots(lag) else { continue }
                    scores.append((lag, d / (em * ep).squareRoot()))
                }
            }
        }
        // The peaks, highest first, each more than a second from a higher one.
        var peaks: [(lag: Int, r: Double)] = []
        for k in scores.indices where (k == 0 || scores[k - 1].r <= scores[k].r) && (k == scores.count - 1 || scores[k + 1].r < scores[k].r) {
            peaks.append(scores[k])
        }
        var places: [Int] = []
        let away = Int(1.0 / hop)
        for s in peaks.sorted(by: { $0.r > $1.r }) where places.count < candidates {
            if places.allSatisfy({ abs($0 - s.lag) > away }) { places.append(s.lag) }
        }
        // At each place: the shapes, exactly, and the loudness where both have music and the master is not fading.
        // A place whose shapes could not lift it past the second best even with the loudness agreeing fully is
        // not judged further: it changes neither the best nor the runner-up.
        var judged: [(lag: Int, r: Double)] = []
        ms.withUnsafeBufferPointer { mb in
            ps.withUnsafeBufferPointer { pb in
                for lag in places {
                    guard let n = norm(lag) else { continue }
                    let i0 = max(0, -lag), i1 = min(nm, np - lag)
                    var dot: Float = 0
                    vDSP_dotpr(mb.baseAddress! + i0 * b, 1, pb.baseAddress! + (i0 + lag) * b, 1, &dot, vDSP_Length((i1 - i0) * b))
                    let s = Double(dot) / n
                    let second = judged.count < 2 ? -Double.infinity : judged.map(\.r).sorted(by: >)[1]
                    guard (s + 1) / 2 > second else { continue }
                    judged.append((lag, (s + loudness(master, pre, lag: lag)) / 2))
                }
            }
        }
        guard let top = judged.max(by: { $0.r < $1.r }) else { return (nil, 0, 0, nil) }
        let second = judged.filter { $0.lag != top.lag }.max(by: { $0.r < $1.r })
        return (top.lag, top.r, second?.r ?? 0, second?.lag)
    }

    /// What one second of music against silence costs the loudness correlation at a shift.
    static let edgeCost = 0.2

    /// The loudness at a shift (hops), over the master hops outside its own fades: the correlation where both files
    /// have music (not `shapeBelow` under their loud level), less `edgeCost` for every second where one has music
    /// (not `quietBelow` under) and the other is silent (under `shapeBelow`, or before or after the pre-master
    /// file): music meeting silence puts the edge of the music in the wrong place. -1 when too little is left.
    static func loudness(_ master: Envelope, _ pre: Envelope, lag: Int) -> Double {
        let m = master.values, p = pre.values
        let fades = usable(master, pre, offset: Double(lag) * hop)
        let lm = master.loud - shapeBelow, lp = pre.loud - shapeBelow
        let mm = master.loud - quietBelow, pm = pre.loud - quietBelow
        var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0, n = 0.0, clash = 0
        for i in fades.head..<max(fades.head, m.count - fades.tail) {
            let j = i + lag
            guard j >= 0, j < p.count else {
                if m[i] >= mm { clash += 1 }
                continue
            }
            guard m[i] >= lm, p[j] >= lp else {
                if (m[i] >= mm && p[j] < lp) || (p[j] >= pm && m[i] < lm) { clash += 1 }
                continue
            }
            let x = Double(m[i]), y = Double(p[j])
            sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y; n += 1
        }
        guard n >= Double(max(50, m.count / 4)) else { return -1 }
        let vx = sxx - sx * sx / n, vy = syy - sy * sy / n
        let r = vx > 1e-9 && vy > 1e-9 ? (sxy - sx * sy / n) / (vx * vy).squareRoot() : 0
        return max(-1, r - edgeCost * Double(clash) * hop)
    }

    /// Σ over hops and bands of master[i] · pre[i + lag], for every lag at once (FFT); nil outside the overlap.
    static func crossCorrelation(_ a: [Float], _ b: [Float], bands: Int, masterCount nm: Int, preCount np: Int) -> (Int) -> Double? {
        var size = 1
        while size < nm + np { size *= 2 }
        let log2n = vDSP_Length(size.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return { _ in nil } }
        defer { vDSP_destroy_fftsetup(setup) }
        let half = size / 2
        var sumRe = [Float](repeating: 0, count: half), sumIm = [Float](repeating: 0, count: half)
        var aRe = [Float](repeating: 0, count: half), aIm = [Float](repeating: 0, count: half)
        var bRe = [Float](repeating: 0, count: half), bIm = [Float](repeating: 0, count: half)
        var line = [Float](repeating: 0, count: size)
        func forward(_ src: [Float], count: Int, band: Int, _ re: inout [Float], _ im: inout [Float]) {
            vDSP_vclr(&line, 1, vDSP_Length(size))
            var zero: Float = 0
            src.withUnsafeBufferPointer { s in
                line.withUnsafeMutableBufferPointer { l in
                    vDSP_vsadd(s.baseAddress! + band, vDSP_Stride(bands), &zero, l.baseAddress!, 1, vDSP_Length(count))
                }
            }
            re.withUnsafeMutableBufferPointer { rb in
                im.withUnsafeMutableBufferPointer { ib in
                    var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                    line.withUnsafeBufferPointer { l in
                        l.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
        }
        for k in 0..<bands {
            forward(a, count: nm, band: k, &aRe, &aIm)
            forward(b, count: np, band: k, &bRe, &bIm)
            // conj(A) · B added up; element 0 holds the two real bins (DC, Nyquist) in its two halves.
            let dc = sumRe[0] + aRe[0] * bRe[0], ny = sumIm[0] + aIm[0] * bIm[0]
            aRe.withUnsafeMutableBufferPointer { ar in aIm.withUnsafeMutableBufferPointer { ai in
                bRe.withUnsafeMutableBufferPointer { br in bIm.withUnsafeMutableBufferPointer { bi in
                    sumRe.withUnsafeMutableBufferPointer { sr in sumIm.withUnsafeMutableBufferPointer { si in
                        var a = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
                        var b = DSPSplitComplex(realp: br.baseAddress!, imagp: bi.baseAddress!)
                        var s = DSPSplitComplex(realp: sr.baseAddress!, imagp: si.baseAddress!)
                        vDSP_zvcma(&a, 1, &b, 1, &s, 1, &s, 1, vDSP_Length(half))
                    } }
                } }
            } }
            sumRe[0] = dc
            sumIm[0] = ny
        }
        sumRe.withUnsafeMutableBufferPointer { rb in
            sumIm.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                line.withUnsafeMutableBufferPointer { l in
                    l.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half)) }
                }
            }
        }
        let c = line
        return { lag in
            guard lag > -nm, lag < np else { return nil }
            return Double(c[(lag + size) % size])
        }
    }

    /// The coarse match on the loudness envelopes alone, for envelopes without bands.
    static func loudnessMatch(_ master: Envelope, _ pre: Envelope) -> (lag: Int?, best: Double, runnerUp: Double, second: Int?) {
        let m = master.values, p = pre.values
        let nm = m.count, np = p.count
        guard nm >= 50, np >= 50 else { return (nil, 0, 0, nil) }
        let maxLag = Int(maxShift / hop)
        let minOverlap = max(50, nm / 2)
        var pSum = [Double](repeating: 0, count: np + 1), pSq = [Double](repeating: 0, count: np + 1)
        var mSum = [Double](repeating: 0, count: nm + 1), mSq = [Double](repeating: 0, count: nm + 1)
        for i in 0..<np { pSum[i + 1] = pSum[i] + Double(p[i]); pSq[i + 1] = pSq[i] + Double(p[i]) * Double(p[i]) }
        for i in 0..<nm { mSum[i + 1] = mSum[i] + Double(m[i]); mSq[i + 1] = mSq[i] + Double(m[i]) * Double(m[i]) }
        var scores: [(Int, Double)] = []
        m.withUnsafeBufferPointer { mb in
            p.withUnsafeBufferPointer { pb in
                for lag in -maxLag...maxLag {
                    // Master hop i meets pre-master hop i + lag.
                    let i0 = max(0, -lag), i1 = min(nm, np - lag)
                    let n = i1 - i0
                    guard n >= minOverlap else { continue }
                    var dot: Float = 0
                    vDSP_dotpr(mb.baseAddress! + i0, 1, pb.baseAddress! + i0 + lag, 1, &dot, vDSP_Length(n))
                    let N = Double(n)
                    let sm = mSum[i1] - mSum[i0], sp = pSum[i1 + lag] - pSum[i0 + lag]
                    let vm = (mSq[i1] - mSq[i0]) - sm * sm / N
                    let vp = (pSq[i1 + lag] - pSq[i0 + lag]) - sp * sp / N
                    guard vm > 1e-9, vp > 1e-9 else { continue }
                    let r = (Double(dot) - sm * sp / N) / (vm * vp).squareRoot()
                    scores.append((lag, r))
                }
            }
        }
        guard let top = scores.max(by: { $0.1 < $1.1 }) else { return (nil, 0, 0, nil) }
        let away = Int(1.0 / hop)
        let second = scores.filter { abs($0.0 - top.0) > away }.max(by: { $0.1 < $1.1 })
        return (top.0, top.1, second?.1 ?? 0, second?.0)
    }

    /// Refines `coarse` (seconds) to a fraction of a millisecond on a few busy passages of the master.
    static func fineOffset(_ master: Envelope, _ pre: Envelope, around coarse: Double, isCancelled: () -> Bool) throws -> Double? {
        let seg = segmentSeconds, search = fineSearch
        // Busy passages: where the coarse envelope moves most, inside both files and outside the master's own fades.
        let m = master.values
        let width = Int(seg / hop)
        guard m.count > width else { return nil }
        var candidates: [(Double, Double)] = []
        let fades = usable(master, pre, offset: coarse)
        let part = fades.head..<max(fades.head, m.count - fades.tail)
        var start = part.lowerBound
        while start + width <= part.upperBound {
            let t0 = Double(start) * hop
            if t0 + coarse - search >= 0, t0 + seg + coarse + search <= pre.seconds {
                var diff = 0.0
                for i in (start + 1)..<(start + width) { diff += Double(abs(m[i] - m[i - 1])) }
                candidates.append((t0, diff))
            }
            start += width / 2
        }
        var chosen: [Double] = []
        for c in candidates.sorted(by: { $0.1 > $1.1 }) where chosen.count < 4 {
            if chosen.allSatisfy({ abs($0 - c.0) >= seg }) { chosen.append(c.0) }
        }
        guard !chosen.isEmpty else { return nil }
        let lags = Int((search / fineStep).rounded())
        let points = Int((seg / fineStep).rounded())
        var total = [Double](repeating: 0, count: 2 * lags + 1)
        for t0 in chosen {
            if isCancelled() { throw CancellationError() }
            let em = try fineEnvelope(master.url, from: t0, count: points)
            let ep = try fineEnvelope(pre.url, from: t0 + coarse - Double(lags) * fineStep, count: points + 2 * lags)
            let r = correlations(em, ep, lags: 2 * lags + 1)
            for i in r.indices { total[i] += r[i] }
        }
        guard let bestIndex = total.indices.max(by: { total[$0] < total[$1] }) else { return nil }
        var delta = 0.0
        if bestIndex > 0, bestIndex < total.count - 1 {
            let a = total[bestIndex - 1], b = total[bestIndex], c = total[bestIndex + 1]
            let d = a - 2 * b + c
            if d < 0 { delta = 0.5 * (a - c) / d }
        }
        return coarse + (Double(bestIndex - lags) + delta) * fineStep
    }

    /// Pearson correlation of `a` with each `a.count`-long window of `b`, window `k` starting at `b[k]`.
    public static func correlations(_ a: [Float], _ b: [Float], lags: Int) -> [Double] {
        let n = a.count
        let meanA = a.reduce(0, +) / Float(n)
        let ca = a.map { $0 - meanA }
        var va: Float = 0
        vDSP_svesq(ca, 1, &va, vDSP_Length(n))
        var bSum = [Double](repeating: 0, count: b.count + 1), bSq = [Double](repeating: 0, count: b.count + 1)
        for i in b.indices { bSum[i + 1] = bSum[i] + Double(b[i]); bSq[i + 1] = bSq[i] + Double(b[i]) * Double(b[i]) }
        var out = [Double](repeating: 0, count: lags)
        ca.withUnsafeBufferPointer { cb in
            b.withUnsafeBufferPointer { bb in
                for k in 0..<lags where k + n <= b.count {
                    var dot: Float = 0
                    vDSP_dotpr(cb.baseAddress!, 1, bb.baseAddress! + k, 1, &dot, vDSP_Length(n))
                    let s = bSum[k + n] - bSum[k]
                    let vb = (bSq[k + n] - bSq[k]) - s * s / Double(n)
                    guard vb > 1e-12, va > 0 else { continue }
                    out[k] = Double(dot) / (Double(va) * vb).squareRoot()
                }
            }
        }
        return out
    }

    /// Mean absolute level of the mono sum over ±`fineWindow` around `count` points `fineStep` apart from `start`
    /// seconds. Points outside the file read 0.
    static func fineEnvelope(_ url: URL, from start: Double, count: Int) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = file.processingFormat.sampleRate
        let channels = Int(file.processingFormat.channelCount)
        let first = Int64(((start - fineWindow) * rate).rounded(.down)) - 1
        let last = Int64(((start + Double(count) * fineStep + fineWindow) * rate).rounded(.up)) + 1
        let lo = max(0, first), hi = min(file.length, last)
        var prefix = [Double](repeating: 0, count: Int(max(0, last - first)) + 1)
        if hi > lo {
            file.framePosition = lo
            let n = AVAudioFrameCount(hi - lo)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n) else { return [] }
            try file.read(into: buffer, frameCount: n)
            if let data = buffer.floatChannelData {
                let skip = Int(lo - first)
                for i in 0..<Int(buffer.frameLength) {
                    var s: Float = 0
                    for c in 0..<channels { s += data[c][i] }
                    prefix[skip + i + 1] = Double(abs(s) / Float(channels))
                }
            }
        }
        for i in 1..<prefix.count { prefix[i] += prefix[i - 1] }
        var out = [Float](repeating: 0, count: count)
        for k in 0..<count {
            let t = start + Double(k) * fineStep
            let a = Int(((t - fineWindow) * rate).rounded()) - Int(first)
            let b = Int(((t + fineWindow) * rate).rounded()) - Int(first)
            let ca = min(max(a, 0), prefix.count - 1), cb = min(max(b, ca), prefix.count - 1)
            out[k] = Float((prefix[cb] - prefix[ca]) / Double(max(cb - ca, 1)))
        }
        return out
    }
}
