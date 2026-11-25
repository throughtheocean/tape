import XCTest
@testable import TapeCore

/// Sequence steps 2 to 4: sides and edits, measurements and checks, and the pre-master export.
final class SequenceStepTests: XCTestCase {
    private func file(_ name: String, rate: Double = 48000, frames: Int64, channels: Int = 2, depth: Int = 24) -> SequenceFile {
        SequenceFile(path: "/tmp/\(name).wav", bookmark: nil, size: frames * 6, modified: Date(timeIntervalSince1970: 1_700_000_000),
                     sampleRate: rate, channelCount: channels, frameCount: frames, bitDepth: depth, isFloat: false)
    }

    /// A WAV written byte for byte: PCM, little endian, `samples` interleaved integers at `depth`.
    @discardableResult
    static func writeRawWAV(_ url: URL, samples: [Int32], channels: Int, rate: Int = 48000, depth: Int) throws -> Data {
        var d = Data()
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        let bps = depth / 8
        var data = Data()
        for s in samples {
            let v = Int64(s)
            for b in 0..<bps { data.append(UInt8(truncatingIfNeeded: bps == 1 ? v + 128 : v >> (8 * b))) }
        }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + data.count); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(channels); u32(rate); u32(rate * channels * bps)
        u16(channels * bps); u16(depth)
        d.append(contentsOf: Array("data".utf8)); u32(data.count)
        d.append(data)
        try d.write(to: url)
        return data
    }

    /// The bytes of a WAV file's data chunk.
    static func dataChunk(_ url: URL) throws -> Data {
        let d = try Data(contentsOf: url)
        var i = 12
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" { return d[(i + 8)..<min(d.count, i + 8 + size)] }
            i += 8 + size + size % 2
        }
        throw TapeError.unreadable(url, "no data chunk")
    }

    /// Random full-range integers at `depth`, never at full scale.
    static func noise(_ count: Int, depth: Int, seed: UInt64 = 7) -> [Int32] {
        var x = seed
        let top = Int64(1) << (depth - 1)
        return (0..<count).map { _ in
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int32(Int64(x >> 33) % (top - 1) - (top - 1) / 2)
        }
    }

    // MARK: Step 2: sides and edits

    /// Eight tracks on four sides; one track dragged from side A to side C: numbers, letters and lengths follow.
    func testFourSidesAndATrackDraggedFromAToC() throws {
        let entries = (0..<8).map { i in SequenceEntry(file: file("t\(i)", frames: Int64(48000 * (10 + i))), title: "T\(i)", gap: 2) }
        var seq = TapeSequence(artist: "A", album: "B", items: entries.map(SequenceItem.track))
        for at in [6, 4, 2] { seq.items.insert(.sideBreak(id: UUID()), at: at) }
        XCTAssertEqual(seq.sides.map(\.letter), ["A", "B", "C", "D"])
        var t = SequenceTimeline(seq, rate: 48000)
        var sides = t.sides(seq)
        XCTAssertEqual(sides.map { $0.length / 48000 }, [10 + 2 + 11, 12 + 2 + 13, 14 + 2 + 15, 16 + 2 + 17] as [Int64])
        XCTAssertEqual(seq.numbers(bySide: true)[entries[1].id], "A2")

        // Drag T0 to the end of side C (before the break that starts D).
        let breakBeforeD = seq.items.firstIndex { $0.id == sides[3].breakID }!
        SequenceOperations.move(&seq, ids: [entries[0].id], to: breakBeforeD)
        t = SequenceTimeline(seq, rate: 48000)
        sides = t.sides(seq)
        let n = seq.numbers(bySide: true)
        XCTAssertEqual(n[entries[1].id], "A1")
        XCTAssertEqual(n[entries[0].id], "C3")
        XCTAssertEqual(seq.sideLetters[entries[0].id], "C")
        XCTAssertEqual(sides.map { $0.length / 48000 }, [11, 12 + 2 + 13, 14 + 2 + 15 + 2 + 10, 16 + 2 + 17] as [Int64])
        XCTAssertEqual(t.startsWithinSides(seq)[entries[0].id], Int64((14 + 2 + 15 + 2) * 48000))
        let name = PremasterNaming.name(PremasterNaming.trackPattern, nr: n[entries[0].id]!, artist: seq.artist, title: "T0")
        XCTAssertEqual(name, "C3-A-T0-premaster")

        // Saved and reopened: everything back.
        let dir = TestAudio.tempDirectory()
        let pkg = try TapePackage.create(at: dir.appendingPathComponent("Sides.tape"))
        seq.sideTarget = SideTarget(kind: .lp45, seconds: 13 * 60 + 30)
        seq.updateEntry(entries[2].id) { $0.note = "check the click at 0:12"; $0.trimStart = 4800; $0.fadeIn.length = 960 }
        try pkg.save(ProjectFile(document: Project(sequence: seq), view: ViewState()))
        let reopened = try TapePackage(url: pkg.url).load().document.sequence
        XCTAssertEqual(reopened, seq)
        let r = try XCTUnwrap(reopened)
        XCTAssertEqual(SequenceTimeline(r, rate: 48000).sides(r), SequenceTimeline(seq, rate: 48000).sides(seq))
    }

    func testSideBreakTogglesAtTheSelection() {
        let e = (0..<4).map { SequenceEntry(file: file("f\($0)", frames: 48000), title: "\($0)") }
        var seq = TapeSequence(items: e.map(SequenceItem.track))
        let added = SequenceOperations.toggleSideBreak(&seq, selection: [e[1].id])
        XCTAssertNotNil(added)
        XCTAssertEqual(seq.items.map(\.id)[2], added)
        XCTAssertEqual(seq.sides.count, 2)
        XCTAssertNil(SequenceOperations.toggleSideBreak(&seq, selection: [e[1].id]), "same place again removes it")
        XCTAssertEqual(seq.sides.count, 1)
        let id = SequenceOperations.toggleSideBreak(&seq, selection: [e[2].id])!
        SequenceOperations.toggleSideBreak(&seq, selection: [id])
        XCTAssertFalse(seq.items.contains { $0.id == id }, "a selected break is removed")
        XCTAssertNil(SequenceOperations.toggleSideBreak(&seq, selection: [e[3].id]), "nothing after the last track")
        XCTAssertEqual(seq.items.count, 4)
    }

    func testTrimsAndFadesStayInsideTheFile() {
        let f = file("a", frames: 480_000)
        var e = SequenceEntry(file: f)
        e.setTrimStart(-100, file: f)
        XCTAssertEqual(e.trimStart, 0)
        e.setTrimEnd(500_000, file: f)
        XCTAssertNil(e.trimEnd, "at or past the end: no end trim")
        e.setTrimEnd(100_000, file: f)
        e.setTrimStart(99_000, file: f)
        XCTAssertEqual(e.trimStart, 100_000 - 4800, "at least 0.1 s stays")
        e.setTrimStart(0, file: f)
        e.setFade(.fadeIn, length: 80_000, file: f)
        e.setFade(.fadeOut, length: 80_000, file: f)
        XCTAssertLessThanOrEqual(e.fadeIn.length + e.fadeOut.length, 100_000)
        e.trimEnd = 400_000
        let shorter = file("a", frames: 300_000)
        XCTAssertTrue(e.endTrimPastEnd(of: shorter))
        XCTAssertEqual(e.playedRange(frameCount: shorter.frameCount).end, 300_000)
    }

    func testReplaceFileKeepsTitleTrimsFadesGapAndNote() {
        let old = file("old", frames: 480_000)
        let e = SequenceEntry(file: old, title: "Song", trimStart: 4800, trimEnd: 400_000, fadeIn: Fade(length: 480),
                              fadeOut: Fade(length: 9600, shape: .exp), gap: 3.5, note: "mix 4")
        var seq = TapeSequence(items: [.track(e)])
        let new = file("new", rate: 96000, frames: 960_000)
        SequenceOperations.replaceFile(&seq, id: e.id, with: new)
        let r = seq.entry(e.id)!
        XCTAssertEqual(r.file, new)
        XCTAssertEqual(r.title, "Song")
        XCTAssertEqual(r.note, "mix 4")
        XCTAssertEqual(r.gap, 3.5)
        XCTAssertEqual(r.trimStart, 9600, "the same time at the new rate")
        XCTAssertEqual(r.trimEnd, 800_000)
        XCTAssertEqual(r.fadeIn.length, 960)
        XCTAssertEqual(r.fadeOut.shape, .exp)
    }

    func testChangedMovedAndMissingFiles() throws {
        let dir = TestAudio.tempDirectory()
        let url = dir.appendingPathComponent("bounce.wav")
        try Self.writeRawWAV(url, samples: Self.noise(9600, depth: 16), channels: 2, depth: 16)
        let f = try SequenceFile.read(url)
        XCTAssertEqual(SequenceFileState.check(f), .unchanged)
        try Self.writeRawWAV(url, samples: Self.noise(19200, depth: 16), channels: 2, depth: 16)
        guard case let .changed(now) = SequenceFileState.check(f) else { return XCTFail("a new bounce reads as changed") }
        XCTAssertEqual(now.frameCount, 9600)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(SequenceFileState.check(f), .missing)
    }

    // MARK: Step 3: measurements, checks, match loudness

    func testClippedAndCutTailFilesAreFlaggedAndNothingIsFixed() throws {
        let dir = TestAudio.tempDirectory()
        let n = 48000
        // A sine at -6 dBFS with a run of five samples at full scale in the middle; fades in and out by hand.
        var clipped = (0..<n).map { i -> Int32 in
            let env = min(1, Double(min(i, n - 1 - i)) / 2400)
            return Int32((sin(Double(i) * 2 * .pi * 440 / 48000) * 0.5 * env * 8_388_607).rounded())
        }
        for i in 24000..<24005 { clipped[i] = 8_388_607 }
        // Ends at full level: a cut tail and an abrupt end.
        let cut = (0..<n).map { i -> Int32 in
            let env = min(1, Double(i) / 2400)
            return Int32((sin(Double(i) * 2 * .pi * 440 / 48000) * 0.5 * env * 8_388_607).rounded())
        }
        let interleave: ([Int32]) -> [Int32] = { mono in mono.flatMap { [$0, $0] } }
        let clippedURL = dir.appendingPathComponent("clipped.wav"), cutURL = dir.appendingPathComponent("cut.wav")
        try Self.writeRawWAV(clippedURL, samples: interleave(clipped), channels: 2, depth: 24)
        try Self.writeRawWAV(cutURL, samples: interleave(cut), channels: 2, depth: 24)
        let a = SequenceEntry(file: try SequenceFile.read(clippedURL))
        let b = SequenceEntry(file: try SequenceFile.read(cutURL))
        let seq = TapeSequence(items: [.track(a), .track(b)])
        var m: [UUID: SequenceMeasurement] = [:]
        for e in [a, b] { m[e.id] = try SequenceMeasurement.measure(SequenceTrackReader(entry: e, file: e.file)) }
        XCTAssertEqual(m[a.id]?.clipRuns, 1)
        XCTAssertEqual(m[a.id]!.samplePeakDB, 0, accuracy: 0.01)
        XCTAssertEqual(m[b.id]?.clipRuns, 0)
        XCTAssertGreaterThan(m[b.id]!.tailPeakDB, -60)
        let issues = SequenceChecks.run(seq, timeline: SequenceTimeline(seq, rate: 48000), file: { $0.file }, measurement: { m[$0.id] },
                                        missing: { _ in false }, changed: { _ in false })
        let kinds = issues.map(\.kind)
        XCTAssertTrue(kinds.contains(.clipping(runs: 1)))
        XCTAssertTrue(kinds.contains { if case .cutTail = $0 { return true }; return false })
        XCTAssertTrue(kinds.contains(.abruptEnd))
        let abruptOnA = issues.filter { (i: SequenceIssue) -> Bool in
            i.entryID == a.id && (i.kind == SequenceIssue.Kind.abruptEnd || i.kind == SequenceIssue.Kind.abruptStart)
        }
        XCTAssertEqual(abruptOnA.count, 0, "the clipped file fades in and out")
        XCTAssertFalse(issues.contains(where: \.blocks), "warnings only")
        XCTAssertEqual(seq.entry(b.id), b, "the checks change nothing")

        // A fade out on the cut track clears both of its warnings.
        var faded = seq
        faded.updateEntry(b.id) { $0.fadeOut = Fade(length: 4800) }
        let fb = faded.entry(b.id)!
        let mb = try SequenceMeasurement.measure(SequenceTrackReader(entry: fb, file: fb.file))
        XCTAssertLessThan(mb.lastSampleDB, -40)
        let after = SequenceChecks.run(faded, timeline: nil, file: { $0.file }, measurement: { $0.id == b.id ? mb : m[$0.id] },
                                       missing: { _ in false }, changed: { _ in false })
        XCTAssertFalse(after.contains { $0.entryID == b.id && $0.kind == .abruptEnd })
        XCTAssertFalse(after.contains { if case .cutTail = $0.kind { return $0.entryID == b.id }; return false })
    }

    func testMeasurementSeesTheTrimmedAndFadedResult() throws {
        let dir = TestAudio.tempDirectory()
        let url = dir.appendingPathComponent("steps.wav")
        // One second at -20 dBFS, then one at -6.
        let quiet = Int32(0.1 * 32767), loud = Int32(0.5 * 32767)
        let samples = (0..<96000).map { i in (i / 48 % 2 == 0 ? 1 : -1) * (i < 48000 ? quiet : loud) }
        try Self.writeRawWAV(url, samples: samples, channels: 1, depth: 16)
        let f = try SequenceFile.read(url)
        let whole = try SequenceMeasurement.measure(SequenceTrackReader(entry: SequenceEntry(file: f), file: f))
        let firstHalf = try SequenceMeasurement.measure(SequenceTrackReader(entry: SequenceEntry(file: f, trimEnd: 48000), file: f))
        XCTAssertEqual(whole.samplePeakDB, 20 * log10(Double(loud) / 32768), accuracy: 0.01)
        XCTAssertEqual(firstHalf.samplePeakDB, 20 * log10(Double(quiet) / 32768), accuracy: 0.01)
        XCTAssertEqual(firstHalf.frames, 48000)
        XCTAssertEqual(firstHalf.bitDepth, 16)
        XCTAssertEqual(firstHalf.channels, 1)
        XCTAssertNotEqual(SequenceMeasurementKey(entry: SequenceEntry(file: f), file: f),
                          SequenceMeasurementKey(entry: SequenceEntry(file: f, trimEnd: 48000), file: f), "a trim measures again")
    }

    func testMatchLoudnessOnlyTurnsDownToTheQuietest() {
        let a = UUID(), b = UUID(), c = UUID()
        let gains = SequenceLoudnessMatch.gains([(a, -10), (b, -14.5), (c, -12)])
        XCTAssertEqual(gains[b], 0)
        XCTAssertEqual(gains[a]!, -4.5, accuracy: 1e-9)
        XCTAssertEqual(gains[c]!, -2.5, accuracy: 1e-9)
        XCTAssertTrue(gains.values.allSatisfy { $0 <= 0 }, "never up")
    }

    // MARK: Step 4: export

    private func exportFixture(_ dir: URL, depth: Int = 24, channels: Int = 2, sideBreaks: [Int] = [], count: Int = 2,
                               options: PremasterOptions = PremasterOptions()) throws
        -> (seq: TapeSequence, plan: PremasterPlan, sources: [URL: Data]) {
        var entries: [SequenceEntry] = []
        var sources: [URL: Data] = [:]
        for i in 0..<count {
            let url = dir.appendingPathComponent("Bounce \(i + 1) v3.wav")
            let frames = 48000 + 1234 * i
            sources[url] = try Self.writeRawWAV(url, samples: Self.noise(frames * channels, depth: depth, seed: UInt64(i + 1)),
                                                channels: channels, depth: depth)
            entries.append(SequenceEntry(file: try SequenceFile.read(url), title: "Song \(i + 1)", gap: 0.5 + Double(i) * 0.25))
        }
        var seq = TapeSequence(artist: "Maik Bluhm", album: "Gate of Years", items: entries.map(SequenceItem.track))
        for at in sideBreaks.sorted(by: >) { seq.items.insert(.sideBreak(id: UUID()), at: at) }
        let plan = PremasterPlan.make(seq, options: options, timeline: SequenceTimeline(seq, rate: 48000), file: { $0.file },
                                      missing: { _ in false }, measurement: { _ in nil })
        return (seq, plan, sources)
    }

    /// The identical-samples rule: an untrimmed track without fades comes out with exactly its source's data bytes,
    /// at 24 and 16 bit, stereo and mono; a trimmed and faded one keeps every untouched sample.
    func testUntrimmedTrackExportsBitIdenticalToItsSource() throws {
        for (depth, channels) in [(24, 2), (16, 1), (16, 2), (32, 2), (8, 1)] {
            let dir = TestAudio.tempDirectory()
            let (seq, plan, sources) = try exportFixture(dir, depth: depth, channels: channels)
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let folder = try PremasterExporter(plan: plan, destination: out, sequencePath: "/x/Seq.tape", appVersion: "test").run()
            for t in plan.tracks {
                let written = folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracks").appendingPathComponent(t.fileName)
                let source = sources[URL(fileURLWithPath: t.file.path)]!
                XCTAssertEqual(try Self.dataChunk(written), source, "\(depth) bit, \(channels) ch: identical data")
                let read = try SequenceFile.read(written)
                XCTAssertEqual(read.bitDepth, depth)
                XCTAssertEqual(read.channelCount, channels)
                XCTAssertEqual(read.sampleRate, 48000)
            }
            XCTAssertEqual(seq.entries.count, plan.tracks.count)
            for (url, data) in sources { XCTAssertEqual(try Self.dataChunk(url), data, "sources untouched") }
        }

        // Trimmed and faded: everything between the fades is the source's samples, shifted by the trim.
        let dir = TestAudio.tempDirectory()
        var (seq, _, sources) = try exportFixture(dir, count: 1)
        let id = seq.entries[0].id
        seq.updateEntry(id) { $0.trimStart = 1000; $0.trimEnd = 40000; $0.fadeIn = Fade(length: 480, shape: .sCurve); $0.fadeOut = Fade(length: 960) }
        let plan = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                      measurement: { _ in nil })
        let folder = try PremasterExporter(plan: plan, destination: dir, sequencePath: nil, appVersion: "test").run()
        let written = try Self.dataChunk(folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracks")
            .appendingPathComponent(plan.tracks[0].fileName))
        let source = sources.values.first!
        XCTAssertEqual(written.count, 39000 * 6)
        let bpf = 6
        XCTAssertEqual(written[written.startIndex + 480 * bpf..<written.startIndex + (39000 - 960) * bpf],
                       source[source.startIndex + 1480 * bpf..<source.startIndex + (40000 - 960) * bpf])
        XCTAssertNotEqual(written.prefix(bpf * 10), source[source.startIndex + 1000 * bpf..<source.startIndex + 1010 * bpf],
                          "the fade in changed the first samples")
    }

    func testFourSidesWriteFourSideFilesWithTheRightLengths() throws {
        let dir = TestAudio.tempDirectory()
        let (seq, plan, _) = try exportFixture(dir, sideBreaks: [2, 4, 6], count: 8)
        XCTAssertEqual(plan.sides.map(\.letter), ["A", "B", "C", "D"])
        let folder = try PremasterExporter(plan: plan, destination: dir, sequencePath: "/x/Seq.tape", appVersion: "test").run()
        let sidesDir = folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("sides")
        let names = try FileManager.default.contentsOfDirectory(atPath: sidesDir.path).sorted()
        XCTAssertEqual(names, ["Maik Bluhm-Gate of Years-side-A-premaster.wav", "Maik Bluhm-Gate of Years-side-B-premaster.wav",
                               "Maik Bluhm-Gate of Years-side-C-premaster.wav", "Maik Bluhm-Gate of Years-side-D-premaster.wav"])
        let t = SequenceTimeline(seq, rate: 48000)
        for (side, summary) in zip(plan.sides, t.sides(seq)) {
            let f = try SequenceFile.read(sidesDir.appendingPathComponent(side.fileName))
            XCTAssertEqual(f.frameCount, summary.length, "side \(side.letter): its tracks and the gaps between them")
            var expected: Int64 = 0
            for (i, track) in side.tracks.enumerated() {
                expected += track.length
                if i < side.tracks.count - 1 { expected += Int64((track.entry.gap * 48000).rounded()) }
            }
            XCTAssertEqual(f.frameCount, expected)
        }
        // The side file holds the tracks' samples, then silence, then the next track.
        let a = try Self.dataChunk(sidesDir.appendingPathComponent(plan.sides[0].fileName))
        let t1 = plan.tracks[0], t2 = plan.tracks[1]
        let bpf = 6
        let gap = Int(t1.gapFrames)
        XCTAssertEqual(a.prefix(Int(t1.length) * bpf), try Self.dataChunk(URL(fileURLWithPath: t1.file.path)))
        XCTAssertTrue(a[a.startIndex + Int(t1.length) * bpf..<a.startIndex + (Int(t1.length) + gap) * bpf].allSatisfy { $0 == 0 })
        XCTAssertEqual(a.suffix(Int(t2.length) * bpf), try Self.dataChunk(URL(fileURLWithPath: t2.file.path)))
        XCTAssertEqual(plan.tracks.map(\.fileName).first, "A1-Maik Bluhm-Song 1-premaster.wav")
    }

    func testReferenceListsEveryOriginalPathAndTracklistHasTheHeadline() throws {
        let dir = TestAudio.tempDirectory()
        var options = PremasterOptions()
        options.numberBySide = false
        let (_, plan, sources) = try exportFixture(dir, sideBreaks: [2], count: 4, options: options)
        let folder = try PremasterExporter(plan: plan, destination: dir, sequencePath: "/Users/x/Seq.tape", appVersion: "Tape 9.9").run()
        XCTAssertEqual(folder.lastPathComponent, "\(PremasterPlan.dateStamp(plan.date))-Gate of Years-premaster-01")
        let reference = try String(contentsOf: folder.appendingPathComponent(plan.referenceName(1)), encoding: .utf8)
        for url in sources.keys {
            XCTAssertTrue(reference.contains("Source:      \(url.path)\n"), url.path)
        }
        XCTAssertTrue(reference.contains("Tape 9.9"))
        XCTAssertTrue(reference.contains("/Users/x/Seq.tape"))
        XCTAssertTrue(reference.contains("tracks/01-Maik Bluhm-Song 1-premaster.wav"), "plain numbers in names")
        XCTAssertTrue(reference.contains("sides/Maik Bluhm-Gate of Years-side-B-premaster.wav"))
        let delivery = folder.appendingPathComponent(plan.deliveryName)
        let tracklist = try String(contentsOf: delivery.appendingPathComponent("tracklist.txt"), encoding: .utf8)
        XCTAssertTrue(tracklist.hasPrefix("Pre-master. No limiting, no normalising, no dither, no sample rate conversion applied on export."))
        XCTAssertTrue(tracklist.contains("Side A total"))
        XCTAssertTrue(tracklist.contains("B2"), "the tracklist numbers by side")
        XCTAssertTrue(tracklist.contains("LUFS"), "measured during the export when the list had not")
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivery.appendingPathComponent(plan.referenceName(1)).path),
                       "the reference stays outside the folder that goes out")

        // Again: the next number, nothing overwritten, no partial folder left.
        let second = try PremasterExporter(plan: plan, destination: dir, sequencePath: nil, appVersion: "t").run()
        XCTAssertTrue(second.lastPathComponent.hasSuffix("-premaster-02"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.appendingPathComponent(plan.referenceName(2)).path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".tape-premaster") }
        XCTAssertEqual(leftovers, [])
    }

    func testCancelLeavesNothingBehind() throws {
        let dir = TestAudio.tempDirectory()
        let (_, plan, _) = try exportFixture(dir, count: 3)
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var calls = 0
        XCTAssertThrowsError(try PremasterExporter(plan: plan, destination: out, sequencePath: nil, appVersion: "t")
            .run(isCancelled: { calls += 1; return calls > 4 }))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }

    func testMixedFormatSideIsNotWrittenAndNamesItsTracks() throws {
        let dir = TestAudio.tempDirectory()
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav"), c = dir.appendingPathComponent("c.wav")
        try Self.writeRawWAV(a, samples: Self.noise(9600, depth: 24), channels: 2, depth: 24)
        try Self.writeRawWAV(b, samples: Self.noise(9600, depth: 16), channels: 2, depth: 16)
        try Self.writeRawWAV(c, samples: Self.noise(9600, depth: 24), channels: 2, depth: 24)
        let e = try [a, b, c].map { SequenceEntry(file: try SequenceFile.read($0)) }
        var seq = TapeSequence(items: e.map(SequenceItem.track))
        seq.items.insert(.sideBreak(id: UUID()), at: 2)
        let plan = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                      measurement: { _ in nil })
        XCTAssertNotNil(plan.sides[0].blockedReason)
        XCTAssertTrue(plan.sides[0].blockedReason!.contains("A1 a (48 kHz 24-bit stereo)"))
        XCTAssertTrue(plan.sides[0].blockedReason!.contains("A2 b (48 kHz 16-bit stereo)"))
        XCTAssertNil(plan.sides[1].blockedReason)
        XCTAssertTrue(plan.canExport, "the rest still goes out")
        let folder = try PremasterExporter(plan: plan, destination: dir, sequencePath: nil, appVersion: "t").run()
        let sides = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(plan.deliveryName)
            .appendingPathComponent("sides").path)
        XCTAssertEqual(sides, ["side-B-premaster.wav"])
        XCTAssertEqual(try Self.dataChunk(folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracks")
            .appendingPathComponent(plan.tracks[1].fileName)), try Self.dataChunk(b), "16 bit stays 16 bit")
    }

    func testDuplicateNamesAndMissingFilesBlock() {
        let f = file("x", frames: 48000)
        let a = SequenceEntry(file: f, title: "Intro"), b = SequenceEntry(file: f, title: "intro")
        let seq = TapeSequence(items: [.track(a), .track(b)])
        var options = PremasterOptions()
        options.trackPattern = "{title}"
        let plan = PremasterPlan.make(seq, options: options, timeline: nil, file: { $0.file }, missing: { _ in false },
                                      measurement: { _ in nil })
        XCTAssertFalse(plan.canExport)
        XCTAssertEqual(plan.duplicates, ["Intro.wav would be written by 01 Intro, 02 intro"])
        let missing = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file },
                                         missing: { $0.id == b.id }, measurement: { _ in nil })
        XCTAssertFalse(missing.canExport)
        XCTAssertTrue(missing.blockers[0].contains("file missing"))
    }

    // MARK: Pre-master export

    private func premasterRow(_ e: SequenceEntry) -> PremasterExportRow {
        guard let p = e.premaster, p.isAligned, let o = p.offset else { return .blocked("no pre-master") }
        return .take(.premaster(e, master: e.file, premaster: p.file, offset: o))
    }

    private func wav(_ dir: URL, _ name: String, frames: Int, seed: UInt64) throws -> (SequenceFile, Data) {
        let url = dir.appendingPathComponent(name)
        let data = try Self.writeRawWAV(url, samples: Self.noise(frames * 2, depth: 24, seed: seed), channels: 2, depth: 24)
        return (try SequenceFile.read(url), data)
    }

    /// Pre-masters are written at the master's place: an untrimmed one is its source's samples from the offset on, a
    /// trimmed and faded one keeps every sample no fade touches, and the reference names both files and the offset.
    func testPremasterExportWritesEachPremasterWhereItsMasterIs() throws {
        let dir = TestAudio.tempDirectory()
        let bpf = 6
        let (m1, master1) = try wav(dir, "One Master.wav", frames: 48000, seed: 1)
        let (p1, d1) = try wav(dir, "One Premaster.wav", frames: 96000, seed: 11)
        let (m2, _) = try wav(dir, "Two Master.wav", frames: 48000, seed: 2)
        let (p2, d2) = try wav(dir, "Two Premaster.wav", frames: 96000, seed: 12)
        var a = SequenceEntry(file: m1, title: "One")
        a.premaster = PremasterSource(file: p1, offset: 0.25, confidence: 0.9)
        var b = SequenceEntry(file: m2, title: "Two", trimStart: 4800, trimEnd: 40000)
        b.fadeOut = Fade(length: 960)
        b.premaster = PremasterSource(file: p2, offset: 0.5, setByHand: true)
        let seq = TapeSequence(artist: "A", album: "B", items: [.track(a), .track(b)])
        let plan = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                      measurement: { _ in nil }, premaster: premasterRow)
        XCTAssertTrue(plan.canExport, plan.blockers.joined(separator: "; "))
        XCTAssertEqual(plan.version, .premaster)
        XCTAssertEqual(plan.tracks.map(\.range), [SampleRange(start: 12000, end: 60000), SampleRange(start: 28800, end: 64000)])
        XCTAssertEqual(Array(plan.files.compactMap(\.length).prefix(2)),
                       [PremasterPlan.time(48000, rate: 48000), PremasterPlan.time(35200, rate: 48000)], "the sheet shows written lengths")
        let folder = try PremasterExporter(plan: plan, destination: dir, sequencePath: nil, appVersion: "test").run()
        let tracks = folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracks")
        let w1 = try Self.dataChunk(tracks.appendingPathComponent(plan.tracks[0].fileName))
        XCTAssertEqual(w1, d1[d1.startIndex + 12000 * bpf..<d1.startIndex + 60000 * bpf], "untrimmed: the pre-master's samples in range")
        XCTAssertNotEqual(w1, master1, "never the master")
        let w2 = try Self.dataChunk(tracks.appendingPathComponent(plan.tracks[1].fileName))
        XCTAssertEqual(w2.count, 35200 * bpf)
        XCTAssertEqual(w2.prefix((35200 - 960) * bpf), d2[d2.startIndex + 28800 * bpf..<d2.startIndex + (64000 - 960) * bpf])
        XCTAssertNotEqual(w2.suffix(10 * bpf), d2[d2.startIndex + 63990 * bpf..<d2.startIndex + 64000 * bpf], "the fade out applied")

        let reference = try String(contentsOf: folder.appendingPathComponent(plan.referenceName(1)), encoding: .utf8)
        for text in ["Exported:    the pre-master", "Pre-master:  \(p1.path)\n", "Master:      \(m1.path)\n",
                     "Pre-master:  \(p2.path)\n", "Master:      \(m2.path)\n",
                     "Offset:      +0.25000 s, found (match score 0.90)", "Offset:      +0.50000 s, set by hand",
                     "(samples 12000 to 60000 of the pre-master)", "(samples 4800 to 40000 of the master)"] {
            XCTAssertTrue(reference.contains(text), text)
        }
        let tracklist = try String(contentsOf: folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracklist.txt"),
                                   encoding: .utf8)
        XCTAssertTrue(tracklist.contains("0:00.73"), "the tracklist has the written length:\n\(tracklist)")
    }

    func testShortPremasterIsFlaggedAndAMissingOneBlocksWithTheRowNamed() throws {
        let dir = TestAudio.tempDirectory()
        let (m1, _) = try wav(dir, "One Master.wav", frames: 48000, seed: 1)
        let (p1, _) = try wav(dir, "One Premaster.wav", frames: 30000, seed: 11)
        let (m2, _) = try wav(dir, "Two Master.wav", frames: 48000, seed: 2)
        var a = SequenceEntry(file: m1, title: "One")
        a.premaster = PremasterSource(file: p1, offset: 0, confidence: 0.9)
        let b = SequenceEntry(file: m2, title: "Two")
        var seq = TapeSequence(items: [.track(a), .track(b)])
        let mixed = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                       measurement: { _ in nil }, premaster: premasterRow)
        XCTAssertFalse(mixed.canExport)
        XCTAssertEqual(mixed.blockers, ["02 Two: no pre-master"])
        XCTAssertTrue(mixed.issues.contains { $0.kind == .coverage && $0.text.contains("Pre-master ends 0.38 s before the trim end") },
                      mixed.issues.map(\.text).joined(separator: "; "))

        seq.updateEntry(b.id) { $0.premaster = PremasterSource(file: m2, offset: 0, confidence: 0.9) }
        let missing = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                         measurement: { _ in nil },
                                         premaster: { $0.id == b.id ? .blocked("pre-master missing (/gone.wav)") : self.premasterRow($0) })
        XCTAssertEqual(missing.blockers, ["02 Two: pre-master missing (/gone.wav)"])
        XCTAssertFalse(missing.issues.contains { $0.kind == .missingFile }, "the master is there; only the row's reason is shown")

        seq.updateEntry(b.id) { $0.premaster = nil }
        seq.updateEntry(a.id) { $0.premaster = nil }
        let none = PremasterPlan.make(seq, options: PremasterOptions(), timeline: nil, file: { $0.file }, missing: { _ in false },
                                      measurement: { _ in nil })
        XCTAssertTrue(none.canExport, "without pre-masters the export works as before")
        XCTAssertEqual(none.version, .master)
    }

    func testNamesAreMadeSafe() {
        XCTAssertEqual(PremasterNaming.name("{nr}-{title}", nr: "A1", title: "What/If: \"Yes\"?"), "A1-What-If- -Yes--")
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.sidePattern, artist: "", album: "LP", side: "B"), "LP-side-B-premaster")
    }
}
