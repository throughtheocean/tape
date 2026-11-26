import XCTest
@testable import TapeCore

/// `flock` locks of two separate opens conflict within one process too, so a second acquire stands in for a
/// second Tape.
final class PackageLockTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tape-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("A.tape/sources"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var package: URL { folder.appendingPathComponent("A.tape") }

    private func acquire(_ url: URL) -> PackageLock? {
        if case let .acquired(lock) = PackageLock.acquire(url) { return lock }
        return nil
    }

    func testSecondHolderIsTurnedAwayUntilTheFirstReleases() throws {
        let first = try XCTUnwrap(acquire(package))
        guard case .heldElsewhere = PackageLock.acquire(package) else { return XCTFail("second lock taken") }
        let lockFile = package.appendingPathComponent(PackageLock.fileName).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockFile))
        first.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockFile), "a clean close removes the lock file")
        let second = try XCTUnwrap(acquire(package))
        second.release()
    }

    func testLockFileIsNotInSources() throws {
        let lock = try XCTUnwrap(acquire(package))
        let sources = try FileManager.default.contentsOfDirectory(atPath: package.appendingPathComponent("sources").path)
        XCTAssertTrue(sources.isEmpty)
        lock.release()
    }

    func testFollowsAMovedPackage() throws {
        let lock = try XCTUnwrap(acquire(package))
        let moved = folder.appendingPathComponent("Saved.tape")
        try FileManager.default.moveItem(at: package, to: moved)
        let followed = try XCTUnwrap(lock.follow(to: moved))
        XCTAssertTrue(followed === lock, "same volume: the lock moved with the file")
        guard case .heldElsewhere = PackageLock.acquire(moved) else { return XCTFail("moved package not locked") }
        XCTAssertEqual(followed.currentPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       moved.appendingPathComponent(PackageLock.fileName).resolvingSymlinksInPath().path)
        followed.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent(PackageLock.fileName).path))
    }

    func testTakenAgainWhenTheFileDidNotMoveAlong() throws {
        let lock = try XCTUnwrap(acquire(package))
        // A copy to another volume and a delete leave the lock on the old file.
        let copy = folder.appendingPathComponent("Copy.tape")
        try FileManager.default.copyItem(at: package, to: copy)
        let followed = try XCTUnwrap(lock.follow(to: copy))
        XCTAssertFalse(followed === lock)
        guard case .heldElsewhere = PackageLock.acquire(copy) else { return XCTFail("copy not locked") }
        followed.release()
    }

    func testReadOnlyPackageIsUnsupportedNotHeld() throws {
        let readOnly = folder.appendingPathComponent("RO.tape")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path) }
        guard case .unsupported = PackageLock.acquire(readOnly) else { return XCTFail("expected unsupported") }
    }
}
