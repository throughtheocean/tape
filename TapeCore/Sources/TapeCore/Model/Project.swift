import Foundation

/// Half open range of session frames.
public struct SampleRange: Codable, Equatable, Hashable, Sendable {
    public var start: Int64
    public var end: Int64

    public init(start: Int64, end: Int64) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    public var length: Int64 { end - start }
    public var isEmpty: Bool { end <= start }

    public func contains(_ frame: Int64) -> Bool { frame >= start && frame < end }

    public func clamped(to other: SampleRange) -> SampleRange {
        SampleRange(start: max(start, other.start), end: max(max(start, other.start), min(end, other.end)))
    }
}

public enum FadeShape: String, Codable, CaseIterable, Sendable {
    case linear, sCurve, log, exp

    /// Neighbour used by the continuous shape blend, in the order linear, S, log, exp.
    public var next: FadeShape? {
        switch self {
        case .linear: return .sCurve
        case .sCurve: return .log
        case .log: return .exp
        case .exp: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .linear: return "Linear"
        case .sCurve: return "S-Curve"
        case .log: return "Logarithmic"
        case .exp: return "Exponential"
        }
    }
}

public struct Fade: Codable, Equatable, Hashable, Sendable {
    /// Length in session frames.
    public var length: Int64
    public var shape: FadeShape
    /// 0 to 1 blend from `shape` towards `shape.next`.
    public var blend: Double

    public init(length: Int64 = 0, shape: FadeShape = .linear, blend: Double = 0) {
        self.length = length
        self.shape = shape
        self.blend = blend
    }

    public static let none = Fade()
}

/// A connected region's link to a region on a magnetic track: it starts `offset` frames after the anchor's start.
public struct Anchor: Codable, Equatable, Hashable, Sendable {
    public var regionId: UUID
    public var offset: Int64

    public init(regionId: UUID, offset: Int64) {
        self.regionId = regionId
        self.offset = offset
    }
}

public struct Region: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Source id of gap regions: silence of any length that keeps a magnetic sequence intact. No source has it.
    public static let gapSourceID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    /// A gap's `sourceIn`, far from 0 so its start can be trimmed earlier as freely as its end later.
    public static let gapOrigin: Int64 = 1 << 40

    public var id: UUID
    public var name: String
    /// The track the region belongs to.
    public var trackId: UUID
    public var sourceId: UUID
    /// First source frame, at session rate.
    public var sourceIn: Int64
    /// One past the last source frame, at session rate.
    public var sourceOut: Int64
    /// Timeline frame of the region start.
    public var position: Int64
    public var gainDB: Double
    public var fadeIn: Fade
    public var fadeOut: Fade
    /// Set on a connected region: it follows its anchor when the anchor moves.
    public var anchor: Anchor?

    public init(id: UUID = UUID(), name: String, trackId: UUID = Track.firstID, sourceId: UUID, sourceIn: Int64, sourceOut: Int64,
                position: Int64, gainDB: Double = 0, fadeIn: Fade = .none, fadeOut: Fade = .none, anchor: Anchor? = nil) {
        self.id = id
        self.name = name
        self.trackId = trackId
        self.sourceId = sourceId
        self.sourceIn = sourceIn
        self.sourceOut = sourceOut
        self.position = position
        self.gainDB = gainDB
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.anchor = anchor
    }

    /// Silence of `length` on `track` at `position`.
    public static func gap(id: UUID = UUID(), track: UUID, position: Int64, length: Int64) -> Region {
        Region(id: id, name: "Gap", trackId: track, sourceId: gapSourceID, sourceIn: gapOrigin, sourceOut: gapOrigin + length,
               position: position)
    }

    public var isGap: Bool { sourceId == Self.gapSourceID }

    public var length: Int64 { sourceOut - sourceIn }
    public var end: Int64 { position + length }
    public var timelineRange: SampleRange { SampleRange(start: position, end: end) }
}

public struct SourceRef: Codable, Equatable, Hashable, Identifiable, Sendable {
    public enum Location: Codable, Equatable, Hashable, Sendable {
        /// File outside the package, referenced by security scoped bookmark with the path as fallback.
        case external(path: String, bookmark: Data?)
        /// File inside the package `sources/` directory.
        case package(fileName: String)
    }

    /// How a file in the package's `sources/` came to be there. Optional, so no format change: older documents and
    /// builds have none, and a file without one counts as audio that exists nowhere else.
    public enum Origin: Codable, Equatable, Hashable, Sendable {
        /// Written by the record engine.
        case recorded
        /// Rendered by a process from source `from`.
        case processed(from: UUID)
        /// Copied by Consolidate from a file outside the package, which had `size` bytes and was modified at
        /// `modified` then. Both are nil in documents of the build before they were kept.
        case consolidated(path: String, bookmark: Data?, size: Int64? = nil, modified: Date? = nil)
    }

    /// Size and modification date of a file, to tell whether it changed.
    public struct FileFacts: Equatable, Sendable {
        public var size: Int64
        public var modified: Date

        public init(size: Int64, modified: Date) {
            self.size = size
            self.modified = modified
        }

        public init?(url: URL) {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
            self.init(size: Int64(size), modified: modified)
        }
    }

    public var id: UUID
    public var name: String
    public var location: Location
    public var origin: Origin?
    /// Native rate of the file.
    public var sampleRate: Double
    public var channelCount: Int
    /// Native frame count of the file.
    public var frameCount: Int64
    /// For recordings: native frames of pre-roll before the moment R was pressed.
    public var preRollFrames: Int64?
    /// For an external file in the folder the `.tape` package is in or below: its place from there, as
    /// `SequenceFile.relativePath`.
    public var relativePath: String?

    public init(id: UUID = UUID(), name: String, location: Location, sampleRate: Double, channelCount: Int, frameCount: Int64,
                preRollFrames: Int64? = nil, origin: Origin? = nil) {
        self.id = id
        self.name = name
        self.location = location
        self.origin = origin
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.preRollFrames = preRollFrames
    }

    /// Pre-roll length in session frames, 0 when the source is not a recording.
    public func sessionPreRoll(sessionRate: Double) -> Int64 {
        guard let preRollFrames, preRollFrames > 0 else { return 0 }
        if sampleRate == sessionRate { return preRollFrames }
        return Int64((Double(preRollFrames) * sessionRate / sampleRate).rounded())
    }

    /// Frame count once read at `sessionRate`.
    public func sessionFrameCount(sessionRate: Double) -> Int64 {
        if sampleRate == sessionRate { return frameCount }
        return Int64((Double(frameCount) * sessionRate / sampleRate).rounded())
    }
}

/// A lane of regions with its mix settings. The regions live in `Project.regions` and point here by `trackId`.
public struct Track: Equatable, Hashable, Identifiable, Sendable {
    /// Id of the first track of a new or migrated document.
    public static let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// Size of the default color palette; `color` is an index into it.
    public static let paletteCount = 8
    /// Gains at or below this are silence, shown as minus infinity.
    public static let silentDB = -120.0
    public static let maxGainDB = 12.0

    public var id: UUID
    public var name: String
    public var color: Int
    public var gainDB: Double
    /// -1 left to 1 right.
    public var pan: Double
    public var mute: Bool
    public var solo: Bool
    /// The regions are one sequence without gaps from `magneticStart`; positions follow from order and lengths.
    public var magnetic: Bool
    /// Where a magnetic track's sequence starts: the first region's position when magnetic was switched on,
    /// moved by dragging the first region in time.
    public var magneticStart: Int64

    public init(id: UUID = UUID(), name: String, color: Int = 0, gainDB: Double = 0, pan: Double = 0,
                mute: Bool = false, solo: Bool = false, magnetic: Bool = false, magneticStart: Int64 = 0) {
        self.id = id
        self.name = name
        self.color = color
        self.gainDB = gainDB
        self.pan = pan
        self.mute = mute
        self.solo = solo
        self.magnetic = magnetic
        self.magneticStart = magneticStart
    }
}

public struct Master: Codable, Equatable, Hashable, Sendable {
    public var gainDB: Double

    public init(gainDB: Double = 0) { self.gainDB = gainDB }
}

/// The undoable document model. Regions are kept in one list sorted by position; each names its track.
public struct Project: Equatable, Sendable {
    /// Rate of the first source; nil while the document is empty.
    public var sessionRate: Double?
    public var channelCount: Int
    public var sources: [SourceRef]
    public var regions: [Region]
    /// Never empty.
    public var tracks: [Track]
    public var master: Master
    /// The files, tracks and alignments the sequence plays.
    public internal(set) var facts = SequenceFacts()
    /// The sequence's decisions; nil until the first file is added.
    var sequenceRows: SequenceRows?
    var joinedSequence: TapeSequence?
    /// Track id by row id.
    var rowTracks: [UUID: UUID] = [:]
    /// Every sequence of the project in menu order; `sequenceRows` holds the shown one's, `parkedRows` the others'.
    var sequenceList = [SequenceName(id: Project.firstSequenceID)]
    var activeSequence = Project.firstSequenceID
    var parkedRows: [UUID: SequenceRows] = [:]

    /// The id of a project's only sequence, which a document with one sequence does not store.
    static let firstSequenceID = UUID(uuidString: "5E9E0000-0000-4000-8000-000000000001")!

    /// The running order of the Sequence view, apart from the timeline, with each row's files and alignment; nil
    /// until the first file is added. Setting it changes decisions and adds rows; files and alignments of rows it
    /// has change only through the calls on `Project` (`updateFile`, `replaceMaster`, `setPremaster`, …).
    public var sequence: TapeSequence? {
        get { joinedSequence }
        set { store(newValue, importing: false) }
    }

    public init(sessionRate: Double? = nil, channelCount: Int = 2, sources: [SourceRef] = [], regions: [Region] = [],
                tracks: [Track] = [], master: Master = Master(), sequence: TapeSequence? = nil) {
        self.sessionRate = sessionRate
        self.channelCount = channelCount
        self.sources = sources
        self.regions = regions
        self.tracks = tracks.isEmpty ? [Track(id: Track.firstID, name: "Track 1", color: 0)] : tracks
        self.master = master
        store(sequence, importing: true)
        assignOrphans()
    }

    /// The same document: what the timeline and the sequence's rows show. The ids of files and tracks are not part.
    public static func == (a: Project, b: Project) -> Bool {
        a.sessionRate == b.sessionRate && a.channelCount == b.channelCount && a.sources == b.sources && a.regions == b.regions
            && a.tracks == b.tracks && a.master == b.master && a.sequence == b.sequence && a.sameSequences(as: b)
    }

    public var length: Int64 { regions.map(\.end).max() ?? 0 }

    /// The project without its sequence: what the timeline plays and the mix export writes.
    public var timeline: Project {
        var p = self
        p.sequence = nil
        return p
    }

    /// Channels the mix renders and plays: always stereo, whatever the first source had. `channelCount` keeps the
    /// first source's count; sessions recorded with more than two channels keep them.
    public var mixChannelCount: Int { max(2, channelCount) }

    public func source(_ id: UUID) -> SourceRef? { sources.first { $0.id == id } }

    public func track(_ id: UUID) -> Track? { tracks.first { $0.id == id } }

    public func trackIndex(_ id: UUID) -> Int? { tracks.firstIndex { $0.id == id } }

    public func regions(onTrack id: UUID) -> [Region] { regions.filter { $0.trackId == id } }

    /// Keeps regions sorted and on existing tracks.
    public mutating func sortRegions() {
        regions.sort { $0.position == $1.position ? $0.id.uuidString < $1.id.uuidString : $0.position < $1.position }
        assignOrphans()
    }

    /// Regions whose track does not exist move to the first track.
    mutating func assignOrphans() {
        if tracks.isEmpty { tracks = [Track(id: Track.firstID, name: "Track 1", color: 0)] }
        guard tracks.count > 1 || regions.contains(where: { $0.trackId != tracks[0].id }) else { return }
        let ids = Set(tracks.map(\.id))
        for i in regions.indices where !ids.contains(regions[i].trackId) { regions[i].trackId = tracks[0].id }
    }

    /// Next palette color: the first one no track uses, else in order.
    public var nextTrackColor: Int {
        let used = Set(tracks.map(\.color))
        return (0..<Track.paletteCount).first { !used.contains($0) } ?? tracks.count % Track.paletteCount
    }

    /// "Track N" with the lowest N not in use.
    public var nextTrackName: String {
        let names = Set(tracks.map(\.name))
        var n = tracks.count + 1
        while names.contains("Track \(n)") { n += 1 }
        return "Track \(n)"
    }
}

extension Project: Codable {
    private enum Keys: String, CodingKey {
        case sessionRate, channelCount, sources, regions, tracks, master, sequence
        case sequenceFiles, sequenceTracks, pairAlignments, sequences, activeSequence
    }

    /// A track as stored on disk: its fields plus its regions.
    private struct TrackFile: Codable {
        var id: UUID
        var name: String
        var color: Int
        var gainDB: Double
        var pan: Double
        var mute: Bool
        var solo: Bool
        /// Written only when on, so documents without magnetic tracks read as before.
        var magnetic: Bool?
        var magneticStart: Int64?
        var regions: [Region]
    }

    /// Version 2 nests regions in `tracks`. Version 1 has a flat `regions` list, which becomes "Track 1".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessionRate = try c.decodeIfPresent(Double.self, forKey: .sessionRate)
        channelCount = try c.decode(Int.self, forKey: .channelCount)
        sources = try c.decode([SourceRef].self, forKey: .sources)
        master = try c.decodeIfPresent(Master.self, forKey: .master) ?? Master()
        let sequence = try c.decodeIfPresent(TapeSequence.self, forKey: .sequence)
        if let files = try c.decodeIfPresent([TrackFile].self, forKey: .tracks) {
            tracks = files.map { Track(id: $0.id, name: $0.name, color: $0.color, gainDB: $0.gainDB, pan: $0.pan,
                                       mute: $0.mute, solo: $0.solo, magnetic: $0.magnetic ?? false,
                                       magneticStart: $0.magneticStart ?? 0) }
            regions = files.flatMap { f in f.regions.map { r in
                var r = r
                r.trackId = f.id
                return r
            } }
        } else {
            tracks = []
            regions = try c.decode([VersionOneRegion].self, forKey: .regions).map(\.region)
        }
        if c.contains(.sequences) {
            try read(SequenceSetsFile(from: decoder))
        } else {
            store(sequence, importing: true)
        }
        sortRegions()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encodeIfPresent(sessionRate, forKey: .sessionRate)
        try c.encode(channelCount, forKey: .channelCount)
        try c.encode(sources, forKey: .sources)
        try c.encode(master, forKey: .master)
        let files = tracks.map { t in
            TrackFile(id: t.id, name: t.name, color: t.color, gainDB: max(t.gainDB, Track.silentDB), pan: t.pan, mute: t.mute,
                      solo: t.solo, magnetic: t.magnetic ? true : nil,
                      magneticStart: t.magnetic && t.magneticStart != 0 ? t.magneticStart : nil, regions: regions.filter { $0.trackId == t.id })
        }
        try c.encode(files, forKey: .tracks)
        try c.encodeIfPresent(sequence, forKey: .sequence)
        if sequenceList.count > 1 { try setsFile.encode(to: encoder) }
    }
}

/// A region from a version 1 file, which has no `trackId`.
private struct VersionOneRegion: Decodable {
    var region: Region

    private enum Keys: String, CodingKey { case id, name, sourceId, sourceIn, sourceOut, position, gainDB, fadeIn, fadeOut }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        region = Region(id: try c.decode(UUID.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                        trackId: Track.firstID, sourceId: try c.decode(UUID.self, forKey: .sourceId),
                        sourceIn: try c.decode(Int64.self, forKey: .sourceIn), sourceOut: try c.decode(Int64.self, forKey: .sourceOut),
                        position: try c.decode(Int64.self, forKey: .position), gainDB: try c.decode(Double.self, forKey: .gainDB),
                        fadeIn: try c.decode(Fade.self, forKey: .fadeIn), fadeOut: try c.decode(Fade.self, forKey: .fadeOut))
    }
}

/// Editor state saved with the document but not part of undo.
public struct ViewState: Codable, Equatable, Sendable {
    public var playhead: Int64 = 0
    public var range: SampleRange?
    public var loopEnabled = false
    public var viewStart: Double = 0
    public var samplesPerPoint: Double?
    public var amplitudeZoom: Double = 1
    /// Multitrack view instead of the single track view.
    public var multitrack = false
    /// Version compare view: the first four tracks as squares, one heard at a time.
    public var compare = false
    /// Sequence view: the running order as a list.
    public var sequence = false
    /// Playhead of the sequence, in frames of its playback rate; `playhead` is the timeline's.
    public var sequencePlayhead: Int64 = 0
    /// What the sequence plays and shows: masters, or the pre-masters where rows have an aligned one.
    public var sequenceVersion: SequenceVersion = .master
    /// The track the single view shows and recordings go to.
    public var selectedTrack: UUID?
    /// Lane height in the multitrack view, points.
    public var laneHeight: Double = 80
    /// The selected track's lane at full waveform detail.
    public var expandSelected = false
    /// Vertical scroll of the lanes, points.
    public var laneScroll: Double = 0
    /// Each sequence's place in the list, by sequence id, when the project has more than one.
    public var sequenceViews: [UUID: SequenceViewState] = [:]
    /// The Sequence view's TRACK column as dragged, points; nil for its default width.
    public var sequenceTitleWidth: Double?

    public init() {}

    private enum Keys: String, CodingKey {
        case playhead, range, loopEnabled, viewStart, samplesPerPoint, amplitudeZoom
        case multitrack, compare, sequence, sequencePlayhead, sequenceVersion, selectedTrack, laneHeight, expandSelected, laneScroll
        case sequenceViews, sequenceTitleWidth
        /// The switch on Clean: written as `sequenceVersion` "premaster" plus this, so a build without the clean
        /// version reads a switch it knows (and finds the field it does not know).
        case sequenceClean
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(playhead, forKey: .playhead)
        try c.encodeIfPresent(range, forKey: .range)
        try c.encode(loopEnabled, forKey: .loopEnabled)
        try c.encode(viewStart, forKey: .viewStart)
        try c.encodeIfPresent(samplesPerPoint, forKey: .samplesPerPoint)
        try c.encode(amplitudeZoom, forKey: .amplitudeZoom)
        try c.encode(multitrack, forKey: .multitrack)
        try c.encode(compare, forKey: .compare)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(sequencePlayhead, forKey: .sequencePlayhead)
        try c.encode(sequenceVersion == .clean ? .premaster : sequenceVersion, forKey: .sequenceVersion)
        if sequenceVersion == .clean { try c.encode(true, forKey: .sequenceClean) }
        try c.encodeIfPresent(selectedTrack, forKey: .selectedTrack)
        try c.encode(laneHeight, forKey: .laneHeight)
        try c.encode(expandSelected, forKey: .expandSelected)
        try c.encode(laneScroll, forKey: .laneScroll)
        try c.encodeIfPresent(sequenceTitleWidth, forKey: .sequenceTitleWidth)
        if !sequenceViews.isEmpty {
            try c.encode(Dictionary(uniqueKeysWithValues: sequenceViews.map { ($0.key.uuidString, $0.value) }), forKey: .sequenceViews)
        }
    }

    /// Fields missing from older files keep their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        playhead = try c.decodeIfPresent(Int64.self, forKey: .playhead) ?? 0
        range = try c.decodeIfPresent(SampleRange.self, forKey: .range)
        loopEnabled = try c.decodeIfPresent(Bool.self, forKey: .loopEnabled) ?? false
        viewStart = try c.decodeIfPresent(Double.self, forKey: .viewStart) ?? 0
        samplesPerPoint = try c.decodeIfPresent(Double.self, forKey: .samplesPerPoint)
        amplitudeZoom = try c.decodeIfPresent(Double.self, forKey: .amplitudeZoom) ?? 1
        multitrack = try c.decodeIfPresent(Bool.self, forKey: .multitrack) ?? false
        compare = try c.decodeIfPresent(Bool.self, forKey: .compare) ?? false
        sequence = try c.decodeIfPresent(Bool.self, forKey: .sequence) ?? false
        sequencePlayhead = try c.decodeIfPresent(Int64.self, forKey: .sequencePlayhead) ?? 0
        sequenceVersion = try c.decodeIfPresent(SequenceVersion.self, forKey: .sequenceVersion) ?? .master
        if try c.decodeIfPresent(Bool.self, forKey: .sequenceClean) == true { sequenceVersion = .clean }
        selectedTrack = try c.decodeIfPresent(UUID.self, forKey: .selectedTrack)
        laneHeight = try c.decodeIfPresent(Double.self, forKey: .laneHeight) ?? 80
        expandSelected = try c.decodeIfPresent(Bool.self, forKey: .expandSelected) ?? false
        laneScroll = try c.decodeIfPresent(Double.self, forKey: .laneScroll) ?? 0
        sequenceTitleWidth = try c.decodeIfPresent(Double.self, forKey: .sequenceTitleWidth)
        let views = try c.decodeIfPresent([String: SequenceViewState].self, forKey: .sequenceViews) ?? [:]
        sequenceViews = Dictionary(uniqueKeysWithValues: views.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
    }
}

/// Where one sequence's list was left: its playhead, selected rows and scroll.
public struct SequenceViewState: Codable, Equatable, Sendable {
    public var playhead: Int64 = 0
    public var selection: [UUID] = []
    public var scroll: Double = 0

    public init(playhead: Int64 = 0, selection: [UUID] = [], scroll: Double = 0) {
        self.playhead = playhead
        self.selection = selection
        self.scroll = scroll
    }
}

/// On-disk shape of `project.json`.
public struct ProjectFile: Codable, Equatable, Sendable {
    /// Format of a document without a sequence; Tape 0.10 reads it.
    public static let currentVersion = 2
    /// Format of a document with a sequence. Tape 0.10 refuses it rather than saving it back without the sequence.
    public static let sequenceVersion = 3
    /// Format of a document with pre-masters (or the switch on Pre-master). Builds that know only format 3 refuse it
    /// rather than saving it back without them.
    public static let premasterVersion = 4
    /// Format of a document with two or more sequences. Builds that know only format 4 refuse it rather than saving it
    /// back with one.
    public static let sequencesVersion = 5
    /// The newest format this Tape reads.
    public static let latestVersion = sequencesVersion

    public var version: Int
    public var document: Project
    public var view: ViewState

    public init(document: Project, view: ViewState = ViewState()) {
        self.document = document
        self.view = view
        self.version = 0
        self.version = Self.version(for: self)
    }

    /// The oldest format that holds everything in `file`, so older builds keep reading what they can.
    public static func version(for file: ProjectFile) -> Int {
        if file.document.sequences.count > 1 { return sequencesVersion }
        guard let sequence = file.document.sequence else { return currentVersion }
        if sequence.entries.contains(where: { $0.premaster != nil || $0.clean != nil }) || file.view.sequenceVersion != .master {
            return premasterVersion
        }
        return sequenceVersion
    }
}

/// A document this build must not save over: written in a newer format, or holding fields this build does not know
/// (a newer build added them), which saving would drop.
public struct NewerDocument: Error, Equatable, Sendable, LocalizedError {
    public var version: Int
    /// Key paths in `project.json` this build would not write back, e.g. `document.sequence.items[].premaster.fades`.
    public var unknownFields: [String]

    public var errorDescription: String? { message }

    public var message: String {
        if version > ProjectFile.latestVersion {
            return "This document was saved by a newer Tape (format \(version); this build knows up to \(ProjectFile.latestVersion))."
        }
        let shown = unknownFields.prefix(3).joined(separator: ", ") + (unknownFields.count > 3 ? ", …" : "")
        return "This document holds data this build of Tape does not know (\(shown)), saved by a newer build."
    }
}

extension ProjectFile {
    /// Keys older formats had that this build reads and then writes in another place (version 1 kept regions at the
    /// top level of the document; they are on their tracks now).
    static let migratedKeys: Set<String> = ["document.regions", "document.regions[]"]

    /// What `data` holds that a decode and encode by this build would lose. Empty for a document this build knows.
    public static func unknownFields(in data: Data) -> [String] {
        guard let original = try? JSONSerialization.jsonObject(with: data),
              let file = try? JSONDecoder().decode(ProjectFile.self, from: data),
              let encoded = try? JSONEncoder().encode(file),
              let again = try? JSONSerialization.jsonObject(with: encoded) else { return [] }
        var before = Set<String>(), after = Set<String>()
        keyPaths(original, "", into: &before)
        keyPaths(again, "", into: &after)
        let lost = before.subtracting(after).filter { path in !migratedKeys.contains { path == $0 || path.hasPrefix($0 + ".") } }
        // Only the outermost unknown key of each branch.
        return lost.filter { path in !lost.contains { path.hasPrefix($0 + ".") || path.hasPrefix($0 + "[]") } }.sorted()
    }

    private static func keyPaths(_ value: Any, _ path: String, into out: inout Set<String>) {
        if let dict = value as? [String: Any] {
            for (k, v) in dict where !(v is NSNull) {
                let p = path.isEmpty ? k : path + "." + k
                out.insert(p)
                keyPaths(v, p, into: &out)
            }
        } else if let array = value as? [Any] {
            for v in array { keyPaths(v, path + "[]", into: &out) }
        }
    }
}
