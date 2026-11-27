import XCTest
@testable import TapeCore

/// Locate Missing Files: which file is the one, where one found by hand leads to the others, places relative to the
/// project, and that a file found elsewhere keeps its alignment and confirmations.
final class FileLocatorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = TestAudio.tempDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func file(_ path: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func wanted(_ path: String, bytes: Int64) -> FileLocator.Wanted {
        FileLocator.Wanted(path: path, identity: .file(size: bytes, modified: Date()))
    }

    func testSameNameAndSizeIsFoundInSubfoldersAnotherSizeIsLeftAlone() throws {
        let a = try file("New/Album/masters/01 Halo.wav", bytes: 100)
        try file("New/Album/masters/02 Moon.wav", bytes: 300)
        let out = try XCTUnwrap(FileLocator.search([wanted("/Old/Album/masters/01 Halo.wav", bytes: 100),
                                      wanted("/Old/Album/masters/02 Moon.wav", bytes: 200),
                                      wanted("/Old/Album/masters/03 Gone.wav", bytes: 100)], in: root.appendingPathComponent("New")))
        XCTAssertEqual(out[0].url?.resolvingSymlinksInPath(), a.resolvingSymlinksInPath())
        XCTAssertEqual(out[1], .otherSize)
        XCTAssertEqual(out[2], .notFound)
    }

    func testOfSeveralThatFitTheOneInAFolderNamedAsBeforeWinsOtherwiseNone() throws {
        try file("New/Album/masters/01.wav", bytes: 100)
        let pre = try file("New/Album/premasters/01.wav", bytes: 100)
        let out = try XCTUnwrap(FileLocator.search([wanted("/Old/premasters/01.wav", bytes: 100), wanted("/Old/elsewhere/01.wav", bytes: 100)],
                                                   in: root.appendingPathComponent("New")))
        XCTAssertEqual(out[0].url?.resolvingSymlinksInPath(), pre.resolvingSymlinksInPath())
        XCTAssertEqual(out[1], .ambiguous)
    }

    func testOneFoundByHandLeadsToTheSameFolderAndSiblingFolders() throws {
        let hand = try file("Disk/Album/masters/01.wav", bytes: 10)
        let next = try file("Disk/Album/masters/02.wav", bytes: 20)
        let pre = try file("Disk/Album/premasters/01 pre.wav", bytes: 30)
        let up = try file("Disk/Mixes/mix.wav", bytes: 40)
        let old = "/Users/me/Album/masters/01.wav"
        func follow(_ path: String, _ bytes: Int64) -> URL? {
            FileLocator.follow(wanted(path, bytes: bytes), located: old, at: hand).url?.resolvingSymlinksInPath()
        }
        XCTAssertEqual(follow("/Users/me/Album/masters/02.wav", 20), next.resolvingSymlinksInPath())
        XCTAssertEqual(follow("/Users/me/Album/premasters/01 pre.wav", 30), pre.resolvingSymlinksInPath())
        XCTAssertEqual(follow("/Users/me/Mixes/mix.wav", 40), up.resolvingSymlinksInPath())
        XCTAssertNil(follow("/Users/me/Album/premasters/02 pre.wav", 30))
        XCTAssertEqual(FileLocator.follow(wanted("/Users/me/Album/masters/02.wav", bytes: 99), located: old, at: hand), .otherSize)
    }

    func testPrivateTmpAndTmpAreTheSamePlace() {
        let out = FileLocator.candidates(for: "/private/tmp/x/Album/premasters/p.wav", located: "/tmp/x/Album/masters/m.wav",
                                         at: URL(fileURLWithPath: "/tmp/x/Moved/Album/masters/m.wav"))
        XCTAssertTrue(out.map(\.path).contains("/tmp/x/Moved/Album/premasters/p.wav"), "\(out)")
    }

    func testARenamedFolderStillLeadsToItsSiblings() throws {
        let hand = try file("Disk/Album final/Masters/01.wav", bytes: 10)
        let pre = try file("Disk/Album final/Premasters/01.wav", bytes: 30)
        let out = FileLocator.follow(wanted("/Users/me/Album/Premasters/01.wav", bytes: 30), located: "/Users/me/Album/Masters/01.wav", at: hand)
        XCTAssertEqual(out.url?.resolvingSymlinksInPath(), pre.resolvingSymlinksInPath())
    }

    func testRelativePathOnlyForFilesInTheProjectFolderOrBelow() {
        let folder = URL(fileURLWithPath: "/Volumes/Work/Album")
        XCTAssertEqual(FileLocator.relativePath("/Volumes/Work/Album/masters/01.wav", under: folder), "masters/01.wav")
        XCTAssertEqual(FileLocator.relativePath("/Volumes/Work/Album/01.wav", under: folder), "01.wav")
        XCTAssertNil(FileLocator.relativePath("/Volumes/Work/Album 2/01.wav", under: folder))
        XCTAssertNil(FileLocator.relativePath("/Volumes/Other/01.wav", under: folder))
    }

    func testSavedProjectCarriesRelativePathsAndOpensWithoutThemInOlderFiles() throws {
        let master = SequenceFile(path: "/A/Album/masters/01.wav", bookmark: nil, size: 10, modified: Date(), sampleRate: 48000,
                                  channelCount: 2, frameCount: 100, bitDepth: 24, isFloat: false)
        var pre = master
        pre.path = "/A/Other/01 pre.wav"
        var entry = SequenceEntry(file: master)
        entry.premaster = PremasterSource(file: pre, offset: 0.5)
        let source = SourceRef(name: "x", location: .external(path: "/A/Album/x.wav", bookmark: nil), sampleRate: 48000,
                               channelCount: 2, frameCount: 10)
        let project = Project(sources: [source], sequence: TapeSequence(items: [.track(entry)]))
        let saved = project.withRelativePaths(under: URL(fileURLWithPath: "/A/Album"))
        XCTAssertEqual(saved.sources[0].relativePath, "x.wav")
        XCTAssertEqual(saved.sequence?.entries[0].file.relativePath, "masters/01.wav")
        XCTAssertNil(saved.sequence?.entries[0].premaster?.file.relativePath)
        let data = try JSONEncoder().encode(ProjectFile(document: saved))
        let back = try JSONDecoder().decode(ProjectFile.self, from: data)
        XCTAssertEqual(back.document.sources[0].relativePath, "x.wav")
        let plain = try JSONEncoder().encode(ProjectFile(document: project))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("relativePath"), "no field when there is none")
    }

    func testAFileFoundWithAnotherDateKeepsOffsetAndConfirmations() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let master = SequenceFile(path: "/Old/m.wav", bookmark: nil, size: 10, modified: date, sampleRate: 48000, channelCount: 2,
                                  frameCount: 100, bitDepth: 24, isFloat: false)
        var pre = master
        pre.path = "/Old/p.wav"
        pre.size = 20
        var entry = SequenceEntry(file: master, trimStart: 5, fadeIn: Fade(length: 3))
        let versions = [master.contentID, pre.contentID]
        entry.premaster = PremasterSource(file: pre, offset: 0.25, confidence: 0.5, setByHand: true, alignedVersions: versions,
                                          difference: PremasterDifference(versions: versions, offset: 0.25, spans: [.init(start: 1, end: 2)], confirmed: true))
        var s = TapeSequence(items: [.track(entry)])
        var newMaster = master
        newMaster.path = "/New/m.wav"
        newMaster.modified = date.addingTimeInterval(3600)
        var newPre = pre
        newPre.path = "/New/p.wav"
        newPre.modified = date.addingTimeInterval(7200)
        SequenceOperations.relocate(&s, id: entry.id, version: .master, to: newMaster, as: .same)
        SequenceOperations.relocate(&s, id: entry.id, version: .premaster, to: newPre, as: .same)
        let e = s.entries[0]
        let now = [newMaster.contentID, newPre.contentID]
        XCTAssertEqual(e.file.path, "/New/m.wav")
        XCTAssertEqual(e.trimStart, 5)
        XCTAssertEqual(e.fadeIn.length, 3)
        XCTAssertEqual(e.premaster?.file.path, "/New/p.wav")
        XCTAssertEqual(e.premaster?.offset, 0.25)
        XCTAssertEqual(e.premaster?.setByHand, true)
        XCTAssertEqual(e.premaster?.alignedVersions, now)
        XCTAssertEqual(e.premaster?.difference?.versions, now)
        XCTAssertEqual(e.premaster?.difference?.confirmed, true)

        var other = TapeSequence(items: [.track(entry)])
        SequenceOperations.relocate(&other, id: entry.id, version: .master, to: newMaster, as: .other)
        XCTAssertEqual(other.entries[0].premaster?.alignedVersions, versions, "another file is checked again")
    }

    // MARK: Dates

    private func stamped(_ path: String, bytes: Int, date: Date) throws -> URL {
        let url = try file(path, bytes: bytes)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    private func known(_ url: URL, bytes: Int64, date: Date) -> SequenceFile {
        SequenceFile(path: "/Old/" + url.lastPathComponent, bookmark: nil, size: bytes, modified: date, sampleRate: 48000,
                     channelCount: 2, frameCount: 10, bitDepth: 24, isFloat: false)
    }

    func testSameNameSizeAndDateWithinTwoSecondsIsTheSameFileAnotherDateIsChanged() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let a = try stamped("a/01.wav", bytes: 50, date: date.addingTimeInterval(1.5))
        let b = try stamped("b/01.wav", bytes: 50, date: date.addingTimeInterval(60))
        let c = try stamped("c/01.wav", bytes: 51, date: date)
        let d = try stamped("d/02.wav", bytes: 50, date: date)
        let k = known(a, bytes: 50, date: date)
        XCTAssertEqual(FileLocator.Relocation.of(a, for: k), .same)
        XCTAssertEqual(FileLocator.Relocation.of(b, for: k), .changed)
        XCTAssertEqual(FileLocator.Relocation.of(c, for: k), .other)
        XCTAssertEqual(FileLocator.Relocation.of(d, for: k), .other, "another name")
    }

    func testOfSeveralOfTheSameSizeTheOneWithTheDateWins() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try stamped("New/x/01.wav", bytes: 50, date: date.addingTimeInterval(600))
        let right = try stamped("New/y/01.wav", bytes: 50, date: date)
        let w = FileLocator.Wanted(path: "/Old/z/01.wav", identity: .file(size: 50, modified: date))
        let out = try XCTUnwrap(FileLocator.search([w], in: root.appendingPathComponent("New")))
        XCTAssertEqual(out[0].url?.resolvingSymlinksInPath(), right.resolvingSymlinksInPath())
    }

    func testAFileWithAnotherDateIsLinkedAsAChangedFileAndKeepsNoConfirmation() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let master = SequenceFile(path: "/Old/m.wav", bookmark: Data([1]), size: 10, modified: date, sampleRate: 48000, channelCount: 2,
                                  frameCount: 100, bitDepth: 24, isFloat: false)
        var pre = master
        pre.path = "/Old/p.wav"
        var entry = SequenceEntry(file: master)
        let versions = [master.contentID, pre.contentID]
        entry.premaster = PremasterSource(file: pre, offset: 0.25, setByHand: true, alignedVersions: versions,
                                          difference: PremasterDifference(versions: versions, offset: 0.25, spans: [], confirmed: true))
        var s = TapeSequence(items: [.track(entry)])
        var bounce = master
        bounce.path = "/New/m.wav"
        bounce.bookmark = Data([2])
        bounce.modified = date.addingTimeInterval(3600)
        SequenceOperations.relocate(&s, id: entry.id, version: .master, to: bounce, as: .changed)
        let e = s.entries[0]
        XCTAssertEqual(e.file.path, "/New/m.wav", "linked at its new place")
        XCTAssertEqual(e.file.bookmark, Data([2]))
        XCTAssertEqual(e.file.modified, date, "the row keeps the stamp it knew, so the disk check finds a changed file")
        XCTAssertEqual(e.premaster?.alignedVersions, versions, "nothing carried over to the new bounce")
        XCTAssertNotEqual(e.premaster?.alignedVersions, [bounce.contentID, pre.contentID])
        XCTAssertEqual(e.premaster?.offset, 0.25)
    }

    func testASearchStoppedByItsProgressFindsNothing() throws {
        for i in 0..<450 { try file("Many/\(i).wav", bytes: 1) }
        var calls: [Int] = []
        let out = FileLocator.search([wanted("/Old/1.wav", bytes: 1)], in: root.appendingPathComponent("Many")) { n in
            calls.append(n)
            return n < 400
        }
        XCTAssertNil(out)
        XCTAssertEqual(calls, [200, 400])
        XCTAssertNotNil(FileLocator.search([wanted("/Old/1.wav", bytes: 1)], in: root.appendingPathComponent("Many")))
    }
}
