import Foundation

/// What is true of the files a sequence plays, stored once per project whatever plays them. A row only names its
/// track; the track names its files; the alignment belongs to the pair of files. Changed through the calls on
/// `Project` (`updateFile`, `replaceMaster`, `setPremaster`, `updateAlignment`, …), never through `Project.sequence`.
public struct SequenceFacts: Equatable, Sendable {
    /// Files by id: where each is and the stamp it was taken with. One record per path.
    public internal(set) var files: [UUID: SequenceFile] = [:]
    public internal(set) var tracks: [UUID: SequenceTrack] = [:]
    /// Alignments by the master's and pre-master's `contentID`: a pair aligned or confirmed once is so for every
    /// track that plays it.
    public internal(set) var alignments: [[UUID]: PremasterAlignmentRecord] = [:]

    public init() {}

    /// The record of the file at `file.path`, made from `file` when there is none. Reading an older document, two
    /// rows that knew the same file differently keep the later stamp.
    mutating func fileID(for file: SequenceFile, importing: Bool) -> UUID {
        let path = URL(fileURLWithPath: file.path).standardizedFileURL.path
        if let (id, known) = files.first(where: { URL(fileURLWithPath: $0.value.path).standardizedFileURL.path == path }) {
            if importing, known != file, file.modified > known.modified { files[id] = file }
            return id
        }
        let id = UUID()
        files[id] = file
        return id
    }

    /// The track for a row that plays `entry`'s files. A new row joins the first track in `order` with its master (and
    /// gets that track's pre-master and clean version); one read from a document joins only the track with all of its
    /// files.
    mutating func track(for entry: SequenceEntry, order: inout [UUID], importing: Bool) -> UUID {
        let master = fileID(for: entry.file, importing: importing)
        let premaster = entry.premaster.map { fileID(for: $0.file, importing: importing) }
        let clean = entry.clean.map { fileID(for: $0.file, importing: importing) }
        if !importing, entry.premaster == nil, entry.clean == nil, let id = order.first(where: { tracks[$0]?.master == master }) {
            return id
        }
        if let id = order.first(where: { tracks[$0]?.master == master && tracks[$0]?.premaster == premaster && tracks[$0]?.clean == clean }) {
            for v in SequenceVersion.aligned { if let p = entry.source(v) { setAlignment(of: id, v, from: p, merging: true) } }
            return id
        }
        let id = UUID()
        tracks[id] = SequenceTrack(master: master, premaster: premaster, clean: clean)
        for v in SequenceVersion.aligned { if let p = entry.source(v) { setAlignment(of: id, v, from: p, merging: importing) } }
        order.append(id)
        return id
    }

    /// The alignment of the track's `version` becomes `p`'s: kept for its pair of files, or on the track when it names
    /// none. Merging (reading a document whose rows knew the same pair differently), the confirmed one wins, then the
    /// one set by hand, then the surer match.
    mutating func setAlignment(of id: UUID, _ version: SequenceVersion, from p: PremasterSource, merging: Bool) {
        guard var t = tracks[id] else { return }
        var record = PremasterAlignmentRecord(p)
        if let pair = p.alignedVersions {
            if merging, let known = alignments[pair], known != record {
                if !record.wins(over: known) { record = known }
                NSLog("Tape: two rows knew the alignment of the same files differently; kept the %@ one",
                      record == known ? "earlier" : "later")
            }
            alignments[pair] = record
            t.setAlignment(version, pair: pair, own: nil)
        } else {
            t.setAlignment(version, pair: nil, own: record.isEmpty ? nil : record)
        }
        tracks[id] = t
    }

    /// The pre-master or clean version as a row shows it, nil without one.
    func source(of t: SequenceTrack, _ version: SequenceVersion) -> PremasterSource? {
        guard let id = t.file(version), version != .master, let file = files[id] else { return nil }
        let pair = t.pair(version)
        let r = pair.flatMap { alignments[$0] } ?? t.ownAlignment(version) ?? PremasterAlignmentRecord()
        return PremasterSource(file: file, offset: r.offset, confidence: r.confidence, setByHand: r.setByHand,
                               alignedVersions: pair, difference: r.difference, closeCall: r.closeCall)
    }

    func premaster(of t: SequenceTrack) -> PremasterSource? { source(of: t, .premaster) }
}

/// A master with its pre-master and clean version: what rows that play the same music share.
public struct SequenceTrack: Equatable, Sendable {
    /// File ids in `SequenceFacts.files`.
    public internal(set) var master: UUID
    public internal(set) var premaster: UUID?
    /// The pair (`contentID`s) the alignment was found, set or confirmed for: its key in `SequenceFacts.alignments`.
    public internal(set) var alignedPair: [UUID]?
    /// An alignment for no pair (an older document's offset without versions).
    public internal(set) var ownAlignment: PremasterAlignmentRecord?
    /// The clean version, with its alignment as the pre-master's: the pair is (master, clean).
    public internal(set) var clean: UUID?
    public internal(set) var cleanPair: [UUID]?
    public internal(set) var cleanOwnAlignment: PremasterAlignmentRecord?

    /// The file id of `version`.
    public func file(_ version: SequenceVersion) -> UUID? {
        switch version {
        case .master: return master
        case .premaster: return premaster
        case .clean: return clean
        }
    }

    /// The pair the alignment of `version` is kept for; nil for the master.
    public func pair(_ version: SequenceVersion) -> [UUID]? {
        switch version {
        case .master: return nil
        case .premaster: return alignedPair
        case .clean: return cleanPair
        }
    }

    func ownAlignment(_ version: SequenceVersion) -> PremasterAlignmentRecord? {
        switch version {
        case .master: return nil
        case .premaster: return ownAlignment
        case .clean: return cleanOwnAlignment
        }
    }

    /// `version` plays `file` (a pre-master or clean version, nil for none); the master is set on its own.
    mutating func setFile(_ version: SequenceVersion, _ file: UUID?) {
        switch version {
        case .master: if let file { master = file }
        case .premaster: premaster = file
        case .clean: clean = file
        }
    }

    mutating func setAlignment(_ version: SequenceVersion, pair: [UUID]?, own: PremasterAlignmentRecord?) {
        switch version {
        case .master: break
        case .premaster: alignedPair = pair; ownAlignment = own
        case .clean: cleanPair = pair; cleanOwnAlignment = own
        }
    }
}

/// What was found or decided about one pair of files: `PremasterSource` without its file and versions.
public struct PremasterAlignmentRecord: Equatable, Sendable {
    public var offset: Double?
    public var confidence: Double?
    public var setByHand = false
    public var difference: PremasterDifference?
    public var closeCall: PremasterCloseCall?

    init() {}

    init(_ p: PremasterSource) {
        offset = p.offset
        confidence = p.confidence
        setByHand = p.setByHand
        difference = p.difference
        closeCall = p.closeCall
    }

    var isEmpty: Bool { self == PremasterAlignmentRecord() }

    private var confirmed: Bool { closeCall?.confirmed == true || difference?.confirmed == true }

    func wins(over other: PremasterAlignmentRecord) -> Bool {
        if confirmed != other.confirmed { return confirmed }
        if setByHand != other.setByHand { return setByHand }
        return (confidence ?? 0) > (other.confidence ?? 0)
    }
}

/// A row of a sequence as stored: its decisions, and the track it plays.
struct SequenceRow: Codable, Equatable, Sendable {
    var id: UUID
    var track: UUID
    var title: String
    var trimStart: Int64
    var trimEnd: Int64?
    var fadeIn: Fade
    var fadeOut: Fade
    var gap: Double
    var note: String

    init(_ e: SequenceEntry, track: UUID) {
        id = e.id
        self.track = track
        title = e.title
        trimStart = e.trimStart
        trimEnd = e.trimEnd
        fadeIn = e.fadeIn
        fadeOut = e.fadeOut
        gap = e.gap
        note = e.note
    }
}

/// A sequence as stored: its order, sides and names, with rows that name their tracks.
struct SequenceRows: Equatable, Sendable {
    enum Item: Equatable, Sendable {
        case row(SequenceRow)
        case sideBreak(id: UUID)
    }

    var artist: String
    var album: String
    var defaultGap: Double
    var sideTarget: SideTarget
    var items: [Item]
    var engineerNote: String = ""
}

extension Project {
    /// Debug builds stop at a fact written through `sequence`; release builds log it and keep the old value.
    nonisolated(unsafe) static var stopsAtFactWrite = true

    /// The sequence as rows show it: each row with its track's files and alignment.
    func joined() -> (TapeSequence?, [UUID: UUID]) {
        guard let rows = sequenceRows else { return (nil, [:]) }
        var rowTracks: [UUID: UUID] = [:]
        let items = rows.items.map { item -> SequenceItem in
            switch item {
            case let .sideBreak(id): return .sideBreak(id: id)
            case let .row(r):
                rowTracks[r.id] = r.track
                let t = facts.tracks[r.track]!
                return .track(SequenceEntry(id: r.id, file: facts.files[t.master]!, title: r.title, trimStart: r.trimStart,
                                            trimEnd: r.trimEnd, fadeIn: r.fadeIn, fadeOut: r.fadeOut, gap: r.gap, note: r.note,
                                            premaster: facts.source(of: t, .premaster), clean: facts.source(of: t, .clean)))
            }
        }
        return (TapeSequence(artist: rows.artist, album: rows.album, defaultGap: rows.defaultGap, sideTarget: rows.sideTarget,
                             items: items, engineerNote: rows.engineerNote), rowTracks)
    }

    /// Stores `sequence`'s decisions. A row it did not have gets a track (`importing`: as read from a document). A row
    /// it had keeps its facts: a different file or alignment there is not taken.
    mutating func store(_ sequence: TapeSequence?, importing: Bool) {
        guard let sequence else {
            sequenceRows = nil
            rejoin()
            return
        }
        let known = importing ? [:] : Dictionary(self.sequence?.entries.map { ($0.id, $0) } ?? [], uniquingKeysWith: { a, _ in a })
        var order: [UUID] = []
        if !importing {
            for e in self.sequence?.entries ?? [] { if let t = rowTracks[e.id], !order.contains(t) { order.append(t) } }
            for rows in parkedRowsInOrder { for case let .row(r) in rows.items where !order.contains(r.track) { order.append(r.track) } }
        }
        let items = sequence.items.map { item -> SequenceRows.Item in
            switch item {
            case let .sideBreak(id): return .sideBreak(id: id)
            case let .track(e):
                if let old = known[e.id], let track = rowTracks[e.id] {
                    if old.file != e.file || old.premaster != e.premaster || old.clean != e.clean { Self.reportFactWrite(e.id) }
                    return .row(SequenceRow(e, track: track))
                }
                return .row(SequenceRow(e, track: facts.track(for: e, order: &order, importing: importing)))
            }
        }
        sequenceRows = SequenceRows(artist: sequence.artist, album: sequence.album, defaultGap: sequence.defaultGap,
                                    sideTarget: sequence.sideTarget, items: items, engineerNote: sequence.engineerNote)
        rejoin()
    }

    static func reportFactWrite(_ row: UUID) {
        NSLog("Tape: a file or alignment of row %@ was changed through the sequence; kept the one it had", row.uuidString)
        if stopsAtFactWrite { assertionFailure("Facts change through the calls on Project, not through Project.sequence") }
    }

    mutating func rejoin() {
        (joinedSequence, rowTracks) = joined()
    }

    // MARK: Facts

    /// The id of the file record `version` of the row plays; nil without that row or version.
    public func fileID(row: UUID, _ version: SequenceVersion) -> UUID? {
        rowTracks[row].flatMap { facts.tracks[$0] }?.file(version)
    }

    /// The files the sequences play, each once, in row order (master, then pre-master, then clean): the shown one's
    /// first, then the others' in menu order.
    public var sequenceFileIDs: [UUID] {
        var out: [UUID] = []
        func add(_ track: SequenceTrack?) {
            for id in SequenceVersion.allCases.compactMap({ track?.file($0) }) where !out.contains(id) { out.append(id) }
        }
        for e in sequence?.entries ?? [] { add(rowTracks[e.id].flatMap { facts.tracks[$0] }) }
        for rows in parkedRowsInOrder { for case let .row(r) in rows.items { add(facts.tracks[r.track]) } }
        return out
    }

    /// The rows that play the file, in order.
    public func rows(playing fileID: UUID) -> [UUID] {
        (sequence?.entries ?? []).filter { e in SequenceVersion.allCases.contains { self.fileID(row: e.id, $0) == fileID } }.map(\.id)
    }

    /// The same file, known anew: moved, a new bounce taken, found elsewhere. Every row that plays it follows.
    public mutating func updateFile(_ id: UUID, _ change: (inout SequenceFile) -> Void) {
        guard var f = facts.files[id] else { return }
        change(&f)
        guard f != facts.files[id] else { return }
        facts.files[id] = f
        rejoin()
    }

    /// Every file of the sequence looked at on disk: `moved`, the files to take at their new path (`moveFile`);
    /// `states`, those missing or changed. Moved and changed: the new path is taken, the change still shows.
    public func checkSequenceFiles() -> (states: [UUID: SequenceFileState], moved: [UUID: SequenceFile]) {
        var states: [UUID: SequenceFileState] = [:], moved: [UUID: SequenceFile] = [:]
        for id in sequenceFileIDs {
            guard let file = facts.files[id] else { continue }
            switch SequenceFileState.check(file) {
            case .unchanged: break
            case let .moved(now): moved[id] = now
            case let .changed(now):
                if now.path != file.path {
                    var known = file
                    known.path = now.path
                    moved[id] = known
                }
                states[id] = .changed(now)
            case .missing: states[id] = .missing
            }
        }
        return (states, moved)
    }

    /// The file is at another path now, found by its bookmark (renamed or moved in the Finder): the record takes the
    /// place, and a master under another name retitles the rows whose title came from the file, as Replace File does.
    /// A renamed pre-master or clean changes no title.
    public mutating func moveFile(_ id: UUID, to file: SequenceFile) {
        guard let known = facts.files[id], known != file else { return }
        facts.files[id] = file
        let tracks = facts.tracks
        followMaster(rowsWhere: { tracks[$0]?.master == id }, from: known, to: file)
        rejoin()
    }

    /// The rows of the track whose title stays where the master's new name would have given another: entered by
    /// hand, so Replace File leaves it.
    public func titlesKept(replacing row: UUID, with file: SequenceFile) -> [UUID] {
        guard let track = rowTracks[row], let old = facts.tracks[track].flatMap({ facts.files[$0.master] }),
              let rows = sequenceRows else { return [] }
        let was = SequenceEntry.title(for: old), now = SequenceEntry.title(for: file)
        guard was != now else { return [] }
        return rows.items.compactMap { item in
            guard case let .row(r) = item, r.track == track, r.title != was, r.title != now else { return nil }
            return r.id
        }
    }

    public mutating func updateFile(row: UUID, _ version: SequenceVersion, _ change: (inout SequenceFile) -> Void) {
        guard let id = fileID(row: row, version) else { return }
        updateFile(id, change)
    }

    /// Replace File…: the row's track plays `file` as its master. Every row of the track keeps its trims, fades, gap
    /// and note, and a title entered by hand; a title from the file becomes the new file's (each row on its own).
    /// Trims and fades keep their time when the new file has another rate.
    public mutating func replaceMaster(row: UUID, with file: SequenceFile) {
        guard let track = rowTracks[row], let old = facts.tracks[track].flatMap({ facts.files[$0.master] }) else { return }
        let id = facts.fileID(for: file, importing: false)
        facts.tracks[track]?.master = id
        followMaster(rowsWhere: { $0 == track }, from: old, to: file)
        rejoin()
    }

    /// The rows whose track passes now play `new` instead of `old` as their master: trims and fades from frames at
    /// the old rate to frames at the new one, and a title from the file to the new file's.
    private mutating func followMaster(rowsWhere track: (UUID) -> Bool, from old: SequenceFile, to new: SequenceFile) {
        let ratio = new.sampleRate / max(old.sampleRate, 1)
        let was = SequenceEntry.title(for: old), now = SequenceEntry.title(for: new)
        guard ratio != 1 || was != now else { return }
        func scaled(_ f: Int64) -> Int64 { ratio == 1 ? f : Int64((Double(f) * ratio).rounded()) }
        func follow(_ rows: inout SequenceRows) {
            for i in rows.items.indices {
                guard case var .row(r) = rows.items[i], track(r.track) else { continue }
                r.trimStart = scaled(r.trimStart)
                r.trimEnd = r.trimEnd.map(scaled)
                r.fadeIn.length = scaled(r.fadeIn.length)
                r.fadeOut.length = scaled(r.fadeOut.length)
                if r.title == was { r.title = now }
                rows.items[i] = .row(r)
            }
        }
        if var rows = sequenceRows {
            follow(&rows)
            sequenceRows = rows
        }
        for id in parkedRows.keys { follow(&parkedRows[id]!) }
    }

    /// The row's track gets `file` as its pre-master. `keepAlignment`: the offset stays, for the files it was set for
    /// (so a changed pair asks for a check); otherwise it is found anew. No title changes.
    public mutating func setPremaster(row: UUID, _ file: SequenceFile, keepAlignment: Bool) {
        setVersion(.premaster, row: row, file, keepAlignment: keepAlignment)
    }

    /// The row's track gets `file` as its clean version, as `setPremaster` does for the pre-master. Every row of the
    /// track gets it. No title changes.
    public mutating func setClean(row: UUID, _ file: SequenceFile, keepAlignment: Bool) {
        setVersion(.clean, row: row, file, keepAlignment: keepAlignment)
    }

    public mutating func removePremaster(row: UUID) { removeVersion(.premaster, row: row) }

    public mutating func removeClean(row: UUID) { removeVersion(.clean, row: row) }

    private mutating func setVersion(_ version: SequenceVersion, row: UUID, _ file: SequenceFile, keepAlignment: Bool) {
        guard version != .master, let track = rowTracks[row], var t = facts.tracks[track] else { return }
        let hadOne = t.file(version) != nil
        t.setFile(version, facts.fileID(for: file, importing: false))
        if !keepAlignment || !hadOne { t.setAlignment(version, pair: nil, own: nil) }
        facts.tracks[track] = t
        rejoin()
    }

    private mutating func removeVersion(_ version: SequenceVersion, row: UUID) {
        guard version != .master, let track = rowTracks[row], var t = facts.tracks[track], t.file(version) != nil else { return }
        t.setFile(version, nil)
        t.setAlignment(version, pair: nil, own: nil)
        facts.tracks[track] = t
        rejoin()
    }

    /// Changes the alignment of the row's pre-master or clean version: offset, match, confirmations and the pair it is
    /// for. Every row of the track, and every track of the pair, follows. The file stays whatever `change` does to it.
    public mutating func updateAlignment(row: UUID, _ version: SequenceVersion = .premaster, _ change: (inout PremasterSource) -> Void) {
        guard let track = rowTracks[row], let t = facts.tracks[track], var p = facts.source(of: t, version) else { return }
        let before = p
        change(&p)
        guard p != before else { return }
        if p.file != before.file { Self.reportFactWrite(row) }
        facts.setAlignment(of: track, version, from: p, merging: false)
        rejoin()
    }

    /// The alignment kept for `pair`, nil when the pair has none.
    public func alignment(for pair: [UUID]) -> PremasterAlignmentRecord? { facts.alignments[pair] }

    /// The row's track takes the alignment kept for `pair` for `version`: found or confirmed for the same files by
    /// another track.
    public mutating func adoptAlignment(row: UUID, _ version: SequenceVersion = .premaster, pair: [UUID]) {
        guard let track = rowTracks[row], facts.alignments[pair] != nil, let t = facts.tracks[track], t.file(version) != nil,
              t.pair(version) != pair else { return }
        facts.tracks[track]?.setAlignment(version, pair: pair, own: nil)
        rejoin()
    }

    /// The row's master or pre-master is at `file` now: a file found in another place. Every row that plays the file
    /// follows; trims, fades, gaps and notes stay, and a pre-master keeps its offset. A master under another name
    /// retitles the rows whose title came from the file; a title entered by hand stays.
    /// - `.same`: the file takes the new stamp, and alignments and confirmations carry over to it.
    /// - `.changed`: only the place changes; the stamp stays, so the check on disk finds a changed file.
    /// - `.other`: another file chosen by hand; trims and fades scale on another rate.
    public mutating func relocate(row: UUID, _ version: SequenceVersion, to file: SequenceFile, as kind: FileLocator.Relocation) {
        guard let id = fileID(row: row, version) else { return }
        relocate(id, to: file, as: kind)
    }

    public mutating func relocate(_ id: UUID, to file: SequenceFile, as kind: FileLocator.Relocation) {
        guard let known = facts.files[id] else { return }
        switch kind {
        case .changed:
            var placed = known
            placed.path = file.path
            placed.bookmark = file.bookmark
            placed.relativePath = nil
            placed.inPackage = nil
            placed.origin = nil
            facts.files[id] = placed
        case .same, .other:
            facts.files[id] = file
            if kind == .same { carryOver(from: known.contentID, to: file.contentID) }
        }
        let tracks = facts.tracks
        followMaster(rowsWhere: { tracks[$0]?.master == id }, from: known, to: facts.files[id] ?? file)
        rejoin()
    }

    /// The same files under new content ids: every alignment of a pair with `old` is kept for the pair with `new`.
    private mutating func carryOver(from old: UUID, to new: UUID) {
        guard old != new else { return }
        for (id, t) in facts.tracks {
            for version in SequenceVersion.aligned {
                guard let pair = t.pair(version), pair.contains(old) else {
                    if t.pair(version) == nil, var own = t.ownAlignment(version), let v = own.difference?.versions, v.contains(old) {
                        own.difference?.versions = v.map { $0 == old ? new : $0 }
                        facts.tracks[id]?.setAlignment(version, pair: nil, own: own)
                    }
                    continue
                }
                let moved = pair.map { $0 == old ? new : $0 }
                if facts.alignments[moved] == nil, var r = facts.alignments[pair] {
                    if let v = r.difference?.versions { r.difference?.versions = v.map { $0 == old ? new : $0 } }
                    facts.alignments[moved] = r
                }
                facts.tracks[id]?.setAlignment(version, pair: moved, own: nil)
            }
        }
    }

    /// Where each file of the sequence is from `folder` (the folder the package is in), for saving; a file inside
    /// the package has `inPackage` instead.
    mutating func setRelativePaths(under folder: URL) {
        for (id, f) in facts.files {
            facts.files[id]?.relativePath = f.inPackage == nil ? FileLocator.relativePath(f.path, under: folder) : nil
        }
        rejoin()
    }
}
