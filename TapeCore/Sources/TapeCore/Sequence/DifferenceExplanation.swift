import Foundation

/// What a span of "differs from the master" looks like, read from the same envelopes the check uses (per 10 ms the
/// loudness and the octave band levels of both files, through the offset): per band how the master stands to the
/// version inside the span against how it stands over the rest of the track, and a guess at what it is.
public struct DifferenceExplanation: Equatable, Sendable {
    public enum Guess: String, Sendable {
        case silent, length, differentMusic, processing, level, cannotTell
    }

    /// The lower edge of each octave band, for labels.
    public static let bandNames = ["50", "100", "200", "400", "800", "1.6k", "3.2k", "6.4k"]

    public var span: ClosedRange<Double>
    /// Per octave band, dB: the master against the version inside the span, less the same over the rest of the
    /// track. Negative: the master is lower here than it usually is against the version. Nil where too little is
    /// known.
    public var bands: [Double?]
    /// The same for the loudness.
    public var loudness: Double?
    /// How well the events line up (the band levels' fast movements, correlated): inside the span, and the median
    /// over 5 s stretches of the rest.
    public var eventsInside: Double?
    public var eventsRest: Double?
    /// One file silent in the span: whether it is the master, and from when (master seconds).
    public var silentMaster: Bool?
    public var silentFrom: Double?
    public var guess: Guess
    public var sentence: String
    /// dB that bring the version to the master's loudness over the whole track: for the picture only.
    public var versionGain: Double

    // The thresholds. See docs/report.md (0.17.0) for how they were chosen.

    /// A file counts as silent at a hop this far under its loud level (dB), as in the check.
    public static let silentBelow: Float = PremasterAlignment.quietBelow
    /// ... over at least this share of the span, while the other file has music there.
    public static let silentShare = 0.5
    /// The span runs to the end of a file when it ends within this many seconds of it.
    public static let endMargin = 1.0
    /// The events inside the span line up less than this share of how they line up in the rest: different music.
    public static let eventAgreement = 0.6
    /// A band departs from the others by at least this much (dB): processing.
    public static let bandDeparture = 3.0
    /// The loudness departs by at least this much (dB): a level move.
    public static let levelDeparture = 2.0
    /// Fast movements: each band level less its mean over ±250 ms.
    static let eventWindow = 25
    /// A band this far under the hop's mean band level (dB) is too empty to compare.
    static let bandFloor: Float = -30

    /// `spans` are all spans of the finding, left out of "the rest"; `span` is the one explained. `version` names the
    /// version in the sentence ("pre-master", "clean").
    public static func explain(_ master: PremasterAlignment.Envelope, _ version: PremasterAlignment.Envelope, offset: Double,
                               span: ClosedRange<Double>, spans: [ClosedRange<Double>], toEnd: Bool, version word: String) -> DifferenceExplanation {
        let hop = PremasterAlignment.hop
        let b = PremasterAlignment.bandCount
        let m = master.values, p = version.values
        let lag = Int((offset / hop).rounded())
        let use = PremasterAlignment.usable(master, version, offset: offset).use
        let mq = master.loud - silentBelow, pq = version.loud - silentBelow
        let hasBands = master.bands.count == m.count * b && version.bands.count == p.count * b
            && master.bandMeans.count == m.count && version.bandMeans.count == p.count
        func inside(_ i: Int) -> Bool { span.contains(Double(i) * hop) }
        func inAnySpan(_ i: Int) -> Bool { spans.contains { $0.contains(Double(i) * hop) } || inside(i) }
        func j(_ i: Int) -> Int? { let k = i + lag; return k >= 0 && k < p.count ? k : nil }
        func bothSound(_ i: Int) -> Bool { guard let k = j(i) else { return false }; return m[i] >= mq && p[k] >= pq }
        let first = max(0, Int((span.lowerBound / hop).rounded(.down))), last = min(m.count, Int((span.upperBound / hop).rounded(.up)))

        // The picture: the version's loudness over the whole track brought to the master's (energy means).
        func energyMean(_ v: [Float], _ q: Float) -> Double {
            let loud = v.filter { $0 >= q }
            guard !loud.isEmpty else { return 0 }
            return 10 * log10(loud.reduce(0.0) { $0 + pow(10, Double($1) / 10) } / Double(loud.count))
        }
        let gain = energyMean(m, mq) - energyMean(p, pq)

        // One file silent in the span while the other has music.
        var silentMaster: Bool?, silentFrom: Double?
        var mSilent = 0, pSilent = 0, both = 0
        var mFirst: Int?, pFirst: Int?
        for i in first..<max(first, last) {
            guard let k = j(i) else { continue }
            both += 1
            if m[i] < mq, p[k] >= pq { mSilent += 1; if mFirst == nil { mFirst = i } }
            if p[k] < pq, m[i] >= mq { pSilent += 1; if pFirst == nil { pFirst = i } }
        }
        if both > 0 {
            if Double(mSilent) >= silentShare * Double(both), mSilent >= pSilent { silentMaster = true; silentFrom = mFirst.map { Double($0) * hop } }
            else if Double(pSilent) >= silentShare * Double(both) { silentMaster = false; silentFrom = pFirst.map { Double($0) * hop } }
        }

        // Each band's absolute level, and its fast movement.
        func level(_ e: PremasterAlignment.Envelope, _ i: Int, _ k: Int) -> Float { e.bands[i * b + k] + e.bandMeans[i] }
        func movement(_ e: PremasterAlignment.Envelope, _ k: Int) -> [Float] {
            let n = e.values.count, w = eventWindow
            var prefix = [Double](repeating: 0, count: n + 1)
            for i in 0..<n { prefix[i + 1] = prefix[i] + Double(level(e, i, k)) }
            return (0..<n).map { i in
                let lo = max(0, i - w), hi = min(n, i + w + 1)
                return level(e, i, k) - Float((prefix[hi] - prefix[lo]) / Double(hi - lo))
            }
        }
        func bandUsable(_ i: Int, _ k: Int) -> Bool {
            guard let jj = j(i) else { return false }
            return master.bands[i * b + k] > bandFloor && version.bands[jj * b + k] > bandFloor
        }

        var bands = [Double?](repeating: nil, count: b)
        var loudness: Double?
        var eventsInside: Double?, eventsRest: Double?
        if hasBands {
            let mm = (0..<b).map { movement(master, $0) }, pm = (0..<b).map { movement(version, $0) }
            /// The mean over bands of how the fast movements correlate on hops `range`.
            func events(_ range: Range<Int>, _ take: (Int) -> Bool) -> Double? {
                var rs: [Double] = []
                for k in 0..<b {
                    var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0, n = 0.0
                    for i in range where take(i) && bothSound(i) && bandUsable(i, k) {
                        let x = Double(mm[k][i]), y = Double(pm[k][i + lag])
                        sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y; n += 1
                    }
                    guard n >= 50 else { continue }
                    let vx = sxx / n - (sx / n) * (sx / n), vy = syy / n - (sy / n) * (sy / n)
                    guard vx >= 0.5, vy >= 0.5 else { continue }
                    rs.append((sxy / n - sx * sy / (n * n)) / (vx * vy).squareRoot())
                }
                return rs.isEmpty ? nil : rs.reduce(0, +) / Double(rs.count)
            }
            eventsInside = events(first..<max(first, last)) { use[$0] || toEnd }
            let width = Int(PremasterAlignment.sectionSeconds / hop)
            var rest: [Double] = []
            var start = 0
            while start + width / 2 <= m.count {
                if let r = events(start..<min(m.count, start + width), { use[$0] && !inAnySpan($0) }) { rest.append(r) }
                start += width
            }
            rest.sort()
            eventsRest = rest.isEmpty ? nil : rest[rest.count / 2]

            func median(_ v: [Float]) -> Double? {
                guard !v.isEmpty else { return nil }
                let s = v.sorted()
                return Double(s[s.count / 2])
            }
            for k in 0..<b {
                var inDiff: [Float] = [], restDiff: [Float] = []
                for i in 0..<m.count where bothSound(i) && bandUsable(i, k) {
                    let d = level(master, i, k) - level(version, i + lag, k)
                    if inside(i) { if use[i] || toEnd { inDiff.append(d) } } else if use[i], !inAnySpan(i) { restDiff.append(d) }
                }
                if inDiff.count >= 50, restDiff.count >= 200, let a = median(inDiff), let r = median(restDiff) { bands[k] = a - r }
            }
            var inL: [Float] = [], restL: [Float] = []
            for i in 0..<m.count where bothSound(i) {
                let d = m[i] - p[i + lag]
                if inside(i) { if use[i] || toEnd { inL.append(d) } } else if use[i], !inAnySpan(i) { restL.append(d) }
            }
            if inL.count >= 50, restL.count >= 200, let a = median(inL), let r = median(restL) { loudness = a - r }
        }

        // The guess, in this order.
        func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
        let versionEnd = Double(version.frameCount) / max(version.sampleRate, 1) - offset
        let known = bands.compactMap { $0 }
        let middle = known.isEmpty ? 0 : known.sorted()[known.count / 2]
        let departures = bands.map { $0.map { $0 - middle } }
        let guess: Guess
        var sentence: String
        if let silentMaster {
            guess = .silent
            let who = silentMaster ? "the master" : "the \(word)"
            sentence = "Looks like one file has nothing here: \(who) is silent" + (silentFrom.map { " from \(clock($0))." } ?? " here.")
        } else if toEnd || span.upperBound >= master.seconds - endMargin || span.upperBound >= versionEnd - endMargin {
            guess = .length
            sentence = "Looks like a different length: probably another edit."
        } else if let inside = eventsInside, let rest = eventsRest, inside < rest * eventAgreement {
            guess = .differentMusic
            sentence = "Looks like different music: another revision or another edit."
        } else if eventsInside != nil, departures.contains(where: { abs($0 ?? 0) >= bandDeparture }) {
            guess = .processing
            let groups: [(String, Range<Int>)] = [("low end", 0..<2), ("low mids", 2..<4), ("mids", 4..<6), ("high end", 6..<8)]
            let parts = groups.compactMap { name, range -> String? in
                let d = range.compactMap { departures[$0] }.max { abs($0) < abs($1) } ?? 0
                return abs(d) >= bandDeparture ? "\(d < 0 ? "less" : "more") \(name)" : nil
            }
            sentence = "Looks like processing: the master has \(parts.joined(separator: " and ")) here than in the rest of the track. Same take."
        } else if eventsInside != nil, let l = loudness, abs(l) >= levelDeparture {
            guess = .level
            sentence = String(format: "Looks like a level move: the master is %.0f dB %@ here. Same take.", abs(l), l < 0 ? "quieter" : "louder")
        } else {
            guess = .cannotTell
            sentence = "Cannot tell. Listen."
        }
        return DifferenceExplanation(span: span, bands: bands, loudness: loudness, eventsInside: eventsInside, eventsRest: eventsRest,
                                     silentMaster: silentMaster, silentFrom: silentFrom, guess: guess, sentence: sentence, versionGain: gain)
    }
}
