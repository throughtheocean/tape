import XCTest
@testable import TapeCore

/// Master and pre-master per row: the model, the automatic alignment, the version takes and the two playback lanes.
final class PremasterTests: XCTestCase {
    /// A few seconds of "music" at `rate`: kick, hats and a bass line, its pattern drawn from `seed`.
    static func music(seconds: Double, rate: Double, seed: UInt64) -> [Float] {
        // The pattern has its own generator, so the same seed gives the same music at every rate.
        var x = seed &* 6364136223846793005 &+ 1442695040888963407
        var y = seed &+ 99
        func rnd() -> Double {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            return Double(x >> 11) / Double(1 << 53)
        }
        func noise() -> Double {
            y = y &* 6364136223846793005 &+ 1442695040888963407
            return Double(y >> 11) / Double(1 << 53) * 2 - 1
        }
        let n = Int(seconds * rate)
        var out = [Float](repeating: 0, count: n)
        let beat = 60.0 / (110 + 30 * rnd())
        var t = 0.0
        var step = 0
        while t < seconds {
            let start = Int(t * rate)
            if step % 2 == 0, rnd() > 0.2 {
                // Kick: a falling sine, 150 ms.
                let len = min(n - start, Int(0.15 * rate))
                var phase = 0.0
                for i in 0..<max(0, len) {
                    let s = Double(i) / rate
                    phase += 2 * .pi * (50 + 90 * exp(-s * 30)) / rate
                    out[start + i] += Float(0.8 * exp(-s * 18) * sin(phase))
                }
            }
            if rnd() > 0.3 {
                // Hat: a short noise burst.
                let len = min(n - start, Int(0.03 * rate))
                let level = 0.1 + 0.25 * rnd()
                for i in 0..<max(0, len) { out[start + i] += Float(level * noise() * exp(-Double(i) / rate * 120)) }
            }
            // Bass: a held note per half beat, its pitch drawn.
            let f = 55 * pow(2, Double(Int(rnd() * 12)) / 12)
            let len = min(n - start, Int(beat / 2 * rate))
            let level = 0.15 + 0.2 * rnd()
            for i in 0..<max(0, len) {
                let s = Double(i) / rate
                out[start + i] += Float(level * sin(2 * .pi * f * (t + s)) * min(1, s * 200) * exp(-s * 3))
            }
            t += beat / 2
            step += 1
        }
        return out
    }

    struct Pair {
        var master: URL
        var premaster: URL
        /// Seconds: where the master's first sample sits in the pre-master.
        var offset: Double
    }

    /// The pre-master is the music with `head` and `tail` seconds of silence around it; the master the same music
    /// louder, hard limited, cut `cut` seconds into the music (negative: with that much silence of its own first).
    static func writePair(_ dir: URL, name: String, seed: UInt64, seconds: Double = 20, head: Double, tail: Double, cut: Double,
                          cutEnd: Double = 0.3, masterRate: Double = 48000, premasterRate: Double = 48000) throws -> Pair {
        func write(_ url: URL, _ mono: [Float], rate: Double) throws {
            var samples: [Int32] = []
            samples.reserveCapacity(mono.count * 2)
            let top = Float((1 << 23) - 1)
            for v in mono {
                let s = Int32(max(-1, min(1, v)) * top)
                samples.append(s)
                samples.append(s)
            }
            _ = try SequenceStepTests.writeRawWAV(url, samples: samples, channels: 2, rate: Int(rate), depth: 24)
        }
        let pm = music(seconds: seconds, rate: premasterRate, seed: seed).map { $0 * 0.5 }
        let pre = [Float](repeating: 0, count: Int(head * premasterRate)) + pm + [Float](repeating: 0, count: Int(tail * premasterRate))
        let mm = music(seconds: seconds, rate: masterRate, seed: seed)
        let ceiling: Float = 0.89
        let loud = mm.map { max(-ceiling, min(ceiling, $0 * 0.5 * 2.8)) }
        let lead = cut < 0 ? [Float](repeating: 0, count: Int(-cut * masterRate)) : []
        let from = cut > 0 ? Int(cut * masterRate) : 0
        let master = lead + Array(loud[from..<(loud.count - Int(cutEnd * masterRate))])
        let mURL = dir.appendingPathComponent("\(name) Master.wav"), pURL = dir.appendingPathComponent("\(name) Premaster.wav")
        try write(mURL, master, rate: masterRate)
        try write(pURL, pre, rate: premasterRate)
        // Master sample 0 is music time `cut` (or silence `-cut` before the music); the music starts at `head`.
        return Pair(master: mURL, premaster: pURL, offset: head + cut)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tape-premaster-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: Alignment

    func testSixPairsOfDifferentLengthsAlignWithinOneMillisecond() throws {
        let dir = try tempDir()
        let setups: [(Double, Double, Double, Double, Double)] = [
            // head, tail, cut, master rate, pre-master rate
            (1.24, 0.8, 0.0, 48000, 48000),
            (0.0, 3.0, 0.35, 48000, 48000),
            (2.71, 0.0, 0.12, 48000, 48000),
            (0.2, 2.2, -1.5, 48000, 48000),
            (0.9, 1.4, 0.05, 44100, 96000),
            (3.0, 3.0, 0.48, 48000, 44100),
        ]
        for (i, s) in setups.enumerated() {
            let pair = try Self.writePair(dir, name: "Track \(i)", seed: UInt64(i + 1), head: s.0, tail: s.1, cut: s.2,
                                          masterRate: s.3, premasterRate: s.4)
            let started = Date()
            let match = try PremasterAlignment.find(master: pair.master, premaster: pair.premaster)
            let error = abs(match.offset - pair.offset) * 1000
            print(String(format: "pair %d: true %+.4f s found %+.4f s error %.3f ms confidence %.2f (r %.2f, next %.2f) in %.2f s",
                         i, pair.offset, match.offset, error, match.confidence, match.correlation, match.runnerUp,
                         Date().timeIntervalSince(started)))
            XCTAssertLessThan(error, 1.0, "pair \(i)")
            XCTAssertTrue(match.isClear, "pair \(i)")
        }
    }

    func testUnrelatedMusicDoesNotAlign() throws {
        let dir = try tempDir()
        let a = try Self.writePair(dir, name: "A", seed: 11, head: 1, tail: 1, cut: 0.1)
        let b = try Self.writePair(dir, name: "B", seed: 12, head: 1, tail: 1, cut: 0.1)
        let match = try PremasterAlignment.find(master: a.master, premaster: b.premaster)
        print(String(format: "unrelated: confidence %.2f (r %.2f, next %.2f)", match.confidence, match.correlation, match.runnerUp))
        XCTAssertFalse(match.isClear)
    }

    // MARK: Model

    func testOlderEntriesDecodeWithoutPremasterAndNewOnesRoundTrip() throws {
        let file = SequenceFile(path: "/tmp/a.wav", bookmark: nil, size: 10, modified: Date(timeIntervalSince1970: 1), sampleRate: 48000,
                                channelCount: 2, frameCount: 480_000, bitDepth: 24, isFloat: false)
        let old = SequenceEntry(file: file)
        let oldJSON = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: oldJSON, as: UTF8.self).contains("premaster"))
        XCTAssertNil(try JSONDecoder().decode(SequenceEntry.self, from: oldJSON).premaster)
        var pre = file
        pre.path = "/tmp/a pm.wav"
        let entry = SequenceEntry(file: file, premaster: PremasterSource(file: pre, offset: -0.31, confidence: 0.9, setByHand: true,
                                                                         alignedVersions: [file.versionID, pre.versionID]))
        let back = try JSONDecoder().decode(SequenceEntry.self, from: try JSONEncoder().encode(entry))
        XCTAssertEqual(back, entry)
        var view = ViewState()
        view.sequenceVersion = .premaster
        XCTAssertEqual(try JSONDecoder().decode(ViewState.self, from: try JSONEncoder().encode(view)).sequenceVersion, .premaster)
        XCTAssertEqual(try JSONDecoder().decode(ViewState.self, from: Data("{}".utf8)).sequenceVersion, .master)
    }

    func testDocumentsWithPremastersAreFormatFourAndNewerOnesAreNeverSavedOver() throws {
        let f = SequenceFile(path: "/tmp/a.wav", bookmark: nil, size: 10, modified: Date(timeIntervalSince1970: 1), sampleRate: 48000,
                             channelCount: 2, frameCount: 480_000, bitDepth: 24, isFloat: false)
        var seq = TapeSequence()
        seq.items = [.track(SequenceEntry(file: f))]
        let pkg = try TapePackage.create(at: TestAudio.tempDirectory().appendingPathComponent("V.tape"))
        try pkg.save(ProjectFile(document: Project(sequence: seq)))
        XCTAssertEqual(try pkg.load().version, 3, "a sequence without pre-masters stays readable by format 3 builds")
        var view = ViewState()
        view.sequenceVersion = .premaster
        try pkg.save(ProjectFile(document: Project(sequence: seq), view: view))
        XCTAssertEqual(try pkg.load().version, 4, "the switch on Pre-master is format 4")
        seq.updateEntry(seq.entries[0].id) { $0.premaster = PremasterSource(file: f, offset: 0.5, confidence: 0.9) }
        try pkg.save(ProjectFile(document: Project(sequence: seq)))
        let saved = try pkg.load()
        XCTAssertEqual(saved.version, 4)
        XCTAssertEqual(saved.document.sequence, seq)
        XCTAssertTrue(ProjectFile.unknownFields(in: try Data(contentsOf: pkg.projectURL)).isEmpty, "this build knows its own file")

        // A field a newer build added, without a new format number: found, and the file is not saved over.
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: pkg.projectURL)) as! [String: Any]
        var doc = json["document"] as! [String: Any]
        var sequence = doc["sequence"] as! [String: Any]
        var items = sequence["items"] as! [[String: Any]]
        var pm = items[0]["premaster"] as! [String: Any]
        pm["matchedFades"] = ["fadeOut": ["length": 4800]]
        items[0]["premaster"] = pm
        sequence["items"] = items
        sequence["futureSetting"] = true
        doc["sequence"] = sequence
        json["document"] = doc
        let withNew = try JSONSerialization.data(withJSONObject: json)
        try withNew.write(to: pkg.projectURL)
        let opened = try pkg.open()
        XCTAssertEqual(opened.newer?.unknownFields, ["document.sequence.futureSetting", "document.sequence.items[].premaster.matchedFades"])
        XCTAssertEqual(opened.file.document.sequence?.entries.first?.premaster?.offset, 0.5, "it can still be looked at")
        XCTAssertThrowsError(try pkg.load())
        XCTAssertThrowsError(try pkg.save(opened.file)) { XCTAssertTrue($0 is NewerDocument) }
        XCTAssertEqual(try Data(contentsOf: pkg.projectURL), withNew, "nothing dropped")

        // A newer format number: the same.
        let next = ProjectFile.latestVersion + 1
        json["version"] = next
        let newer = try JSONSerialization.data(withJSONObject: json)
        try newer.write(to: pkg.projectURL)
        XCTAssertEqual(try pkg.open().newer?.version, next)
        XCTAssertTrue(try pkg.open().newer!.message.contains("newer Tape (format \(next)"))
        XCTAssertThrowsError(try pkg.save(opened.file))
        XCTAssertEqual(try Data(contentsOf: pkg.projectURL), newer)
    }

    /// `TAPE_SCAN=1`: every document listed in /tmp/tape-docs.txt (one package path per line) is read, never written,
    /// and must hold nothing this build would drop.
    func testRealDocumentsHoldNoUnknownFields() throws {
        guard ProcessInfo.processInfo.environment["TAPE_SCAN"] == "1" else { throw XCTSkip("set TAPE_SCAN=1") }
        let list = try String(contentsOfFile: "/tmp/tape-docs.txt", encoding: .utf8).split(separator: "\n").map(String.init)
        for path in Set(list) {
            let pkg = TapePackage(url: URL(fileURLWithPath: path))
            let (file, newer) = try pkg.open()
            print("scan: format \(file.version) \(newer.map { "UNKNOWN \($0.unknownFields)" } ?? "ok") \(path)")
            XCTAssertNil(newer, path)
        }
    }

    func testNamesPairIgnoringVersionWordsAndWhatFollows() {
        let masters = ["01 Night Drive - Master.wav", "02 Halo master v3.wav", "03 Paper Moon_MST.wav",
                       "04 Saltwater - Master 2025-11-02.wav", "05 Glass House (Master).wav", "06 Undertow - Master.wav",
                       "07 Fever Dream master.wav", "08 Lantern - Master.wav", "09 Mastermind - Master.wav",
                       "10 Low Tide_master_final.wav", "11 Northern Line - Master.wav", "12 Goodnight - MASTER.wav"]
        let pres = ["01 Night Drive premaster.wav", "02_Halo_pre-master_24b.wav", "03 Paper Moon_pre_master.wav",
                    "04 Saltwater Pre Master.wav", "05 Glass House (Premaster).wav", "06 Undertow premaster 44k.wav",
                    "07 Fever Dream - Pre-master.wav", "Bounce final v7.wav", "09 Mastermind premaster.wav",
                    "10_Low_Tide_PREMASTER.wav", "11 Northern Line premaster.wav", "12 Goodnight - Premaster mix 4.wav",
                    "Demo idea 3.wav"]
        let ids = masters.map { _ in UUID() }
        let urls = pres.map { URL(fileURLWithPath: "/x/" + $0) }
        func propose(_ ms: [(UUID, String)], _ files: [URL], _ scores: [UUID: [URL: Double]] = [:]) -> [UUID: PremasterPairing.Proposal] {
            PremasterPairing.propose(masters: ms.map { (id: $0.0, fileName: $0.1) }, files: files, scores: scores)
        }
        let album = propose(Array(zip(ids, masters)), urls)
        for i in 0..<12 where i != 7 {
            XCTAssertEqual(album[ids[i]]?.choice?.lastPathComponent, pres[i], masters[i])
            XCTAssertEqual(album[ids[i]]?.how, .name, masters[i])
        }
        XCTAssertNil(album[ids[7]]?.choice)
        // By sound: the misnamed file, clear only for 08.
        let bounce = urls[7]
        let sound = propose(Array(zip(ids, masters)), urls, [ids[7]: [bounce: 0.9, urls[12]: 0.01]])
        XCTAssertEqual(sound[ids[7]]?.choice, bounce)
        XCTAssertEqual(sound[ids[7]]?.how, .sound)
        // "Mastermind" is a word of its own; "master" inside it does not cut the name.
        XCTAssertTrue(PremasterPairing.names("09 Mastermind - Master.wav").contains(.init(title: "09mastermind", revision: nil)))
        XCTAssertFalse(PremasterPairing.names("09 Mastermind - Master.wav").contains { $0.title == "09" })
        // Two files for one name: neither is picked.
        let song = [URL(fileURLWithPath: "/x/Song premaster.wav"), URL(fileURLWithPath: "/x/Song pre-master.wav")]
        XCTAssertNil(propose([(ids[0], "Song - Master.wav")], song)[ids[0]]?.choice)
        // The whole title must match: "01 Intro" does not take "01 Intro Reprise"'s pre-master.
        let a = UUID(), b = UUID()
        let nested = propose([(a, "01 Intro - Master.wav"), (b, "01 Intro Reprise - Master.wav")],
                             [URL(fileURLWithPath: "/x/01 Intro Reprise premaster.wav"), URL(fileURLWithPath: "/x/01 Intro premaster.wav")])
        XCTAssertEqual(nested[a]?.choice?.lastPathComponent, "01 Intro premaster.wav")
        XCTAssertEqual(nested[b]?.choice?.lastPathComponent, "01 Intro Reprise premaster.wav")
    }

    func testRevisionNumbersCountAndSeveralClearFilesAreNotPickedSilently() {
        // The revision is the last plain number before the version word; a leading number is a track number.
        XCTAssertTrue(PremasterPairing.names("First Patch 09 Rev Sep26 Master.wav").contains(.init(title: "firstpatch", revision: "9")))
        XCTAssertTrue(PremasterPairing.names("07 Fever Dream master.wav").contains(.init(title: "07feverdream", revision: nil)))
        let m09 = UUID(), m05 = UUID(), long = UUID()
        let masters = [(id: m09, fileName: "First Patch 09 Rev Sep26 Master.wav"), (id: m05, fileName: "Second Light 05 Rev Oct02 Master.wav"),
                       (id: long, fileName: "Long Way Home 03 Rev Oct10 Master.wav")]
        let f09 = URL(fileURLWithPath: "/x/First Patch 09 Rev Sep26 Premaster.wav")
        let f08 = URL(fileURLWithPath: "/x/First Patch 08 Rev Sep12 Premaster.wav")
        let f04 = URL(fileURLWithPath: "/x/Second Light 04 Rev Sep20 Premaster.wav")
        let fLong = URL(fileURLWithPath: "/x/Long Way Home 03 Rev Oct10 Premaster.wav")
        let files = [f09, f08, f04, fLong]
        XCTAssertEqual(PremasterPairing.nameMatches(master: masters[0].fileName, files: files), [f09: .same, f08: .differentRevision(file: "08", master: "09")])
        // Names alone: revision 09 by name; only revision 04 for 05, proposed and marked.
        var p = PremasterPairing.propose(masters: masters, files: files, scores: [:])
        XCTAssertEqual(p[m09]?.choice, f09)
        XCTAssertEqual(p[m09]?.how, .name)
        XCTAssertEqual(p[m05]?.choice, f04)
        XCTAssertEqual(p[m05]?.how, .differentRevision(file: "04", master: "05"))
        // With the scores measured on the revision media: 09 and 08 both clear for First Patch, so "2 candidates";
        // revision 09 is still chosen because it is the only one matching by name and revision.
        let scores: [UUID: [URL: Double]] = [m09: [f09: 0.977, f08: 0.938, fLong: 0.081, f04: 0.010],
                                             m05: [f04: 0.833, f09: 0.024, f08: 0.026, fLong: 0.010],
                                             long: [fLong: 0.546, f09: 0.028, f08: 0.013, f04: 0.004]]
        p = PremasterPairing.propose(masters: masters, files: files, scores: scores)
        XCTAssertEqual(p[m09]?.how, .candidates(2))
        XCTAssertEqual(p[m09]?.choice, f09)
        // The long version belongs to Long Way Home by name, so it is not offered here even if it scored.
        XCTAssertEqual(p[m09]?.candidates.map(\.url), [f09, f08])
        XCTAssertEqual(p[m05]?.how, .differentRevision(file: "04", master: "05"))
        XCTAssertEqual(p[long]?.choice, fLong)
        // Two clear files and neither matches by name and revision: nothing is picked.
        let other = URL(fileURLWithPath: "/x/Bounce A.wav"), other2 = URL(fileURLWithPath: "/x/Bounce B.wav")
        let q = PremasterPairing.propose(masters: [(id: m09, fileName: "Song Master.wav")], files: [other, other2],
                                         scores: [m09: [other: 0.9, other2: 0.8]])
        XCTAssertEqual(q[m09]?.how, .candidates(2))
        XCTAssertNil(q[m09]?.choice)
    }

    func testSectionsShowWhereMasterAndPremasterDiffer() {
        func s(_ rs: [Double?]) -> [PremasterAlignment.Section] {
            rs.enumerated().map { PremasterAlignment.Section(start: Double($0.offset) * 5, end: Double($0.offset + 1) * 5, correlation: $0.element) }
        }
        // The right pair on the hard chain (track 09: lowest 0.60 against a median of 0.77): nothing differs.
        XCTAssertEqual(PremasterAlignment.differences(s([0.77, 0.8, 0.6, 0.75, 0.82, 0.7, 0.79])), [])
        // Revision 08 against 09's master: bars 12 to 16 changed.
        XCTAssertEqual(PremasterAlignment.differences(s([1, 1, 0.99, 0.96, 0.72, 0.43, 0.99, 1, 1, 0.97, 0.97, 0.97])), [25.0...30.0])
        // The long version against the short edit: everything after the edit.
        XCTAssertEqual(PremasterAlignment.differences(s([1, 1, 1, 0.98, 0.97, 0.97, 0.44, 0.32, 0.31, 0.02, 0.59])), [30.0...50.0])
        XCTAssertEqual(PremasterAlignment.differences(s([nil, 0.9])), [])
    }

    // MARK: Difference check on envelopes

    /// A pre-master envelope (10 ms hops, dB): music-like level that moves by several dB within every section.
    private func preEnvelope(seconds: Double, seed: UInt64 = 5) -> [Float] {
        var x = seed
        func rnd() -> Float { x = x &* 6364136223846793005 &+ 1442695040888963407; return Float(x >> 40) / Float(1 << 24) }
        var out: [Float] = []
        var level: Float = -22
        for i in 0..<Int(seconds * 100) {
            if i % 40 == 0 { level = -26 + 8 * rnd() }
            out.append(level + 9 * rnd() * (i % 50 < 8 ? 1 : 0.3))
        }
        return out
    }

    private func envelope(_ v: [Float], name: String) -> PremasterAlignment.Envelope {
        let top = v.max() ?? 0
        return PremasterAlignment.Envelope(url: URL(fileURLWithPath: "/tmp/\(name).wav"), sampleRate: 48000,
                                           frameCount: Int64(v.count * 480), values: v.map { max($0, top - 60) })
    }

    /// The master as the limiter makes it: louder, flatter, a little noise, from `start` hops of the pre-master on.
    private func limited(_ p: [Float], start: Int, count: Int, seed: UInt64 = 9) -> [Float] {
        var x = seed
        func rnd() -> Float { x = x &* 6364136223846793005 &+ 1442695040888963407; return Float(x >> 40) / Float(1 << 24) - 0.5 }
        return (0..<count).map { 0.55 * p[start + $0] + 3 + rnd() }
    }

    func testFadesInTheMasterAreNotDifferences() {
        let p = preEnvelope(seconds: 60)
        var m = limited(p, start: 150, count: 5400)
        // A 3 s fade in and a 9 s fade out in the master's own file, down to silence (linear in amplitude).
        for i in 0..<300 { m[i] += 20 * log10(max(Float(i) / 300, 1e-4)) }
        for i in 0..<900 { m[5399 - i] += 20 * log10(max(Float(i) / 900, 1e-4)) }
        let d = PremasterAlignment.difference(envelope(m, name: "m"), envelope(p, name: "p"), offset: 1.5)
        XCTAssertEqual(d.ranges, [], d.sections.map { $0.correlation.map { String(format: "%.2f", $0) } ?? "-" }.joined(separator: " "))
        // Counted from where the fade is 1.5 dB down: 2.5 s of the fade in, 7.6 s of the fade out.
        XCTAssertEqual(d.headFall, 2.5, accuracy: 0.5)
        XCTAssertEqual(d.tailFall, 7.6, accuracy: 0.5)
        // A short fade (200 ms) changes nothing either.
        var short = limited(p, start: 150, count: 5400)
        for i in 0..<20 { short[5399 - i] += 20 * log10(max(Float(i) / 20, 1e-4)) }
        XCTAssertEqual(PremasterAlignment.difference(envelope(short, name: "m"), envelope(p, name: "p"), offset: 1.5).ranges, [])
    }

    func testSilenceInBothIsNotADifference() {
        var p = preEnvelope(seconds: 60)
        // 8 s of digital silence and 8 s of faint hiss, 50 dB down, in both files; the hiss is not the same noise.
        for i in 2000..<2800 { p[i] = -200 }
        var hiss: UInt64 = 77
        func rnd() -> Float { hiss = hiss &* 6364136223846793005 &+ 1442695040888963407; return Float(hiss >> 40) / Float(1 << 24) }
        for i in 3600..<4400 { p[i] = -72 + 6 * rnd() }
        var m = limited(p, start: 150, count: 5400)
        for i in 1850..<2650 { m[i] = -200 }
        for i in 3450..<4250 { m[i] = -64 + 6 * rnd() }
        let d = PremasterAlignment.difference(envelope(m, name: "m"), envelope(p, name: "p"), offset: 1.5)
        XCTAssertEqual(d.ranges, [], d.sections.map { $0.correlation.map { String(format: "%.2f", $0) } ?? "-" }.joined(separator: " "))
    }

    func testAChangedPartIsFoundAndOneRunningToTheEndIsAnotherEdit() {
        let p = preEnvelope(seconds: 60)
        let other = preEnvelope(seconds: 60, seed: 99)
        // 20 to 25 s of the master hold other music.
        var m = limited(p, start: 150, count: 5400)
        for i in 2000..<2500 { m[i] = 0.55 * other[i] + 3 }
        var d = PremasterAlignment.difference(envelope(m, name: "m"), envelope(p, name: "p"), offset: 1.5)
        XCTAssertEqual(d.ranges, [20.0...25.0])
        XCTAssertFalse(d.toEnd)
        // From 30 s to the end: another edit.
        m = limited(p, start: 150, count: 5400)
        for i in 3000..<5400 { m[i] = 0.55 * other[i] + 3 }
        d = PremasterAlignment.difference(envelope(m, name: "m"), envelope(p, name: "p"), offset: 1.5)
        XCTAssertTrue(d.toEnd)
        XCTAssertEqual(d.ranges.last?.lowerBound, 30)
        XCTAssertEqual(d.ranges.last?.upperBound ?? 0, 54, accuracy: 0.01)
    }

    /// `TAPE_ALBUM=1`, after scripts/selftest/make-premaster-album.py: every master against every pre-master file.
    /// Each master must match its own pre-master clearly and within 1 ms, and nothing else clearly.
    func testAlbumScoresEveryMasterAgainstEveryFile() throws {
        guard ProcessInfo.processInfo.environment["TAPE_ALBUM"] == "1" else { throw XCTSkip("set TAPE_ALBUM=1") }
        let dir = URL(fileURLWithPath: "/tmp/tape-album")
        let truth = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("truth.json"))) as! [String: [String: Any]]
        let masters = PremasterPairing.audioFiles([dir.appendingPathComponent("masters")])
        let pres = PremasterPairing.audioFiles([dir.appendingPathComponent("premasters")])
        let preEnv = try pres.map { try PremasterAlignment.envelope($0) }
        var worstOwn = 1.0, bestOther = 0.0, unrelatedBest = 0.0
        for m in masters {
            let t = truth[m.lastPathComponent]!
            let own = t["premaster"] as! String
            let me = try PremasterAlignment.envelope(m)
            var others: [(String, Double)] = []
            for (url, env) in zip(pres, preEnv) {
                let r = try PremasterAlignment.match(me, env)
                if url.lastPathComponent == own {
                    let err = abs(r.offset - (t["offset"] as! Double)) * 1000
                    print(String(format: "album: %@ own %.3f (r %.3f, runner-up %.3f) error %.3f ms %@", m.lastPathComponent,
                                 r.confidence, r.correlation, r.runnerUp, err, t["kind"] as! String))
                    XCTAssertTrue(r.isClear, m.lastPathComponent)
                    XCTAssertLessThan(err, 1, m.lastPathComponent)
                    let secs = PremasterAlignment.sections(me, env, offset: r.offset)
                    let rs = secs.compactMap(\.correlation).sorted()
                    let lowest = rs.first ?? 1
                    print(String(format: "album:   lowest section %.2f median %.2f ratio %.2f", lowest, rs[rs.count / 2], lowest / rs[rs.count / 2]))
                    XCTAssertEqual(PremasterAlignment.differences(secs), [], m.lastPathComponent)
                    worstOwn = min(worstOwn, r.confidence)
                } else {
                    others.append((url.lastPathComponent, r.confidence))
                    bestOther = max(bestOther, r.confidence)
                    if url.lastPathComponent == "Demo idea 3.wav" { unrelatedBest = max(unrelatedBest, r.confidence) }
                    XCTAssertFalse(r.isClear, "\(m.lastPathComponent) with \(url.lastPathComponent)")
                }
            }
            let top = others.max { $0.1 < $1.1 }!
            print(String(format: "album:   best other %@ %.3f; Demo idea 3 %.3f", top.0, top.1,
                         others.first { $0.0 == "Demo idea 3.wav" }!.1))
        }
        print(String(format: "album: weakest own %.3f, strongest other %.3f, unrelated file best %.3f, threshold %.2f",
                     worstOwn, bestOther, unrelatedBest, PremasterAlignment.clearConfidence))
    }

    /// `TAPE_ALBUM=1`: the album's pre-masters exported with the offsets found, every other track trimmed and faded.
    /// Each written file is the pre-master's own samples wherever no fade applies, lines up with its master at the
    /// trim start within 1 ms, and is as long in time as the master's played part.
    func testAlbumExportWritesEveryPremasterAtItsMastersPlace() throws {
        guard ProcessInfo.processInfo.environment["TAPE_ALBUM"] == "1" else { throw XCTSkip("set TAPE_ALBUM=1") }
        let dir = URL(fileURLWithPath: "/tmp/tape-album")
        let truth = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("truth.json"))) as! [String: [String: Any]]
        var entries: [SequenceEntry] = []
        var withoutPremaster: SequenceEntry?
        for (i, m) in PremasterPairing.audioFiles([dir.appendingPathComponent("masters")]).enumerated() {
            let mf = try SequenceFile.read(m)
            var e = SequenceEntry(file: mf, title: m.deletingPathExtension().lastPathComponent)
            if i % 2 == 1 {
                let rate = mf.sampleRate
                e.trimStart = Int64(0.5 * rate)
                e.trimEnd = mf.frameCount - Int64(1.0 * rate)
                e.fadeIn = Fade(length: Int64(0.2 * rate), shape: .sCurve)
                e.fadeOut = Fade(length: Int64(1.5 * rate))
            }
            guard let own = truth[m.lastPathComponent]?["premaster"] as? String else { withoutPremaster = e; continue }
            let p = dir.appendingPathComponent("premasters").appendingPathComponent(own)
            let r = try PremasterAlignment.match(PremasterAlignment.envelope(m), PremasterAlignment.envelope(p))
            e.premaster = PremasterSource(file: try SequenceFile.read(p), offset: r.offset, confidence: r.confidence)
            entries.append(e)
        }
        func row(_ e: SequenceEntry) -> PremasterExportRow {
            guard let p = e.premaster, p.isAligned, let o = p.offset else { return .blocked("no pre-master") }
            return .take(.premaster(e, master: e.file, premaster: p.file, offset: o))
        }
        if let lone = withoutPremaster {
            let mixed = PremasterPlan.make(TapeSequence(items: (entries + [lone]).map(SequenceItem.track)), options: PremasterOptions(),
                                           timeline: nil, file: { $0.file }, missing: { _ in false }, measurement: { _ in nil },
                                           premaster: row)
            XCTAssertEqual(mixed.blockers, ["\(String(format: "%02d", entries.count + 1)) \(lone.title): no pre-master"])
        }
        let plan = PremasterPlan.make(TapeSequence(items: entries.map(SequenceItem.track)), options: PremasterOptions(), timeline: nil,
                                      file: { $0.file }, missing: { _ in false }, measurement: { _ in nil }, premaster: row)
        XCTAssertTrue(plan.canExport, plan.blockers.joined(separator: "; "))
        let out = try tempDir()
        let folder = try PremasterExporter(plan: plan, destination: out, sequencePath: nil, appVersion: "test").run()
        let tracks = folder.appendingPathComponent(plan.deliveryName).appendingPathComponent("tracks")
        for t in plan.tracks {
            let written = tracks.appendingPathComponent(t.fileName)
            let wf = try SequenceFile.read(written)
            XCTAssertEqual(wf.sampleRate, t.file.sampleRate)
            XCTAssertEqual(wf.bitDepth, t.file.bitDepth)
            let played = t.entry.playedRange(frameCount: t.master.frameCount)
            let masterSeconds = Double(played.length) / t.master.sampleRate
            let lengthError = abs(Double(wf.frameCount) / wf.sampleRate - masterSeconds) * 1000
            XCTAssertEqual(t.take.coverageWarnings, [], t.entry.title)
            XCTAssertLessThan(lengthError, 1000 / wf.sampleRate, "\(t.entry.title): as long as the master's played part")

            let bpf = wf.channelCount * wf.bitDepth / 8
            let (fi, fo) = t.take.fadeLengths
            let w = try SequenceStepTests.dataChunk(written), s = try SequenceStepTests.dataChunk(URL(fileURLWithPath: t.file.path))
            let n = Int(t.length - fi - fo)
            let same = w[w.startIndex + Int(fi) * bpf..<w.startIndex + (Int(fi) + n) * bpf]
                == s[s.startIndex + Int(t.range.start + fi) * bpf..<s.startIndex + (Int(t.range.start + fi) + n) * bpf]
            XCTAssertTrue(same, "\(t.entry.title): every sample no fade touches is the pre-master's")

            let r = try PremasterAlignment.match(PremasterAlignment.envelope(URL(fileURLWithPath: t.master.path)),
                                                 PremasterAlignment.envelope(written))
            let expected = -Double(played.start) / t.master.sampleRate
            let error = abs(r.offset - expected) * 1000
            print(String(format: "album export: %@ %@ %.0f Hz, length %.4f s (master %.4f s, %.3f ms), offset %+.4f s (expected %+.4f, error %.3f ms), score %.3f, %d untouched frames identical: %@",
                         t.entry.title, (truth[URL(fileURLWithPath: t.master.path).lastPathComponent]?["kind"] as? String) ?? "",
                         wf.sampleRate, Double(wf.frameCount) / wf.sampleRate, masterSeconds, lengthError, r.offset, expected, error,
                         r.confidence, n, same ? "yes" : "NO"))
            XCTAssertLessThan(error, 1, "\(t.entry.title): the written pre-master lines up with its master")
        }
    }

    /// `TAPE_DIFFERS=1`, after make-premaster-album.py, make-premaster-revisions.py, make-premaster-differs.py,
    /// make-premaster-hot.py and make-premaster-loop.py: every right pair of the five folders is checked and nothing
    /// may differ; the weakest section shows the margin.
    func testEveryRightPairIsClean() throws {
        guard ProcessInfo.processInfo.environment["TAPE_DIFFERS"] == "1" else { throw XCTSkip("set TAPE_DIFFERS=1") }
        var pairs: [(master: URL, pre: URL, offset: Double, what: String)] = []
        for folder in ["/tmp/tape-album", "/tmp/tape-differs", "/tmp/tape-hot", "/tmp/tape-loop"] {
            let dir = URL(fileURLWithPath: folder)
            let truth = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("truth.json"))) as! [String: [String: Any]]
            for (m, t) in truth.sorted(by: { $0.key < $1.key }) {
                pairs.append((dir.appendingPathComponent("masters").appendingPathComponent(m),
                              dir.appendingPathComponent("premasters").appendingPathComponent(t["premaster"] as! String),
                              t["offset"] as! Double, (t["kind"] as? String) ?? ""))
            }
        }
        let rev = URL(fileURLWithPath: "/tmp/tape-revisions")
        pairs.append((rev.appendingPathComponent("masters/First Patch 09 Rev Sep26 Master.wav"),
                      rev.appendingPathComponent("premasters/First Patch 09 Rev Sep26 Premaster.wav"), 1.55, "hard"))
        var total = 0, flagged = 0, undetermined = 0
        var weakest = (ratio: 9.0, value: 9.0, pair: "", at: 0.0)
        for pair in pairs {
            let me = try PremasterAlignment.envelope(pair.master), pe = try PremasterAlignment.envelope(pair.pre)
            let r = try PremasterAlignment.match(me, pe)
            let d = PremasterAlignment.difference(me, pe, offset: r.offset)
            let rs = d.sections.compactMap(\.correlation).sorted()
            let median = rs.isEmpty ? 1 : rs[rs.count / 2]
            total += d.sections.count
            undetermined += d.sections.filter { $0.correlation == nil }.count
            flagged += d.sections.filter { ($0.correlation ?? 1) < median * PremasterAlignment.sectionAgreement }.count
            for s in d.sections { if let c = s.correlation, c / median < weakest.ratio { weakest = (c / median, c, pair.master.lastPathComponent, s.start) } }
            var lufs = ""
            if !["easy", "hard"].contains(pair.what) || pair.master.lastPathComponent.hasPrefix("Fade") || pair.master.lastPathComponent.hasPrefix("Quiet") {
                let f = try SequenceFile.read(pair.master)
                let mm = try SequenceMeasurement.measure(SequenceTrackReader(entry: SequenceEntry(file: f), file: f))
                lufs = String(format: ", master %.1f LUFS", mm.integratedLUFS)
            }
            print(String(format: "right pair: %@ %@: score %.3f error %.3f ms, fades read %.2f s / %.2f s, sections %@ (median %.2f, lowest %.2f = %.2f of it)%@: %@",
                         pair.master.lastPathComponent, pair.what, r.confidence, abs(r.offset - pair.offset) * 1000, d.headFall, d.tailFall,
                         d.sections.map { $0.correlation.map { String(format: "%.2f", $0) } ?? "-" }.joined(separator: " "),
                         median, rs.first ?? 0, (rs.first ?? 0) / median, lufs,
                         d.ranges.isEmpty ? "clean" : "DIFFERS " + d.ranges.map { "\($0)" }.joined(separator: ", ")))
            XCTAssertEqual(d.ranges, [], pair.master.lastPathComponent)
            XCTAssertLessThan(abs(r.offset - pair.offset) * 1000, 1, pair.master.lastPathComponent)
        }
        print(String(format: "right pairs: %d pairs, %d sections, %d flagged, %d undetermined; weakest %.2f of its pair's median (%.2f) in %@ at %.0f s; flagged below %.2f",
                     pairs.count, total, flagged, undetermined, weakest.ratio, weakest.value, weakest.pair, weakest.at, PremasterAlignment.sectionAgreement))
    }

    func testTheShapeCorrelationOverEveryShiftIsTheDirectSum() {
        var x: UInt64 = 7
        func rnd() -> Float { x = x &* 6364136223846793005 &+ 1442695040888963407; return Float(x >> 40) / Float(1 << 24) - 0.5 }
        let b = 3, nm = 40, np = 57
        let a = (0..<(nm * b)).map { _ in rnd() }, p = (0..<(np * b)).map { _ in rnd() }
        let c = PremasterAlignment.crossCorrelation(a, p, bands: b, masterCount: nm, preCount: np)
        // The FFT carries a fixed scale; the ratio to the direct sum is the same at every shift.
        var scale: Double?
        for lag in -(nm - 1)..<np {
            var direct = 0.0
            for i in 0..<nm where i + lag >= 0 && i + lag < np {
                for k in 0..<b { direct += Double(a[i * b + k]) * Double(p[(i + lag) * b + k]) }
            }
            guard abs(direct) > 0.5, let v = c(lag) else { continue }
            if scale == nil { scale = v / direct }
            XCTAssertEqual(v / direct, scale!, accuracy: abs(scale!) * 1e-3, "lag \(lag)")
        }
        XCTAssertGreaterThan(scale ?? 0, 0)
        XCTAssertNil(c(np))
    }

    /// `TAPE_MARGINS=1`, after the album, revisions, differs, hot and loop media scripts: every master of the five
    /// folders against every pre-master file. Right pairs must be clear and within 1 ms, except one whose truth says
    /// "close call": that one must be a close call with one of its two places within 1 ms. The edit (Long Way Home)
    /// must be neither. Other tracks and the unrelated file must not be clear; two loop files are the same loop, so
    /// they are only printed. Prints one `margin:` line per pair, with the gap, for comparing two builds.
    func testAlignmentMarginsAcrossAllMedia() throws {
        guard ProcessInfo.processInfo.environment["TAPE_MARGINS"] == "1" else { throw XCTSkip("set TAPE_MARGINS=1") }
        var masters: [(url: URL, truth: [String: Any])] = []
        var pres: [URL] = []
        for folder in ["/tmp/tape-album", "/tmp/tape-revisions", "/tmp/tape-differs", "/tmp/tape-hot", "/tmp/tape-loop"] {
            let dir = URL(fileURLWithPath: folder)
            let truth = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("truth.json"))) as! [String: [String: Any]]
            masters += PremasterPairing.audioFiles([dir.appendingPathComponent("masters")]).map { ($0, truth[$0.lastPathComponent]!) }
            pres += PremasterPairing.audioFiles([dir.appendingPathComponent("premasters")])
        }
        var started = Date()
        let preEnv = try pres.map { try PremasterAlignment.envelope($0) }
        let masterEnv = try masters.map { try PremasterAlignment.envelope($0.url) }
        let reading = Date().timeIntervalSince(started)
        started = Date()
        var coarseCount = 0
        var worstRight = 1.0, worstError = 0.0, bestOther = 0.0, unrelated = 0.0, bestOtherFit = 0.0
        for (k, m) in masters.enumerated() {
            let name = m.url.lastPathComponent
            for (url, pe) in zip(pres, preEnv) {
                let p = url.lastPathComponent
                // The right pre-master (album, differs, hot), or a revision of this track with its own true offset.
                let truth = (m.truth["premaster"] as? String) == p ? m.truth["offset"] as? Double : m.truth[p] as? Double
                if let truth {
                    let r = try PremasterAlignment.match(masterEnv[k], pe)
                    let err = abs(r.offset - truth) * 1000
                    let right = (m.truth["premaster"] as? String) == p || p == "First Patch 09 Rev Sep26 Premaster.wav"
                    print(String(format: "margin: %@ | %@ | %@ | score %.3f | r %.3f | runner-up %.3f | error %.3f ms | gap %.3f | %@",
                                 right ? "right" : "revision", name, p, r.confidence, r.correlation, r.runnerUp, err,
                                 r.correlation - r.runnerUp, r.alternative.map { String(format: "CLOSE CALL, other %+.4f s", $0) } ?? "-"))
                    if right, (m.truth["kind"] as? String)?.contains("close call") == true {
                        XCTAssertTrue(r.isCloseCall, name)
                        let otherErr = abs((r.alternative ?? .infinity) - truth) * 1000
                        XCTAssertLessThan(min(err, otherErr), 1, name)
                    } else if right {
                        XCTAssertTrue(r.isClear, name)
                        XCTAssertFalse(r.isCloseCall, name)
                        XCTAssertLessThan(err, 1, name)
                        worstRight = min(worstRight, r.confidence)
                        worstError = max(worstError, err)
                    }
                    if name.hasPrefix("Long Way Home") {
                        XCTAssertFalse(r.isClear || r.isCloseCall, "the edit stays not aligned")
                    }
                } else {
                    let s = PremasterAlignment.score(masterEnv[k], pe).confidence
                    let c = PremasterAlignment.coarseMatch(masterEnv[k], pe)
                    coarseCount += 1
                    let what = p == "Demo idea 3.wav" ? "unrelated" : name.hasPrefix("Loop") && p.hasPrefix("Loop") ? "same loop" : "other"
                    print(String(format: "margin: %@ | %@ | %@ | score %.3f | r %.3f | runner-up %.3f | gap %.3f",
                                 what, name, p, s, c.best, c.runnerUp, c.best - c.runnerUp))
                    if what == "same loop" { continue }
                    bestOtherFit = max(bestOtherFit, c.best)
                    XCTAssertLessThan(c.best, PremasterAlignment.closeFit, "\(name) with \(p) fits like a close call")
                    if what == "unrelated" { unrelated = max(unrelated, s) } else { bestOther = max(bestOther, s) }
                    // A revision without its own truth (Long Way Home's master against another track) is still another track.
                    XCTAssertFalse(s >= PremasterAlignment.clearConfidence, "\(name) with \(p)")
                }
            }
        }
        print(String(format: "margins: weakest right %.3f, largest error %.3f ms, strongest other %.3f (best fit %.3f), unrelated %.3f; envelopes %.1f s for %d files, %.1f s for the pairs (%d coarse only)",
                     worstRight, worstError, bestOther, bestOtherFit, unrelated, reading, pres.count + masters.count, Date().timeIntervalSince(started), coarseCount))
    }

    /// `TAPE_REVISIONS=1`, after scripts/selftest/make-premaster-revisions.py: the wrong version of the right track.
    func testRevisionsAndEditsScoreAndSections() throws {
        guard ProcessInfo.processInfo.environment["TAPE_REVISIONS"] == "1" else { throw XCTSkip("set TAPE_REVISIONS=1") }
        let dir = URL(fileURLWithPath: "/tmp/tape-revisions")
        let truth = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("truth.json"))) as! [String: [String: Any]]
        let masters = PremasterPairing.audioFiles([dir.appendingPathComponent("masters")])
        let pres = PremasterPairing.audioFiles([dir.appendingPathComponent("premasters")])
        for m in masters {
            let me = try PremasterAlignment.envelope(m)
            for p in pres {
                let pe = try PremasterAlignment.envelope(p)
                let r = try PremasterAlignment.match(me, pe)
                let t = truth[m.lastPathComponent]?[p.lastPathComponent] as? Double
                let diff = PremasterAlignment.difference(me, pe, offset: r.offset)
                let secs = diff.sections
                let text = secs.map { s in s.correlation.map { String(format: "%.2f", $0) } ?? "-" }.joined(separator: " ")
                let differs = diff.ranges
                if p.lastPathComponent == "Long Way Home 03 Rev Oct10 Premaster.wav", m.lastPathComponent.hasPrefix("Long Way") {
                    XCTAssertTrue(diff.toEnd, "the long version against the edit differs to the end")
                    XCTAssertEqual(differs.first?.lowerBound ?? 0, 30, accuracy: 0.01)
                }
                print(String(format: "rev: %@ vs %@: score %.3f (r %.3f, runner-up %.3f) offset %+.4f s%@\n      sections: %@\n      differs: %@",
                             m.lastPathComponent, p.lastPathComponent, r.confidence, r.correlation, r.runnerUp, r.offset,
                             t.map { String(format: " truth %+.4f s error %.3f ms", $0, abs(r.offset - $0) * 1000) } ?? "", text,
                             differs.map { String(format: "%.0f-%.0f s", $0.lowerBound, $0.upperBound) }.joined(separator: ", ")))
                guard r.isClear else { continue }
                // Only the right file lines up throughout; every other clear one differs somewhere.
                let right = p.lastPathComponent == "First Patch 09 Rev Sep26 Premaster.wav"
                XCTAssertEqual(differs.isEmpty, right, "\(m.lastPathComponent) vs \(p.lastPathComponent)")
                if let t { XCTAssertLessThan(abs(r.offset - t) * 1000, 1) }
            }
        }
    }

    func testWeakMatchIsNotUsedUntilSetByHand() {
        let f = SequenceFile(path: "/tmp/p.wav", bookmark: nil, size: 1, modified: Date(), sampleRate: 48000, channelCount: 2,
                             frameCount: 1, bitDepth: 24, isFloat: false)
        var p = PremasterSource(file: f, offset: 1.2, confidence: 0.2)
        XCTAssertFalse(p.isAligned)
        p.setByHand = true
        XCTAssertTrue(p.isAligned)
        p = PremasterSource(file: f, offset: 1.2, confidence: 0.9)
        XCTAssertTrue(p.isAligned)
        XCTAssertFalse(PremasterSource(file: f).isAligned)
    }

    func testACloseCallPlaysTheBetterPlaceAndWaitsForConfirm() throws {
        let f = SequenceFile(path: "/tmp/p.wav", bookmark: nil, size: 1, modified: Date(), sampleRate: 48000, channelCount: 2,
                             frameCount: 1, bitDepth: 24, isFloat: false)
        let versions = [UUID(), UUID()]
        var p = PremasterSource(file: f)
        var close = PremasterAlignment.Match(offset: 5.5, confidence: 0.4, correlation: 0.897, runnerUp: 0.831)
        close.alternative = 15.5
        p.take(close, versions: versions)
        XCTAssertTrue(p.isAligned)
        XCTAssertTrue(p.isCloseCall)
        XCTAssertEqual(p.offset, 5.5)
        XCTAssertEqual(p.closeCall?.other, 15.5)
        XCTAssertEqual(p.closeCall?.gap ?? 0, 0.066, accuracy: 1e-9)
        // Saved and read back, still waiting.
        let back = try JSONDecoder().decode(PremasterSource.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        // Confirmed: plays, no longer waits.
        p.closeCall?.confirmed = true
        XCTAssertTrue(p.isAligned)
        XCTAssertFalse(p.isCloseCall)
        // A new automatic match replaces it; a clear one ends it.
        p.take(close, versions: versions)
        XCTAssertTrue(p.isCloseCall)
        p.take(.init(offset: 5.5, confidence: 0.9, correlation: 0.9, runnerUp: 0.6), versions: versions)
        XCTAssertNil(p.closeCall)
        XCTAssertTrue(p.isAligned)
        // A weak match without a second place is not aligned; a hand offset is never a close call.
        p.take(.init(offset: 5.5, confidence: 0.1, correlation: 0.5, runnerUp: 0.48), versions: versions)
        XCTAssertFalse(p.isAligned)
        p.take(close, versions: versions)
        p.setByHand = true
        XCTAssertFalse(p.isCloseCall)
        // A file saved before close calls reads without one.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PremasterSource(file: f, offset: 1, confidence: 0.9))) as! [String: Any]
        old["closeCall"] = nil
        XCTAssertNil(try JSONDecoder().decode(PremasterSource.self, from: JSONSerialization.data(withJSONObject: old)).closeCall)
    }

    // MARK: Takes

    private func files(masterFrames: Int64, preFrames: Int64, masterRate: Double = 48000, preRate: Double = 48000) -> (SequenceFile, SequenceFile) {
        let m = SequenceFile(path: "/tmp/m.wav", bookmark: nil, size: 1, modified: Date(timeIntervalSince1970: 1), sampleRate: masterRate,
                             channelCount: 2, frameCount: masterFrames, bitDepth: 24, isFloat: false)
        let p = SequenceFile(path: "/tmp/p.wav", bookmark: nil, size: 1, modified: Date(timeIntervalSince1970: 1), sampleRate: preRate,
                             channelCount: 2, frameCount: preFrames, bitDepth: 24, isFloat: false)
        return (m, p)
    }

    func testTheMasterDefinesTheRangeAndTrimsNarrowItForBoth() {
        let (m, p) = files(masterFrames: 480_000, preFrames: 700_000, preRate: 96000)
        var e = SequenceEntry(file: m)
        // Untrimmed: the whole master, placed 1.5 s into the pre-master, as long in time.
        var take = SequenceTake.premaster(e, master: m, premaster: p, offset: 1.5)
        XCTAssertEqual(take.span, SampleRange(start: 144_000, end: 144_000 + 960_000))
        XCTAssertEqual(take.range, SampleRange(start: 144_000, end: 700_000))
        XCTAssertEqual(take.missingAtEnd, 960_000 + 144_000 - 700_000)
        XCTAssertEqual(take.coverageWarnings, [String(format: "Pre-master ends %.2f s before the trim end", Double(404_000) / 96000)])
        // Trims narrow it: 1 s from the start, the end at 4 s.
        e.trimStart = 48000
        e.trimEnd = 192_000
        e.fadeOut.length = 4800
        take = .premaster(e, master: m, premaster: p, offset: 1.5)
        XCTAssertEqual(take.range, SampleRange(start: 144_000 + 96000, end: 144_000 + 384_000))
        XCTAssertEqual(take.fadeOut.length, 9600)
        XCTAssertTrue(take.coverageWarnings.isEmpty)
        // A negative offset: the master starts 0.2 s before the pre-master.
        e.trimStart = 0
        e.fadeIn.length = 4800
        take = .premaster(e, master: m, premaster: p, offset: -0.2)
        XCTAssertEqual(take.missingAtStart, 19200)
        XCTAssertEqual(take.coverageWarnings.first, "Pre-master starts 0.20 s after the trim start, fade in not applied")
        // The master's own take is unchanged by all of this.
        XCTAssertEqual(SequenceTake.master(e, file: m).range, e.playedRange(frameCount: m.frameCount))
    }

    func testAFadeOutsideThePremasterIsNotAppliedAndOneInsideLandsAtTheSameTime() {
        let (m, p) = files(masterFrames: 48000, preFrames: 48000)
        var e = SequenceEntry(file: m)
        e.fadeIn = Fade(length: 9600, shape: .linear)
        // The pre-master starts 2400 frames (50 ms) after the master's first sample.
        let reader = SequenceTrackReader(take: .premaster(e, master: m, premaster: p, offset: -0.05))
        XCTAssertEqual(reader.range.start, 0)
        // Pre-master frame 0 is 2400 frames into the fade in: gain 0.25 there, not 0.
        XCTAssertEqual(reader.gain(at: 0), 0.25, accuracy: 1e-9)
        XCTAssertEqual(reader.gain(at: 7200), 1, accuracy: 1e-9)
    }

    // MARK: Playback lanes

    func testBothLanesPlayTheSameMusicAtTheSamePlace() throws {
        let dir = try tempDir()
        let rate = 48000.0
        let pairs = [try Self.writePair(dir, name: "One", seed: 3, seconds: 8, head: 1.3, tail: 0.5, cut: 0.2),
                     try Self.writePair(dir, name: "Two", seed: 4, seconds: 8, head: 0.4, tail: 2.0, cut: -0.6)]
        var seq = TapeSequence()
        var sources: [UUID: SampleSource] = [:]
        var parts: [UUID: (TapeCore.SequenceTimeline.LanePart, TapeCore.SequenceTimeline.LanePart)] = [:]
        for pair in pairs {
            let m = try SequenceFile.read(pair.master), p = try SequenceFile.read(pair.premaster)
            let e = SequenceEntry(file: m, gap: 1, premaster: PremasterSource(file: p, offset: pair.offset, confidence: 1))
            seq.items.append(.track(e))
            let ms = try FileSource(url: pair.master), ps = try FileSource(url: pair.premaster)
            sources[m.versionID] = ms
            sources[p.versionID] = ps
            parts[e.id] = (.init(sourceID: m.versionID), .init(sourceID: p.versionID, offset: pair.offset))
        }
        let timeline = SequenceTimeline(seq, rate: rate)
        let regions = timeline.laneRegions(seq, master: { parts[$0.id]?.0 }, premaster: { parts[$0.id]?.1 })
        XCTAssertEqual(regions.count, 4)
        let list = EditList(regions: regions, sources: sources, channelCount: 2,
                            tracks: [TrackMix(id: SequenceTimeline.masterLane), TrackMix(id: SequenceTimeline.premasterLane)])
            .comparing([SequenceTimeline.masterLane, SequenceTimeline.premasterLane])
        let renderer = EditListRenderer()
        // Three places: inside track one, inside track two, and where track two's music begins.
        for at in [timeline.slots[0].position + Int64(3 * rate), timeline.slots[1].position + Int64(4 * rate),
                   timeline.slots[1].position + Int64(0.3 * rate)] {
            let n = Int(rate)
            let a = SampleBuffer(channelCount: 2, capacity: n), b = SampleBuffer(channelCount: 2, capacity: n)
            renderer.render(list.isolating(SequenceTimeline.masterLane), start: at, frames: n, into: a)
            renderer.render(list.isolating(SequenceTimeline.premasterLane), start: at, frames: n, into: b)
            let ma = Array(UnsafeBufferPointer(start: a.channels[0], count: n))
            let mb = Array(UnsafeBufferPointer(start: b.channels[0], count: n))
            // The lag (ms) at which the two lanes match best.
            let lags = 96
            let r = PremasterAlignment.correlations(Array(ma[lags..<(n - lags)]), mb, lags: 2 * lags + 1)
            let best = r.indices.max { r[$0] < r[$1] }!
            print(String(format: "lanes at %.2f s: best lag %d samples, r %.3f", Double(at) / rate, best - lags, r[best]))
            XCTAssertLessThanOrEqual(abs(best - lags), 48, "within 1 ms at \(at)")
            XCTAssertGreaterThan(r[best], 0.8)
        }
    }
}
