import Foundation

/// What the Export Pre-master sheet asks; remembered between exports.
public struct PremasterOptions: Codable, Equatable, Sendable {
    public enum GapMode: String, Codable, CaseIterable, Sendable {
        /// Gaps appear only in the tracklist; track files hold just the track.
        case tracklistOnly
        /// Each track file ends with its gap as silence.
        case silenceAtEnd

        public var title: String {
            switch self {
            case .tracklistOnly: return "Only in the tracklist"
            case .silenceAtEnd: return "As silence at the end of each track"
            }
        }
    }

    public var tracks: Bool
    public var sides: Bool
    /// A1, A2, B1 … when the sequence has sides; 01, 02 … otherwise or when off.
    public var numberBySide: Bool
    public var gapMode: GapMode
    public var trackPattern: String
    public var sidePattern: String
    /// "Include clean versions". Not remembered: the sheet starts with it on whenever a row has a clean.
    public var includeClean: Bool
    /// "Include my masters as reference": off until turned on, and remembered.
    public var includeReference: Bool

    public init(tracks: Bool = true, sides: Bool = true, numberBySide: Bool = true, gapMode: GapMode = .tracklistOnly,
                trackPattern: String = PremasterNaming.trackPattern, sidePattern: String = PremasterNaming.sidePattern,
                includeClean: Bool = true, includeReference: Bool = false) {
        self.tracks = tracks
        self.sides = sides
        self.numberBySide = numberBySide
        self.gapMode = gapMode
        self.trackPattern = trackPattern
        self.sidePattern = sidePattern
        self.includeClean = includeClean
        self.includeReference = includeReference
    }

    private enum CodingKeys: String, CodingKey { case tracks, sides, numberBySide, gapMode, trackPattern, sidePattern, includeReference }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PremasterOptions()
        tracks = try c.decodeIfPresent(Bool.self, forKey: .tracks) ?? d.tracks
        sides = try c.decodeIfPresent(Bool.self, forKey: .sides) ?? d.sides
        numberBySide = try c.decodeIfPresent(Bool.self, forKey: .numberBySide) ?? d.numberBySide
        gapMode = (try? c.decodeIfPresent(GapMode.self, forKey: .gapMode)) ?? d.gapMode
        trackPattern = try c.decodeIfPresent(String.self, forKey: .trackPattern) ?? d.trackPattern
        sidePattern = try c.decodeIfPresent(String.self, forKey: .sidePattern) ?? d.sidePattern
        if trackPattern == PremasterNaming.oldTrackPattern { trackPattern = PremasterNaming.trackPattern }
        if sidePattern == PremasterNaming.oldSidePattern { sidePattern = PremasterNaming.sidePattern }
        includeClean = d.includeClean
        includeReference = try c.decodeIfPresent(Bool.self, forKey: .includeReference) ?? d.includeReference
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(sides, forKey: .sides)
        try c.encode(numberBySide, forKey: .numberBySide)
        try c.encode(gapMode, forKey: .gapMode)
        try c.encode(trackPattern, forKey: .trackPattern)
        try c.encode(sidePattern, forKey: .sidePattern)
        try c.encode(includeReference, forKey: .includeReference)
    }
}

// MARK: - WAV writer

/// Writes a WAV file sample for sample: integers at the source depth, rounded, never dithered, so a value read as
/// `n / 2^31` from a file of that depth comes out as `n` again. Float files (and lossy ones) as 32 bit float.
public final class PremasterWAVWriter {
    public let url: URL
    public let sampleRate: Double
    public let bitDepth: Int
    public let isFloat: Bool
    public let channels: Int
    public private(set) var framesWritten: Int64 = 0

    private let handle: FileHandle
    private var bytes: [UInt8] = []
    private var headerSize = 0
    private var factOffset: Int?

    /// The bit depth and float flag a source of `file`'s format is written at.
    public static func outputFormat(_ file: SequenceFile) -> (bits: Int, float: Bool) {
        if file.bitDepth == 0 { return (32, true) }
        if file.isFloat { return (file.bitDepth == 64 ? 64 : 32, true) }
        return (min(max(file.bitDepth, 8), 32).roundedUpToByte, false)
    }

    public init(url: URL, sampleRate: Double, bitDepth: Int, isFloat: Bool, channels: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.isFloat = isFloat
        self.channels = channels
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let h = try? FileHandle(forWritingTo: url) else {
            throw TapeError.unreadable(url, "Cannot create the file.")
        }
        handle = h
        try handle.write(contentsOf: header(dataBytes: 0, frames: 0))
    }

    private var bytesPerSample: Int { bitDepth / 8 }

    private func header(dataBytes: UInt32, frames: UInt32) -> Data {
        var d = Data()
        func u16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        let extensible = channels > 2
        let blockAlign = channels * bytesPerSample
        let fmtSize: UInt32 = extensible ? 40 : (isFloat ? 18 : 16)
        let hasFact = isFloat
        let pad = dataBytes % 2
        let riffSize = 4 + (8 + fmtSize) + (hasFact ? 12 : 0) + 8 + dataBytes + pad
        d.append(contentsOf: Array("RIFF".utf8)); u32(riffSize); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(fmtSize)
        u16(extensible ? 0xFFFE : (isFloat ? 3 : 1))
        u16(channels)
        u32(UInt32(sampleRate.rounded()))
        u32(UInt32(Int(sampleRate.rounded()) * blockAlign))
        u16(blockAlign)
        u16(bitDepth)
        if extensible {
            u16(22)
            u16(bitDepth)
            let masks: [Int: UInt32] = [3: 0x7, 4: 0x33, 5: 0x37, 6: 0x3F, 7: 0x13F, 8: 0x63F]
            u32(masks[channels] ?? 0)
            u32(isFloat ? 3 : 1)
            d.append(contentsOf: [0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
        } else if isFloat {
            u16(0)
        }
        if hasFact {
            d.append(contentsOf: Array("fact".utf8)); u32(4); u32(frames)
        }
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }

    /// Appends `count` frames of planar samples in -1...1 (integers as `n / 2^31`).
    public func write(_ planar: [[Double]], count: Int) throws {
        guard count > 0 else { return }
        let bps = bytesPerSample
        bytes.removeAll(keepingCapacity: true)
        bytes.reserveCapacity(count * channels * bps)
        if isFloat {
            for i in 0..<count {
                for c in 0..<channels {
                    let v = planar[min(c, planar.count - 1)][i]
                    if bps == 8 {
                        withUnsafeBytes(of: v.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
                    } else {
                        withUnsafeBytes(of: Float(v).bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
                    }
                }
            }
        } else {
            let scale = Double(Int64(1) << (bitDepth - 1))
            let lo = -scale, hi = scale - 1
            for i in 0..<count {
                for c in 0..<channels {
                    let v = Int64(min(max((planar[min(c, planar.count - 1)][i] * scale).rounded(), lo), hi))
                    switch bps {
                    case 1: bytes.append(UInt8(truncatingIfNeeded: v + 128))
                    case 2: bytes.append(UInt8(truncatingIfNeeded: v)); bytes.append(UInt8(truncatingIfNeeded: v >> 8))
                    case 3:
                        bytes.append(UInt8(truncatingIfNeeded: v)); bytes.append(UInt8(truncatingIfNeeded: v >> 8))
                        bytes.append(UInt8(truncatingIfNeeded: v >> 16))
                    default:
                        bytes.append(UInt8(truncatingIfNeeded: v)); bytes.append(UInt8(truncatingIfNeeded: v >> 8))
                        bytes.append(UInt8(truncatingIfNeeded: v >> 16)); bytes.append(UInt8(truncatingIfNeeded: v >> 24))
                    }
                }
            }
        }
        try handle.write(contentsOf: bytes)
        framesWritten += Int64(count)
    }

    /// Appends digital silence.
    public func writeSilence(frames: Int64) throws {
        guard frames > 0 else { return }
        let block = 1 << 15
        let silenceValue: UInt8 = (!isFloat && bitDepth == 8) ? 128 : 0
        let chunk = [UInt8](repeating: silenceValue, count: block * channels * bytesPerSample)
        var left = frames
        while left > 0 {
            let n = Int(min(left, Int64(block)))
            try handle.write(contentsOf: chunk[0..<(n * channels * bytesPerSample)])
            left -= Int64(n)
        }
        framesWritten += frames
    }

    /// Fills in the sizes and closes the file.
    public func finish() throws {
        let dataBytes = framesWritten * Int64(channels * bytesPerSample)
        guard dataBytes < Int64(UInt32.max) - 1024 else {
            try? handle.close()
            throw TapeError.unreadable(url, "The file would be larger than a WAV file can be (4 GB).")
        }
        if dataBytes % 2 == 1 { try handle.write(contentsOf: [0]) }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: UInt32(dataBytes), frames: UInt32(truncatingIfNeeded: framesWritten)))
        try handle.close()
    }

    /// Closes without finishing (the caller deletes the file).
    public func abandon() { try? handle.close() }
}

private extension Int {
    var roundedUpToByte: Int { (self + 7) / 8 * 8 }
}

// MARK: - Plan

/// What a row exports when the sequence has pre-masters: its pre-master take, or why it cannot.
public enum PremasterExportRow: Sendable {
    case take(SequenceTake)
    case blocked(String)
}

/// The clean versions (or reference masters) an export of pre-masters may include. `row` is nil for a row without a
/// clean: such a row never blocks, the sheet lists it.
public struct PremasterVersionSource {
    public var row: (SequenceEntry) -> PremasterExportRow?
    public var measurement: (SequenceEntry) -> SequenceMeasurement?
    public var changed: (SequenceEntry) -> Bool

    public init(row: @escaping (SequenceEntry) -> PremasterExportRow?,
                measurement: @escaping (SequenceEntry) -> SequenceMeasurement? = { _ in nil },
                changed: @escaping (SequenceEntry) -> Bool = { _ in false }) {
        self.row = row
        self.measurement = measurement
        self.changed = changed
    }
}

/// One track file of a pre-master export and what the tracklist and reference say about it.
public struct PremasterTrack: Sendable {
    public var entry: SequenceEntry
    /// What is written: the master's played part, or the pre-master's (or clean's) placed through the offset.
    public var take: SequenceTake
    /// The master as it is now (also when the pre-master is written).
    public var master: SequenceFile
    /// The file written from, as it is now.
    public var file: SequenceFile
    /// A1 with sides, 01 without: what the tracklist shows.
    public var number: String
    /// The number in the file name: by side or plain, as chosen.
    public var nameNumber: String
    public var side: String
    /// With ".wav".
    public var fileName: String
    /// The played part, frames of the file.
    public var range: SampleRange
    /// The gap after it at the file's rate; 0 after the last track.
    public var gapFrames: Int64
    /// Where it starts within its side (or the whole sequence without sides), frames of the file.
    public var startWithinSide: Int64
    /// Whether it is the last track of its side.
    public var lastOfSide: Bool
    public var measurement: SequenceMeasurement?
    /// The master written into `reference-masters/`, for reference only.
    public var isReference = false

    public var rate: Double { file.sampleRate }
    public var length: Int64 { range.length }
    public var version: SequenceVersion { take.version }
    /// "Pre-master", "Clean", "Reference master" (or "Master" in an export of masters).
    public var versionTitle: String { isReference ? "Reference master" : version.title }
}

public struct PremasterSide: Sendable {
    public var letter: String
    /// With ".wav".
    public var fileName: String
    public var tracks: [PremasterTrack]
    /// Why its file is not written (its tracks differ in format, or a clean side misses a clean); nil when it is.
    public var blockedReason: String?
    public var rate: Double { tracks.first?.rate ?? 48000 }
    /// Tracks and the gaps between them, frames of the file.
    public var length: Int64 {
        tracks.enumerated().reduce(Int64(0)) { sum, t in sum + t.element.length + (t.offset < tracks.count - 1 ? t.element.gapFrames : 0) }
    }
}

/// Everything a pre-master export writes, worked out before it starts so the sheet can show it.
public struct PremasterPlan: Sendable {
    public var options: PremasterOptions
    public var artist: String
    public var album: String
    public var date: Date
    public var sided: Bool
    /// What the track files hold: the masters, or (when any row has one) the pre-masters, never a mix.
    public var version: SequenceVersion
    public var tracks: [PremasterTrack]
    /// Side files to write or to report as blocked; empty when sides are off or there are no breaks.
    public var sides: [PremasterSide]
    /// Whether any row has a clean: the sheet then offers "Include clean versions".
    public var hasClean: Bool = false
    /// The clean files written next to the pre-masters, in list order; empty unless clean versions are included.
    public var cleans: [PremasterTrack] = []
    /// Clean side files to write or to report as skipped, as `sides`.
    public var cleanSides: [PremasterSide] = []
    /// "A3 Title" of each row without a clean, when clean versions are included. Never blocks.
    public var withoutClean: [String] = []
    /// The masters written as reference, one per track, in list order; empty unless included.
    public var references: [PremasterTrack] = []
    public var includesReference = false
    /// The note printed at the top of the tracklist.
    public var engineerNote: String = ""
    /// The checks' findings for the sheet.
    public var issues: [SequenceIssue]
    /// Names that two or more files would share, with whose they are.
    public var duplicates: [String]
    /// What stops the export as a whole: missing files, clashing names, nothing to write.
    public var blockers: [String]

    public var canExport: Bool { blockers.isEmpty }
    public var writesTracks: Bool { options.tracks }
    public var includesClean: Bool { hasClean && options.includeClean && version == .premaster }
    public var writtenSides: [PremasterSide] { sides.filter { $0.blockedReason == nil } }
    public var writtenCleanSides: [PremasterSide] { cleanSides.filter { $0.blockedReason == nil } }
    public func clean(of t: PremasterTrack) -> PremasterTrack? { cleans.first { $0.entry.id == t.entry.id } }
    public func reference(of t: PremasterTrack) -> PremasterTrack? { references.first { $0.entry.id == t.entry.id } }

    /// `file`, `missing`, `changed` and `measurement` describe the masters. With `premaster` (when any row has one)
    /// every row exports its pre-master take; a row that cannot blocks the export with its reason, and `measurement`,
    /// `changed` and the checks are then about the pre-masters. With `clean` and "Include clean versions" on, each row
    /// with a clean also writes it, with the same range, trims and fades; a clean that cannot blocks, a row without
    /// one does not.
    public static func make(_ sequence: TapeSequence, options: PremasterOptions, timeline: SequenceTimeline?,
                            file: (SequenceEntry) -> SequenceFile, missing: (SequenceEntry) -> Bool,
                            changed: (SequenceEntry) -> Bool = { _ in false },
                            measurement: (SequenceEntry) -> SequenceMeasurement?,
                            premaster: ((SequenceEntry) -> PremasterExportRow)? = nil,
                            clean: PremasterVersionSource? = nil, reference: PremasterVersionSource? = nil,
                            date: Date = Date()) -> PremasterPlan {
        let sided = sequence.isSided
        let sideNumbers = sequence.numbers(bySide: true)
        let plainNumbers = sequence.numbers(bySide: false)
        let letters = sequence.sideLetters
        let entries = sequence.entries
        var takes: [UUID: SequenceTake] = [:]
        var blockedRows: [UUID: String] = [:]
        for e in entries {
            switch premaster?(e) {
            case let .take(t)?: takes[e.id] = t
            case let .blocked(why)?:
                blockedRows[e.id] = why
                takes[e.id] = .master(e, file: file(e))
            case nil: takes[e.id] = .master(e, file: file(e))
            }
        }
        let cleanRows: [UUID: PremasterExportRow] = premaster == nil ? [:]
            : Dictionary(entries.compactMap { e in clean?.row(e).map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let hasClean = !cleanRows.isEmpty
        let includesClean = hasClean && options.includeClean
        var cleanTakes: [UUID: SequenceTake] = [:]
        var blockedCleans: [UUID: String] = [:]
        if includesClean {
            for (id, row) in cleanRows {
                switch row {
                case let .take(t): cleanTakes[id] = t
                case let .blocked(why): blockedCleans[id] = why
                }
            }
        }
        let exported: (SequenceEntry) -> SequenceFile = { takes[$0.id]?.file ?? file($0) }
        // Reference masters: the master's own take, never in place of a pre-master, so only beside pre-masters.
        let includesReference = premaster != nil && options.includeReference && reference != nil
        var referenceTakes: [UUID: SequenceTake] = [:]
        var blockedReferences: [UUID: String] = [:]
        if includesReference, let reference {
            for e in entries {
                switch reference.row(e) {
                case let .take(t)?: referenceTakes[e.id] = t
                case let .blocked(why)?: blockedReferences[e.id] = why
                case nil: break
                }
            }
        }

        func track(_ e: SequenceEntry, _ take: SequenceTake, side: String, last: Bool, start: Int64,
                   measured: SequenceMeasurement?, isReference: Bool = false) -> PremasterTrack {
            let f = take.file
            let gap = e.id == entries.last?.id ? 0 : Int64((max(0, e.gap) * f.sampleRate).rounded())
            let number = (sided ? sideNumbers[e.id] : plainNumbers[e.id]) ?? ""
            let nameNumber = (sided && options.numberBySide ? sideNumbers[e.id] : plainNumbers[e.id]) ?? ""
            let name = PremasterNaming.name(options.trackPattern, version: take.version, reference: isReference, nr: nameNumber,
                                            artist: sequence.artist, album: sequence.album, title: e.title,
                                            side: letters[e.id] ?? "") + ".wav"
            return PremasterTrack(entry: e, take: take, master: file(e), file: f, number: number, nameNumber: nameNumber,
                                  side: sided ? side : "", fileName: name, range: take.range, gapFrames: gap,
                                  startWithinSide: start, lastOfSide: last, measurement: measured, isReference: isReference)
        }
        var tracks: [PremasterTrack] = []
        var cleans: [PremasterTrack] = []
        var references: [PremasterTrack] = []
        for side in sequence.sides {
            // Starts count in seconds over every track of the side, so a track after one at another rate, or a
            // clean after a track without one, is placed where it is heard.
            var start = 0.0, cleanStart = 0.0
            for (i, id) in side.entryIDs.enumerated() {
                guard let e = sequence.entry(id), let take = takes[id] else { continue }
                let last = i == side.entryIDs.count - 1
                let t = track(e, take, side: side.letter, last: last, start: Int64((start * take.file.sampleRate).rounded()),
                              measured: blockedRows[id] == nil ? measurement(e) : nil)
                tracks.append(t)
                if let rt = referenceTakes[id] {
                    references.append(track(e, rt, side: side.letter, last: last, start: Int64((start * rt.file.sampleRate).rounded()),
                                            measured: reference?.measurement(e), isReference: true))
                }
                start += Double(t.length + t.gapFrames) / t.rate
                if let ct = cleanTakes[id] {
                    let c = track(e, ct, side: side.letter, last: last, start: Int64((cleanStart * ct.file.sampleRate).rounded()),
                                  measured: clean?.measurement(e))
                    cleans.append(c)
                    cleanStart += Double(c.length + c.gapFrames) / c.rate
                } else {
                    cleanStart += Double(t.length + t.gapFrames) / t.rate
                }
            }
        }
        let isPremaster = premaster != nil
        let unusable: (SequenceEntry) -> Bool = { isPremaster ? blockedRows[$0.id] != nil : missing($0) }
        var sides: [PremasterSide] = []
        var cleanSides: [PremasterSide] = []
        if sided && options.sides {
            let formatIssues = SequenceChecks.sideFormatIssues(sequence, file: exported, missing: unusable)
            let cleanFormatIssues = SequenceChecks.sideFormatIssues(sequence, file: { cleanTakes[$0.id]?.file ?? file($0) },
                                                                    missing: { cleanTakes[$0.id] == nil })
            func sideFormat(_ issues: [SequenceIssue], _ letter: String) -> String? {
                issues.first { if case let .sideFormats(s, _) = $0.kind { return s == letter }; return false }?.text
            }
            for side in sequence.sides {
                let name = PremasterNaming.name(options.sidePattern, version: isPremaster ? .premaster : .master,
                                                artist: sequence.artist, album: sequence.album, side: side.letter) + ".wav"
                sides.append(PremasterSide(letter: side.letter, fileName: name,
                                           tracks: tracks.filter { side.entryIDs.contains($0.entry.id) },
                                           blockedReason: sideFormat(formatIssues, side.letter)))
                guard includesClean else { continue }
                let cleanName = PremasterNaming.name(options.sidePattern, version: .clean, artist: sequence.artist,
                                                     album: sequence.album, side: side.letter) + ".wav"
                let onSide = side.entryIDs.compactMap { sequence.entry($0) }
                let lacking = onSide.filter { cleanRows[$0.id] == nil }
                let held = onSide.filter { blockedCleans[$0.id] != nil }
                func names(_ es: [SequenceEntry]) -> String { es.map { "\(sideNumbers[$0.id] ?? "") \($0.title)" }.joined(separator: ", ") }
                var reason = sideFormat(cleanFormatIssues, side.letter).map { "Clean " + $0.prefix(1).lowercased() + $0.dropFirst() }
                if !lacking.isEmpty {
                    reason = "Side \(side.letter) gets no clean side file: \(names(lacking))"
                        + (lacking.count == 1 ? " has" : " have") + " no clean version"
                } else if !held.isEmpty {
                    reason = "Side \(side.letter) gets no clean side file until the clean of \(names(held)) can go out"
                }
                cleanSides.append(PremasterSide(letter: side.letter, fileName: cleanName,
                                                tracks: cleans.filter { side.entryIDs.contains($0.entry.id) }, blockedReason: reason))
            }
        }
        var issues = SequenceChecks.run(sequence, timeline: timeline, file: exported,
                                        measurement: { blockedRows[$0.id] == nil ? measurement($0) : nil }, missing: unusable,
                                        changed: changed, coverage: { takes[$0.id]?.coverageWarnings ?? [] })
        if includesClean, let clean {
            // The same checks on the clean files, each finding marked as the clean's. Sides are judged above.
            let found = SequenceChecks.run(sequence, timeline: nil, file: { cleanTakes[$0.id]?.file ?? file($0) },
                                           measurement: { cleanTakes[$0.id] == nil ? nil : clean.measurement($0) },
                                           missing: { cleanTakes[$0.id] == nil }, changed: clean.changed,
                                           coverage: { cleanTakes[$0.id]?.coverageWarnings ?? [] })
            for var issue in found {
                switch issue.kind {
                case .missingFile, .sideFormats, .sideOverTarget: continue
                case .mixedFormats: issue.text = "Clean versions: " + issue.text.prefix(1).lowercased() + issue.text.dropFirst()
                default:
                    if let id = issue.entryID, let e = sequence.entry(id) {
                        issue.text = "\(sideNumbers[id] ?? "") \(e.title), clean: \(issue.detail)"
                    }
                }
                issues.append(issue)
            }
        }
        var blockers: [String] = []
        if premaster == nil {
            for e in entries where missing(e) { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): file missing (\(e.file.path))") }
        } else {
            // The blocked rows say why themselves; a check's "file missing" would name the master.
            issues.removeAll { $0.kind == .missingFile }
            for e in entries {
                if let why = blockedRows[e.id] { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): \(why)") }
                if let why = blockedCleans[e.id] { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): \(why)") }
                if let why = blockedReferences[e.id] { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): \(why)") }
            }
        }
        let withoutClean = includesClean
            ? entries.filter { cleanRows[$0.id] == nil }.map { "\(sideNumbers[$0.id] ?? "") \($0.title)" } : []
        var duplicates: [String] = []
        func clashes(_ names: [(String, String)]) {
            let groups = Dictionary(grouping: names) { $0.0.lowercased() }
            for (_, group) in groups.sorted(by: { $0.key < $1.key }) where group.count > 1 {
                duplicates.append("\(group[0].0) would be written by \(group.map(\.1).joined(separator: ", "))")
            }
        }
        if options.tracks {
            clashes(tracks.map { ($0.fileName, "\($0.number) \($0.entry.title)") }
                    + cleans.map { ($0.fileName, "\($0.number) \($0.entry.title) (clean)") })
        }
        if includesReference {
            clashes(references.map { ($0.fileName, "\($0.number) \($0.entry.title) (reference master)") })
        }
        if !sides.isEmpty {
            clashes(sides.map { ($0.fileName, "side \($0.letter)") }
                    + cleanSides.filter { $0.blockedReason == nil }.map { ($0.fileName, "side \($0.letter) (clean)") })
        }
        blockers += duplicates.map { "Same name twice: \($0)" }
        if entries.isEmpty { blockers.append("The sequence has no tracks.") }
        if !options.tracks && (sides.isEmpty || !sides.contains { $0.blockedReason == nil }) {
            blockers.append(sided ? "Nothing to write: tracks are off and no side file can be written." : "Nothing to write: tracks are off.")
        }
        return PremasterPlan(options: options, artist: sequence.artist, album: sequence.album, date: date, sided: sided,
                             version: premaster == nil ? .master : .premaster, tracks: tracks, sides: sides,
                             hasClean: hasClean, cleans: cleans, cleanSides: cleanSides, withoutClean: withoutClean,
                             references: references, includesReference: includesReference, engineerNote: sequence.engineerNote, issues: issues, duplicates: duplicates, blockers: blockers)
    }

    // MARK: Folder names

    public static func dateStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyMMdd"
        return f.string(from: date)
    }

    private var albumPart: String { PremasterNaming.name("{album}", album: album.isEmpty ? "sequence" : album) }

    /// `261124-album-premaster-01`
    public func folderName(_ number: Int) -> String { "\(Self.dateStamp(date))-\(albumPart)-premaster-\(String(format: "%02d", number))" }

    /// `261124-album-reference-01.txt`
    public func referenceName(_ number: Int) -> String {
        "\(Self.dateStamp(date))-\(albumPart)-reference-\(String(format: "%02d", number)).txt"
    }

    /// `artist-album-premaster`: the folder that goes to the engineer.
    public var deliveryName: String {
        PremasterNaming.name("{artist}-{album}-premaster", artist: artist, album: album.isEmpty ? "sequence" : album)
    }

    /// The first number whose folder does not exist in `directory`.
    public func nextNumber(in directory: URL) -> Int {
        var n = 1
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(folderName(n)).path) { n += 1 }
        return n
    }

    /// Every file the export writes, relative to the export folder, in order.
    public var fileList: [String] { files.map(\.path) }

    /// Every file the export writes with the length it will have (nil for the tracklist). A track's clean follows
    /// its pre-master, a side's clean its side.
    public var files: [(path: String, length: String?)] {
        var out: [(path: String, length: String?)] = [("\(deliveryName)/tracklist.txt", nil)]
        func trackFile(_ t: PremasterTrack) -> (path: String, length: String?) {
            let frames = t.length + (options.gapMode == .silenceAtEnd ? t.gapFrames : 0)
            return ("\(deliveryName)/tracks/\(t.fileName)", Self.time(frames, rate: t.rate))
        }
        if options.tracks {
            for t in tracks {
                out.append(trackFile(t))
                if let c = clean(of: t) { out.append(trackFile(c)) }
            }
        }
        for r in references {
            let frames = r.length + (options.gapMode == .silenceAtEnd ? r.gapFrames : 0)
            out.append(("\(deliveryName)/reference-masters/\(r.fileName)", Self.time(frames, rate: r.rate)))
        }
        for s in sides {
            if s.blockedReason == nil { out.append(("\(deliveryName)/sides/\(s.fileName)", Self.time(s.length, rate: s.rate))) }
            if let c = writtenCleanSides.first(where: { $0.letter == s.letter }) {
                out.append(("\(deliveryName)/sides/\(c.fileName)", Self.time(c.length, rate: c.rate)))
            }
        }
        return out
    }

    /// Frames to write in all, for progress.
    public var totalFrames: Int64 {
        let gaps = options.gapMode == .silenceAtEnd
        return (options.tracks ? (tracks + cleans).reduce(0) { $0 + $1.length + (gaps ? $1.gapFrames : 0) } : 0)
            + references.reduce(0) { $0 + $1.length + (gaps ? $1.gapFrames : 0) }
            + (writtenSides + writtenCleanSides).reduce(0) { $0 + $1.length }
    }
}

// MARK: - Text files

extension PremasterPlan {
    static let headline = "Pre-master. No limiting, no normalising, no dither, no sample rate conversion applied on export."
    static let cleanHeadline = "Pre-master and clean versions. No limiting, no normalising, no dither, no sample rate conversion "
        + "applied on export."

    static let sameLengthLine = "All files of a track start at the same moment and have the same length."
    static let referenceLine = "reference-masters/ holds my own masters, for reference only."

    /// What the sheet offers at the end of the note when reference masters go out.
    public static let referenceNote = "The folder reference-masters holds my own masters. They are for reference only: this is "
        + "where I took the record. Please master from the pre-master or clean files."

    /// The note with what the sheet offers for these files: the clean text when cleans go out, the reference
    /// sentence after it when reference masters go out. Only into a note that is empty or still exactly an offered
    /// text; a note written or edited by the user comes back unchanged. An offered text already there stays (the
    /// stale-note warning is for that).
    public static func offeredNote(_ note: String, clean: Bool, reference: Bool) -> String {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let both = cleanNote + "\n\n" + referenceNote
        guard [cleanNote, referenceNote, both].contains(n) || n.isEmpty else { return note }
        let withClean = clean || n == cleanNote || n == both, withReference = reference || n == referenceNote || n == both
        let out = [withClean ? cleanNote : nil, withReference ? referenceNote : nil].compactMap { $0 }.joined(separator: "\n\n")
        return out == n ? note : out
    }

    /// The limited check of one group, for the sheet: its warning, or that it waits for tracks still being measured.
    public enum LimitedCheck: Equatable, Sendable {
        case warning(String)
        case waiting(Int, String)

        public var text: String {
            switch self {
            case let .warning(text): return text
            case let .waiting(n, what): return "Limited check: waiting for \(n) \(n == 1 ? String(what.dropLast()) : what)"
            }
        }
    }

    /// In the sheet, warn only: more than half of a group's tracks with the same true peak within 0.1 dB look
    /// limited. Runs on the files written as pre-masters and, as their own group, on the clean files; never on
    /// reference masters. No check below four tracks. A group with tracks not measured yet waits for them instead
    /// of giving a result.
    public var limitedChecks: [LimitedCheck] {
        [Self.limitedCheck(tracks, what: "tracks"), Self.limitedCheck(cleans, what: "clean versions")].compactMap { $0 }
    }

    /// The warnings of the groups measured in full.
    public var limitedWarnings: [String] {
        limitedChecks.compactMap { if case let .warning(text) = $0 { return text } else { return nil } }
    }

    /// Tracks the check still waits for, in all groups.
    public var limitedWaiting: Int {
        limitedChecks.reduce(0) { if case let .waiting(n, _) = $1 { return $0 + n } else { return $0 } }
    }

    static func limitedCheck(_ group: [PremasterTrack], what: String) -> LimitedCheck? {
        guard group.count >= 4 else { return nil }
        let unmeasured = group.filter { $0.measurement == nil }.count
        if unmeasured > 0 { return .waiting(unmeasured, what) }
        return limitedWarning(group, what: what).map { .warning($0) }
    }

    static func limitedWarning(_ group: [PremasterTrack], what: String) -> String? {
        let peaks = group.compactMap(\.measurement?.truePeakDB).filter(\.isFinite).sorted()
        var best = 0..<0, start = 0
        for end in peaks.indices {
            while peaks[end] - peaks[start] > 0.1 + 1e-9 { start += 1 }
            if end + 1 - start > best.count { best = start..<(end + 1) }
        }
        guard best.count * 2 > group.count else { return nil }
        let at = peaks[best.lowerBound + best.count / 2]
        return "\(best.count) of \(group.count) \(what) peak at exactly \(String(format: at > 0.05 ? "%+.1f" : "%.1f", at)) dBTP. "
            + "They look limited. A pre-master is normally the version without the limiter."
    }

    /// Above the Export button: a note that is still exactly what the sheet offered and describes files the export
    /// does not write. A note edited by hand is the user's and gets none.
    public static func staleNoteWarnings(_ note: String, includesClean: Bool, includesReference: Bool) -> [String] {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let both = cleanNote + "\n\n" + referenceNote
        let mentionsClean = n == cleanNote || n == both
        let mentionsReference = n == referenceNote || n == both
        var out: [String] = []
        if mentionsClean && !includesClean { out.append("The note mentions clean versions, but none are exported.") }
        if mentionsReference && !includesReference { out.append("The note mentions reference masters, but none are exported.") }
        return out
    }

    /// What the sheet offers as the note when clean versions go out and the sequence has none yet.
    public static let cleanNote = "Two versions per track where available. Pre-master: with my master bus chain (compressor and EQ), "
        + "no limiter. Clean: the same take without the master bus chain. Same start, length and fades. Please use whichever you "
        + "prefer per track."

    public static func time(_ frames: Int64, rate: Double) -> String {
        let ms = Int64((Double(frames) / max(rate, 1) * 1000).rounded())
        let s = ms / 1000
        return s >= 3600 ? String(format: "%lld:%02lld:%02lld.%03lld", s / 3600, s / 60 % 60, s % 60, ms % 1000)
            : String(format: "%lld:%02lld.%03lld", s / 60, s % 60, ms % 1000)
    }

    static func db(_ v: Double?, _ unit: String) -> String {
        guard let v, v.isFinite else { return "–" }
        return String(format: "%.1f %@", v, unit)
    }

    /// Lines of columns padded with spaces to the widest cell; numbers right-aligned.
    static func table(_ rows: [[String]], right: Set<Int>) -> [String] {
        guard let first = rows.first else { return [] }
        var widths = [Int](repeating: 0, count: first.count)
        for r in rows { for (i, c) in r.enumerated() where i < widths.count { widths[i] = max(widths[i], c.count) } }
        return rows.map { r in
            r.enumerated().map { i, c in
                let pad = String(repeating: " ", count: max(0, widths[i] - c.count))
                return right.contains(i) ? pad + c : c + pad
            }.joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
    }

    /// tracklist.txt, for the engineer. With clean versions, each track has a second line for its clean file, with
    /// its own levels, or "no clean version".
    public func tracklist() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        var lines: [String] = []
        let note = engineerNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines += ["Note to the engineer", ""] + note.components(separatedBy: .newlines) + [""] }
        lines.append(includesClean ? Self.cleanHeadline : Self.headline)
        if includesClean || includesReference { lines.append(Self.sameLengthLine) }
        if includesReference { lines.append(Self.referenceLine) }
        lines += ["", "Artist:  \(artist)", "Album:   \(album)", "Date:    \(df.string(from: date))", ""]
        let withVersion = includesClean || includesReference
        var header = ["Nr", "Title", "File", "Length", "Gap after", "Start in side", "Format", "Sample peak", "True peak", "Loudness", "Note"]
        if withVersion { header.insert("Version", at: 2) }
        let right = Set(["Length", "Gap after", "Start in side", "Sample peak", "True peak", "Loudness"].compactMap { header.firstIndex(of: $0) })
        var groups: [(String, [PremasterTrack])] = []
        for t in tracks {
            let title = sided ? "Side \(t.side)" : "Tracks"
            if groups.last?.0 == title { groups[groups.count - 1].1.append(t) } else { groups.append((title, [t])) }
        }
        func cells(_ t: PremasterTrack, first: Bool) -> [String] {
            let m = t.measurement
            let fileName: String = options.tracks ? t.fileName : "–"
            let gap: String = t.lastOfSide && sided ? "–" : String(format: "%.1f s", Double(t.gapFrames) / t.rate)
            let shownName = t.isReference ? "reference-masters/" + t.fileName : fileName
            var row: [String] = [first ? t.number : "", first ? t.entry.title : "", shownName, Self.time(t.length, rate: t.rate), gap]
            if withVersion { row.insert(t.versionTitle, at: 2) }
            row.append(Self.time(t.startWithinSide, rate: t.rate))
            row.append(SequenceChecks.fullFormatText(t.file))
            row.append(Self.db(m?.samplePeakDB, "dBFS"))
            row.append(Self.db(m?.truePeakDB, "dBTP"))
            row.append(Self.db(m?.integratedLUFS, "LUFS"))
            row.append(t.isReference ? "reference only" : first ? t.entry.note : "")
            return row
        }
        var rows: [[String]] = [header]
        var groupRows: [(title: String, range: Range<Int>, total: String)] = []
        for (title, group) in groups {
            let start = rows.count
            for t in group {
                rows.append(cells(t, first: true))
                if let c = clean(of: t) {
                    rows.append(cells(c, first: false))
                } else if includesClean {
                    var row = [String](repeating: "", count: header.count)
                    row[2] = SequenceVersion.clean.title
                    row[3] = "no clean version"
                    rows.append(row)
                }
                if let r = reference(of: t) { rows.append(cells(r, first: false)) }
            }
            let length = group.enumerated().reduce(Int64(0)) { s, t in s + t.element.length + (t.offset < group.count - 1 ? t.element.gapFrames : 0) }
            let rate = group.first?.rate ?? 48000
            groupRows.append((title, start..<rows.count,
                              "\(title) total: \(Self.time(length, rate: rate)), \(group.count) track\(group.count == 1 ? "" : "s"), gaps inside included"))
        }
        let formatted = Self.table(rows, right: right)
        for g in groupRows {
            lines.append(g.title)
            lines.append(formatted[0])
            lines.append(String(repeating: "-", count: formatted[0].count))
            lines += formatted[g.range]
            lines.append(g.total)
            lines.append("")
        }
        if !sides.isEmpty && (!writtenSides.isEmpty || sides.contains(where: { $0.blockedReason != nil }) || !cleanSides.isEmpty) {
            lines.append("Side files")
            for s in sides {
                lines.append(s.blockedReason == nil ? "  \(s.letter)  \(s.fileName)  \(Self.time(s.length, rate: s.rate))"
                             : "  \(s.letter)  not written: its tracks differ in format")
                guard let c = cleanSides.first(where: { $0.letter == s.letter }) else { continue }
                if c.blockedReason == nil {
                    lines.append("  \(c.letter)  \(c.fileName)  \(Self.time(c.length, rate: c.rate))")
                } else {
                    let missing = c.tracks.count < s.tracks.count
                    lines.append("  \(c.letter)  no clean side file: " + (missing ? "not every track of the side has a clean version"
                                                                            : "its clean versions differ in format"))
                }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// The reference file, for the one who made the sequence: where every exported file came from.
    public func reference(folder: String, sequencePath: String?, appVersion: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = ["Tape pre-master reference", "",
                     "Exported:   \(df.string(from: date))",
                     "Tape:       \(appVersion)",
                     "Sequence:   \(sequencePath ?? "(not saved)")",
                     "Folder:     \(folder)/\(deliveryName)",
                     "Artist:     \(artist)",
                     "Album:      \(album)",
                     "Gaps in track files: \(options.gapMode.title.lowercased())", ""]
        func describe(_ f: SequenceFile, _ label: String, indent: String) -> [String] {
            let stamp = (try? FileStamp(url: f.resolvedURL())) ?? f.stamp
            var place = ["\(indent)\(label)\(f.path)"]
            if let inside = f.inPackage { place.append("\(indent)In project:  \(inside)") }
            if case let .consolidated(path, _, _, _)? = f.origin { place.append("\(indent)Original:    \(path)") }
            return place + ["\(indent)Size:        \(stamp.size) bytes",
                            "\(indent)Modified:    \(df.string(from: stamp.modified))",
                            "\(indent)Format:      \(SequenceChecks.fullFormatText(f))"]
        }
        func source(_ t: PremasterTrack, indent: String) -> [String] {
            let rate = t.rate
            let cutEnd = t.file.frameCount - t.range.end
            func fade(_ f: Fade, _ effective: Int64) -> String {
                guard f.length > 0 else { return "none" }
                return String(format: "%.0f ms (%lld samples), %@", Double(effective) / rate * 1000, effective,
                              Self.shapeText(f))
            }
            let (fi, fo) = t.take.fadeLengths
            var out = ["\(indent)Track:       \(t.number) \(t.entry.title)"]
            func placed(_ take: SequenceTake, _ p: PremasterSource, label: String) -> [String] {
                let rate = take.file.sampleRate
                let word = take.version.word
                var out = describe(take.file, label, indent: indent)
                var offset = String(format: "%+.5f s", p.offset ?? 0)
                if p.setByHand {
                    offset += ", set by hand"
                } else {
                    offset += ", found" + (p.confidence.map { String(format: " (match score %.2f)", $0) } ?? "")
                    if let c = p.closeCall {
                        offset += String(format: "; %+.5f s fit almost as well, this one was confirmed by ear", c.other)
                    }
                }
                out.append("\(indent)Offset:      \(offset): the master's first sample lies there in the \(word)")
                out.append("\(indent)Range:       \(Self.time(take.range.start, rate: rate)) to \(Self.time(take.range.end, rate: rate)) "
                           + "(samples \(take.range.start) to \(take.range.end) of the \(word))")
                for w in take.coverageWarnings { out.append("\(indent)Short:       \(w)") }
                if let d = p.difference, d.differs, d.confirmed {
                    let spans = d.spans.map { String(format: "%.2f to %.2f s", $0.start, $0.end) }.joined(separator: ", ")
                    out.append("\(indent)Differs:     \(d.place) of the master (\(spans))\(d.toEnd ? ", probably a different edit" : ""); "
                               + "heard and confirmed for these two files")
                }
                return out
            }
            if t.take.version == .premaster, let p = t.entry.premaster {
                let mrate = max(t.master.sampleRate, 1)
                let played = t.entry.playedRange(frameCount: t.master.frameCount)
                out.append("\(indent)Exported:    the pre-master" + (clean(of: t) != nil ? " and the clean" : ""))
                out += describe(t.master, "Master:      ", indent: indent)
                out.append("\(indent)Master trim: \(Self.time(played.start, rate: mrate)) to \(Self.time(played.end, rate: mrate)) "
                           + "(samples \(played.start) to \(played.end) of the master)")
                out += placed(t.take, p, label: "Pre-master:  ")
                if let c = clean(of: t), let cp = t.entry.clean {
                    if options.tracks { out.append("\(indent)Clean file:  tracks/\(c.fileName)") }
                    out += placed(c.take, cp, label: "Clean:       ")
                    out.append("\(indent)Clean length: \(Self.time(c.length, rate: c.rate)) (\(c.length) samples)")
                } else if includesClean {
                    out.append("\(indent)Clean:       no clean version")
                }
                if let r = reference(of: t) {
                    out.append("\(indent)Reference:   reference-masters/\(r.fileName): the master as the row plays it, for reference only")
                    out.append("\(indent)Reference length: \(Self.time(r.length, rate: r.rate)) (\(r.length) samples of the master)")
                }
            } else {
                out += describe(t.file, "Source:      ", indent: indent)
                out.append("\(indent)Trim start:  \(Self.time(t.range.start, rate: rate)) (\(t.range.start) samples)")
                out.append("\(indent)Trim end:    at \(Self.time(t.range.end, rate: rate)) (\(t.range.end) samples), "
                           + "\(Self.time(cutEnd, rate: rate)) (\(cutEnd) samples) cut from the end")
            }
            out += [
                "\(indent)Length:      \(Self.time(t.length, rate: rate)) (\(t.length) samples)",
                "\(indent)Fade in:     \(fade(t.take.fadeIn, fi))",
                "\(indent)Fade out:    \(fade(t.take.fadeOut, fo))",
                "\(indent)Gap after:   \(String(format: "%.1f s", t.entry.gap))" + (t.gapFrames == 0 ? " (last track, not used)" : ""),
            ]
            if !t.entry.note.isEmpty { out.append("\(indent)Note:        \(t.entry.note)") }
            return out
        }
        if options.tracks {
            for t in tracks {
                lines.append("tracks/\(t.fileName)")
                lines += source(t, indent: "    ")
                lines.append("")
            }
        }
        for s in writtenSides {
            lines.append("sides/\(s.fileName)")
            lines.append("    Length:      \(Self.time(s.length, rate: s.rate)) (\(s.length) samples)")
            for t in s.tracks {
                lines.append("    Starts at:   \(Self.time(t.startWithinSide, rate: t.rate)) (\(t.startWithinSide) samples)")
                lines += source(t, indent: "    ")
                lines.append("")
            }
        }
        for c in writtenCleanSides {
            lines.append("sides/\(c.fileName)")
            lines.append("    Length:      \(Self.time(c.length, rate: c.rate)) (\(c.length) samples)")
            for t in c.tracks {
                lines.append("    Starts at:   \(Self.time(t.startWithinSide, rate: t.rate)) (\(t.startWithinSide) samples): "
                             + "the clean of \(t.number) \(t.entry.title), listed with its track")
            }
            lines.append("")
        }
        for c in cleanSides { if let why = c.blockedReason { lines += [why, ""] } }
        return lines.joined(separator: "\n") + "\n"
    }

    static func shapeText(_ fade: Fade) -> String {
        guard fade.blend > 0.005, let next = fade.shape.next else { return fade.shape.displayName }
        return "\(fade.shape.displayName) \(Int((fade.blend * 100).rounded()))% to \(next.displayName)"
    }
}

// MARK: - Export

/// Writes a plan into a new folder: everything under a temporary name first, renamed when all is done. A cancel or a
/// failure removes what was written. Source files are only ever read.
public final class PremasterExporter: @unchecked Sendable {
    public let plan: PremasterPlan
    public let destination: URL
    public let sequencePath: String?
    public let appVersion: String

    public init(plan: PremasterPlan, destination: URL, sequencePath: String?, appVersion: String) {
        self.plan = plan
        self.destination = destination
        self.sequencePath = sequencePath
        self.appVersion = appVersion
    }

    /// Runs the export; returns the export folder. `progress` gets 0...1 and what is being written.
    public func run(isCancelled: @escaping () -> Bool = { false },
                    progress: (Double, String) -> Void = { _, _ in }) throws -> URL {
        guard plan.canExport else { throw TapeError.unreadable(destination, plan.blockers.joined(separator: "\n")) }
        let fm = FileManager.default
        let temp = destination.appendingPathComponent(".tape-premaster-\(UUID().uuidString).partial")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        do {
            let url = try write(into: temp, isCancelled: isCancelled, progress: progress)
            return url
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private func write(into temp: URL, isCancelled: @escaping () -> Bool, progress: (Double, String) -> Void) throws -> URL {
        let fm = FileManager.default
        let delivery = temp.appendingPathComponent(plan.deliveryName)
        try fm.createDirectory(at: delivery, withIntermediateDirectories: true)
        var plan = self.plan
        let total = Double(max(plan.totalFrames, 1))
        var done: Int64 = 0

        // Measure what the list had not measured yet, for the tracklist.
        for i in plan.tracks.indices where plan.tracks[i].measurement == nil {
            if isCancelled() { throw CancellationError() }
            progress(0, "Measuring \(plan.tracks[i].entry.title)")
            plan.tracks[i].measurement = try? SequenceMeasurement.measure(reader(plan.tracks[i]), isCancelled: isCancelled)
        }
        for i in plan.cleans.indices where plan.cleans[i].measurement == nil {
            if isCancelled() { throw CancellationError() }
            progress(0, "Measuring the clean of \(plan.cleans[i].entry.title)")
            plan.cleans[i].measurement = try? SequenceMeasurement.measure(reader(plan.cleans[i]), isCancelled: isCancelled)
        }
        for i in plan.references.indices where plan.references[i].measurement == nil {
            if isCancelled() { throw CancellationError() }
            progress(0, "Measuring the master of \(plan.references[i].entry.title)")
            plan.references[i].measurement = try? SequenceMeasurement.measure(reader(plan.references[i]), isCancelled: isCancelled)
        }
        for s in plan.sides.indices {
            plan.sides[s].tracks = plan.sides[s].tracks.map { t in plan.tracks.first { $0.entry.id == t.entry.id } ?? t }
        }
        for s in plan.cleanSides.indices {
            plan.cleanSides[s].tracks = plan.cleanSides[s].tracks.map { t in plan.cleans.first { $0.entry.id == t.entry.id } ?? t }
        }

        func writeFile(_ final: URL, format t: PremasterTrack, _ body: (PremasterWAVWriter) throws -> Void) throws {
            let partial = final.deletingLastPathComponent().appendingPathComponent("." + final.lastPathComponent + ".partial")
            let (bits, float) = PremasterWAVWriter.outputFormat(t.file)
            let writer = try PremasterWAVWriter(url: partial, sampleRate: t.file.sampleRate, bitDepth: bits, isFloat: float,
                                                channels: t.file.channelCount)
            do {
                try body(writer)
                try writer.finish()
            } catch {
                writer.abandon()
                throw error
            }
            try fm.moveItem(at: partial, to: final)
        }
        func copyTrack(_ t: PremasterTrack, to writer: PremasterWAVWriter) throws {
            try reader(t).read(isCancelled: isCancelled) { channels, count, _ in
                try writer.write(channels, count: count)
                done += Int64(count)
                progress(Double(done) / total, t.entry.title)
            }
        }

        if plan.options.tracks {
            let dir = delivery.appendingPathComponent("tracks")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            for t in plan.tracks + plan.cleans {
                try writeFile(dir.appendingPathComponent(t.fileName), format: t) { w in
                    try copyTrack(t, to: w)
                    if plan.options.gapMode == .silenceAtEnd {
                        try w.writeSilence(frames: t.gapFrames)
                        done += t.gapFrames
                    }
                }
            }
        }
        if !plan.references.isEmpty {
            let dir = delivery.appendingPathComponent("reference-masters")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            for t in plan.references {
                try writeFile(dir.appendingPathComponent(t.fileName), format: t) { w in
                    try copyTrack(t, to: w)
                    if plan.options.gapMode == .silenceAtEnd {
                        try w.writeSilence(frames: t.gapFrames)
                        done += t.gapFrames
                    }
                }
            }
        }
        if !plan.writtenSides.isEmpty || !plan.writtenCleanSides.isEmpty {
            let dir = delivery.appendingPathComponent("sides")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            for side in plan.writtenSides + plan.writtenCleanSides {
                guard let first = side.tracks.first else { continue }
                try writeFile(dir.appendingPathComponent(side.fileName), format: first) { w in
                    for (i, t) in side.tracks.enumerated() {
                        try copyTrack(t, to: w)
                        if i < side.tracks.count - 1 {
                            try w.writeSilence(frames: t.gapFrames)
                            done += t.gapFrames
                        }
                    }
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        try Data(plan.tracklist().utf8).write(to: delivery.appendingPathComponent("tracklist.txt"), options: .withoutOverwriting)

        // The final name: the first free number, taken at the very end so nothing is ever overwritten.
        var number = plan.nextNumber(in: destination)
        while true {
            let folder = plan.folderName(number)
            let reference = temp.appendingPathComponent(plan.referenceName(number))
            try? fm.removeItem(at: reference)
            try Data(plan.reference(folder: folder, sequencePath: sequencePath, appVersion: appVersion).utf8)
                .write(to: reference, options: .withoutOverwriting)
            let final = destination.appendingPathComponent(folder)
            do {
                try fm.moveItem(at: temp, to: final)
                progress(1, "Done")
                return final
            } catch where fm.fileExists(atPath: final.path) {
                try? fm.removeItem(at: reference)
                number += 1
            }
        }
    }

    private func reader(_ t: PremasterTrack) -> SequenceTrackReader {
        SequenceTrackReader(take: t.take)
    }
}
