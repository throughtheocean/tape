import Darwin
import Foundation

/// An exclusive lock on a package while one Tape has it open, so no two Tapes write into the same package.
/// `flock` on a hidden file in the package root: the system drops it when the process ends, crashed or killed
/// included, so a lock is never left behind. Builds before this one take no lock.
public final class PackageLock {
    public enum Outcome {
        case acquired(PackageLock)
        /// Another process holds it: the package is open in another Tape.
        case heldElsewhere
        /// No lock could be taken for another reason (no lock support, read-only volume or package): open as before.
        case unsupported
    }

    public static let fileName = ".tape-lock"

    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { if fd >= 0 { close(fd) } }

    public static func acquire(_ package: URL) -> Outcome {
        let path = package.appendingPathComponent(fileName).path
        // A Tape closing in between removes the file it held; the lock must be on the file that is at the path.
        for _ in 0..<3 {
            let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard fd >= 0 else { return .unsupported }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let error = errno
                close(fd)
                return error == EWOULDBLOCK ? .heldElsewhere : .unsupported
            }
            if sameFile(fd, path) { return .acquired(PackageLock(fd: fd)) }
            close(fd)
        }
        return .unsupported
    }

    /// The package moved to `package` (Save, Save As): the lock goes along when the file moved with it (same volume),
    /// otherwise it is taken again at the new place. Nil when that fails; the package is then open without a lock.
    public func follow(to package: URL) -> PackageLock? {
        let path = package.appendingPathComponent(Self.fileName).path
        if Self.sameFile(fd, path) { return self }
        let next: PackageLock?
        if case let .acquired(lock) = Self.acquire(package) { next = lock } else { next = nil }
        release()
        return next
    }

    /// Where the lock file is now, wherever the package went (moved, or put in the Trash).
    public var currentPath: String? {
        guard fd >= 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// A clean close: the lock file goes, then the lock.
    public func release() {
        guard fd >= 0 else { return }
        if let path = currentPath { unlink(path) }
        close(fd)
        fd = -1
    }

    private static func sameFile(_ fd: Int32, _ path: String) -> Bool {
        var held = stat(), named = stat()
        return fstat(fd, &held) == 0 && stat(path, &named) == 0 && held.st_ino == named.st_ino && held.st_dev == named.st_dev
    }
}
