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
        return SequenceTake(entry: entry, version: .premaster, file: premaster, span: span, range: range, fadeIn: fadeIn, fadeOut: fadeOut)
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
        guard version == .premaster else { return [] }
        let rate = max(file.sampleRate, 1)
        let (fi, fo) = fadeLengths
        var out: [String] = []
        if missingAtStart > 0 {
            var text = String(format: "Pre-master starts %.2f s after the trim start", Double(missingAtStart) / rate)
            if fi > 0 { text += missingAtStart >= fi ? ", fade in not applied" : ", fade in only partly applied" }
            out.append(text)
        }
        if missingAtEnd > 0 {
            var text = String(format: "Pre-master ends %.2f s before the trim end", Double(missingAtEnd) / rate)
            if fo > 0 { text += missingAtEnd >= fo ? ", fade out not applied" : ", fade out only partly applied" }
            out.append(text)
        }
        return out
    }
}

/// Finds where a master's first sample sits in its pre-master.
///
/// The master is a limited, processed copy, so samples are not compared: first the loudness envelopes (10 ms) of both
/// files are correlated over every shift for a coarse position, then a fine envelope (2 ms windows on a 0.1 ms grid)
/// of a few busy passages is correlated in a ±30 ms window around it. Constant shift only; nothing is resampled.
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
        /// 0 to 1: the envelope correlation, lowered when another shift fits almost as well.
        public var confidence: Double
        /// Envelope correlation at the best shift, and the best one more than a second away.
        public var correlation: Double
        public var runnerUp: Double
        public var isClear: Bool { confidence >= PremasterAlignment.clearConfidence }
    }

    /// A file's 10 ms loudness envelope, dB, floored 60 dB under its loudest hop. Computed once per file.
    public struct Envelope: Sendable {
        public let url: URL
        public let sampleRate: Double
        public let frameCount: Int64
        public let values: [Float]
        public var seconds: Double { Double(frameCount) / max(sampleRate, 1) }
    }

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
        }
        if count > 0 { close() }
        let top = values.max() ?? 0
        let floor = top - 60
        for i in values.indices where values[i] < floor { values[i] = floor }
        return Envelope(url: url, sampleRate: rate, frameCount: file.length, values: values)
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
        return Match(offset: offset, confidence: confidence, correlation: coarse.best, runnerUp: coarse.runnerUp)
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
    public static func sections(_ master: Envelope, _ pre: Envelope, offset: Double) -> [Section] {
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
            for i in start..<end where i + lag >= 0 && i + lag < p.count {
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

    /// The shift (in 10 ms hops) at which the envelopes correlate best, the correlation there, and the best
    /// correlation more than a second away from it.
    static func coarseMatch(_ master: Envelope, _ pre: Envelope) -> (lag: Int?, best: Double, runnerUp: Double) {
        let m = master.values, p = pre.values
        let nm = m.count, np = p.count
        guard nm >= 50, np >= 50 else { return (nil, 0, 0) }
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
        guard let top = scores.max(by: { $0.1 < $1.1 }) else { return (nil, 0, 0) }
        let away = Int(1.0 / hop)
        let runnerUp = scores.filter { abs($0.0 - top.0) > away }.map(\.1).max() ?? 0
        return (top.0, top.1, runnerUp)
    }

    /// Refines `coarse` (seconds) to a fraction of a millisecond on a few busy passages of the master.
    static func fineOffset(_ master: Envelope, _ pre: Envelope, around coarse: Double, isCancelled: () -> Bool) throws -> Double? {
        let seg = segmentSeconds, search = fineSearch
        // Busy passages: where the coarse envelope moves most, inside both files.
        let m = master.values
        let width = Int(seg / hop)
        guard m.count > width else { return nil }
        var candidates: [(Double, Double)] = []
        var start = 0
        while start + width <= m.count {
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
