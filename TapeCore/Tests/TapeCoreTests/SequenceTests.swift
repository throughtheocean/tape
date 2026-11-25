import XCTest
@testable import TapeCore

/// Sequence step 1: model, layout at the playback rate, transitions, list edits, saving, and playback through the
/// timeline's renderer and engine.
final class SequenceTests: XCTestCase {
    private func file(_ name: String, rate: Double = 48000, frames: Int64, channels: Int = 2, depth: Int = 24) -> SequenceFile {
        SequenceFile(path: "/tmp/\(name).wav", bookmark: nil, size: frames * 6, modified: Date(timeIntervalSince1970: 1_700_000_000),
                     sampleRate: rate, channelCount: channels, frameCount: frames, bitDepth: depth, isFloat: false)
    }

    private func sequence(_ entries: [SequenceEntry]) -> TapeSequence {
        TapeSequence(artist: "Artist", album: "Album", items: entries.map(SequenceItem.track))
    }

    // MARK: Layout

    func testTracksFollowEachOtherWithTheirGapsAndNoGapAfterTheLast() {
        let a = SequenceEntry(file: file("a", frames: 480_000), gap: 2)
        let b = SequenceEntry(file: file("b", frames: 240_000), gap: 0.5)
        let c = SequenceEntry(file: file("c", frames: 96_000), gap: 3)
        let t = SequenceTimeline(sequence([a, b, c]), rate: 48000)
        let positions: [Int64] = [0, 576_000, 840_000]
        let gaps: [Int64] = [96_000, 24_000, 0]
        XCTAssertEqual(t.slots.map(\.position), positions)
        XCTAssertEqual(t.slots.map(\.gapAfter), gaps)
        XCTAssertEqual(t.length, 840_000 + 96_000, "the gap after the last track does not count")
        XCTAssertEqual(t.slotIndex(at: 480_000 + 10), 0, "in a gap belongs to the track before")
        XCTAssertEqual(t.slotIndex(at: 576_000), 1)
    }

    func testTrimsAndOtherRatesAreScaledToThePlaybackRate() {
        // 44.1 kHz file, 2 s, trimmed 0.5 s at the start and ending at 1.5 s: 1 s played, 48000 frames at 48 kHz.
        let e = SequenceEntry(file: file("cd", rate: 44100, frames: 88200), trimStart: 22050, trimEnd: 66150,
                              fadeIn: Fade(length: 4410, shape: .linear))
        let s = SequenceTimeline(sequence([e]), rate: 48000).slots[0]
        XCTAssertEqual(s.sourceIn, 24000)
        XCTAssertEqual(s.length, 48000)
        XCTAssertEqual(s.sourceFrames, 96000)
        XCTAssertEqual(s.fadeIn.length, 4800)
    }

    func testEndTrimPastTheFileIsClampedToTheFile() {
        let e = SequenceEntry(file: file("short", frames: 1000), trimStart: 200, trimEnd: 5000)
        XCTAssertEqual(e.playedRange(frameCount: 1000), SampleRange(start: 200, end: 1000))
        let gone = SequenceEntry(file: file("short", frames: 1000), trimStart: 2000)
        XCTAssertEqual(gone.playedRange(frameCount: 1000).length, 0)
    }

    func testPlaybackRateIsTheMostCommonRateEarlierWinsATie() {
        let s = sequence([SequenceEntry(file: file("a", rate: 44100, frames: 10)), SequenceEntry(file: file("b", frames: 10)),
                          SequenceEntry(file: file("c", rate: 44100, frames: 10)), SequenceEntry(file: file("d", frames: 10))])
        XCTAssertEqual(s.playbackRate, 44100)
        XCTAssertEqual(sequence([SequenceEntry(file: file("a", rate: 96000, frames: 10)),
                                 SequenceEntry(file: file("b", frames: 10))]).playbackRate, 96000)
        XCTAssertNil(TapeSequence().playbackRate)
    }

    // MARK: Transitions

    func testOneKeyStepsThroughAllElevenTransitionsOfTwelveTracks() {
        let entries = (1...12).map { SequenceEntry(file: file("t\($0)", frames: Int64(13 + $0) * 48000)) }
        let t = SequenceTimeline(sequence(entries), rate: 48000)
        var frame: Int64 = 0
        var visited: [Int64] = []
        while let next = t.nextTransition(after: frame, preRoll: 10) {
            visited.append(next)
            frame = next
        }
        XCTAssertEqual(visited.count, 11)
        for (i, start) in visited.enumerated() {
            XCTAssertEqual(start, t.slots[i].end - 480_000, "10 s before the end of track \(i + 1)")
        }
        XCTAssertNil(t.nextTransition(after: visited.last!, preRoll: 10), "no transition after the last track")
        XCTAssertEqual(t.previousTransition(before: visited[5] + 48000 * 3, preRoll: 10), visited[5])
        XCTAssertEqual(t.previousTransition(before: visited[5] + 48000, preRoll: 10), visited[4],
                       "pressed again within 2 s goes one further back")
    }

    func testTransitionOfATrackShorterThanThePreRollStartsAtItsStart() {
        let t = SequenceTimeline(sequence([SequenceEntry(file: file("a", frames: 48000 * 4)),
                                           SequenceEntry(file: file("b", frames: 48000 * 30))]), rate: 48000)
        XCTAssertEqual(t.transitionStarts(preRoll: 10), [0])
    }

    // MARK: Editing the list

    func testMovesKeepSideBreaksInPlaceAndBlocksAtTheEdgeStay() {
        let e = (0..<4).map { SequenceEntry(file: file("t\($0)", frames: 10)) }
        let brk = SequenceItem.sideBreak(id: UUID())
        var s = TapeSequence(items: [.track(e[0]), .track(e[1]), brk, .track(e[2]), .track(e[3])])
        SequenceOperations.move(&s, ids: [e[2].id], by: -1)
        XCTAssertEqual(s.items.map(\.id), [e[0].id, e[1].id, e[2].id, brk.id, e[3].id], "a track moves across a break")
        XCTAssertEqual(s.sides.map(\.entryIDs.count), [3, 1])
        SequenceOperations.move(&s, ids: [e[0].id, e[1].id], by: -1)
        XCTAssertEqual(s.items.first?.id, e[0].id, "a block at the top stays")
        SequenceOperations.move(&s, ids: [e[0].id, e[3].id], to: 2)
        XCTAssertEqual(s.items.map(\.id), [e[1].id, e[0].id, e[3].id, e[2].id, brk.id])
        SequenceOperations.remove(&s, ids: [e[1].id])
        XCTAssertEqual(s.entries.count, 3)
        SequenceOperations.insert(&s, [e[1]], at: 0)
        XCTAssertEqual(s.items.first?.id, e[1].id)
    }

    func testTheSameFileMayAppearTwice() {
        let f = file("same", frames: 48000)
        let s = sequence([SequenceEntry(file: f), SequenceEntry(file: f)])
        let t = SequenceTimeline(s, rate: 48000)
        XCTAssertEqual(t.slots.count, 2)
        XCTAssertNotEqual(t.slots[0].entryID, t.slots[1].entryID)
        XCTAssertEqual(t.regions(s) { $0.file.versionID }.map(\.sourceId), [f.versionID, f.versionID])
    }

    // MARK: Numbering and names

    func testNumbersPlainAndBySide() {
        let e = (0..<5).map { SequenceEntry(file: file("t\($0)", frames: 10)) }
        var s = sequence(e)
        XCTAssertEqual(s.numbers(bySide: true)[e[4].id], "05", "without breaks by side is plain")
        s.items.insert(.sideBreak(id: UUID()), at: 3)
        let bySide = s.numbers(bySide: true)
        XCTAssertEqual(e.map { bySide[$0.id]! }, ["A1", "A2", "A3", "B1", "B2"])
        XCTAssertEqual(s.numbers(bySide: false)[e[3].id], "04")
        XCTAssertEqual(TapeSequence.sideLetter(26), "AA")
    }

    func testExportNamesFillTokensAndDropSeparatorsOfEmptyOnes() {
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, nr: "01", artist: "Band", title: "Song"),
                       "01-Band-Song-premaster")
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, nr: "01", title: "Song"), "01-Song-premaster")
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.sidePattern, side: "A"), "side-A-premaster")
        XCTAssertEqual(PremasterNaming.name(PremasterNaming.trackPattern, nr: "B2", artist: "AC/DC", title: "What?"),
                       "B2-AC-DC-What--premaster")
        XCTAssertEqual(PremasterNaming.sanitize("..hidden"), "hidden")
    }

    // MARK: Saving

    func testSequenceIsSavedAsVersionThreeAndOnlyThen() throws {
        let dir = TestAudio.tempDirectory()
        let pkg = try TapePackage.create(at: dir.appendingPathComponent("Seq.tape"))
        let a = SequenceEntry(file: file("a", frames: 480_000), title: "Opener", trimStart: 100, trimEnd: 400_000,
                              fadeIn: Fade(length: 480, shape: .sCurve), fadeOut: Fade(length: 9600, shape: .exp, blend: 0.3),
                              gap: 1.5, note: "louder intro")
        let b = SequenceEntry(file: file("b", rate: 44100, frames: 44100, channels: 1, depth: 16))
        var seq = sequence([a, b])
        seq.items.insert(.sideBreak(id: UUID()), at: 1)
        seq.sideTarget = SideTarget(kind: .lp45, seconds: 800)
        var view = ViewState()
        view.sequence = true
        view.sequencePlayhead = 12345
        try pkg.save(ProjectFile(document: Project(sequence: seq), view: view))

        let reopened = try TapePackage(url: pkg.url).load()
        XCTAssertEqual(reopened.version, 3)
        XCTAssertEqual(reopened.document.sequence, seq)
        XCTAssertEqual(reopened.view.sequence, true)
        XCTAssertEqual(reopened.view.sequencePlayhead, 12345)
        let json = try String(contentsOf: pkg.projectURL, encoding: .utf8)
        XCTAssertTrue(json.contains("\"sideBreak\""))

        try pkg.save(ProjectFile(document: Project(), view: ViewState()))
        XCTAssertEqual(try TapePackage(url: pkg.url).load().version, 2, "no sequence: readable by the version before")
    }

    func testFileIsReadWithItsFormatAndStamp() throws {
        let dir = TestAudio.tempDirectory()
        let url = dir.appendingPathComponent("Song Title.wav")
        try TestAudio.write([[Float](repeating: 0.1, count: 4410)], sampleRate: 44100, to: url, bitDepth: 16)
        let f = try SequenceFile.read(url)
        XCTAssertEqual(f.sampleRate, 44100)
        XCTAssertEqual(f.channelCount, 1)
        XCTAssertEqual(f.frameCount, 4410)
        XCTAssertEqual(f.bitDepth, 16)
        XCTAssertFalse(f.isFloat)
        XCTAssertEqual(SequenceEntry(file: f).title, "Song Title")
        XCTAssertTrue(try FileStamp(url: url).matches(f.stamp))
        XCTAssertEqual(f.versionID, try SequenceFile.read(url).versionID, "same file, same cache key")
    }

    // MARK: Playback

    /// Three real files, one at 44.1 kHz and one mono, loaded like the app does and played through the edit list
    /// renderer and the engine in manual rendering: each track's samples in order, silence in the gaps.
    func testPlaybackPlaysTracksInOrderWithSilentGaps() throws {
        let dir = TestAudio.tempDirectory()
        let pkg = try TapePackage.create(at: dir.appendingPathComponent("Play.tape"))
        let n = 9600
        let left = (0..<n).map { Float(sin(Double($0) * 0.031)) * 0.5 }
        let right = (0..<n).map { Float(cos(Double($0) * 0.017)) * 0.4 }
        let mono = (0..<n).map { Float($0 % 200) / 400 }
        let urls = ["a", "b", "c"].map { dir.appendingPathComponent("\($0).wav") }
        try TestAudio.write([left, right], sampleRate: 48000, to: urls[0])
        try TestAudio.write([[Float](repeating: 0.25, count: 4410)], sampleRate: 44100, to: urls[1])
        try TestAudio.write([mono], sampleRate: 48000, to: urls[2])
        let entries = try urls.map { SequenceEntry(file: try SequenceFile.read($0), gap: 0.1) }
        let seq = sequence(entries)
        let rate = try XCTUnwrap(seq.playbackRate)
        XCTAssertEqual(rate, 48000)

        var sources: [UUID: any SampleSource] = [:]
        for e in entries {
            let id = e.file.versionID
            sources[id] = try SourceLoader.load(e.file.sourceRef(id: id), in: pkg, sessionRate: rate).source
        }
        let timeline = SequenceTimeline(seq, rate: rate)
        let list = EditList(regions: timeline.regions(seq) { $0.file.versionID }, sources: sources, channelCount: 2)
        let total = Int(timeline.length)
        XCTAssertEqual(timeline.slots[1].length, 4800, "the 44.1 kHz track converted for listening")

        let out = SampleBuffer(channelCount: 2, capacity: total)
        EditListRenderer().render(list, start: 0, frames: total, into: out)
        let rendered = out.toArrays(count: total)
        XCTAssertEqual(Array(rendered[0][0..<n]), left, "track 1 left, untouched")
        XCTAssertEqual(Array(rendered[1][0..<n]), right, "track 1 right, untouched")
        let gap1 = n..<(n + 4800)
        XCTAssertTrue(gap1.allSatisfy { rendered[0][$0] == 0 && rendered[1][$0] == 0 }, "first gap silent")
        let second = Int(timeline.slots[1].position)
        XCTAssertEqual(rendered[0][second + 2400], 0.25, accuracy: 0.01, "second track plays after the gap")
        let third = Int(timeline.slots[2].position)
        XCTAssertEqual(third, second + 4800 + 4800)
        XCTAssertTrue((second + 4800..<third).allSatisfy { rendered[0][$0] == 0 }, "second gap silent")
        XCTAssertEqual(Array(rendered[0][third..<(third + n)]), mono, "mono track on the left")
        XCTAssertEqual(Array(rendered[1][third..<(third + n)]), mono, "and on the right")

        let engine = PlaybackEngine()
        try engine.configure(sessionRate: rate, channelCount: 2, manualRendering: true)
        defer { engine.shutdown() }
        engine.setEditList(list)
        let from = Int64(n - 1000)
        engine.play(from: from, speed: 1)
        let played = try engine.renderManual(frames: 12000)
        for c in 0..<2 {
            for i in 0..<12000 where abs(played[c][i] - rendered[c][Int(from) + i]) > 1e-6 {
                return XCTFail("engine differs from the renderer at frame \(Int(from) + i) channel \(c)")
            }
        }
    }
}
