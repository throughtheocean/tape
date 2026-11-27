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

    public init(tracks: Bool = true, sides: Bool = true, numberBySide: Bool = true, gapMode: GapMode = .tracklistOnly,
                trackPattern: String = PremasterNaming.trackPattern, sidePattern: String = PremasterNaming.sidePattern) {
        self.tracks = tracks
        self.sides = sides
        self.numberBySide = numberBySide
        self.gapMode = gapMode
        self.trackPattern = trackPattern
        self.sidePattern = sidePattern
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PremasterOptions()
        tracks = try c.decodeIfPresent(Bool.self, forKey: .tracks) ?? d.tracks
        sides = try c.decodeIfPresent(Bool.self, forKey: .sides) ?? d.sides
        numberBySide = try c.decodeIfPresent(Bool.self, forKey: .numberBySide) ?? d.numberBySide
        gapMode = (try? c.decodeIfPresent(GapMode.self, forKey: .gapMode)) ?? d.gapMode
        trackPattern = try c.decodeIfPresent(String.self, forKey: .trackPattern) ?? d.trackPattern
        sidePattern = try c.decodeIfPresent(String.self, forKey: .sidePattern) ?? d.sidePattern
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

/// One track file of a pre-master export and what the tracklist and reference say about it.
public struct PremasterTrack: Sendable {
    public var entry: SequenceEntry
    /// What is written: the master's played part, or the pre-master's placed through the offset.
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

    public var rate: Double { file.sampleRate }
    public var length: Int64 { range.length }
}

public struct PremasterSide: Sendable {
    public var letter: String
    /// With ".wav".
    public var fileName: String
    public var tracks: [PremasterTrack]
    /// Why its file is not written (its tracks differ in format); nil when it is.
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
    /// The checks' findings for the sheet.
    public var issues: [SequenceIssue]
    /// Names that two or more files would share, with whose they are.
    public var duplicates: [String]
    /// What stops the export as a whole: missing files, clashing names, nothing to write.
    public var blockers: [String]

    public var canExport: Bool { blockers.isEmpty }
    public var writesTracks: Bool { options.tracks }
    public var writtenSides: [PremasterSide] { sides.filter { $0.blockedReason == nil } }

    /// `file`, `missing`, `changed` and `measurement` describe the masters. With `premaster` (when any row has one)
    /// every row exports its pre-master take; a row that cannot blocks the export with its reason, and `measurement`,
    /// `changed` and the checks are then about the pre-masters.
    public static func make(_ sequence: TapeSequence, options: PremasterOptions, timeline: SequenceTimeline?,
                            file: (SequenceEntry) -> SequenceFile, missing: (SequenceEntry) -> Bool,
                            changed: (SequenceEntry) -> Bool = { _ in false },
                            measurement: (SequenceEntry) -> SequenceMeasurement?,
                            premaster: ((SequenceEntry) -> PremasterExportRow)? = nil, date: Date = Date()) -> PremasterPlan {
        let sided = sequence.isSided
        let sideNumbers = sequence.numbers(bySide: true)
        let plainNumbers = sequence.numbers(bySide: false)
        let letters = sequence.sideLetters
        var tracks: [PremasterTrack] = []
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
        let exported: (SequenceEntry) -> SequenceFile = { takes[$0.id]?.file ?? file($0) }
        for side in sequence.sides {
            var start: Int64 = 0
            for (i, id) in side.entryIDs.enumerated() {
                guard let e = sequence.entry(id), let take = takes[id] else { continue }
                let f = take.file
                let range = take.range
                let isLast = e.id == entries.last?.id
                let gap = isLast ? 0 : Int64((max(0, e.gap) * f.sampleRate).rounded())
                let number = (sided ? sideNumbers[id] : plainNumbers[id]) ?? ""
                let nameNumber = (sided && options.numberBySide ? sideNumbers[id] : plainNumbers[id]) ?? ""
                let name = PremasterNaming.name(options.trackPattern, nr: nameNumber, artist: sequence.artist,
                                                album: sequence.album, title: e.title, side: letters[id] ?? "") + ".wav"
                tracks.append(PremasterTrack(entry: e, take: take, master: file(e), file: f, number: number, nameNumber: nameNumber,
                                             side: sided ? side.letter : "", fileName: name, range: range, gapFrames: gap,
                                             startWithinSide: start, lastOfSide: i == side.entryIDs.count - 1,
                                             measurement: blockedRows[id] == nil ? measurement(e) : nil))
                start += range.length + gap
            }
        }
        let isPremaster = premaster != nil
        let unusable: (SequenceEntry) -> Bool = { isPremaster ? blockedRows[$0.id] != nil : missing($0) }
        var sides: [PremasterSide] = []
        if sided && options.sides {
            let formatIssues = SequenceChecks.sideFormatIssues(sequence, file: exported, missing: unusable)
            for side in sequence.sides {
                let name = PremasterNaming.name(options.sidePattern, artist: sequence.artist, album: sequence.album,
                                                side: side.letter) + ".wav"
                let blocked = formatIssues.first { if case let .sideFormats(s, _) = $0.kind { return s == side.letter }; return false }
                sides.append(PremasterSide(letter: side.letter, fileName: name,
                                           tracks: tracks.filter { side.entryIDs.contains($0.entry.id) },
                                           blockedReason: blocked?.text))
            }
        }
        var issues = SequenceChecks.run(sequence, timeline: timeline, file: exported,
                                        measurement: { blockedRows[$0.id] == nil ? measurement($0) : nil }, missing: unusable,
                                        changed: changed, coverage: { takes[$0.id]?.coverageWarnings ?? [] })
        var blockers: [String] = []
        if premaster == nil {
            for e in entries where missing(e) { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): file missing (\(e.file.path))") }
        } else {
            // The blocked rows say why themselves; a check's "file missing" would name the master.
            issues.removeAll { $0.kind == .missingFile }
            for e in entries { if let why = blockedRows[e.id] { blockers.append("\(sideNumbers[e.id] ?? "") \(e.title): \(why)") } }
        }
        var duplicates: [String] = []
        func clashes(_ names: [(String, String)], _ kind: String) {
            let groups = Dictionary(grouping: names) { $0.0.lowercased() }
            for (_, group) in groups.sorted(by: { $0.key < $1.key }) where group.count > 1 {
                duplicates.append("\(group[0].0) would be written by \(group.map(\.1).joined(separator: ", "))")
            }
        }
        if options.tracks { clashes(tracks.map { ($0.fileName, "\($0.number) \($0.entry.title)") }, "track") }
        if !sides.isEmpty { clashes(sides.map { ($0.fileName, "side \($0.letter)") }, "side") }
        blockers += duplicates.map { "Same name twice: \($0)" }
        if entries.isEmpty { blockers.append("The sequence has no tracks.") }
        if !options.tracks && (sides.isEmpty || !sides.contains { $0.blockedReason == nil }) {
            blockers.append(sided ? "Nothing to write: tracks are off and no side file can be written." : "Nothing to write: tracks are off.")
        }
        return PremasterPlan(options: options, artist: sequence.artist, album: sequence.album, date: date, sided: sided,
                             version: premaster == nil ? .master : .premaster, tracks: tracks, sides: sides, issues: issues,
                             duplicates: duplicates, blockers: blockers)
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

    /// Every file the export writes with the length it will have (nil for the tracklist).
    public var files: [(path: String, length: String?)] {
        var out: [(path: String, length: String?)] = [("\(deliveryName)/tracklist.txt", nil)]
        if options.tracks {
            out += tracks.map { t in
                let frames = t.length + (options.gapMode == .silenceAtEnd ? t.gapFrames : 0)
                return ("\(deliveryName)/tracks/\(t.fileName)", Self.time(frames, rate: t.rate))
            }
        }
        out += writtenSides.map { ("\(deliveryName)/sides/\($0.fileName)", Self.time($0.length, rate: $0.rate)) }
        return out
    }

    /// Frames to write in all, for progress.
    public var totalFrames: Int64 {
        (options.tracks ? tracks.reduce(0) { $0 + $1.length + (options.gapMode == .silenceAtEnd ? $1.gapFrames : 0) } : 0)
            + writtenSides.reduce(0) { $0 + $1.length }
    }
}

// MARK: - Text files

extension PremasterPlan {
    static let headline = "Pre-master. No limiting, no normalising, no dither, no sample rate conversion applied on export."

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

    /// tracklist.txt, for the engineer.
    public func tracklist() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        var lines = [Self.headline, "", "Artist:  \(artist)", "Album:   \(album)", "Date:    \(df.string(from: date))", ""]
        let header = ["Nr", "Title", "File", "Length", "Gap after", "Start in side", "Format", "Sample peak", "True peak", "Loudness", "Note"]
        var groups: [(String, [PremasterTrack])] = []
        for t in tracks {
            let title = sided ? "Side \(t.side)" : "Tracks"
            if groups.last?.0 == title { groups[groups.count - 1].1.append(t) } else { groups.append((title, [t])) }
        }
        var rows: [[String]] = [header]
        var groupRows: [(title: String, range: Range<Int>, total: String)] = []
        for (title, group) in groups {
            let start = rows.count
            for t in group {
                let m = t.measurement
                let fileName: String = options.tracks ? t.fileName : "–"
                let gap: String = t.lastOfSide && sided ? "–" : String(format: "%.1f s", Double(t.gapFrames) / t.rate)
                var row: [String] = [t.number, t.entry.title, fileName, Self.time(t.length, rate: t.rate), gap]
                row.append(Self.time(t.startWithinSide, rate: t.rate))
                row.append(SequenceChecks.fullFormatText(t.file))
                row.append(Self.db(m?.samplePeakDB, "dBFS"))
                row.append(Self.db(m?.truePeakDB, "dBTP"))
                row.append(Self.db(m?.integratedLUFS, "LUFS"))
                row.append(t.entry.note)
                rows.append(row)
            }
            let length = group.enumerated().reduce(Int64(0)) { s, t in s + t.element.length + (t.offset < group.count - 1 ? t.element.gapFrames : 0) }
            let rate = group.first?.rate ?? 48000
            groupRows.append((title, start..<rows.count,
                              "\(title) total: \(Self.time(length, rate: rate)), \(group.count) track\(group.count == 1 ? "" : "s"), gaps inside included"))
        }
        let formatted = Self.table(rows, right: [3, 4, 5, 7, 8, 9])
        for g in groupRows {
            lines.append(g.title)
            lines.append(formatted[0])
            lines.append(String(repeating: "-", count: formatted[0].count))
            lines += formatted[g.range]
            lines.append(g.total)
            lines.append("")
        }
        if !writtenSides.isEmpty || sides.contains(where: { $0.blockedReason != nil }) {
            lines.append("Side files")
            for s in sides {
                lines.append(s.blockedReason == nil ? "  \(s.letter)  \(s.fileName)  \(Self.time(s.length, rate: s.rate))"
                             : "  \(s.letter)  not written: its tracks differ in format")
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
            if t.take.version == .premaster, let p = t.entry.premaster {
                let mrate = max(t.master.sampleRate, 1)
                let played = t.entry.playedRange(frameCount: t.master.frameCount)
                out.append("\(indent)Exported:    the pre-master")
                out += describe(t.file, "Pre-master:  ", indent: indent)
                out += describe(t.master, "Master:      ", indent: indent)
                var offset = String(format: "%+.5f s", p.offset ?? 0)
                if p.setByHand {
                    offset += ", set by hand"
                } else {
                    offset += ", found" + (p.confidence.map { String(format: " (match score %.2f)", $0) } ?? "")
                    if let c = p.closeCall {
                        offset += String(format: "; %+.5f s fit almost as well, this one was confirmed by ear", c.other)
                    }
                }
                out.append("\(indent)Offset:      \(offset): the master's first sample lies there in the pre-master")
                out.append("\(indent)Master trim: \(Self.time(played.start, rate: mrate)) to \(Self.time(played.end, rate: mrate)) "
                           + "(samples \(played.start) to \(played.end) of the master)")
                out.append("\(indent)Range:       \(Self.time(t.range.start, rate: rate)) to \(Self.time(t.range.end, rate: rate)) "
                           + "(samples \(t.range.start) to \(t.range.end) of the pre-master)")
                for w in t.take.coverageWarnings { out.append("\(indent)Short:       \(w)") }
                if let d = p.difference, d.differs, d.confirmed {
                    let spans = d.spans.map { String(format: "%.2f to %.2f s", $0.start, $0.end) }.joined(separator: ", ")
                    out.append("\(indent)Differs:     \(d.place) of the master (\(spans))\(d.toEnd ? ", probably a different edit" : ""); "
                               + "heard and confirmed for these two files")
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
        for s in plan.sides.indices {
            plan.sides[s].tracks = plan.sides[s].tracks.map { t in plan.tracks.first { $0.entry.id == t.entry.id } ?? t }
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
            for t in plan.tracks {
                try writeFile(dir.appendingPathComponent(t.fileName), format: t) { w in
                    try copyTrack(t, to: w)
                    if plan.options.gapMode == .silenceAtEnd {
                        try w.writeSilence(frames: t.gapFrames)
                        done += t.gapFrames
                    }
                }
            }
        }
        if !plan.writtenSides.isEmpty {
            let dir = delivery.appendingPathComponent("sides")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            for side in plan.writtenSides {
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
