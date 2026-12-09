import AVFoundation
import Foundation

/// A track's played part read from its file at the file's own rate and depth, the fades applied in double precision.
/// Measurements and the pre-master export both read through it, so what is measured is what is written.
///
/// Integer files are read as 32 bit integers and handed on as `value / 2^31`, which a double holds exactly: a sample
/// no fade touches comes back out of `PremasterWriter` as the very value it was in the source.
public struct SequenceTrackReader: Sendable {
    public static let blockFrames = 1 << 16

    public let take: SequenceTake
    public var entry: SequenceEntry { take.entry }
    /// The file as it is now (a new bounce of a changed file).
    public var file: SequenceFile { take.file }
    public let url: URL
    /// The played part, frames of the file.
    public var range: SampleRange { take.range }

    public init(entry: SequenceEntry, file: SequenceFile, url: URL? = nil) {
        self.init(take: .master(entry, file: file), url: url)
    }

    public init(take: SequenceTake, url: URL? = nil) {
        self.take = take
        self.url = url ?? take.file.resolvedURL()
    }

    public var length: Int64 { range.length }

    /// Whether the file holds integer samples (PCM, FLAC, ALAC); float and lossy files are read as float.
    public var isInteger: Bool { file.bitDepth > 0 && file.bitDepth <= 32 && !file.isFloat }

    /// Fade lengths as playback uses them: scaled down together when they exceed the row's range.
    public var fadeLengths: (Int64, Int64) { take.fadeLengths }

    /// Gain of played frame `i` (0 at the first played frame): the fades with the playback renderer's timing, placed
    /// from the ends of the row's range, so a range the file does not fully hold keeps its fades where they were.
    public func gain(at i: Int64) -> Double {
        let (fi, fo) = fadeLengths
        let p = i + take.missingAtStart, total = take.span.length
        var g = 1.0
        if fi > 0, p < fi { g *= FadeCurves.exactValue(take.fadeIn, at: Double(max(p, 0)) / Double(fi)) }
        if fo > 0, p >= total - fo { g *= FadeCurves.exactValue(take.fadeOut, at: Double(total - p) / Double(fo)) }
        return g
    }

    /// Calls `body` with consecutive blocks of the played part: planar channels, `count` frames, the block's first
    /// played frame. Throws `CancellationError` when `isCancelled` turns true.
    public func read(isCancelled: () -> Bool = { false },
                     _ body: (_ channels: [[Double]], _ count: Int, _ offset: Int64) throws -> Void) throws {
        let audio: AVAudioFile
        do {
            audio = try AVAudioFile(forReading: url, commonFormat: isInteger ? .pcmFormatInt32 : .pcmFormatFloat32,
                                    interleaved: false)
        } catch {
            throw TapeError.unreadable(url, error.localizedDescription)
        }
        let channels = Int(audio.processingFormat.channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat,
                                            frameCapacity: AVAudioFrameCount(Self.blockFrames)) else { return }
        var out = [[Double]](repeating: [Double](repeating: 0, count: Self.blockFrames), count: channels)
        let (fi, fo) = fadeLengths
        let scale = 1.0 / 2_147_483_648.0
        audio.framePosition = range.start
        var offset: Int64 = 0
        while offset < length {
            if isCancelled() { throw CancellationError() }
            let want = AVAudioFrameCount(min(Int64(Self.blockFrames), length - offset))
            try audio.read(into: buffer, frameCount: want)
            let n = Int(buffer.frameLength)
            guard n > 0 else { break }
            for c in 0..<channels {
                if isInteger, let data = buffer.int32ChannelData?[c] {
                    for i in 0..<n { out[c][i] = Double(data[i]) * scale }
                } else if let data = buffer.floatChannelData?[c] {
                    for i in 0..<n { out[c][i] = Double(data[i]) }
                }
            }
            let p = offset + take.missingAtStart, total = take.span.length
            let touched = (fi > 0 && p < fi) || (fo > 0 && p + Int64(n) > total - fo)
            if touched {
                for i in 0..<n {
                    let g = gain(at: offset + Int64(i))
                    if g != 1 { for c in 0..<channels { out[c][i] *= g } }
                }
            }
            try body(out, n, offset)
            offset += Int64(n)
        }
        if offset < length { throw TapeError.unreadable(url, "The file ends before the trim does.") }
    }
}

/// What the list shows and the checks look at, measured on a track's trimmed and faded result at its own rate.
public struct SequenceMeasurement: Codable, Equatable, Sendable {
    public var samplePeakDB: Double
    public var truePeakDB: Double
    public var integratedLUFS: Double
    /// Played length, frames of the file.
    public var frames: Int64
    public var sampleRate: Double
    public var bitDepth: Int
    public var channels: Int
    public var isFloat: Bool
    /// Places where three or more samples in a row sit at full scale.
    public var clipRuns: Int
    /// The first and last played sample, largest over the channels, dBFS.
    public var firstSampleDB: Double
    public var lastSampleDB: Double
    /// Peak of the last 10 ms before the end, dBFS.
    public var tailPeakDB: Double

    public var seconds: Double { Double(frames) / max(sampleRate, 1) }

    /// Raised when a measurement changes meaning, so kept ones are measured again.
    public static let version = 2

    static func dB(_ v: Double) -> Double { v > 0 ? 20 * log10(v) : -.infinity }

    /// Reads and measures the track. Runs for seconds on long files; call it off the main thread.
    public static func measure(_ reader: SequenceTrackReader, isCancelled: () -> Bool = { false }) throws -> SequenceMeasurement {
        let file = reader.file
        let n = Int(reader.length)
        var floats = [[Float]](repeating: [Float](repeating: 0, count: n), count: max(file.channelCount, 1))
        var peak = 0.0, first = 0.0, last = 0.0, tail = 0.0
        let tailStart = max(0, reader.length - Int64(0.01 * file.sampleRate))
        let full = fullScale(file)
        // A place where any channel sits at full scale for three or more frames in a row counts once.
        var run = 0
        var clipRuns = 0
        var atFull = [Bool](repeating: false, count: Int(SequenceTrackReader.blockFrames))
        try reader.read(isCancelled: isCancelled) { channels, count, offset in
            for i in 0..<count { atFull[i] = false }
            for c in channels.indices where c < floats.count {
                let src = channels[c]
                for i in 0..<count {
                    let v = src[i], a = abs(v)
                    floats[c][Int(offset) + i] = Float(v)
                    if a > peak { peak = a }
                    let frame = offset + Int64(i)
                    if frame == 0 { first = max(first, a) }
                    if frame == reader.length - 1 { last = max(last, a) }
                    if frame >= tailStart, a > tail { tail = a }
                    if a >= full { atFull[i] = true }
                }
            }
            for i in 0..<count {
                if atFull[i] {
                    run += 1
                    if run == 3 { clipRuns += 1 }
                } else {
                    run = 0
                }
            }
        }
        let buffer = AudioBuffer(channels: floats, sampleRate: file.sampleRate)
        return SequenceMeasurement(samplePeakDB: dB(peak), truePeakDB: Loudness.truePeakDB(buffer),
                                   integratedLUFS: Loudness.integrated(buffer), frames: reader.length,
                                   sampleRate: file.sampleRate, bitDepth: file.bitDepth, channels: file.channelCount,
                                   isFloat: file.isFloat, clipRuns: clipRuns, firstSampleDB: dB(first),
                                   lastSampleDB: dB(last), tailPeakDB: dB(tail))
    }

    /// The largest value a sample of this file can hold: (2^(b-1) - 1) / 2^(b-1) for integers, 1 for float.
    static func fullScale(_ file: SequenceFile) -> Double {
        guard file.bitDepth > 0, file.bitDepth <= 32, !file.isFloat else { return 1 }
        let half = pow(2, Double(file.bitDepth - 1))
        return (half - 1) / half
    }
}

/// What the measurements depend on: the file version, the played part and the fades. A new key measures again.
public struct SequenceMeasurementKey: Codable, Hashable, Sendable {
    public var version: UUID
    public var start: Int64
    public var end: Int64
    public var fadeIn: Fade
    public var fadeOut: Fade
    /// The row's range when the file does not hold all of it (a pre-master that starts late or ends early).
    public var spanStart: Int64?
    public var spanEnd: Int64?

    public init(entry: SequenceEntry, file: SequenceFile) {
        self.init(take: .master(entry, file: file))
    }

    public init(take: SequenceTake) {
        version = take.file.versionID
        start = take.range.start
        end = take.range.end
        fadeIn = take.fadeIn
        fadeOut = take.fadeOut
        if take.span != take.range {
            spanStart = take.span.start
            spanEnd = take.span.end
        }
    }
}

/// Match Loudness, for listening only: louder tracks are turned down to the quietest; nothing is turned up.
public enum SequenceLoudnessMatch {
    /// Gain in dB per entry: 0 for the quietest and for tracks without a reading, negative for the others.
    public static func gains(_ readings: [(UUID, Double)]) -> [UUID: Double] {
        let finite = readings.filter { $0.1.isFinite }
        guard let quietest = finite.map(\.1).min() else { return [:] }
        return Dictionary(finite.map { ($0.0, min(0, quietest - $0.1)) }, uniquingKeysWith: { a, _ in a })
    }
}

/// Something the checks before export found. Only a missing file and a side whose tracks differ in format block.
public struct SequenceIssue: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case missingFile
        case clipping(runs: Int)
        case truePeakOver(db: Double)
        case abruptStart
        case abruptEnd
        case cutTail(db: Double)
        case endTrimPastEnd
        case mixedFormats(String)
        case sideOverTarget(side: String, seconds: Double, target: Double)
        case sideFormats(side: String, tracks: [String])
        case changedSinceListened
        /// The pre-master does not reach the row's trim start or end; what is missing stays out, nothing is padded.
        case coverage
    }

    public var id: String { "\(entryID?.uuidString ?? "-") \(text)" }
    public var entryID: UUID?
    public var kind: Kind
    public var text: String
    /// The text without the track's number and title, for its row.
    public var detail: String = ""
    /// Missing files block the export; a side with mixed formats blocks that side file only.
    public var blocks: Bool {
        switch kind {
        case .missingFile, .sideFormats: return true
        default: return false
        }
    }
}

public enum SequenceChecks {
    /// A first or last sample at least this loud without a fade reads as an abrupt start or end.
    public static let abruptDB = -40.0
    /// The end is cut when its last 10 ms still peak above this without a fade out.
    public static let tailDB = -60.0

    /// Everything the checks find, track by track in list order, then the sequence-wide ones. Never fixes anything.
    public static func run(_ sequence: TapeSequence, timeline: SequenceTimeline?,
                           file: (SequenceEntry) -> SequenceFile,
                           measurement: (SequenceEntry) -> SequenceMeasurement?,
                           missing: (SequenceEntry) -> Bool,
                           changed: (SequenceEntry) -> Bool,
                           coverage: (SequenceEntry) -> [String] = { _ in [] }) -> [SequenceIssue] {
        var out: [SequenceIssue] = []
        let numbers = sequence.numbers(bySide: true)
        for e in sequence.entries {
            let name = "\(numbers[e.id] ?? "") \(e.title)"
            func add(_ kind: SequenceIssue.Kind, _ text: String) { out.append(SequenceIssue(entryID: e.id, kind: kind, text: "\(name): \(text)", detail: text)) }
            if missing(e) {
                add(.missingFile, "file missing (\(e.file.path))")
                continue
            }
            if changed(e) { add(.changedSinceListened, "file changed since the sequence was last played") }
            for text in coverage(e) { add(.coverage, text) }
            let f = file(e)
            if e.endTrimPastEnd(of: f) { add(.endTrimPastEnd, "the end trim lies past the end of the new file") }
            guard let m = measurement(e) else { continue }
            if m.clipRuns > 0 { add(.clipping(runs: m.clipRuns), "clipping, \(m.clipRuns) place\(m.clipRuns == 1 ? "" : "s") with 3 or more samples at full scale") }
            if m.truePeakDB > 0 { add(.truePeakOver(db: m.truePeakDB), String(format: "true peak %+.1f dBTP", m.truePeakDB)) }
            if e.fadeIn.length == 0, m.firstSampleDB > abruptDB { add(.abruptStart, String(format: "abrupt start (%.0f dBFS, no fade in)", m.firstSampleDB)) }
            if e.fadeOut.length == 0, m.lastSampleDB > abruptDB { add(.abruptEnd, String(format: "abrupt end (%.0f dBFS, no fade out)", m.lastSampleDB)) }
            if e.fadeOut.length == 0, m.tailPeakDB > tailDB { add(.cutTail(db: m.tailPeakDB), String(format: "cut tail: still %.0f dBFS at the end, no fade out", m.tailPeakDB)) }
        }
        let present = sequence.entries.filter { !missing($0) }
        let formats = Set(present.map { formatText(file($0)) })
        if formats.count > 1 {
            out.append(SequenceIssue(entryID: nil, kind: .mixedFormats(formats.sorted().joined(separator: ", ")),
                                     text: "Different sample rates or bit depths: \(formats.sorted().joined(separator: ", "))"))
        }
        if let timeline, sequence.isSided {
            let target = sequence.sideTarget.seconds
            for side in timeline.sides(sequence) {
                let seconds = Double(side.length) / timeline.rate
                if seconds > target {
                    out.append(SequenceIssue(entryID: nil, kind: .sideOverTarget(side: side.letter, seconds: seconds, target: target),
                                             text: "Side \(side.letter) is \(clock(seconds)), over its target of \(clock(target))"))
                }
            }
        }
        for issue in sideFormatIssues(sequence, file: file, missing: missing) { out.append(issue) }
        return out
    }

    /// Sides whose tracks differ in rate, depth or channels: their side file cannot be written.
    public static func sideFormatIssues(_ sequence: TapeSequence, file: (SequenceEntry) -> SequenceFile,
                                        missing: (SequenceEntry) -> Bool) -> [SequenceIssue] {
        guard sequence.isSided else { return [] }
        var out: [SequenceIssue] = []
        let numbers = sequence.numbers(bySide: true)
        for side in sequence.sides {
            let entries = side.entryIDs.compactMap { sequence.entry($0) }.filter { !missing($0) }
            let groups = Dictionary(grouping: entries) { fullFormatText(file($0)) }
            guard groups.count > 1 else { continue }
            let tracks = entries.map { "\(numbers[$0.id] ?? "") \($0.title) (\(fullFormatText(file($0))))" }
            out.append(SequenceIssue(entryID: nil, kind: .sideFormats(side: side.letter, tracks: tracks),
                                     text: "Side \(side.letter) is not written: its tracks differ in format. " + tracks.joined(separator: "; ")))
        }
        return out
    }

    public static func formatText(_ f: SequenceFile) -> String {
        let khz = f.sampleRate / 1000
        let rate = khz == khz.rounded() ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)
        return "\(rate) \(depthText(f))"
    }

    /// The True Peak column: a plus sign above 0, as the warning line has.
    public static func truePeakText(_ db: Double) -> String {
        guard db.isFinite else { return "– dBTP" }
        return String(format: db > 0 ? "%+.1f dBTP" : "%.1f dBTP", db)
    }

    /// `text` cut in the middle to the longest that `fits`, so its start (the number) and its end (the version and
    /// the suffix) stay: "01-Band-A Very Lo…-premaster.wav". The end keeps the extra character of an odd split.
    public static func middleTruncated(_ text: String, fits: (String) -> Bool) -> String {
        if fits(text) { return text }
        let chars = Array(text)
        var low = 0, high = chars.count, best = "…"
        while low <= high {
            let keep = (low + high) / 2
            let tail = (keep + 1) / 2, head = keep - tail
            let candidate = String(chars.prefix(head)) + "…" + String(chars.suffix(tail))
            if fits(candidate) {
                best = candidate
                low = keep + 1
            } else {
                high = keep - 1
            }
        }
        return best
    }

    public static func fullFormatText(_ f: SequenceFile) -> String {
        "\(formatText(f)) \(f.channelCount == 1 ? "mono" : f.channelCount == 2 ? "stereo" : "\(f.channelCount) ch")"
    }

    public static func depthText(_ f: SequenceFile) -> String {
        f.bitDepth == 0 ? "lossy" : f.isFloat ? "\(f.bitDepth)-bit float" : "\(f.bitDepth)-bit"
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
