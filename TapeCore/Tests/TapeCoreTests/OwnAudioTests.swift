import XCTest
@testable import TapeCore

final class OwnAudioTests: XCTestCase {
    private func ref(_ file: String, _ origin: SourceRef.Origin?) -> SourceRef {
        SourceRef(name: file, location: .package(fileName: file), sampleRate: 48000, channelCount: 2, frameCount: 48000,
                  origin: origin)
    }

    private func disk(_ path: String) -> SourceRef {
        SourceRef(name: path, location: .external(path: path, bookmark: nil), sampleRate: 48000, channelCount: 2, frameCount: 48000)
    }

    private static let copied = SourceRef.FileFacts(size: 1000, modified: Date(timeIntervalSinceReferenceDate: 100))

    /// Files in `onDisk` are as they were copied; files in `changed` were written again since.
    private func own(_ files: [String], _ sources: [SourceRef], earlier: [SourceRef] = [], played: [SourceRef],
                     onDisk: Set<String> = [], changed: Set<String> = []) -> OwnAudio {
        OwnAudio(files: files, sources: sources, earlier: earlier, played: Set(played.map(\.id))) { path, _ in
            if changed.contains(path) { return SourceRef.FileFacts(size: 2000, modified: Date(timeIntervalSinceReferenceDate: 200)) }
            return onDisk.contains(path) ? Self.copied : nil
        }
    }

    private func copy(_ file: String, of path: String, facts: Bool = true) -> SourceRef {
        ref(file, .consolidated(path: path, bookmark: nil, size: facts ? Self.copied.size : nil,
                                modified: facts ? Self.copied.modified : nil))
    }

    func testConsolidatedCopyOfAChangedOriginalCounts() {
        let a = copy("a.caf", of: "/music/a.wav")
        XCTAssertEqual(own(["a.caf"], [a], played: [a], changed: ["/music/a.wav"]), OwnAudio(otherAudio: 1))
        let sameSizeNewDate = OwnAudio(files: ["a.caf"], sources: [a], played: [a.id]) { _, _ in
            SourceRef.FileFacts(size: Self.copied.size, modified: Date(timeIntervalSinceReferenceDate: 101))
        }
        XCTAssertEqual(sameSizeNewDate, OwnAudio(otherAudio: 1))
    }

    func testConsolidatedWithoutSizeAndDateOnlyNeedsTheOriginal() throws {
        let a = copy("a.caf", of: "/music/a.wav", facts: false)
        XCTAssertEqual(own(["a.caf"], [a], played: [a], changed: ["/music/a.wav"]), OwnAudio(copies: 1))
        // As the build before wrote it: no size and date keys at all.
        let json = #"{"consolidated":{"path":"\/music\/a.wav"}}"#
        let decoded = try JSONDecoder().decode(SourceRef.Origin.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, .consolidated(path: "/music/a.wav", bookmark: nil, size: nil, modified: nil))
    }

    func testRecordingsAndOneUndone() {
        let a = ref("Take.wav", .recorded), b = ref("Take 2.wav", .recorded), c = ref("Take 3.wav", .recorded)
        let o = own(["Take.wav", "Take 2.wav", "Take 3.wav"], [a, b], earlier: [a, b, c], played: [a, b])
        XCTAssertEqual(o, OwnAudio(recordings: 3, offTimeline: 1))
    }

    func testProcessedRecordingAddsNothingAndKeepsItOnTheTimeline() {
        let take = ref("Take.wav", .recorded)
        let dc = ref("Take DC.caf", .processed(from: take.id))
        let norm = ref("Take Norm.caf", .processed(from: dc.id))
        let o = own(["Take.wav", "Take DC.caf", "Take Norm.caf"], [take, dc, norm], played: [norm])
        XCTAssertEqual(o, OwnAudio(recordings: 1, processed: 2))
    }

    func testProcessedFileFromDiskIsCaseOne() {
        let file = disk("/music/a.wav")
        let dc = ref("a DC.caf", .processed(from: file.id))
        let o = own(["a DC.caf"], [file, dc], played: [dc], onDisk: ["/music/a.wav"])
        XCTAssertEqual(o, OwnAudio(processed: 1))
        XCTAssertEqual(o.count, 0)
    }

    func testProcessedFromAFileNowGoneCounts() {
        let file = disk("/music/a.wav")
        let dc = ref("a DC.caf", .processed(from: file.id))
        XCTAssertEqual(own(["a DC.caf"], [file, dc], played: [dc]), OwnAudio(otherAudio: 1))
    }

    func testProcessedFromADeletedTakeCounts() {
        let take = ref("Take.wav", .recorded)
        let dc = ref("Take DC.caf", .processed(from: take.id))
        XCTAssertEqual(own(["Take DC.caf"], [dc], earlier: [take], played: [dc]), OwnAudio(otherAudio: 1))
    }

    func testConsolidatedCopies() {
        let a = copy("a.caf", of: "/music/a.wav")
        let b = copy("b.caf", of: "/music/b.wav")
        XCTAssertEqual(own(["a.caf", "b.caf"], [a, b], played: [a, b], onDisk: ["/music/a.wav", "/music/b.wav"]),
                       OwnAudio(copies: 2))
        XCTAssertEqual(own(["a.caf", "b.caf"], [a, b], played: [a, b], onDisk: ["/music/a.wav"]), OwnAudio(otherAudio: 1, copies: 1))
    }

    func testNoOriginCountsAsAudioThatExistsNowhereElse() {
        let old = ref("Take.wav", nil)
        XCTAssertEqual(own(["Lost.wav", "Take.wav"], [old], played: [old]), OwnAudio(otherAudio: 2, offTimeline: 1))
    }

    func testOriginIsOptionalInTheFile() throws {
        let take = ref("Take.wav", .recorded)
        let consolidated = ref("a.caf", .consolidated(path: "/music/a.wav", bookmark: Data([1, 2]), size: 5,
                                                      modified: Date(timeIntervalSinceReferenceDate: 7.25)))
        let processed = ref("p.caf", .processed(from: take.id))
        for r in [take, consolidated, processed] {
            XCTAssertEqual(try JSONDecoder().decode(SourceRef.self, from: JSONEncoder().encode(r)), r)
        }
        var plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(take)) as! [String: Any]
        plain["origin"] = nil
        let old = try JSONDecoder().decode(SourceRef.self, from: JSONSerialization.data(withJSONObject: plain))
        XCTAssertNil(old.origin)
        XCTAssertEqual(ProjectFile(document: Project()).version, ProjectFile.currentVersion)
    }
}
