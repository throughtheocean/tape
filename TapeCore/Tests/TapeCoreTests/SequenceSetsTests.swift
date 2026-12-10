import XCTest
@testable import TapeCore

/// Several sequences in one project: made, switched, renamed and deleted, and written as format 5.
final class SequenceSetsTests: XCTestCase {
    private func file(_ name: String, frames: Int64 = 48000) -> SequenceFile {
        SequenceFile(path: "/tmp/\(name).wav", bookmark: nil, size: frames * 6, modified: Date(timeIntervalSince1970: 1_700_000_000),
                     sampleRate: 48000, channelCount: 2, frameCount: frames, bitDepth: 24, isFloat: false)
    }

    /// Three rows, the second with a pre-master and a clean version, a side break, a typed title and a note.
    private func album() -> Project {
        let m2 = file("02 Halo"), p2 = file("02 Halo pre"), c2 = file("02 Halo clean")
        var b = SequenceEntry(file: m2, gap: 3, note: "louder")
        b.premaster = PremasterSource(file: p2, offset: 0.5, confidence: 0.9, alignedVersions: [m2.contentID, p2.contentID])
        b.clean = PremasterSource(file: c2, offset: 0.25, setByHand: true, alignedVersions: [m2.contentID, c2.contentID])
        let a = SequenceEntry(file: file("01 Intro"), trimStart: 480)
        let c = SequenceEntry(file: file("03 Outro"), title: "Goodbye")
        var s = TapeSequence(artist: "Band", album: "Vinyl", items: [.track(a), .track(b), .sideBreak(id: UUID()), .track(c)])
        s.engineerNote = "Side A hot"
        return Project(sessionRate: 48000, sequence: s)
    }

    private func encoded(_ p: Project) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ProjectFile(document: p))
    }

    private func keys(_ data: Data) throws -> Set<String> {
        let o = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        return Set((o["document"] as! [String: Any]).keys)
    }

    func testDuplicateKeepsTracksTitlesAndNoteWithNewRowIDs() {
        var p = album()
        let original = p.sequence!, first = p.activeSequenceID
        let names = p.namesForSecondSequence
        XCTAssertEqual(names.existing, "Vinyl")
        XCTAssertEqual(names.copy, "Vinyl copy")
        let id = p.duplicateSequence(named: names.copy, renamingActive: names.existing)
        XCTAssertEqual(p.sequences.map(\.name), ["Vinyl", "Vinyl copy"])
        XCTAssertEqual(p.activeSequenceID, id)
        let copy = p.sequence!
        XCTAssertEqual(copy.entries.map(\.title), original.entries.map(\.title))
        XCTAssertEqual(copy.entries.map { $0.title == SequenceEntry.title(for: $0.file) }, [true, true, false], "followed or by hand")
        XCTAssertEqual(copy.entries.map(\.file), original.entries.map(\.file))
        XCTAssertEqual(copy.entries[1].clean, original.entries[1].clean)
        XCTAssertEqual(copy.entries[1].note, "louder")
        XCTAssertEqual(copy.engineerNote, "Side A hot")
        XCTAssertTrue(Set(copy.items.map(\.id)).isDisjoint(with: original.items.map(\.id)))
        let copyTracks = copy.entries.map { p.rowTracks[$0.id] }
        XCTAssertEqual(p.sequence(first)?.entries.map(\.id), original.entries.map(\.id))
        p.showSequence(first)
        XCTAssertEqual(p.sequence, original)
        XCTAssertEqual(original.entries.map { p.rowTracks[$0.id] }, copyTracks, "the same tracks")
        XCTAssertEqual(p.copyName(of: "Vinyl"), "Vinyl copy 2")
    }

    func testNewHasTheAlbumNamesAndNoRows() {
        var p = album()
        XCTAssertEqual(p.namesForSecondSequence.new, "Sequence 2")
        p.newSequence(named: "Sequence 2", renamingActive: "Vinyl")
        XCTAssertEqual(p.sequence?.entries, [])
        XCTAssertEqual(p.sequence?.album, "Vinyl")
        XCTAssertEqual(p.sequence?.artist, "Band")
        XCTAssertEqual(p.sequence?.engineerNote, "")
        XCTAssertEqual(p.nextSequenceName, "Sequence 3")
    }

    func testEachSequenceKeepsItsDecisionsAndSharesTheFacts() {
        var p = album()
        let first = p.activeSequenceID, row = p.sequence!.entries[1].id
        let copy = p.duplicateSequence(named: "Radio", renamingActive: "Vinyl")
        var s = p.sequence!
        s.items.remove(at: 0)
        s.updateEntry(s.entries[0].id) { $0.gap = 1 }
        p.sequence = s
        let copyRow = s.entries[0].id
        p.showSequence(first)
        XCTAssertEqual(p.sequence?.entries.count, 3)
        XCTAssertEqual(p.sequence?.entries[1].gap, 3)
        // Replace File in one plays the new master in both, with titles from the file following in both.
        p.replaceMaster(row: row, with: file("02 Halo v2"))
        XCTAssertEqual(p.sequence(copy)?.entries.first { $0.id == copyRow }?.file.fileName, "02 Halo v2.wav")
        XCTAssertEqual(p.sequence(copy)?.entries.first { $0.id == copyRow }?.title, "02 Halo v2")
        XCTAssertEqual(p.sequence(copy)?.entries.first { $0.id == copyRow }?.gap, 1)
        // A row added to the copy joins the track the other sequence has.
        p.showSequence(copy)
        var t = p.sequence!
        t.items.append(.track(SequenceEntry(file: file("01 Intro"))))
        p.sequence = t
        let added = p.sequence!.entries.last!.id
        p.showSequence(first)
        let introTrack = p.rowTracks[p.sequence!.entries[0].id]
        p.showSequence(copy)
        XCTAssertEqual(p.rowTracks[added], introTrack)
    }

    func testFilesOfEverySequenceAreSeenOnce() {
        var p = album()
        p.duplicateSequence(named: "Radio", renamingActive: "Vinyl")
        var s = p.sequence!
        s.items = [.track(SequenceEntry(file: file("04 Bonus")))]
        p.sequence = s
        XCTAssertEqual(p.allSequenceFiles.map(\.fileName),
                       ["04 Bonus.wav", "01 Intro.wav", "02 Halo.wav", "02 Halo pre.wav", "02 Halo clean.wav", "03 Outro.wav"])
    }

    func testDeleteShowsTheNextAndTheLastStays() {
        var p = album()
        let original = p
        let first = p.activeSequenceID
        let b = p.duplicateSequence(named: "B", renamingActive: "A")
        p.showSequence(first)
        let c = p.duplicateSequence(named: "C")
        XCTAssertEqual(p.sequences.map(\.name), ["A", "C", "B"], "after the shown one")
        p.deleteSequence(c)
        XCTAssertEqual(p.activeSequenceID, b)
        p.deleteSequence(b)
        XCTAssertEqual(p.activeSequenceID, first)
        XCTAssertEqual(p.sequences.map(\.name), [""])
        p.deleteSequence(first)
        XCTAssertEqual(p.sequences.count, 1)
        XCTAssertEqual(p, original)
    }

    func testOneSequenceIsWrittenAsBefore() throws {
        var p = album()
        let before = try encoded(p)
        p.duplicateSequence(named: "B", renamingActive: "A")
        p.deleteSequence(p.activeSequenceID)
        XCTAssertEqual(try encoded(p), before)
        XCTAssertFalse(try keys(before).contains("sequences"))
        XCTAssertEqual(ProjectFile(document: p).version, ProjectFile.premasterVersion)
    }

    func testFormatFiveRoundTrip() throws {
        var p = album()
        let first = p.activeSequenceID
        p.duplicateSequence(named: "Radio edit", renamingActive: "Vinyl")
        var s = p.sequence!
        s.items.removeLast()
        s.engineerNote = "Radio: limit harder"
        s.updateEntry(s.entries[0].id) { $0.title = "Intro (radio)" }
        p.sequence = s
        p.newSequence(named: "Empty")
        p.showSequence(first)
        var file = ProjectFile(document: p)
        XCTAssertEqual(file.version, 5)
        file.view.sequenceVersion = .clean
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        XCTAssertTrue(try keys(data).isSuperset(of: ["sequence", "sequenceFiles", "sequenceTracks", "pairAlignments", "sequences",
                                                     "activeSequence"]))
        let read = try JSONDecoder().decode(ProjectFile.self, from: data)
        XCTAssertEqual(read.document, p)
        XCTAssertEqual(read.document.activeSequenceID, first)
        XCTAssertEqual(read.document.sequences.map(\.name), ["Vinyl", "Radio edit", "Empty"])
        XCTAssertEqual(read.document.sequence(p.sequences[1].id)?.engineerNote, "Radio: limit harder")
        XCTAssertEqual(read.document.sequence(p.sequences[1].id)?.entries[1].clean?.offset, 0.25)
        XCTAssertEqual(read.document.sequence(p.sequences[1].id)?.entries[1].clean?.setByHand, true)
        XCTAssertEqual(read.view.sequenceVersion, .clean)
        XCTAssertEqual(try encoder.encode(read), data, "written back byte for byte")
        XCTAssertEqual(ProjectFile.unknownFields(in: data), [])
    }

    func testUnusedRecordsAreNotWritten() throws {
        var p = album()
        p.duplicateSequence(named: "B", renamingActive: "A")
        var s = p.sequence!
        s.items = [s.items[0]]
        p.sequence = s
        p.showSequence(p.sequences[0].id)
        s = p.sequence!
        s.items = [s.items[0]]
        p.sequence = s
        p.replaceMaster(row: s.entries[0].id, with: file("01 Intro v2"))
        let o = try JSONSerialization.jsonObject(with: try encoded(p)) as! [String: Any]
        let doc = o["document"] as! [String: Any]
        XCTAssertEqual((doc["sequenceTracks"] as! [Any]).count, 1)
        XCTAssertEqual((doc["sequenceFiles"] as! [[String: Any]]).map { ($0["file"] as! [String: Any])["path"] as! String },
                       ["/tmp/01 Intro v2.wav"])
        XCTAssertEqual((doc["pairAlignments"] as! [Any]).count, 0)
    }

    func testAFactChangeIsNotASequenceChange() {
        var p = album()
        p.duplicateSequence(named: "B", renamingActive: "A")
        let row = p.sequence!.entries[0].id
        var q = p
        q.setPremaster(row: row, file("01 Intro pre"), keepAlignment: false)
        XCTAssertFalse(q.changesSequence(from: p))
        XCTAssertNotEqual(q, p)
        q = p
        q.renameSequence(p.activeSequenceID, to: "C")
        XCTAssertTrue(q.changesSequence(from: p))
        XCTAssertNotEqual(q, p)
        q = p
        q.showSequence(p.sequences[0].id)
        XCTAssertTrue(q.changesSequence(from: p))
    }
}
