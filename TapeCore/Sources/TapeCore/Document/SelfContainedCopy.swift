import CryptoKit
import Foundation

/// Save Self-contained Copy: a new package that holds every file a project uses, each copied byte for byte with its
/// name and dates and checked by checksum. The project it is made from is not touched.
///
/// Layout of the copy:
/// - `sources/`: the project's own audio (recordings, processed, consolidated), as in the original package.
/// - `files/`: every external file the timeline plays and every master and pre-master, below the folders they were
///   in from the deepest folder all of them share (`files/masters/01.wav`, `files/premasters/01.wav`), so two files
///   of the same name from different folders both fit.
/// A timeline source in `files/` is `.package(fileName: "../files/…")`, which older builds resolve as well; a
/// sequence file keeps an absolute path into the copy plus `inPackage`. Both carry the `consolidated` origin.
public struct SelfContainedCopy: Sendable {
    public static let filesFolder = "files"

    public struct Item: Sendable, Equatable {
        /// Where the file is now.
        public var original: URL
        /// Where it goes, from the package (`files/…` or `sources/…`).
        public var inPackage: String
        public var size: Int64
        public var modified: Date
    }

    public private(set) var items: [Item] = []
    /// Names of files the project uses that are not there; a copy cannot be made without them.
    public private(set) var missing: [String] = []
    /// The deepest folder all files in `files/` were in; nil when there are none.
    public private(set) var commonFolder: String?
    private var byPath: [String: Item] = [:]
    private let project: Project

    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }

    /// What a copy of `project` (in `package`) holds. `sequenceFile` gives where a sequence file is now.
    public init(project: Project, package: TapePackage, sequenceFile: (SequenceFile) -> URL = { $0.resolvedURL() }) {
        self.project = project
        let fm = FileManager.default
        var externals: [(key: String, url: URL)] = []
        func add(_ key: String, _ url: URL, name: String) {
            guard !externals.contains(where: { $0.key == key }) else { return }
            if fm.fileExists(atPath: url.path) { externals.append((key, url)) } else if !missing.contains(name) { missing.append(name) }
        }
        let played = Set(project.regions.map(\.sourceId))
        for s in project.sources where played.contains(s.id) {
            if case let .external(path, _) = s.location { add(path, package.resolve(s), name: (path as NSString).lastPathComponent) }
        }
        for e in project.sequence?.entries ?? [] {
            add(e.file.path, sequenceFile(e.file), name: e.file.fileName)
            if let p = e.premaster?.file { add(p.path, sequenceFile(p), name: p.fileName) }
        }
        // Below the deepest folder they all share; the same file under two keys is copied once.
        let folders = externals.map { Self.components($0.url.deletingLastPathComponent()) }
        var common = folders.first ?? []
        for f in folders.dropFirst() {
            common = Array(zip(common, f).prefix { $0 == $1 }.map(\.0))
        }
        if !externals.isEmpty { commonFolder = "/" + common.joined(separator: "/") }
        var byFile: [String: Item] = [:]
        for (key, url) in externals {
            let real = url.resolvingSymlinksInPath().standardizedFileURL.path
            if let item = byFile[real] {
                byPath[key] = item
                continue
            }
            let inside = Self.components(url).dropFirst(common.count).joined(separator: "/")
            let stamp = try? FileStamp(url: url)
            let item = Item(original: url, inPackage: Self.filesFolder + "/" + inside, size: stamp?.size ?? 0,
                            modified: stamp?.modified ?? .distantPast)
            byFile[real] = item
            byPath[key] = item
            items.append(item)
        }
        let own = (try? fm.contentsOfDirectory(atPath: package.sourcesURL.path)) ?? []
        for name in own.filter({ !$0.hasPrefix(".") }).sorted() {
            let url = package.sourcesURL.appendingPathComponent(name)
            let stamp = try? FileStamp(url: url)
            items.append(Item(original: url, inPackage: "sources/" + name, size: stamp?.size ?? 0, modified: stamp?.modified ?? .distantPast))
        }
    }

    /// The project as the copy at `destination` holds it: external files point into the copy and remember where they
    /// came from; external sources no region plays are left out.
    public func project(at destination: URL) -> Project {
        var p = project
        let played = Set(p.regions.map(\.sourceId))
        p.sources.removeAll { s in
            if case .external = s.location { return !played.contains(s.id) }
            return false
        }
        for i in p.sources.indices {
            guard case let .external(path, bookmark) = p.sources[i].location, let item = byPath[path] else { continue }
            p.sources[i].location = .package(fileName: "../" + item.inPackage)
            p.sources[i].origin = .consolidated(path: item.original.path, bookmark: bookmark, size: item.size, modified: item.modified)
            p.sources[i].relativePath = nil
        }
        func placed(_ f: SequenceFile) -> SequenceFile {
            guard let item = byPath[f.path] else { return f }
            var out = f
            out.origin = .consolidated(path: item.original.path, bookmark: f.bookmark, size: item.size, modified: item.modified)
            out.path = destination.appendingPathComponent(item.inPackage).path
            out.bookmark = nil
            out.relativePath = nil
            out.inPackage = item.inPackage
            return out
        }
        if var s = p.sequence {
            for e in s.entries {
                s.updateEntry(e.id) { e in
                    e.file = placed(e.file)
                    if let f = e.premaster?.file { e.premaster?.file = placed(f) }
                }
            }
            p.sequence = s
        }
        return p
    }

    public enum Phase: Sendable { case copying, checking }

    public struct Progress: Sendable {
        public var phase: Phase
        /// 0-based index into `items`.
        public var item: Int
        /// Bytes copied plus bytes checked, of twice `totalBytes`.
        public var done: Int64
        public var total: Int64
    }

    public struct ChecksumMismatch: LocalizedError {
        public var name: String
        public var errorDescription: String? { "The copy of “\(name)” does not match the original." }
    }

    /// Copies every item into `folder` (a new package directory), each checked against its original by SHA-256, with
    /// the original's dates. `progress` says stop by returning false: then it throws `CancellationError`. Returns the
    /// checksum of each item by `inPackage`.
    @discardableResult
    public func copy(into folder: URL, progress: (Progress) -> Bool = { _ in true }) throws -> [String: String] {
        let fm = FileManager.default
        let total = totalBytes * 2
        var done: Int64 = 0
        var sums: [String: String] = [:]
        let chunk = 4 << 20
        for (index, item) in items.enumerated() {
            let target = folder.appendingPathComponent(item.inPackage)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path]) }
            let input = try FileHandle(forReadingFrom: item.original)
            let output = try FileHandle(forWritingTo: target)
            var hash = SHA256()
            do {
                while let data = try input.read(upToCount: chunk), !data.isEmpty {
                    hash.update(data: data)
                    try output.write(contentsOf: data)
                    done += Int64(data.count)
                    guard progress(Progress(phase: .copying, item: index, done: done, total: total)) else { throw CancellationError() }
                }
                try output.synchronize()
            } catch {
                try? input.close()
                try? output.close()
                throw error
            }
            try input.close()
            try output.close()
            let original = Self.hex(hash.finalize())
            let check = try FileHandle(forReadingFrom: target)
            // What is on the disk, not what is still in memory from writing it.
            _ = fcntl(check.fileDescriptor, F_NOCACHE, 1)
            var again = SHA256()
            defer { try? check.close() }
            while let data = try check.read(upToCount: chunk), !data.isEmpty {
                again.update(data: data)
                done += Int64(data.count)
                guard progress(Progress(phase: .checking, item: index, done: done, total: total)) else { throw CancellationError() }
            }
            guard Self.hex(again.finalize()) == original else { throw ChecksumMismatch(name: item.original.lastPathComponent) }
            try Self.copyDates(from: item.original, to: target)
            sums[item.inPackage] = original
        }
        return sums
    }

    /// Free bytes where `url` would go, as the system offers them for files the user asked for.
    public static func freeSpace(at url: URL) -> Int64? {
        var folder = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 { folder.deleteLastPathComponent() }
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Modification and creation date to the nanosecond (Foundation's `setAttributes` rounds them).
    static func copyDates(from source: URL, to target: URL) throws {
        var st = stat()
        guard stat(source.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var times = [st.st_atimespec, st.st_mtimespec]
        guard utimensat(AT_FDCWD, target.path, &times, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = st.st_birthtimespec
        guard setattrlist(target.path, &list, &created, MemoryLayout<timespec>.size, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func components(_ url: URL) -> [String] {
        var out = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.filter { $0 != "/" }
        if out.count > 1, out[0] == "private", ["tmp", "var", "etc"].contains(out[1]) { out.removeFirst() }
        return out
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
