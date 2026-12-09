import XCTest
@testable import TapeCore

/// Facts (files, tracks, alignments) stored once, rows joined to them, and documents read and written as before.
final class SequenceFactsTests: XCTestCase {
    private func file(_ name: String, modified: TimeInterval = 1_700_000_000, frames: Int64 = 48000) -> SequenceFile {
        SequenceFile(path: "/tmp/\(name).wav", bookmark: nil, size: frames * 6, modified: Date(timeIntervalSince1970: modified),
                     sampleRate: 48000, channelCount: 2, frameCount: frames, bitDepth: 24, isFloat: false)
    }

    /// Two rows with the same master and pre-master, as an older build wrote them: one aligned and confirmed pair.
    private func samePairTwice() -> (Project, SequenceEntry, SequenceEntry) {
        let m = file("02 Halo master v3"), p = file("02_Halo_pre-master_24b", frames: 96000)
        let pair = [m.contentID, p.contentID]
        let source = PremasterSource(file: p, offset: 0.25, confidence: 0.9, alignedVersions: pair,
                                     difference: PremasterDifference(versions: pair, offset: 0.25, spans: [.init(start: 10, end: 12)],
                                                                     confirmed: true))
        var a = SequenceEntry(file: m, title: "Halo", trimStart: 480, fadeIn: Fade(length: 960))
        a.premaster = source
        var b = SequenceEntry(file: m, title: "Halo (reprise)", gap: 3)
        b.premaster = source
        let seq = TapeSequence(artist: "A", album: "B", items: [.track(a), .sideBreak(id: UUID()), .track(b)])
        return (Project(sessionRate: 48000, sequence: seq), a, b)
    }

    private func encoded(_ file: ProjectFile) throws -> Data {
        var file = file
        file.version = ProjectFile.version(for: file)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(file)
    }

    /// Reads and writes back a package through `TapePackage`, as opening and saving does; the bytes must not change.
    /// `written`: what the first save wrote, for a file an older build saved (whose view has fewer fields).
    @discardableResult
    private func assertRoundTrip(_ package: URL, fromOlderBuild: Bool = false, file: StaticString = #filePath,
                                 line: UInt = #line) throws -> Data {
        let copy = TestAudio.tempDirectory().appendingPathComponent(package.lastPathComponent)
        try FileManager.default.copyItem(at: package, to: copy)
        let pkg = TapePackage(url: copy)
        let before = try Data(contentsOf: copy.appendingPathComponent("project.json"))
        try pkg.save(try pkg.load())
        let written = try Data(contentsOf: copy.appendingPathComponent("project.json"))
        if !fromOlderBuild { XCTAssertEqual(written, before, "\(package.path) wrote back other bytes", file: file, line: line) }
        try pkg.save(try pkg.load())
        let again = try Data(contentsOf: copy.appendingPathComponent("project.json"))
        XCTAssertEqual(again, written, "\(package.path) changed on a second save", file: file, line: line)
        return written
    }

    /// The same pair on two rows reads and writes back unchanged, and the rows share one track.
    func testSamePairOnTwoRowsRoundTrips() throws {
        let (p, a, b) = samePairTwice()
        XCTAssertEqual(p.facts.tracks.count, 1)
        XCTAssertEqual(p.facts.files.count, 2)
        XCTAssertEqual(p.facts.alignments.count, 1)
        XCTAssertEqual(p.sequence?.entry(a.id), a)
        XCTAssertEqual(p.sequence?.entry(b.id), b)

        let data = try encoded(ProjectFile(document: p))
        let read = try JSONDecoder().decode(ProjectFile.self, from: data)
        XCTAssertEqual(read.document, p)
        XCTAssertEqual(read.version, ProjectFile.premasterVersion)
        XCTAssertEqual(try encoded(read), data)

        let dir = TestAudio.tempDirectory().appendingPathComponent("Same Pair.tape")
        try TapePackage(url: dir).save(ProjectFile(document: p))
        try assertRoundTrip(dir)
    }

    /// One confirmation serves both rows of the same pair, and a moved file moves for both.
    func testSamePairOnTwoRowsSharesFacts() {
        var (p, a, b) = samePairTwice()
        p.updateAlignment(row: a.id) { $0.difference?.confirmed = false }
        XCTAssertEqual(p.sequence?.entry(b.id)?.premaster?.difference?.confirmed, false)
        p.updateAlignment(row: b.id) { $0.difference?.confirmed = true }
        XCTAssertEqual(p.sequence?.entry(a.id)?.premaster?.difference?.confirmed, true)

        p.updateFile(row: a.id, .master) { $0.path = "/Moved/02 Halo master v3.wav" }
        XCTAssertEqual(p.sequence?.entry(b.id)?.file.path, "/Moved/02 Halo master v3.wav")
        XCTAssertEqual(p.sequence?.entry(b.id)?.title, "Halo (reprise)", "decisions stay the row's")
        XCTAssertEqual(p.sequence?.entry(b.id)?.gap, 3)
    }

    /// A row added for a file the sequence already plays joins its track: Replace File… on one changes the other.
    func testAddedRowJoinsTheTrackOfItsMaster() {
        var (p, a, _) = samePairTwice()
        let added = SequenceEntry(file: file("02 Halo master v3"), title: "Halo again")
        p.sequence?.items.append(.track(added))
        XCTAssertEqual(p.facts.tracks.count, 1)
        XCTAssertEqual(p.sequence?.entry(added.id)?.premaster, a.premaster, "the track's pre-master comes with it")

        p.replaceMaster(row: added.id, with: file("02 Halo master v4", modified: 1_700_000_100))
        XCTAssertEqual(p.sequence?.entries.map(\.file.baseName), ["02 Halo master v4", "02 Halo master v4", "02 Halo master v4"])
    }

    /// A file or alignment written through `sequence` is not taken; decisions in the same write are.
    func testFactWrittenThroughTheSequenceIsKeptAndLogged() {
        var (p, a, _) = samePairTwice()
        Project.stopsAtFactWrite = false
        defer { Project.stopsAtFactWrite = true }
        p.sequence?.updateEntry(a.id) { e in
            e.title = "Halo (edit)"
            e.premaster = nil
            e.file.path = "/Elsewhere/x.wav"
        }
        XCTAssertEqual(p.sequence?.entry(a.id)?.title, "Halo (edit)")
        XCTAssertEqual(p.sequence?.entry(a.id)?.premaster, a.premaster)
        XCTAssertEqual(p.sequence?.entry(a.id)?.file, a.file)
    }

    /// Rows read from an older document that knew one pair differently: one alignment, the confirmed one.
    func testDifferingAlignmentsOfOnePairMergeToTheConfirmedOne() {
        let m = file("m"), pre = file("p")
        let pair = [m.contentID, pre.contentID]
        var a = SequenceEntry(file: m), b = SequenceEntry(file: m)
        a.premaster = PremasterSource(file: pre, offset: 0.5, confidence: 0.95, alignedVersions: pair)
        b.premaster = PremasterSource(file: pre, offset: 0.25, confidence: 0.6, alignedVersions: pair,
                                      closeCall: PremasterCloseCall(other: 0.5, gap: 0.01, confirmed: true))
        let p = Project(sequence: TapeSequence(items: [.track(a), .track(b)]))
        XCTAssertEqual(p.sequence?.entries.map { $0.premaster?.offset }, [0.25, 0.25])
    }

    // MARK: Replace File and titles

    /// "Halo 07 Master" with its title from the file, trimmed, faded, with gap and note; and the same track again as
    /// a row whose title was entered.
    private func halo() -> (Project, SequenceEntry, SequenceEntry) {
        let m = file("Halo 07 Master")
        let a = SequenceEntry(file: m, trimStart: 480, trimEnd: 40000, fadeIn: Fade(length: 960), fadeOut: Fade(length: 4800),
                              gap: 3, note: "mix 4")
        let b = SequenceEntry(file: m, title: "Halo (live)")
        return (Project(sequence: TapeSequence(items: [.track(a), .track(b)])), a, b)
    }

    private func exportNames(_ p: Project) -> [String] {
        PremasterPlan.make(p.sequence!, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                           measurement: { _ in nil }).tracks.map(\.fileName)
    }

    /// A title from the file becomes the new file's, and the export name follows; trims, fades, gap and note stay.
    /// A title entered by hand stays. Each row of the track is checked on its own.
    func testReplaceMasterTakesTheNewTitleOnlyWhereItCameFromTheFile() {
        var (p, a, b) = halo()
        XCTAssertEqual(a.title, "Halo 07 Master")
        XCTAssertTrue(exportNames(p)[0].contains("Halo 07 Master"))
        p.replaceMaster(row: a.id, with: file("Northern Line 11 Master", modified: 1_700_000_500))
        let r = p.sequence!.entry(a.id)!
        XCTAssertEqual(r.file.baseName, "Northern Line 11 Master")
        XCTAssertEqual(r.title, "Northern Line 11 Master")
        XCTAssertTrue(exportNames(p)[0].contains("Northern Line 11 Master"), exportNames(p)[0])
        XCTAssertEqual([r.trimStart, r.trimEnd, r.fadeIn.length, r.fadeOut.length], [480, 40000, 960, 4800])
        XCTAssertEqual(r.gap, 3)
        XCTAssertEqual(r.note, "mix 4")
        XCTAssertEqual(p.sequence!.entry(b.id)?.file.baseName, "Northern Line 11 Master", "the same track")
        XCTAssertEqual(p.sequence!.entry(b.id)?.title, "Halo (live)", "an entered title stays")
    }

    /// Locate with another name follows the same rule; the same name changes nothing.
    func testLocateUnderAnotherNameRetitlesTitlesFromTheFile() {
        var (p, a, b) = halo()
        p.relocate(row: a.id, .master, to: file("Halo 07 Master", modified: 1_700_000_001), as: .same)
        XCTAssertEqual(p.sequence!.entry(a.id)?.title, "Halo 07 Master")
        p.relocate(row: a.id, .master, to: file("Halo 07 Master FINAL"), as: .other)
        XCTAssertEqual(p.sequence!.entries.map(\.title), ["Halo 07 Master FINAL", "Halo (live)"])
        XCTAssertEqual(b.title, "Halo (live)")
    }

    /// Setting, replacing, locating or removing the pre-master changes no title.
    func testPremasterChangesNoTitle() {
        var (p, a, _) = halo()
        let titles = p.sequence!.entries.map(\.title)
        p.setPremaster(row: a.id, file("Halo premaster"), keepAlignment: false)
        p.setPremaster(row: a.id, file("Halo premaster v2"), keepAlignment: false)
        p.relocate(row: a.id, .premaster, to: file("Halo premaster v3"), as: .other)
        p.removePremaster(row: a.id)
        XCTAssertEqual(p.sequence!.entries.map(\.title), titles)
    }

    /// Undo puts back the project as it was: file and title in one step.
    func testUndoOfAReplaceRestoresFileAndTitle() {
        var (p, a, _) = halo()
        let before = p
        p.replaceMaster(row: a.id, with: file("Northern Line 11 Master"))
        XCTAssertNotEqual(p, before)
        p = before
        XCTAssertEqual(p.sequence!.entry(a.id)?.title, "Halo 07 Master")
        XCTAssertEqual(p.sequence!.entry(a.id)?.file.baseName, "Halo 07 Master")
    }

    /// A title set back to the file's (what clearing it does) follows the next replace again.
    func testATitleSetBackToTheFilesFollowsAgain() {
        var (p, _, b) = halo()
        p.sequence?.updateEntry(b.id) { $0.title = SequenceEntry.title(for: $0.file) }
        p.replaceMaster(row: b.id, with: file("Northern Line 11 Master"))
        XCTAssertEqual(p.sequence!.entries.map(\.title), ["Northern Line 11 Master", "Northern Line 11 Master"])
    }

    // MARK: Renamed in the Finder

    /// "Halo 29 Master.wav" on disk with a pre-master: row a with the title from the file, trimmed, faded, with gap and
    /// note; row b of the same track with an entered title.
    private func haloOnDisk() throws -> (dir: URL, project: Project, a: SequenceEntry, b: SequenceEntry) {
        let dir = TestAudio.tempDirectory()
        let tone = (0..<48000).map { Float(sin(Double($0) * 0.05)) * 0.3 }
        for name in ["Halo 29 Master", "Halo premaster"] {
            try TestAudio.write([tone, tone], sampleRate: 48000, to: dir.appendingPathComponent(name + ".wav"), bitDepth: 24)
        }
        let m = try SequenceFile.read(dir.appendingPathComponent("Halo 29 Master.wav"))
        let a = SequenceEntry(file: m, trimStart: 480, trimEnd: 40000, fadeIn: Fade(length: 960), fadeOut: Fade(length: 4800),
                              gap: 3, note: "mix 4")
        let b = SequenceEntry(file: m, title: "Halo (live)")
        var p = Project(sequence: TapeSequence(items: [.track(a), .track(b)]))
        p.setPremaster(row: a.id, try SequenceFile.read(dir.appendingPathComponent("Halo premaster.wav")), keepAlignment: false)
        return (dir, p, a, b)
    }

    /// What the document does on open and when the app becomes active.
    private func followFinder(_ p: inout Project) {
        for (id, f) in p.checkSequenceFiles().moved { p.moveFile(id, to: f) }
    }

    private func rename(_ dir: URL, _ from: String, _ to: String) throws {
        try FileManager.default.moveItem(at: dir.appendingPathComponent(from + ".wav"), to: dir.appendingPathComponent(to + ".wav"))
    }

    private func assertFollowed(_ p: Project, _ a: SequenceEntry, file: StaticString = #filePath, line: UInt = #line) {
        let r = p.sequence!.entry(a.id)!
        XCTAssertEqual(r.file.baseName, "Halo 32 Master", file: file, line: line)
        XCTAssertEqual(r.title, "Halo 32 Master", "the title from the file follows", file: file, line: line)
        XCTAssertEqual([r.trimStart, r.trimEnd, r.fadeIn.length, r.fadeOut.length], [480, 40000, 960, 4800], file: file, line: line)
        XCTAssertEqual(r.gap, 3, file: file, line: line)
        XCTAssertEqual(r.note, "mix 4", file: file, line: line)
        XCTAssertEqual(p.sequence!.entries.map(\.title)[1], "Halo (live)", "an entered title stays", file: file, line: line)
    }

    /// Renamed with the project closed: opening finds it by its bookmark and follows the title rule.
    func testMasterRenamedWithTheProjectClosedFollowsTheTitleRule() throws {
        let (dir, p, a, _) = try haloOnDisk()
        let package = dir.appendingPathComponent("Album.tape")
        try TapePackage(url: package).save(ProjectFile(document: p))
        try rename(dir, "Halo 29 Master", "Halo 32 Master")
        var opened = try TapePackage(url: package).load().document
        followFinder(&opened)
        assertFollowed(opened, a)
    }

    /// Renamed with the project open: the next check does the same.
    func testMasterRenamedWithTheProjectOpenFollowsTheTitleRule() throws {
        var (dir, p, a, _) = try haloOnDisk()
        followFinder(&p)
        XCTAssertEqual(p.sequence!.entry(a.id)?.title, "Halo 29 Master", "nothing moved yet")
        try rename(dir, "Halo 29 Master", "Halo 32 Master")
        followFinder(&p)
        assertFollowed(p, a)
    }

    /// A renamed pre-master takes its new path and changes no title.
    func testPremasterRenamedInTheFinderChangesNoTitle() throws {
        var (dir, p, a, _) = try haloOnDisk()
        let titles = p.sequence!.entries.map(\.title)
        try rename(dir, "Halo premaster", "Halo 32 premaster")
        followFinder(&p)
        XCTAssertEqual(p.sequence!.entry(a.id)?.premaster?.file.baseName, "Halo 32 premaster")
        XCTAssertEqual(p.sequence!.entries.map(\.title), titles)
    }

    // MARK: Use File Name as Title

    /// Three rows, one already the file's: two change, and one step back (the project before) restores both.
    func testUseFileNameAsTitleChangesTheRowsThatDiffer() {
        let m1 = file("Halo 07 Master"), m2 = file("Northern Line 11 Master")
        let a = SequenceEntry(file: m1, title: "Halo"), b = SequenceEntry(file: m1), c = SequenceEntry(file: m2, title: "NL")
        var p = Project(sequence: TapeSequence(items: [.track(a), .track(b), .track(c)]))
        let before = p
        let all: Set = [a.id, b.id, c.id]
        XCTAssertEqual(Set(p.sequence!.rowsToRetitle(all)), [a.id, c.id])
        p.sequence?.useFileNameAsTitle(all)
        XCTAssertEqual(p.sequence!.entries.map(\.title), ["Halo 07 Master", "Halo 07 Master", "Northern Line 11 Master"])
        XCTAssertTrue(exportNames(p)[2].contains("Northern Line 11 Master"), "the export name follows at once")
        XCTAssertEqual(p.sequence!.rowsToRetitle(all), [], "then nothing would change: the command is disabled")
        p = before
        XCTAssertEqual(p.sequence!.entries.map(\.title), ["Halo", "Halo 07 Master", "NL"])
    }

    /// Nothing to change: no row differs from its file name.
    func testUseFileNameAsTitleIsDisabledWhenNothingWouldChange() {
        let (p, a, b) = halo()
        XCTAssertEqual(p.sequence!.rowsToRetitle([a.id]), [])
        XCTAssertEqual(p.sequence!.rowsToRetitle([]), [])
        XCTAssertEqual(p.sequence!.rowsToRetitle([a.id, b.id]), [b.id])
    }

    /// Replace File reports the rows whose title stays because it was entered by hand.
    func testReplaceNamesTheTitlesItKeeps() {
        let (p, a, b) = halo()
        XCTAssertEqual(p.titlesKept(replacing: a.id, with: file("Northern Line 11 Master")), [b.id])
        XCTAssertEqual(p.titlesKept(replacing: a.id, with: file("Halo 07 Master", modified: 1_700_000_001)), [], "same name")
    }

    // MARK: The clean version

    /// A clean set on one row is the track's: the other row of the same track has it too, with its own alignment keyed
    /// (master, clean). Written and read back unchanged, as the pre-master's format, the pre-master untouched.
    func testCleanIsTheTracksAndRoundTrips() throws {
        var (p, a, b) = samePairTwice()
        let c = file("02 Halo clean", frames: 97000)
        p.setClean(row: a.id, c, keepAlignment: false)
        p.updateAlignment(row: a.id, .clean) {
            $0.offset = 0.75
            $0.confidence = 0.97
            $0.alignedVersions = [a.file.contentID, c.contentID]
        }
        XCTAssertEqual(p.facts.tracks.count, 1)
        XCTAssertEqual(p.sequence?.entry(b.id)?.clean?.file, c, "the same track twice: both rows get the clean")
        XCTAssertEqual(p.sequence?.entry(b.id)?.clean?.offset, 0.75)
        XCTAssertEqual(p.sequence?.entry(a.id)?.premaster, a.premaster)
        XCTAssertEqual(p.sequence?.entry(a.id)?.clean?.alignedVersions, [a.file.contentID, c.contentID])
        XCTAssertNotNil(p.facts.alignments[[a.file.contentID, c.contentID]])
        XCTAssertEqual(p.sequence?.entry(a.id)?.versionBadge, "M P C")

        let data = try encoded(ProjectFile(document: p))
        let read = try JSONDecoder().decode(ProjectFile.self, from: data)
        XCTAssertEqual(read.document, p)
        XCTAssertEqual(read.version, ProjectFile.premasterVersion, "no new format number")
        XCTAssertEqual(try encoded(read), data)
        let dir = TestAudio.tempDirectory().appendingPathComponent("Clean.tape")
        try TapePackage(url: dir).save(ProjectFile(document: p))
        try assertRoundTrip(dir)

        p.removeClean(row: b.id)
        XCTAssertNil(p.sequence?.entry(a.id)?.clean)
        XCTAssertEqual(p.sequence?.entry(a.id)?.premaster, a.premaster, "Remove Clean leaves the pre-master")
        XCTAssertEqual(p.sequence?.entry(a.id)?.versionBadge, "M P")
    }

    /// Setting, replacing, locating or removing the clean changes no title.
    func testCleanChangesNoTitle() {
        var (p, a, _) = halo()
        let titles = p.sequence!.entries.map(\.title)
        p.setClean(row: a.id, file("Halo clean"), keepAlignment: false)
        p.setClean(row: a.id, file("Halo clean v2"), keepAlignment: false)
        p.relocate(row: a.id, .clean, to: file("Halo clean v3"), as: .other)
        p.removeClean(row: a.id)
        XCTAssertEqual(p.sequence!.entries.map(\.title), titles)
    }

    /// The switch on Clean is written as "premaster" plus `sequenceClean`, so an older build reads a switch it knows
    /// (and, not knowing the key, opens read-only); this build reads Clean back.
    func testSwitchOnCleanIsWrittenForOlderBuilds() throws {
        var v = ViewState()
        v.sequenceVersion = .clean
        let data = try JSONEncoder().encode(v)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["sequenceVersion"] as? String, "premaster")
        XCTAssertEqual(json?["sequenceClean"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(ViewState.self, from: data).sequenceVersion, .clean)
        v.sequenceVersion = .premaster
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(v)) as? [String: Any]
        XCTAssertNil(plain?["sequenceClean"])
    }

    /// Add Versions… sorts by name: "clean" as a word of its own is the clean slot.
    func testSlotFromTheFileName() {
        XCTAssertEqual(PremasterPairing.slot("01 Night Drive clean.wav"), .clean)
        XCTAssertEqual(PremasterPairing.slot("05_Glass_House_CLEAN.wav"), .clean)
        XCTAssertEqual(PremasterPairing.slot("03 Paper Moon - Clean premaster.wav"), .clean)
        XCTAssertEqual(PremasterPairing.slot("07 Fever Dream (Clean).wav"), .clean)
        XCTAssertEqual(PremasterPairing.slot("01 Night Drive premaster.wav"), .premaster)
        XCTAssertEqual(PremasterPairing.slot("Cleaner Mix premaster.wav"), .premaster)
    }

    /// A clean matched against master and pre-master keeps the stronger match, stored against the master either way.
    func testCleanMatchesTheStrongerVersionAndStoresTheOffsetAgainstTheMaster() throws {
        let dir = TestAudio.tempDirectory()
        let pre = try PremasterTests.writePair(dir, name: "Pre", seed: 5, head: 1.25, tail: 1, cut: 0.4)
        let clean = try PremasterTests.writePair(dir, name: "Clean", seed: 5, head: 0.5, tail: 2, cut: 0.4)
        let m = try PremasterAlignment.envelope(pre.master), p = try PremasterAlignment.envelope(pre.premaster)
        let c = try PremasterAlignment.envelope(clean.premaster)
        let alone = try PremasterAlignment.matchClean(m, c, premaster: nil)
        XCTAssertEqual(alone.against, .master)
        XCTAssertNil(alone.premasterScore)
        XCTAssertEqual(alone.match.offset, 0.9, accuracy: 0.001)
        let both = try PremasterAlignment.matchClean(m, c, premaster: (p, pre.offset))
        XCTAssertEqual(both.against, .premaster, "the clean sounds like the pre-master here, not like the limited master")
        XCTAssertGreaterThan(both.premasterScore ?? 0, both.masterScore)
        XCTAssertEqual(both.match.offset, 0.9, accuracy: 0.001)
    }

    /// Every package named in TAPE_ROUNDTRIP (folders holding `project.json`, separated by newlines; copies, never the
    /// originals) reads and writes back byte for byte. One an older build saved gains the view's newer fields on the
    /// first save and must not change after; with TAPE_ROUNDTRIP_OUT that first save is kept there (`<folder name>.json`),
    /// to compare with what an earlier build writes.
    func testDocumentsWriteBackByteForByte() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["TAPE_ROUNDTRIP"] else { throw XCTSkip("TAPE_ROUNDTRIP not set") }
        let packages = list.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        XCTAssertFalse(packages.isEmpty)
        for package in packages {
            let original = try Data(contentsOf: package.appendingPathComponent("project.json"))
            let older = try JSONSerialization.jsonObject(with: original) as? [String: Any]
            let view = (older?["view"] as? [String: Any]).map { Set($0.keys) } ?? []
            let current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ViewState())) as? [String: Any]
            let written = try assertRoundTrip(package, fromOlderBuild: !Set(current?.keys ?? [:].keys).isSubset(of: view))
            if let out = env["TAPE_ROUNDTRIP_OUT"] {
                try written.write(to: URL(fileURLWithPath: out).appendingPathComponent(package.lastPathComponent + ".json"))
            }
        }
    }
}
