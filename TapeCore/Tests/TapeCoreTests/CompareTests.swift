import XCTest
@testable import TapeCore

/// Version compare through the real engine and producer in offline manual rendering: every version is rendered,
/// one is heard, and a switch crossfades within the next callback.
final class CompareTests: XCTestCase {
    private let frames = 48000
    private var tracks: [TrackMix] = []
    private var list = EditList.empty
    private var engine: PlaybackEngine!

    /// Version `v` plays `v + 1 + frame / 100_000` on both channels, so the version and the timeline frame can be
    /// read back from every output sample.
    override func setUpWithError() throws {
        var regions: [Region] = []
        var sources: [UUID: SampleSource] = [:]
        for v in 0..<4 {
            let t = TrackMix(id: UUID(), gainDB: v == 3 ? -6 : 0)
            let samples = (0..<frames).map { Float(v + 1) + Float($0) / 100_000 }
            let id = UUID()
            sources[id] = MemorySource(samples: [samples, samples])
            regions.append(Region(name: "v\(v)", trackId: t.id, sourceId: id, sourceIn: 0, sourceOut: Int64(frames), position: 0))
            tracks.append(t)
        }
        list = EditList(regions: regions, sources: sources, channelCount: 2, tracks: tracks)
        engine = PlaybackEngine()
        try engine.configure(sessionRate: 48000, channelCount: 2, manualRendering: true)
        engine.setEditList(list.comparing(tracks.map(\.id)))
    }

    override func tearDown() {
        engine.shutdown()
        engine = nil
    }

    private func expected(_ version: Int, _ frame: Int) -> Float { Float(version + 1) + Float(frame) / 100_000 }

    private func isolated(_ version: Int, start: Int64, count: Int) -> [Float] {
        let out = SampleBuffer(channelCount: 2, capacity: count)
        EditListRenderer().render(list.isolating(tracks[version].id), start: start, frames: count, into: out)
        return out.toArrays(count: count)[0]
    }

    /// Each lane plays exactly what that version renders isolated, with its own track gain.
    func testEachLaneEqualsTheIsolatedVersion() throws {
        for v in 0..<4 {
            engine.compareLane = v
            engine.play(from: 1000, speed: 1)
            let out = try engine.renderManual(frames: 4096)
            let ref = isolated(v, start: 1000, count: 4096)
            for i in 0..<4096 where abs(out[0][i] - ref[i]) > 1e-6 {
                return XCTFail("version \(v): frame \(i) got \(out[0][i]) want \(ref[i])")
            }
            XCTAssertEqual(out[1], out[0], "both channels")
        }
    }

    /// A switch while playing is a linear crossfade of `compareCrossfadeSeconds` from the old version to the new
    /// one at the same timeline frames: no frame is skipped or repeated.
    func testSwitchCrossfadesWithoutLosingTime() throws {
        engine.compareLane = 0
        engine.play(from: 0, speed: 1)
        let before = try engine.renderManual(frames: 2048)
        for i in 0..<2048 { XCTAssertEqual(before[0][i], expected(0, i), accuracy: 1e-6) }

        engine.compareLane = 2
        let after = try engine.renderManual(frames: 4096)
        let fade = Int(48000 * PlaybackEngine.compareCrossfadeSeconds)
        for k in 0..<4096 {
            let frame = 2048 + k
            let a = expected(0, frame), b = expected(2, frame)
            let want = k < fade ? a + (b - a) * Float(k + 1) / Float(fade) : b
            if abs(after[0][k] - want) > 1e-5 { return XCTFail("frame \(frame) got \(after[0][k]) want \(want)") }
        }
    }

    /// Switching quickly back and forth always lands on the version asked for last.
    func testRapidSwitchesEndOnTheLastVersion() throws {
        engine.play(from: 0, speed: 1)
        for v in [1, 3, 0, 2, 1] {
            engine.compareLane = v
            _ = try engine.renderManual(frames: 256)
        }
        engine.compareLane = 3
        let out = try engine.renderManual(frames: 2048)
        let ref = isolated(3, start: 256 * 5, count: 2048)
        XCTAssertEqual(out[0].last!, ref.last!, accuracy: 1e-6)
    }

    /// A lane chosen while stopped is heard from the first frame of the next play, without a fade.
    func testLaneChosenWhileStoppedStartsWithoutFade() throws {
        engine.compareLane = 0
        engine.play(from: 0, speed: 1)
        _ = try engine.renderManual(frames: 1024)
        engine.pause()
        engine.compareLane = 1
        engine.play(from: 5000, speed: 1)
        let out = try engine.renderManual(frames: 1024)
        for i in 0..<1024 { XCTAssertEqual(out[0][i], expected(1, 5000 + i), accuracy: 1e-6) }
    }

    /// Without compare tracks, playback is the plain mix of every track.
    func testWithoutCompareThePlainMixPlays() throws {
        engine.setEditList(list)
        engine.compareLane = 2
        engine.play(from: 0, speed: 1)
        let out = try engine.renderManual(frames: 1024)
        let mix = SampleBuffer(channelCount: 2, capacity: 1024)
        EditListRenderer().render(list, start: 0, frames: 1024, into: mix)
        let ref = mix.toArrays(count: 1024)[0]
        for i in 0..<1024 { XCTAssertEqual(out[0][i], ref[i], accuracy: 1e-5) }
    }
}
