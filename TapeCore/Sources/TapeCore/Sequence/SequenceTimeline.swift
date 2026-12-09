import Foundation

/// A sequence laid out end to end at the playback rate: each track's trimmed part, then its gap. Playback renders it
/// as an edit list through the same renderer and engine as the timeline; nothing here touches the files.
public struct SequenceTimeline: Equatable, Sendable {
    public struct Slot: Equatable, Sendable {
        public var entryID: UUID
        /// Position among the tracks, from 0.
        public var index: Int
        /// Timeline frame the track starts at.
        public var position: Int64
        /// Played length, playback frames.
        public var length: Int64
        /// First played frame of the file, in playback frames.
        public var sourceIn: Int64
        /// The whole file, in playback frames.
        public var sourceFrames: Int64
        /// Silence after the track, playback frames; 0 after the last.
        public var gapAfter: Int64
        public var fadeIn: Fade
        public var fadeOut: Fade
        /// Whether a side break follows this track.
        public var breakAfter: Bool

        public var end: Int64 { position + length }
        public var range: SampleRange { SampleRange(start: position, end: end) }
    }

    public let rate: Double
    public let slots: [Slot]

    public static let empty = SequenceTimeline(rate: 48000, slots: [])

    init(rate: Double, slots: [Slot]) {
        self.rate = rate
        self.slots = slots
    }

    /// Lays out `sequence` at `rate`. `file` gives each entry's file as it is now (a changed file has a new length).
    public init(_ sequence: TapeSequence, rate: Double, file: (SequenceEntry) -> SequenceFile = { $0.file }) {
        self.rate = rate
        var slots: [Slot] = []
        var position: Int64 = 0
        for item in sequence.items {
            guard case let .track(e) = item else {
                if !slots.isEmpty { slots[slots.count - 1].breakAfter = true }
                continue
            }
            if let last = slots.indices.last { position = slots[last].end + slots[last].gapAfter }
            let f = file(e)
            let ratio = rate / max(f.sampleRate, 1)
            func scaled(_ frames: Int64) -> Int64 { f.sampleRate == rate ? frames : Int64((Double(frames) * ratio).rounded()) }
            let played = e.playedRange(frameCount: f.frameCount)
            let sourceIn = scaled(played.start)
            var fadeIn = e.fadeIn, fadeOut = e.fadeOut
            fadeIn.length = scaled(e.fadeIn.length)
            fadeOut.length = scaled(e.fadeOut.length)
            slots.append(Slot(entryID: e.id, index: slots.count, position: position, length: scaled(played.end) - sourceIn,
                              sourceIn: sourceIn, sourceFrames: scaled(f.frameCount),
                              gapAfter: Int64((max(0, e.gap) * rate).rounded()), fadeIn: fadeIn, fadeOut: fadeOut,
                              breakAfter: false))
        }
        if !slots.isEmpty {
            slots[slots.count - 1].gapAfter = 0
            slots[slots.count - 1].breakAfter = false
        }
        self.slots = slots
    }

    /// From the start of the first track to the end of the last, gaps included; no gap after the last track.
    public var length: Int64 { slots.last?.end ?? 0 }

    public func slot(_ entryID: UUID) -> Slot? { slots.first { $0.entryID == entryID } }

    /// The track playing at `frame`, or in whose gap `frame` lies.
    public func slotIndex(at frame: Int64) -> Int? {
        guard !slots.isEmpty else { return nil }
        return slots.lastIndex { $0.position <= frame } ?? 0
    }

    /// The regions playback renders. `sourceID` names the loaded file of each entry; entries it returns nil for (not
    /// loaded, missing) stay silent and keep their place.
    public func regions(_ sequence: TapeSequence, sourceID: (SequenceEntry) -> UUID?) -> [Region] {
        let entries = Dictionary(sequence.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return slots.compactMap { s in
            guard let e = entries[s.entryID], let id = sourceID(e), s.length > 0 else { return nil }
            return Region(id: s.entryID, name: e.title, sourceId: id, sourceIn: s.sourceIn, sourceOut: s.sourceIn + s.length,
                          position: s.position, fadeIn: s.fadeIn, fadeOut: s.fadeOut)
        }
    }

    /// The tracks of the two lanes a sequence with pre-masters plays as: playback renders both and hears one, so the
    /// switch between them keeps running and crossfades like the version compare.
    public static let masterLane = UUID(uuidString: "5E9A0000-0000-4000-8000-00000000000A")!
    public static let premasterLane = UUID(uuidString: "5E9A0000-0000-4000-8000-00000000000B")!
    public static let cleanLane = UUID(uuidString: "5E9A0000-0000-4000-8000-00000000000C")!

    /// One version of a row as playback places it: its loaded source, the offset (seconds, 0 for the master) and the
    /// listening gain.
    public struct LanePart: Sendable {
        public var sourceID: UUID
        public var offset: Double
        public var gainDB: Double

        public init(sourceID: UUID, offset: Double = 0, gainDB: Double = 0) {
            self.sourceID = sourceID
            self.offset = offset
            self.gainDB = gainDB
        }
    }

    /// The regions of both lanes, or all three with `clean`. Each slot keeps its place and length in each: the
    /// pre-master lane reads the row's pre-master from the master's played part shifted by its offset (silence where
    /// the file does not reach), and a row without an aligned pre-master plays its master there too. The clean lane
    /// does the same with the clean version, and a row without one plays what its pre-master lane plays. Rows `master`
    /// returns nil for stay silent.
    public func laneRegions(_ sequence: TapeSequence, master: (SequenceEntry) -> LanePart?,
                            premaster: (SequenceEntry) -> LanePart?, clean: ((SequenceEntry) -> LanePart?)? = nil) -> [Region] {
        let entries = Dictionary(sequence.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Region] = []
        for s in slots where s.length > 0 {
            guard let e = entries[s.entryID] else { continue }
            let m = master(e)
            let p = premaster(e) ?? m
            var lanes = [(Self.masterLane, m), (Self.premasterLane, p)]
            if let clean { lanes.append((Self.cleanLane, clean(e) ?? p)) }
            for (lane, part) in lanes {
                guard let part else { continue }
                let shift = Int64((part.offset * rate).rounded())
                out.append(Region(id: s.entryID, name: e.title, trackId: lane, sourceId: part.sourceID,
                                  sourceIn: s.sourceIn + shift, sourceOut: s.sourceIn + shift + s.length, position: s.position,
                                  gainDB: part.gainDB, fadeIn: s.fadeIn, fadeOut: s.fadeOut))
            }
        }
        return out
    }

    // MARK: Transitions

    /// Where each transition is played from: `preRoll` seconds before the end of every track but the last, or the
    /// track's start when it is shorter.
    public func transitionStarts(preRoll: Double) -> [Int64] {
        let pre = Int64((max(0, preRoll) * rate).rounded())
        return slots.dropLast().map { max($0.position, $0.end - pre) }
    }

    /// The first transition start after `frame`.
    public func nextTransition(after frame: Int64, preRoll: Double) -> Int64? {
        transitionStarts(preRoll: preRoll).first { $0 > frame }
    }

    /// The last transition start more than `grace` seconds before `frame`, so a second press within that time goes
    /// one further back instead of replaying the same transition.
    public func previousTransition(before frame: Int64, preRoll: Double, grace: Double = 2) -> Int64? {
        let g = Int64(grace * rate)
        return transitionStarts(preRoll: preRoll).last { $0 < frame - g }
    }
}
