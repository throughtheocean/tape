import AVFoundation
import CryptoKit
import Foundation

/// A file a sequence entry plays, as it was when the sequence last knew it: where it is, its size and date, and its
/// format. Nothing in a sequence ever writes to it.
public struct SequenceFile: Codable, Equatable, Hashable, Sendable {
    public var path: String
    public var bookmark: Data?
    public var size: Int64
    public var modified: Date
    public var sampleRate: Double
    public var channelCount: Int
    public var frameCount: Int64
    /// Bits per sample of the stored audio; 0 for formats without one (MP3, AAC).
    public var bitDepth: Int
    public var isFloat: Bool
    /// Where the file is from the folder the `.tape` package is in, when it is in that folder or below; written at
    /// save and tried first at open, so a moved or copied album folder still finds it. Optional, so no format change.
    public var relativePath: String?
    /// In a self-contained copy: where the file is inside the package (`files/…`), tried first at open, so the copy
    /// can be moved or renamed. Optional, as `relativePath`.
    public var inPackage: String?
    /// In a self-contained copy: `consolidated`, with the original's path, bookmark, size and date when it was copied.
    public var origin: SourceRef.Origin?

    public init(path: String, bookmark: Data?, size: Int64, modified: Date, sampleRate: Double, channelCount: Int,
                frameCount: Int64, bitDepth: Int, isFloat: Bool) {
        self.path = path
        self.bookmark = bookmark
        self.size = size
        self.modified = modified
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.bitDepth = bitDepth
        self.isFloat = isFloat
    }

    /// Reads format, size and date of the file at `url`.
    public static func read(_ url: URL, bookmark: Data? = nil) throws -> SequenceFile {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw TapeError.unreadable(url, error.localizedDescription)
        }
        let stamp = try FileStamp(url: url)
        let (bits, isFloat) = Self.storedDepth(file.fileFormat.streamDescription.pointee)
        return SequenceFile(path: url.path, bookmark: bookmark ?? TapePackage.bookmark(for: url), size: stamp.size,
                            modified: stamp.modified, sampleRate: file.fileFormat.sampleRate,
                            channelCount: Int(file.fileFormat.channelCount), frameCount: file.length, bitDepth: bits,
                            isFloat: isFloat)
    }

    /// Bit depth of PCM, FLAC and ALAC data; 0 for lossy formats.
    static func storedDepth(_ d: AudioStreamBasicDescription) -> (Int, Bool) {
        switch d.mFormatID {
        case kAudioFormatLinearPCM:
            return (Int(d.mBitsPerChannel), d.mFormatFlags & kAudioFormatFlagIsFloat != 0)
        case kAudioFormatFLAC, kAudioFormatAppleLossless:
            // Both carry the source depth in the flags: 1 is 16 bit, 2 is 20, 3 is 24, 4 is 32.
            let bits: [UInt32: Int] = [1: 16, 2: 20, 3: 24, 4: 32]
            return (bits[d.mFormatFlags] ?? 0, false)
        default:
            return (d.mBitsPerChannel > 0 ? Int(d.mBitsPerChannel) : 0, false)
        }
    }

    public var fileName: String { (path as NSString).lastPathComponent }
    public var baseName: String { (fileName as NSString).deletingPathExtension }
    public var stamp: FileStamp { FileStamp(size: size, modified: modified) }

    /// Where the file is now: the bookmark first, so a moved file is found, then the path.
    public func resolvedURL() -> URL {
        if let bookmark, let url = TapePackage.resolveBookmark(bookmark) { return url }
        return URL(fileURLWithPath: path)
    }

    /// Stable id of this version of the file, for caches: the same path, size and date give the same id.
    public var versionID: UUID {
        var hasher = SHA256()
        hasher.update(data: Data(path.utf8))
        withUnsafeBytes(of: size) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: modified.timeIntervalSinceReferenceDate) { hasher.update(bufferPointer: $0) }
        let bytes = Array(hasher.finalize())
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6] & 0x0F | 0x50, bytes[7],
                           bytes[8] & 0x3F | 0x80, bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The file's content as far as its stamp tells, without its path: a file moved or located elsewhere keeps it, a
    /// new bounce gets another. What an alignment was found or confirmed for.
    public var contentID: UUID {
        var hasher = SHA256()
        withUnsafeBytes(of: size) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: modified.timeIntervalSinceReferenceDate) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: frameCount) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sampleRate) { hasher.update(bufferPointer: $0) }
        let bytes = Array(hasher.finalize())
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6] & 0x0F | 0x50, bytes[7],
                           bytes[8] & 0x3F | 0x80, bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The same file as a source the loader can open at another rate.
    public func sourceRef(id: UUID) -> SourceRef {
        SourceRef(id: id, name: fileName, location: .external(path: path, bookmark: bookmark), sampleRate: sampleRate,
                  channelCount: channelCount, frameCount: frameCount)
    }
}

/// Size and modification date of a file, which tell a new bounce over the old one.
public struct FileStamp: Codable, Equatable, Hashable, Sendable {
    public var size: Int64
    public var modified: Date

    public init(size: Int64, modified: Date) {
        self.size = size
        self.modified = modified
    }

    public init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        size = Int64(values.fileSize ?? 0)
        modified = values.contentModificationDate ?? .distantPast
    }

    /// Dates within a millisecond count as equal, so a round trip through JSON does not read as a change.
    public func matches(_ other: FileStamp) -> Bool {
        size == other.size && abs(modified.timeIntervalSince(other.modified)) < 0.001
    }
}

/// Which file of a row plays and is shown: the master (the row's `file`), its pre-master or its clean version.
public enum SequenceVersion: String, Codable, Sendable, CaseIterable {
    case master, premaster, clean

    public var title: String {
        switch self {
        case .master: return "Master"
        case .premaster: return "Pre-master"
        case .clean: return "Clean"
        }
    }

    /// "master", "pre-master", "clean", inside a sentence.
    public var word: String { self == .premaster ? "pre-master" : rawValue }

    /// The versions a row may have besides its master, each placed against the master by an offset.
    public static let aligned: [SequenceVersion] = [.premaster, .clean]
}

/// The pre-master of a row: the same music without the limiter, in its own file, which starts and ends elsewhere.
/// `offset` places it: the time in the pre-master where the master's first sample sits. Nothing shifts, stretches or
/// resamples either file because of it; it only says where the row's range, trims and fades land in the pre-master.
/// A row's clean version (the take without the master bus chain) is held the same way, its offset also against the
/// master.
public struct PremasterSource: Codable, Equatable, Hashable, Sendable {
    public var file: SequenceFile
    /// Seconds, signed: negative when the master starts before the pre-master does. Nil until found or set.
    public var offset: Double?
    /// How clearly the last automatic match found `offset`, 0 to 1. Nil before the first run.
    public var confidence: Double?
    /// Set in Align Pre-master: kept until changed there; an automatic run does not overwrite it unless asked to.
    public var setByHand: Bool
    /// The master's and pre-master's content (`SequenceFile.contentID`) the offset was found, set or confirmed for.
    /// A new bounce or replacement of either is aligned again; an offset set by hand is kept but marked for checking.
    public var alignedVersions: [UUID]?
    /// Where master and pre-master stop following each other, for the files and offset it was found for.
    public var difference: PremasterDifference?
    /// The last automatic match found two places fitting almost equally; `offset` is the better one. For the files
    /// of `alignedVersions`, like the match; a new match replaces it, an offset set by hand ends it.
    public var closeCall: PremasterCloseCall?

    public init(file: SequenceFile, offset: Double? = nil, confidence: Double? = nil, setByHand: Bool = false,
                alignedVersions: [UUID]? = nil, difference: PremasterDifference? = nil, closeCall: PremasterCloseCall? = nil) {
        self.file = file
        self.offset = offset
        self.confidence = confidence
        self.setByHand = setByHand
        self.alignedVersions = alignedVersions
        self.difference = difference
        self.closeCall = closeCall
    }

    /// Whether `offset` is used: set by hand, found by a clear automatic match, or the better place of a close call.
    public var isAligned: Bool {
        guard offset != nil else { return false }
        return setByHand || closeCall != nil || (confidence ?? 0) >= PremasterAlignment.clearConfidence
    }

    /// A close call not confirmed yet.
    public var isCloseCall: Bool { !setByHand && closeCall.map { !$0.confirmed } ?? false }

    /// The automatic match `match` for `versions` becomes the offset; it is no longer set by hand.
    public mutating func take(_ match: PremasterAlignment.Match, versions: [UUID]?) {
        offset = match.offset
        confidence = match.confidence
        setByHand = false
        alignedVersions = versions
        closeCall = match.alternative.map { PremasterCloseCall(other: $0, gap: match.correlation - match.runnerUp) }
    }

    private enum Keys: String, CodingKey { case file, offset, confidence, setByHand, alignedVersions, difference, closeCall }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        file = try c.decode(SequenceFile.self, forKey: .file)
        offset = try c.decodeIfPresent(Double.self, forKey: .offset)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence)
        setByHand = try c.decodeIfPresent(Bool.self, forKey: .setByHand) ?? false
        alignedVersions = try c.decodeIfPresent([UUID].self, forKey: .alignedVersions)
        difference = try c.decodeIfPresent(PremasterDifference.self, forKey: .difference)
        closeCall = try c.decodeIfPresent(PremasterCloseCall.self, forKey: .closeCall)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(file, forKey: .file)
        try c.encodeIfPresent(offset, forKey: .offset)
        try c.encodeIfPresent(confidence, forKey: .confidence)
        if setByHand { try c.encode(true, forKey: .setByHand) }
        try c.encodeIfPresent(alignedVersions, forKey: .alignedVersions)
        try c.encodeIfPresent(difference, forKey: .difference)
        try c.encodeIfPresent(closeCall, forKey: .closeCall)
    }
}

/// Two places of a pre-master fitting its master almost equally: the offset plays, `other` is the second place.
/// Waits for a Confirm (which says the offset is the right one) before the export takes it.
public struct PremasterCloseCall: Codable, Equatable, Hashable, Sendable {
    /// Seconds, as `PremasterSource.offset`.
    public var other: Double
    /// How much better the offset fits than `other` (`Match.correlation` less `runnerUp`).
    public var gap: Double
    public var confirmed: Bool

    public init(other: Double, gap: Double, confirmed: Bool = false) {
        self.other = other
        self.gap = gap
        self.confirmed = confirmed
    }
}

/// The difference check of one pair of files at one offset: where the master and its pre-master stop following
/// each other, in seconds of the master, and whether that was confirmed. A confirmation belongs to these files: when
/// either changes the check runs again and the confirmation is gone.
public struct PremasterDifference: Codable, Equatable, Hashable, Sendable {
    public struct Span: Codable, Equatable, Hashable, Sendable {
        public var start: Double
        public var end: Double
        public init(start: Double, end: Double) { self.start = start; self.end = end }
    }

    /// The master's and pre-master's `contentID` it was found for.
    public var versions: [UUID]
    public var offset: Double
    public var spans: [Span]
    /// The last span runs to the end of the master: probably a different edit.
    public var toEnd: Bool
    public var confirmed: Bool

    public init(versions: [UUID], offset: Double, spans: [Span], toEnd: Bool = false, confirmed: Bool = false) {
        self.versions = versions
        self.offset = offset
        self.spans = spans
        self.toEnd = toEnd
        self.confirmed = confirmed
    }

    public var differs: Bool { !spans.isEmpty }

    /// Whether it was found for these files at this offset.
    public func holds(versions: [UUID], offset: Double) -> Bool {
        self.versions == versions && abs(self.offset - offset) < 1e-7
    }

    /// The same finding: a confirmation of one carries over to the other.
    public func sameFinding(_ other: PremasterDifference) -> Bool {
        versions == other.versions && toEnd == other.toEnd && spans.count == other.spans.count
            && zip(spans, other.spans).allSatisfy { abs($0.start - $1.start) < 0.01 && abs($0.end - $1.end) < 0.01 }
    }

    /// "0:25–0:30, 0:40–0:45", or "from 0:30 to the end" for a last span that runs to the end.
    public var text: String {
        func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
        return spans.enumerated().map { i, s in
            toEnd && i == spans.count - 1 ? "from \(clock(s.start)) to the end" : "\(clock(s.start))–\(clock(s.end))"
        }.joined(separator: ", ")
    }

    /// "at 0:25–0:30", or "from 0:30 to the end".
    public var place: String { toEnd && spans.count == 1 ? text : "at \(text)" }

    /// What the row says.
    public var warning: String {
        guard differs else { return "" }
        if toEnd && spans.count == 1 { return "differs \(text). Probably a different edit." }
        return "differs from the master \(place)" + (toEnd ? ". Probably a different edit." : "")
    }

    private enum Keys: String, CodingKey { case versions, offset, spans, toEnd, confirmed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        versions = try c.decode([UUID].self, forKey: .versions)
        offset = try c.decode(Double.self, forKey: .offset)
        spans = try c.decodeIfPresent([Span].self, forKey: .spans) ?? []
        toEnd = try c.decodeIfPresent(Bool.self, forKey: .toEnd) ?? false
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(versions, forKey: .versions)
        try c.encode(offset, forKey: .offset)
        if !spans.isEmpty { try c.encode(spans, forKey: .spans) }
        if toEnd { try c.encode(true, forKey: .toEnd) }
        if confirmed { try c.encode(true, forKey: .confirmed) }
    }
}

public extension PremasterAlignment.Difference {
    /// What a row keeps of this check, for `versions` at `offset`; a confirmation of `previous` carries over when the
    /// finding is the same for the same files.
    func stored(versions: [UUID], offset: Double, previous: PremasterDifference?) -> PremasterDifference {
        var d = PremasterDifference(versions: versions, offset: offset,
                                    spans: ranges.map { .init(start: $0.lowerBound, end: $0.upperBound) }, toEnd: toEnd)
        if let previous, previous.confirmed, previous.sameFinding(d) { d.confirmed = true }
        return d
    }
}

/// One track of a sequence: a whole file with its trims, fades, title, the gap after it and a note.
/// Trims and fade lengths are frames of the master file at its own rate, so an export can name exact samples; the
/// pre-master gets them through its offset.
public struct SequenceEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// The master: what the row plays with the switch on Master, and the time base of trims and fades.
    /// Set inside TapeCore only: a row in a project changes its files through the calls on `Project`.
    public internal(set) var file: SequenceFile
    /// The same music without the limiter, optional.
    public internal(set) var premaster: PremasterSource?
    /// The same take without the master bus chain, optional. Its offset is against the master too.
    public internal(set) var clean: PremasterSource?
    /// What the export names the track. Starts as the file name without extension.
    public var title: String
    /// First file frame played.
    public var trimStart: Int64
    /// One past the last file frame played, counted from the start of the file; nil plays to the end of the file.
    public var trimEnd: Int64?
    /// Lengths in file frames.
    public var fadeIn: Fade
    public var fadeOut: Fade
    /// Seconds of silence after the track. Signed, so overlaps can come later; for now nothing below 0 is set.
    public var gap: Double
    /// One line for the mastering engineer.
    public var note: String

    public init(id: UUID = UUID(), file: SequenceFile, title: String? = nil, trimStart: Int64 = 0, trimEnd: Int64? = nil,
                fadeIn: Fade = .none, fadeOut: Fade = .none, gap: Double = TapeSequence.standardGap, note: String = "",
                premaster: PremasterSource? = nil, clean: PremasterSource? = nil) {
        self.id = id
        self.file = file
        self.premaster = premaster
        self.clean = clean
        self.title = title ?? Self.title(for: file)
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.gap = gap
        self.note = note
    }

    private enum Keys: String, CodingKey { case id, file, title, trimStart, trimEnd, fadeIn, fadeOut, gap, note, premaster, clean }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UUID.self, forKey: .id)
        file = try c.decode(SequenceFile.self, forKey: .file)
        premaster = try c.decodeIfPresent(PremasterSource.self, forKey: .premaster)
        clean = try c.decodeIfPresent(PremasterSource.self, forKey: .clean)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? Self.title(for: file)
        trimStart = try c.decodeIfPresent(Int64.self, forKey: .trimStart) ?? 0
        trimEnd = try c.decodeIfPresent(Int64.self, forKey: .trimEnd)
        fadeIn = try c.decodeIfPresent(Fade.self, forKey: .fadeIn) ?? .none
        fadeOut = try c.decodeIfPresent(Fade.self, forKey: .fadeOut) ?? .none
        gap = try c.decodeIfPresent(Double.self, forKey: .gap) ?? TapeSequence.standardGap
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(file, forKey: .file)
        try c.encode(title, forKey: .title)
        try c.encode(trimStart, forKey: .trimStart)
        try c.encodeIfPresent(trimEnd, forKey: .trimEnd)
        try c.encode(fadeIn, forKey: .fadeIn)
        try c.encode(fadeOut, forKey: .fadeOut)
        try c.encode(gap, forKey: .gap)
        try c.encode(note, forKey: .note)
        try c.encodeIfPresent(premaster, forKey: .premaster)
        try c.encodeIfPresent(clean, forKey: .clean)
    }

    /// The pre-master or the clean version; nil for the master and for a version the row does not have.
    public func source(_ version: SequenceVersion) -> PremasterSource? {
        switch version {
        case .master: return nil
        case .premaster: return premaster
        case .clean: return clean
        }
    }

    mutating func setSource(_ version: SequenceVersion, _ source: PremasterSource?) {
        switch version {
        case .master: break
        case .premaster: premaster = source
        case .clean: clean = source
        }
    }

    /// The versions the row has: "M P C", "M P", "M C", "M".
    public var versionBadge: String {
        (["M"] + SequenceVersion.aligned.filter { self.source($0) != nil }.map { $0 == .premaster ? "P" : "C" }).joined(separator: " ")
    }

    /// The title a row gets from its master file. A row whose title is still this one follows its master: Replace
    /// File and Locate give it the new file's; any other title was entered and stays.
    public static func title(for file: SequenceFile) -> String { file.baseName }

    /// The title of `new` when the row's title is the one `old` gave, else the row's own.
    func title(replacing old: SequenceFile, with new: SequenceFile) -> String {
        title == Self.title(for: old) ? Self.title(for: new) : title
    }

    /// The played part of a file of `frameCount` frames: the trims clamped to the file.
    public func playedRange(frameCount: Int64) -> SampleRange {
        let start = min(max(trimStart, 0), frameCount)
        let end = min(max(trimEnd ?? frameCount, start), frameCount)
        return SampleRange(start: start, end: end)
    }
}

/// A row of the sequence list: a track, or a side break between two tracks.
public enum SequenceItem: Equatable, Hashable, Sendable, Identifiable {
    case track(SequenceEntry)
    case sideBreak(id: UUID)

    public var id: UUID {
        switch self {
        case let .track(e): return e.id
        case let .sideBreak(id): return id
        }
    }

    public var entry: SequenceEntry? {
        if case let .track(e) = self { return e }
        return nil
    }
}

extension SequenceItem: Codable {
    private enum Keys: String, CodingKey { case sideBreak }

    /// A track is stored as its entry's fields, a side break as `{"sideBreak": id}`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let id = try c.decodeIfPresent(UUID.self, forKey: .sideBreak) {
            self = .sideBreak(id: id)
        } else {
            self = .track(try SequenceEntry(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .track(e):
            try e.encode(to: encoder)
        case let .sideBreak(id):
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id, forKey: .sideBreak)
        }
    }
}

/// How long a side may run before its header warns. Guide values; each sequence can change them.
public struct SideTarget: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case lp33, lp45, free

        public var title: String {
            switch self {
            case .lp33: return "12 inch, 33 rpm"
            case .lp45: return "12 inch, 45 rpm"
            case .free: return "Free"
            }
        }

        public var standardSeconds: Double {
            switch self {
            case .lp33: return 20 * 60
            case .lp45: return 13 * 60
            case .free: return 20 * 60
            }
        }
    }

    public var kind: Kind
    public var seconds: Double

    public init(kind: Kind = .lp33, seconds: Double? = nil) {
        self.kind = kind
        self.seconds = seconds ?? kind.standardSeconds
    }
}

/// An ordered list of whole tracks with gaps, side breaks, artist and album. Lives in `Project.sequence`.
public struct TapeSequence: Codable, Equatable, Sendable {
    public static let standardGap = 2.0

    public var artist: String
    public var album: String
    /// The gap a new entry starts with, in seconds.
    public var defaultGap: Double
    public var sideTarget: SideTarget
    public var items: [SequenceItem]
    /// "Note to the engineer": printed at the top of the export's tracklist. Several lines.
    public var engineerNote: String

    public init(artist: String = "", album: String = "", defaultGap: Double = TapeSequence.standardGap,
                sideTarget: SideTarget = SideTarget(), items: [SequenceItem] = [], engineerNote: String = "") {
        self.artist = artist
        self.album = album
        self.defaultGap = defaultGap
        self.sideTarget = sideTarget
        self.items = items
        self.engineerNote = engineerNote
    }

    private enum Keys: String, CodingKey { case artist, album, defaultGap, sideTarget, items, engineerNote }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        defaultGap = try c.decodeIfPresent(Double.self, forKey: .defaultGap) ?? Self.standardGap
        sideTarget = try c.decodeIfPresent(SideTarget.self, forKey: .sideTarget) ?? SideTarget()
        items = try c.decodeIfPresent([SequenceItem].self, forKey: .items) ?? []
        engineerNote = try c.decodeIfPresent(String.self, forKey: .engineerNote) ?? ""
    }

    /// An empty note is left out, so a document without one is written as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(artist, forKey: .artist)
        try c.encode(album, forKey: .album)
        try c.encode(defaultGap, forKey: .defaultGap)
        try c.encode(sideTarget, forKey: .sideTarget)
        try c.encode(items, forKey: .items)
        if !engineerNote.isEmpty { try c.encode(engineerNote, forKey: .engineerNote) }
    }

    /// The tracks in order, without side breaks.
    public var entries: [SequenceEntry] { items.compactMap(\.entry) }

    public func entry(_ id: UUID) -> SequenceEntry? { entries.first { $0.id == id } }

    public func itemIndex(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    public var hasSideBreaks: Bool { items.contains { if case .sideBreak = $0 { return true } else { return false } } }

    /// The rate playback runs at: the one most tracks have, the earlier track's on a tie. Nil without tracks.
    public var playbackRate: Double? {
        var counts: [Double: Int] = [:]
        var order: [Double] = []
        for e in entries {
            if counts[e.file.sampleRate] == nil { order.append(e.file.sampleRate) }
            counts[e.file.sampleRate, default: 0] += 1
        }
        return order.max { counts[$0]! < counts[$1]! || (counts[$0]! == counts[$1]! && order.firstIndex(of: $0)! > order.firstIndex(of: $1)!) }
    }
}
