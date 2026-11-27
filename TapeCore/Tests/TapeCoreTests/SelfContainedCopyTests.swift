import XCTest
@testable import TapeCore

/// Save Self-contained Copy: what goes where, the project of the copy, exact copies with their dates, Cancel.
final class SelfContainedCopyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = TestAudio.tempDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func wav(_ path: String, frames: Int = 4800) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let wave = (0..<frames).map { Float(sin(Double($0) * 0.05) * 0.2) }
        try TestAudio.write([wave, wave], sampleRate: 48000, to: url, bitDepth: 24)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        return url
    }

    private func project() throws -> (Project, TapePackage) {
        let package = try TapePackage.create(at: root.appendingPathComponent("Original.tape"))
        try Data(repeating: 1, count: 100).write(to: package.sourcesURL.appendingPathComponent("Take 1.caf"))
        let a = try wav("Album/A/take.wav"), b = try wav("Album/B/take.wav", frames: 2400)
        let master = try SequenceFile.read(wav("Album/masters/01.wav"))
        let pre = try SequenceFile.read(wav("Album/premasters/01 pre.wav"))
        let unused = SourceRef(name: "gone.wav", location: .external(path: "/nowhere/gone.wav", bookmark: nil), sampleRate: 48000,
                               channelCount: 2, frameCount: 10)
        let sa = SourceRef(name: "take.wav", location: .external(path: a.path, bookmark: nil), sampleRate: 48000, channelCount: 2, frameCount: 4800)
        let sb = SourceRef(name: "take.wav", location: .external(path: b.path, bookmark: nil), sampleRate: 48000, channelCount: 2, frameCount: 2400)
        let own = SourceRef(name: "Take 1", location: .package(fileName: "Take 1.caf"), sampleRate: 48000, channelCount: 2, frameCount: 10,
                            origin: .recorded)
        var entry = SequenceEntry(file: master)
        entry.premaster = PremasterSource(file: pre, offset: 0.1, setByHand: true, alignedVersions: [master.contentID, pre.contentID])
        let p = Project(sessionRate: 48000, sources: [sa, sb, own, unused],
                        regions: [Region(name: "a", sourceId: sa.id, sourceIn: 0, sourceOut: 4800, position: 0),
                                  Region(name: "b", sourceId: sb.id, sourceIn: 0, sourceOut: 2400, position: 4800),
                                  Region(name: "t", sourceId: own.id, sourceIn: 0, sourceOut: 10, position: 7200)],
                        sequence: TapeSequence(items: [.track(entry)]))
        return (p, package)
    }

    func testEveryFileGoesBelowTheFoldersItWasInAndSameNamesBothFit() throws {
        let (p, package) = try project()
        let plan = SelfContainedCopy(project: p, package: package)
        XCTAssertEqual(plan.missing, [])
        XCTAssertEqual(plan.items.map(\.inPackage).sorted(),
                       ["files/A/take.wav", "files/B/take.wav", "files/masters/01.wav", "files/premasters/01 pre.wav", "sources/Take 1.caf"])
        XCTAssertEqual(plan.totalBytes, plan.items.map(\.size).reduce(0, +))
    }

    func testTheCopysProjectPointsIntoItAndRemembersTheOriginals() throws {
        let (p, package) = try project()
        let plan = SelfContainedCopy(project: p, package: package)
        let destination = root.appendingPathComponent("Copy.tape")
        let copy = plan.project(at: destination)
        XCTAssertEqual(copy.sources.count, 3, "the external source no region plays is left out")
        XCTAssertEqual(copy.sources[0].location, .package(fileName: "../files/A/take.wav"))
        XCTAssertEqual(copy.sources[1].location, .package(fileName: "../files/B/take.wav"))
        XCTAssertEqual(copy.sources[2], p.sources[2], "own audio as it was")
        guard case let .consolidated(path, _, size, modified)? = copy.sources[0].origin else { return XCTFail("no origin") }
        XCTAssertEqual(path, root.appendingPathComponent("Album/A/take.wav").path)
        XCTAssertEqual(size, plan.items.first { $0.inPackage == "files/A/take.wav" }?.size)
        XCTAssertEqual(modified, Date(timeIntervalSince1970: 1_700_000_000))
        let e = try XCTUnwrap(copy.sequence?.entries.first), was = try XCTUnwrap(p.sequence?.entries.first)
        XCTAssertEqual(e.file.path, destination.appendingPathComponent("files/masters/01.wav").path)
        XCTAssertEqual(e.file.inPackage, "files/masters/01.wav")
        XCTAssertNil(e.file.bookmark)
        XCTAssertEqual(e.file.contentID, was.file.contentID, "the same content: offsets and confirmations hold")
        XCTAssertEqual(e.premaster?.file.inPackage, "files/premasters/01 pre.wav")
        XCTAssertEqual(e.premaster?.alignedVersions, was.premaster?.alignedVersions)
        XCTAssertEqual(e.premaster?.offset, 0.1)
        if case .consolidated? = e.file.origin {} else { XCTFail("no origin on the master") }
    }

    func testCopiesAreExactWithTheirDatesAndCancelThrows() throws {
        let (p, package) = try project()
        let plan = SelfContainedCopy(project: p, package: package)
        let folder = root.appendingPathComponent("Copy.tape")
        var last: SelfContainedCopy.Progress?
        let sums = try plan.copy(into: folder) { last = $0; return true }
        XCTAssertEqual(last?.done, plan.totalBytes * 2)
        XCTAssertEqual(sums.count, plan.items.count)
        for item in plan.items {
            let copied = folder.appendingPathComponent(item.inPackage)
            XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: item.original), item.inPackage)
            let a = try FileManager.default.attributesOfItem(atPath: copied.path)
            let b = try FileManager.default.attributesOfItem(atPath: item.original.path)
            XCTAssertEqual(a[.modificationDate] as? Date, b[.modificationDate] as? Date, item.inPackage)
            XCTAssertEqual(a[.creationDate] as? Date, b[.creationDate] as? Date, item.inPackage)
        }
        XCTAssertThrowsError(try plan.copy(into: root.appendingPathComponent("Cancelled.tape")) { _ in false }) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testAMissingFileIsNamed() throws {
        let (p, package) = try project()
        try FileManager.default.removeItem(at: root.appendingPathComponent("Album/premasters/01 pre.wav"))
        XCTAssertEqual(SelfContainedCopy(project: p, package: package).missing, ["01 pre.wav"])
    }
}
