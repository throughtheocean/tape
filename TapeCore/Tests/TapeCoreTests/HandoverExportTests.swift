import XCTest
@testable import TapeCore

/// Handover step 2: an export of pre-masters with their clean versions. Plans only; no audio is read.
final class HandoverExportTests: XCTestCase {
    private func file(_ name: String, frames: Int64, rate: Double = 48000) -> SequenceFile {
        SequenceFile(path: "/tmp/\(name).wav", bookmark: nil, size: 1, modified: Date(timeIntervalSince1970: 1), sampleRate: rate,
                     channelCount: 2, frameCount: frames, bitDepth: 24, isFloat: false)
    }

    /// Four tracks on two sides (A: One, Two; B: Three, Four); every one has a pre-master, all but Four a clean, and
    /// Three's clean is at 96 kHz.
    private func album() -> (TapeSequence, [UUID: SequenceTake], [UUID: SequenceTake]) {
        var entries: [SequenceEntry] = []
        var pres: [UUID: SequenceTake] = [:], cleans: [UUID: SequenceTake] = [:]
        for (i, title) in ["One", "Two", "Three", "Four"].enumerated() {
            let m = file("m\(i)", frames: 480_000 + Int64(i) * 1000)
            let p = file("p\(i)", frames: 600_000)
            let c = file("c\(i)", frames: i == 2 ? 1_200_000 : 600_000, rate: i == 2 ? 96000 : 48000)
            let e = SequenceEntry(file: m, title: title, trimStart: 4800, fadeIn: Fade(length: 2400, shape: .linear),
                                  fadeOut: Fade(length: 4800, shape: .linear),
                                  premaster: PremasterSource(file: p, offset: 1.0, confidence: 0.9),
                                  clean: i == 3 ? nil : PremasterSource(file: c, offset: 0.5, confidence: 0.95))
            entries.append(e)
            pres[e.id] = .aligned(.premaster, e, master: m, file: p, offset: 1.0)
            if i != 3 { cleans[e.id] = .aligned(.clean, e, master: m, file: c, offset: 0.5) }
        }
        let items: [SequenceItem] = [.track(entries[0]), .track(entries[1]), .sideBreak(id: UUID()), .track(entries[2]), .track(entries[3])]
        return (TapeSequence(artist: "Band", album: "Record", items: items), pres, cleans)
    }

    private func plan(_ seq: TapeSequence, _ pres: [UUID: SequenceTake], _ cleans: [UUID: SequenceTake],
                      options: PremasterOptions = PremasterOptions(),
                      blocked: [UUID: String] = [:], changedMaster: Set<UUID> = []) -> PremasterPlan {
        PremasterPlan.make(seq, options: options, timeline: nil, file: { $0.file }, missing: { _ in false },
                           measurement: { _ in nil }, premaster: { .take(pres[$0.id]!) },
                           clean: PremasterVersionSource(row: { e in
                               if let why = blocked[e.id] { return .blocked(why) }
                               return cleans[e.id].map { .take($0) }
                           }),
                           reference: PremasterVersionSource(row: { e in
                               changedMaster.contains(e.id) ? .blocked("master changed") : .take(.master(e, file: e.file))
                           }))
    }

    func testCleansGoNextToTheirPremastersAsLongAndARowWithoutOneDoesNotBlock() {
        let (seq, pres, cleans) = album()
        let p = plan(seq, pres, cleans)
        XCTAssertTrue(p.hasClean)
        XCTAssertTrue(p.includesClean)
        XCTAssertTrue(p.canExport, "\(p.blockers)")
        XCTAssertEqual(p.cleans.count, 3)
        XCTAssertEqual(p.withoutClean, ["B2 Four"])
        for c in p.cleans {
            let t = p.tracks.first { $0.entry.id == c.entry.id }!
            XCTAssertEqual(Double(c.length) / c.rate, Double(t.length) / t.rate, accuracy: 0.0005, c.entry.title)
            XCTAssertEqual(c.version, .clean)
        }
        XCTAssertEqual(p.tracks[0].fileName, "A1-Band-One-premaster.wav")
        XCTAssertEqual(p.cleans[0].fileName, "A1-Band-One-clean.wav")
        // Side A has every clean, side B does not: no clean side file for B, and it says which track lacks one.
        XCTAssertEqual(p.writtenCleanSides.map(\.letter), ["A"])
        XCTAssertEqual(p.writtenCleanSides.first?.fileName, "Band-Record-side-A-clean.wav")
        XCTAssertEqual(p.writtenCleanSides.first?.length, p.writtenSides.first?.length)
        // Three's clean (96 kHz) starts where its pre-master does in side B.
        let three = p.cleans.first { $0.entry.title == "Three" }!
        XCTAssertEqual(Double(three.startWithinSide) / three.rate, Double(p.tracks[2].startWithinSide) / p.tracks[2].rate, accuracy: 0.0005)
        let b = p.cleanSides.first { $0.letter == "B" }!
        XCTAssertTrue(b.blockedReason?.contains("B2 Four has no clean version") == true, b.blockedReason ?? "")
        let files = p.fileList
        XCTAssertEqual(files.filter { $0.hasSuffix("-clean.wav") }.count, 4)
        XCTAssertEqual(files.firstIndex(of: "Band-Record-premaster/tracks/A1-Band-One-clean.wav"),
                       files.firstIndex(of: "Band-Record-premaster/tracks/A1-Band-One-premaster.wav")! + 1)
    }

    func testAProblemWithAnExistingCleanBlocksOnlyWhileTheBoxIsOn() {
        let (seq, pres, cleans) = album()
        let three = seq.entries[2].id
        let why = "clean differs from the master in the middle; Go To, listen, then Confirm, or replace it"
        let p = plan(seq, pres, cleans, blocked: [three: why])
        XCTAssertFalse(p.canExport)
        XCTAssertEqual(p.blockers, ["B1 Three: \(why)"])
        var off = PremasterOptions()
        off.includeClean = false
        let q = plan(seq, pres, cleans, options: off, blocked: [three: why])
        XCTAssertTrue(q.canExport)
        XCTAssertTrue(q.hasClean)
        XCTAssertFalse(q.includesClean)
        XCTAssertTrue(q.cleans.isEmpty)
        XCTAssertTrue(q.cleanSides.isEmpty)
        XCTAssertTrue(q.withoutClean.isEmpty)
        XCTAssertFalse(q.fileList.contains { $0.contains("clean") })
    }

    func testTracklistPrintsTheNoteAndBothFilesOfEachTrack() {
        var (seq, pres, cleans) = album()
        seq.engineerNote = "First line\nSecond line"
        let p = plan(seq, pres, cleans)
        let lines = p.tracklist().components(separatedBy: "\n")
        XCTAssertEqual(Array(lines.prefix(5)), ["Note to the engineer", "", "First line", "Second line", ""])
        let text = lines.joined(separator: "\n")
        for t in p.tracks { XCTAssertTrue(text.contains(t.fileName), t.fileName) }
        for c in p.cleans { XCTAssertTrue(text.contains(c.fileName), c.fileName) }
        XCTAssertEqual(lines.filter { $0.contains("no clean version") }.count, 1)
        XCTAssertTrue(text.contains("Band-Record-side-A-clean.wav"))
        // Without a note nothing is printed above the headline.
        seq.engineerNote = ""
        XCTAssertTrue(plan(seq, pres, cleans).tracklist().hasPrefix("Pre-master and clean versions."))
        let reference = p.reference(folder: "f", sequencePath: nil, appVersion: "Tape")
        XCTAssertTrue(reference.contains("Clean:       /tmp/c0.wav\n"))
        XCTAssertTrue(reference.contains("+0.50000 s, found (match score 0.95): the master's first sample lies there in the clean"))
        XCTAssertTrue(reference.contains("Clean:       no clean version"))
    }

    func testVersionTokenAndCleanSuffix() {
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, version: .premaster, nr: "A1", artist: "Band", title: "One"),
                       "A1-Band-One-premaster")
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, version: .clean, nr: "A1", artist: "Band", title: "One"),
                       "A1-Band-One-clean")
        XCTAssertEqual(PremasterNaming.name("{nr} {title}", version: .premaster, nr: "01", title: "One"), "01 One")
        XCTAssertEqual(PremasterNaming.name("{nr} {title}", version: .clean, nr: "01", title: "One"), "01 One-clean")
        XCTAssertEqual(PremasterNaming.name("{title} ({version})", version: .clean, title: "One"), "One (clean)")
        // Masters alone keep the names they had.
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, version: .master, nr: "01", title: "One"), "01-One-premaster")
    }

    func testRememberedOldDefaultsBecomeTheNewOnesAndTheBoxIsNotRemembered() throws {
        var old = PremasterOptions()
        old.trackPattern = PremasterNaming.oldTrackPattern
        old.sidePattern = PremasterNaming.oldSidePattern
        old.includeClean = false
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("includeClean"))
        let read = try JSONDecoder().decode(PremasterOptions.self, from: data)
        XCTAssertEqual(read.trackPattern, PremasterNaming.trackPattern)
        XCTAssertEqual(read.sidePattern, PremasterNaming.sidePattern)
        XCTAssertTrue(read.includeClean)
        var own = PremasterOptions()
        own.trackPattern = "{nr} {title}"
        XCTAssertEqual(try JSONDecoder().decode(PremasterOptions.self, from: JSONEncoder().encode(own)).trackPattern, "{nr} {title}")
    }

    func testTheNoteIsKeptAndAnEmptyOneIsNotWritten() throws {
        var seq = TapeSequence(artist: "A")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(seq), as: UTF8.self).contains("engineerNote"))
        seq.engineerNote = "Two lines\nhere"
        let back = try JSONDecoder().decode(TapeSequence.self, from: JSONEncoder().encode(seq))
        XCTAssertEqual(back.engineerNote, "Two lines\nhere")
        var project = Project()
        project.sequence = seq
        XCTAssertEqual(project.sequence?.engineerNote, "Two lines\nhere")
    }

    // MARK: Step 3: reference masters

    func testReferenceMastersGoIntoTheirOwnFolderAsLongAsThePremastersAndOnlyWhenAsked() {
        let (seq, pres, cleans) = album()
        XCTAssertTrue(plan(seq, pres, cleans).references.isEmpty, "off until turned on")
        var on = PremasterOptions()
        on.includeReference = true
        let p = plan(seq, pres, cleans, options: on)
        XCTAssertTrue(p.includesReference)
        XCTAssertEqual(p.references.count, 4)
        XCTAssertTrue(p.canExport, "\(p.blockers)")
        for r in p.references {
            let t = p.tracks.first { $0.entry.id == r.entry.id }!
            XCTAssertEqual(Double(r.length) / r.rate, Double(t.length) / t.rate, accuracy: 0.0005, r.entry.title)
            XCTAssertEqual(r.range, r.entry.playedRange(frameCount: r.file.frameCount))
            XCTAssertTrue(r.isReference)
        }
        XCTAssertEqual(p.references[0].fileName, "A1-Band-One-reference-master.wav")
        let refs = p.fileList.filter { $0.contains("reference") }
        XCTAssertEqual(refs.count, 4)
        XCTAssertTrue(refs.allSatisfy { $0.hasPrefix("Band-Record-premaster/reference-masters/") })
        XCTAssertFalse(p.fileList.contains { $0.contains("/tracks/") && $0.contains("reference") })
        XCTAssertFalse(p.fileList.contains { $0.contains("/sides/") && $0.contains("reference") })
        let tracklist = p.tracklist()
        XCTAssertTrue(tracklist.contains("All files of a track start at the same moment and have the same length."))
        XCTAssertEqual(tracklist.components(separatedBy: "\n").filter { $0.contains("reference only") && $0.contains("Reference master") }.count, 4)
        XCTAssertTrue(p.reference(folder: "f", sequencePath: nil, appVersion: "Tape")
            .contains("Reference:   reference-masters/A1-Band-One-reference-master.wav"))
        // Off: no folder, no line.
        let off = plan(seq, pres, cleans)
        XCTAssertFalse(off.fileList.contains { $0.contains("reference-masters") })
        XCTAssertFalse(off.tracklist().contains("reference"))
        // A pattern without {version}.
        on.trackPattern = "{nr} {title}"
        XCTAssertEqual(plan(seq, pres, cleans, options: on).references[0].fileName, "A1 One-reference-master.wav")
    }

    func testAChangedMasterBlocksOnlyAsReferenceAndNeverStandsInForAPremaster() {
        let (seq, pres, cleans) = album()
        var on = PremasterOptions()
        on.includeReference = true
        let two = seq.entries[1].id
        XCTAssertEqual(plan(seq, pres, cleans, options: on, changedMaster: [two]).blockers, ["A2 Two: master changed"])
        XCTAssertTrue(plan(seq, pres, cleans, changedMaster: [two]).canExport)
        // Without pre-masters the export writes masters as before; the box adds nothing there.
        let masters = PremasterPlan.make(seq, options: on, timeline: nil, file: { $0.file }, missing: { _ in false },
                                         measurement: { _ in nil },
                                         reference: PremasterVersionSource(row: { .take(.master($0, file: $0.file)) }))
        XCTAssertFalse(masters.includesReference)
        XCTAssertTrue(masters.references.isEmpty)
    }

    /// The sheet offers text only into a note that is empty or still exactly an offered text; a note of mine is
    /// never changed, also with the reference box on and with the sentence deleted on purpose.
    func testTheSheetOffersOnlyIntoAnEmptyOrOfferedNoteAndRememberedBoxStaysOn() throws {
        let clean = PremasterPlan.cleanNote, ref = PremasterPlan.referenceNote
        XCTAssertEqual(PremasterPlan.offeredNote("", clean: false, reference: true), ref, "an empty note gets the offer")
        XCTAssertEqual(PremasterPlan.offeredNote("", clean: true, reference: true), clean + "\n\n" + ref)
        XCTAssertEqual(PremasterPlan.offeredNote(clean, clean: true, reference: true), clean + "\n\n" + ref, "still as offered")
        XCTAssertEqual(PremasterPlan.offeredNote(ref + "\n", clean: true, reference: true), clean + "\n\n" + ref)
        XCTAssertEqual(PremasterPlan.offeredNote("Mine.", clean: true, reference: true), "Mine.", "my note is unchanged")
        XCTAssertEqual(PremasterPlan.offeredNote(clean + " Thanks!", clean: true, reference: true), clean + " Thanks!")
        XCTAssertEqual(PremasterPlan.offeredNote("Mine.\n\n" + ref, clean: true, reference: true), "Mine.\n\n" + ref)
        // An offered text the export no longer writes stays, for the stale-note warning.
        XCTAssertEqual(PremasterPlan.offeredNote(clean, clean: false, reference: false), clean)
        XCTAssertEqual(PremasterPlan.offeredNote("", clean: false, reference: false), "")
        var o = PremasterOptions()
        o.includeReference = true
        XCTAssertTrue(try JSONDecoder().decode(PremasterOptions.self, from: JSONEncoder().encode(o)).includeReference)
        XCTAssertFalse(try JSONDecoder().decode(PremasterOptions.self, from: Data("{}".utf8)).includeReference)
    }

    func testANoteStillAsOfferedWarnsWhenItsFilesDoNotGoOut() {
        let clean = PremasterPlan.cleanNote, ref = PremasterPlan.referenceNote
        let both = PremasterPlan.offeredNote("", clean: true, reference: true)
        let cleanWarning = "The note mentions clean versions, but none are exported."
        let refWarning = "The note mentions reference masters, but none are exported."
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(clean, includesClean: false, includesReference: false), [cleanWarning])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(clean, includesClean: true, includesReference: false), [])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(ref, includesClean: true, includesReference: false), [refWarning])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(both, includesClean: false, includesReference: false), [cleanWarning, refWarning])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(both, includesClean: true, includesReference: false), [refWarning])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(both + "\n", includesClean: false, includesReference: true), [cleanWarning])
        // Edited: mine, no warning.
        XCTAssertEqual(PremasterPlan.staleNoteWarnings(clean + " Thanks!", includesClean: false, includesReference: false), [])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings("Mine.\n\n" + ref, includesClean: false, includesReference: false), [])
        XCTAssertEqual(PremasterPlan.staleNoteWarnings("", includesClean: false, includesReference: false), [])
    }

    // MARK: Limited files

    private func peaks(_ track: PremasterTrack, _ values: [Double]) -> [PremasterTrack] {
        values.map { v in
            var t = track
            t.measurement = SequenceMeasurement(samplePeakDB: v - 0.3, truePeakDB: v, integratedLUFS: -14, frames: t.length,
                                                sampleRate: t.rate, bitDepth: 24, channels: 2, isFloat: false, clipRuns: 0,
                                                firstSampleDB: -90, lastSampleDB: -90, tailPeakDB: -60)
            return t
        }
    }

    /// Nine of twelve pre-masters at -1.0 dBTP (within 0.1 dB) warn; six of twelve do not; below four tracks no
    /// check; the cleans are a group of their own; reference masters never count.
    func testMoreThanHalfAtTheSameTruePeakLookLimited() {
        let (seq, pres, cleans) = album()
        var o = PremasterOptions()
        o.includeReference = true
        var p = plan(seq, pres, cleans, options: o)
        let t = p.tracks[0], c = p.cleans[0]
        let nine = [-1.0, -1.02, -0.95, -1.0, -1.05, -0.98, -1.0, -1.01, -0.96, -3.2, -2.1, -4.0]
        p.tracks = peaks(t, nine)
        XCTAssertEqual(p.limitedWarnings, ["9 of 12 tracks peak at exactly -1.0 dBTP. They look limited. "
                                           + "A pre-master is normally the version without the limiter."])
        p.tracks = peaks(t, [-1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -3.0, -2.5, -2.0, -4.0, -5.0, -6.0])
        XCTAssertEqual(p.limitedWarnings, [], "six of twelve is not more than half")
        p.tracks = peaks(t, [-1.0, -1.0, -1.0])
        XCTAssertEqual(p.limitedWarnings, [], "fewer than four tracks: no check")
        p.tracks = []
        p.cleans = peaks(c, [0.4, 0.4, 0.45, -2])
        XCTAssertEqual(p.limitedWarnings, ["3 of 4 clean versions peak at exactly +0.4 dBTP. They look limited. "
                                           + "A pre-master is normally the version without the limiter."])
        p.cleans = []
        p.references = peaks(p.references[0], Array(repeating: -1.0, count: 12))
        XCTAssertEqual(p.limitedWarnings, [], "reference masters are limited on purpose")
        XCTAssertEqual(p.limitedChecks, [])
    }

    /// Tracks not measured yet: the group waits instead of giving a result, and gives it once they are in.
    func testTheLimitedCheckWaitsForUnmeasuredTracks() {
        let (seq, pres, cleans) = album()
        var p = plan(seq, pres, cleans)
        let t = p.tracks[0]
        var group = peaks(t, Array(repeating: -1.0, count: 12))
        for i in 7..<12 { group[i].measurement = nil }
        p.tracks = group
        p.cleans = []
        XCTAssertEqual(p.limitedChecks.map(\.text), ["Limited check: waiting for 5 tracks"])
        XCTAssertEqual(p.limitedWarnings, [], "no result while it waits")
        XCTAssertEqual(p.limitedWaiting, 5)
        p.tracks = peaks(t, Array(repeating: -1.0, count: 12))
        XCTAssertEqual(p.limitedWarnings, ["12 of 12 tracks peak at exactly -1.0 dBTP. They look limited. "
                                           + "A pre-master is normally the version without the limiter."])
        XCTAssertEqual(p.limitedWaiting, 0)
        p.cleans = peaks(p.cleans.first ?? t, [-2, -3, -4, -5])
        p.cleans[0].measurement = nil
        XCTAssertEqual(p.limitedChecks.last?.text, "Limited check: waiting for 1 clean version")
        p.tracks = peaks(t, [-1, -1, -1])
        p.tracks[0].measurement = nil
        XCTAssertEqual(p.limitedChecks.count, 1, "fewer than four tracks: no check, so nothing to wait for")
    }

    // MARK: Paste Titles

    private func twelve() -> TapeSequence {
        TapeSequence(items: (1...12).map { .track(SequenceEntry(file: file(String(format: "%02d master", $0), frames: 48000))) })
    }

    /// Twelve lines onto twelve rows, onto ten (two dropped), and ten lines onto twelve (two keep theirs); empty lines
    /// skipped. The sequence before is the one undo step.
    func testPasteTitlesSetsOnePerRowInOrder() {
        let lines = (1...12).map { "Song \($0)" }
        let text = lines.joined(separator: "\n") + "\n\n"
        XCTAssertEqual(TapeSequence.pastedTitles("A\n\n  B \r\nC\n"), ["A", "B", "C"])

        var s = twelve()
        let before = s
        let all = Set(s.entries.map(\.id))
        XCTAssertEqual(s.pasteTitles(TapeSequence.pastedTitles(text), onto: all).rows.count, 12)
        s.setPastedTitles(TapeSequence.pastedTitles(text), onto: all)
        XCTAssertEqual(s.entries.map(\.title), lines)
        s = before
        XCTAssertEqual(s.entries.map(\.title), before.entries.map(\.title))

        let ten = Set(s.entries.suffix(10).map(\.id))
        XCTAssertEqual(s.pasteTitles(lines, onto: ten).dropped, 2)
        s.setPastedTitles(lines, onto: ten)
        XCTAssertEqual(s.entries.map(\.title), ["01 master", "02 master"] + lines.prefix(10))
        s = before

        let tenLines = Array(lines.prefix(10))
        XCTAssertEqual(s.pasteTitles(tenLines, onto: all).rows.count, 10)
        s.setPastedTitles(tenLines, onto: all)
        XCTAssertEqual(s.entries.map(\.title), tenLines + ["11 master", "12 master"])
    }

    /// A pasted title counts as entered: Replace File keeps it.
    func testAPastedTitleStaysThroughReplaceFile() {
        var p = Project(sequence: twelve())
        let first = p.sequence!.entries[0].id
        p.sequence?.setPastedTitles(["Opening"], onto: [first])
        p.replaceMaster(row: first, with: file("01 master v2", frames: 48000))
        XCTAssertEqual(p.sequence!.entry(first)?.title, "Opening")
        XCTAssertEqual(p.sequence!.entry(first)?.file.baseName, "01 master v2")
    }
}

/// The list's export name and True Peak column.
final class SequenceListTextTests: XCTestCase {
    /// A long title: the export name keeps its start (the number) and its end (version and suffix).
    func testALongExportNameIsCutInTheMiddle() {
        let name = "01-Maik Bluhm-A Very Long Title That Does Not Fit Under The Row At All-premaster.wav"
        let shown = SequenceChecks.middleTruncated(name) { $0.count <= 40 }
        XCTAssertEqual(shown.count, 40)
        XCTAssertTrue(shown.hasPrefix("01-Maik Bluhm-"), shown)
        XCTAssertTrue(shown.hasSuffix("-premaster.wav"), shown)
        XCTAssertTrue(shown.contains("…"))
        XCTAssertEqual(SequenceChecks.middleTruncated("01-Short-premaster.wav") { $0.count <= 40 }, "01-Short-premaster.wav")
    }

    /// Above 0 the column shows the plus sign; 0 and below as before.
    func testTruePeakAboveZeroShowsThePlusSign() {
        XCTAssertEqual(SequenceChecks.truePeakText(0.4), "+0.4 dBTP")
        XCTAssertEqual(SequenceChecks.truePeakText(-1.0), "-1.0 dBTP")
        XCTAssertEqual(SequenceChecks.truePeakText(0), "0.0 dBTP")
        XCTAssertEqual(SequenceChecks.truePeakText(-.infinity), "– dBTP")
    }
}
