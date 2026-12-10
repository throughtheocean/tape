import Foundation

/// One sequence of a project, as the menu lists it.
public struct SequenceName: Equatable, Hashable, Sendable {
    public var id: UUID
    /// Empty while the project has only one sequence.
    public var name: String

    public init(id: UUID = UUID(), name: String = "") {
        self.id = id
        self.name = name
    }
}

extension Project {
    /// The project's sequences in menu order; never empty. The active one's decisions are `sequence`.
    public var sequences: [SequenceName] { sequenceList }

    public var activeSequenceID: UUID { activeSequence }

    public var activeSequenceName: String { sequenceList.first { $0.id == activeSequence }?.name ?? "" }

    /// The sequence `id` as its rows show it: the active one is `sequence`.
    public func sequence(_ id: UUID) -> TapeSequence? {
        if id == activeSequence { return sequence }
        guard let rows = parkedRows[id] else { return nil }
        var p = self
        p.sequenceRows = rows
        return p.joined().0
    }

    /// `sequence` becomes the one with `id`; the other keeps its decisions as they were. Not an edit.
    public mutating func showSequence(_ id: UUID) {
        guard id != activeSequence, sequenceList.contains(where: { $0.id == id }) else { return }
        parkedRows[activeSequence] = sequenceRows ?? Self.emptyRows(like: nil)
        sequenceRows = parkedRows.removeValue(forKey: id)
        activeSequence = id
        rejoin()
    }

    /// A sequence with the active one's artist, album, gap and side length and no rows, after the active one, shown.
    /// `names`: the existing one's name first when it is the second sequence.
    @discardableResult
    public mutating func newSequence(named name: String, renamingActive activeName: String? = nil) -> UUID {
        addSequence(name, activeName: activeName, rows: Self.emptyRows(like: sequenceRows))
    }

    /// A copy of the active sequence after it, shown: the same tracks, titles, trims, fades, gaps, sides and note,
    /// with new row ids.
    @discardableResult
    public mutating func duplicateSequence(named name: String, renamingActive activeName: String? = nil) -> UUID {
        var rows = sequenceRows ?? Self.emptyRows(like: nil)
        rows.items = rows.items.map { item in
            switch item {
            case .sideBreak: return .sideBreak(id: UUID())
            case var .row(r):
                r.id = UUID()
                return .row(r)
            }
        }
        return addSequence(name, activeName: activeName, rows: rows)
    }

    private mutating func addSequence(_ name: String, activeName: String?, rows: SequenceRows) -> UUID {
        if let activeName { renameSequence(activeSequence, to: activeName) }
        let id = UUID()
        let at = (sequenceList.firstIndex { $0.id == activeSequence } ?? sequenceList.count - 1) + 1
        sequenceList.insert(SequenceName(id: id, name: name), at: at)
        parkedRows[id] = rows
        showSequence(id)
        return id
    }

    public mutating func renameSequence(_ id: UUID, to name: String) {
        guard let i = sequenceList.firstIndex(where: { $0.id == id }) else { return }
        sequenceList[i].name = name
    }

    /// Removes the sequence; its files and tracks stay in the project. The last one cannot go. Deleting the shown
    /// one shows the next (the one before at the end). With one left it has no name.
    public mutating func deleteSequence(_ id: UUID) {
        guard sequenceList.count > 1, let i = sequenceList.firstIndex(where: { $0.id == id }) else { return }
        if id == activeSequence { showSequence(sequenceList[i + 1 < sequenceList.count ? i + 1 : i - 1].id) }
        sequenceList.remove(at: i)
        parkedRows[id] = nil
        if sequenceList.count == 1 { sequenceList[0].name = "" }
    }

    /// The names the naming sheet offers when a second sequence is made: the existing one gets its album name (or
    /// "Sequence 1"), the new one "X copy" for a duplicate, else "Sequence 2".
    public var namesForSecondSequence: (existing: String, new: String, copy: String) {
        let album = (sequence?.album ?? "").trimmingCharacters(in: .whitespaces)
        let existing = album.isEmpty ? "Sequence 1" : album
        return (existing, "Sequence 2", "\(existing) copy")
    }

    /// "X copy", then "X copy 2", … : the first not in use.
    public func copyName(of name: String) -> String {
        let names = Set(sequenceList.map(\.name))
        var candidate = "\(name) copy", n = 2
        while names.contains(candidate) {
            candidate = "\(name) copy \(n)"
            n += 1
        }
        return candidate
    }

    /// "Sequence N" with the lowest N from the count on not in use.
    public var nextSequenceName: String {
        let names = Set(sequenceList.map(\.name))
        var n = sequenceList.count + 1
        while names.contains("Sequence \(n)") { n += 1 }
        return "Sequence \(n)"
    }

    /// Whether going from `old` to `self` changes a sequence rather than only files and alignments: then undoing it
    /// shows its sequence again.
    public func changesSequence(from old: Project) -> Bool {
        activeSequence != old.activeSequence || sequenceList != old.sequenceList || sequenceRows != old.sequenceRows
            || parkedRows != old.parkedRows
    }

    /// The files every sequence plays, each once: the shown one's first, in row order.
    public var allSequenceFiles: [SequenceFile] { sequenceFileIDs.compactMap { facts.files[$0] } }

    /// The parked sequences' rows, for the ones that see all of them.
    var parkedRowsInOrder: [SequenceRows] { sequenceList.compactMap { parkedRows[$0.id] } }

    static func emptyRows(like rows: SequenceRows?) -> SequenceRows {
        let blank = TapeSequence()
        return SequenceRows(artist: rows?.artist ?? blank.artist, album: rows?.album ?? blank.album,
                            defaultGap: rows?.defaultGap ?? blank.defaultGap, sideTarget: rows?.sideTarget ?? blank.sideTarget,
                            items: [])
    }

    /// Equal sequences besides the shown one: the same names in the same order, each with the same rows.
    func sameSequences(as other: Project) -> Bool {
        guard sequenceList.count == other.sequenceList.count else { return false }
        if sequenceList.count == 1 { return true }
        return sequenceList == other.sequenceList && activeSequence == other.activeSequence
            && sequenceList.allSatisfy { $0.id == activeSequence || sequence($0.id) == other.sequence($0.id) }
    }
}

// MARK: Format 5

/// The keys of a document with two or more sequences: the files, tracks and alignments once, and each sequence's rows
/// naming their tracks. The joined `sequence` (the shown one) is written as well.
struct SequenceSetsFile: Codable {
    struct FileRecord: Codable {
        var id: UUID
        var file: SequenceFile
    }

    struct TrackRecord: Codable {
        var id: UUID
        var master: UUID
        var premaster: UUID?
        var alignedPair: [UUID]?
        var ownAlignment: PremasterAlignmentRecord?
        var clean: UUID?
        var cleanPair: [UUID]?
        var cleanOwnAlignment: PremasterAlignmentRecord?
    }

    struct PairRecord: Codable {
        /// The master's and the pre-master's (or clean version's) `contentID`.
        var pair: [UUID]
        var alignment: PremasterAlignmentRecord
    }

    struct ItemRecord: Codable {
        var row: SequenceRow?
        var sideBreak: UUID?
    }

    struct SequenceRecord: Codable {
        var id: UUID
        var name: String
        var artist: String
        var album: String
        var defaultGap: Double
        var sideTarget: SideTarget
        var engineerNote: String?
        var items: [ItemRecord]
    }

    var sequenceFiles: [FileRecord]
    var sequenceTracks: [TrackRecord]
    var pairAlignments: [PairRecord]
    var sequences: [SequenceRecord]
    var activeSequence: UUID
}

extension Project {
    /// Only what some row of some sequence plays is written.
    var setsFile: SequenceSetsFile {
        var rowsByID: [UUID: SequenceRows] = parkedRows
        if let sequenceRows { rowsByID[activeSequence] = sequenceRows }
        let all = sequenceList.map { ($0, rowsByID[$0.id] ?? Self.emptyRows(like: nil)) }
        var trackIDs = Set<UUID>()
        for (_, rows) in all { for case let .row(r) in rows.items { trackIDs.insert(r.track) } }
        let tracks = trackIDs.compactMap { id in facts.tracks[id].map { (id, $0) } }.sorted { $0.0.uuidString < $1.0.uuidString }
        var fileIDs = Set<UUID>(), pairs = Set<[UUID]>()
        for (_, t) in tracks {
            fileIDs.formUnion([t.master, t.premaster, t.clean].compactMap { $0 })
            for p in [t.alignedPair, t.cleanPair].compactMap({ $0 }) { pairs.insert(p) }
        }
        return SequenceSetsFile(
            sequenceFiles: fileIDs.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
                facts.files[id].map { .init(id: id, file: $0) }
            },
            sequenceTracks: tracks.map { id, t in
                .init(id: id, master: t.master, premaster: t.premaster, alignedPair: t.alignedPair, ownAlignment: t.ownAlignment,
                      clean: t.clean, cleanPair: t.cleanPair, cleanOwnAlignment: t.cleanOwnAlignment)
            },
            pairAlignments: pairs.sorted { $0.map(\.uuidString).joined() < $1.map(\.uuidString).joined() }.compactMap { pair in
                facts.alignments[pair].map { .init(pair: pair, alignment: $0) }
            },
            sequences: all.map { name, rows in
                .init(id: name.id, name: name.name, artist: rows.artist, album: rows.album, defaultGap: rows.defaultGap,
                      sideTarget: rows.sideTarget, engineerNote: rows.engineerNote.isEmpty ? nil : rows.engineerNote,
                      items: rows.items.map { item in
                          switch item {
                          case let .row(r): return .init(row: r)
                          case let .sideBreak(id): return .init(sideBreak: id)
                          }
                      })
            },
            activeSequence: activeSequence)
    }

    /// Reads format 5: the records as written; the joined `sequence` beside them is not read.
    mutating func read(_ file: SequenceSetsFile) throws {
        var facts = SequenceFacts()
        for f in file.sequenceFiles { facts.files[f.id] = f.file }
        for t in file.sequenceTracks {
            guard facts.files[t.master] != nil, [t.premaster, t.clean].allSatisfy({ $0.map { facts.files[$0] != nil } ?? true }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Track \(t.id) names a file that is not there"))
            }
            facts.tracks[t.id] = SequenceTrack(master: t.master, premaster: t.premaster, alignedPair: t.alignedPair,
                                               ownAlignment: t.ownAlignment, clean: t.clean, cleanPair: t.cleanPair,
                                               cleanOwnAlignment: t.cleanOwnAlignment)
        }
        for a in file.pairAlignments { facts.alignments[a.pair] = a.alignment }
        var list: [SequenceName] = [], parked: [UUID: SequenceRows] = [:]
        for s in file.sequences {
            let items = try s.items.map { item -> SequenceRows.Item in
                if let r = item.row {
                    guard facts.tracks[r.track] != nil else {
                        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Row \(r.id) names a track that is not there"))
                    }
                    return .row(r)
                }
                return .sideBreak(id: item.sideBreak ?? UUID())
            }
            list.append(SequenceName(id: s.id, name: s.name))
            parked[s.id] = SequenceRows(artist: s.artist, album: s.album, defaultGap: s.defaultGap, sideTarget: s.sideTarget,
                                        items: items, engineerNote: s.engineerNote ?? "")
        }
        guard let active = list.first(where: { $0.id == file.activeSequence })?.id ?? list.first?.id else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "No sequences"))
        }
        self.facts = facts
        sequenceList = list
        activeSequence = active
        sequenceRows = parked.removeValue(forKey: active)
        parkedRows = parked
        rejoin()
    }
}

extension PremasterAlignmentRecord: Codable {
    private enum Keys: String, CodingKey { case offset, confidence, setByHand, difference, closeCall }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        offset = try c.decodeIfPresent(Double.self, forKey: .offset)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence)
        setByHand = try c.decodeIfPresent(Bool.self, forKey: .setByHand) ?? false
        difference = try c.decodeIfPresent(PremasterDifference.self, forKey: .difference)
        closeCall = try c.decodeIfPresent(PremasterCloseCall.self, forKey: .closeCall)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encodeIfPresent(offset, forKey: .offset)
        try c.encodeIfPresent(confidence, forKey: .confidence)
        if setByHand { try c.encode(true, forKey: .setByHand) }
        try c.encodeIfPresent(difference, forKey: .difference)
        try c.encodeIfPresent(closeCall, forKey: .closeCall)
    }
}
