import Foundation

/// Finds files a project points to that are not where they were: in a folder and its subfolders, next to one found by
/// hand, or from the folder the project is in. It only looks; nothing is ever written to the files it finds.
public enum FileLocator {
    /// Dates closer than this are the same date: some disks keep them to the second or two.
    public static let dateTolerance: TimeInterval = 2

    /// What tells a found file is the one: its size for sequence files (and its date, which tells the same file from
    /// another bounce of the same length), its length, rate and channels for timeline sources (a project keeps no
    /// size or date for those).
    public enum Identity: Equatable, Sendable {
        case file(size: Int64, modified: Date)
        case audio(frames: Int64, sampleRate: Double, channels: Int)

        /// Whether it can be the file: the same size, or the same length, rate and channels.
        public func matches(_ url: URL) -> Bool {
            switch self {
            case let .file(size, _):
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let found = values.fileSize else { return false }
                return Int64(found) == size
            case let .audio(frames, rate, channels):
                guard let info = try? AudioFileInfo(url: url) else { return false }
                return info.frameCount == frames && info.sampleRate == rate && info.channelCount == channels
            }
        }

        /// Whether a file that `matches` also has the date: then it is the same file, otherwise another version of
        /// it. Always for timeline sources, which keep no date.
        public func sameDate(_ url: URL) -> Bool {
            guard case let .file(_, modified) = self else { return true }
            guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return false }
            return abs(date.timeIntervalSince(modified)) <= FileLocator.dateTolerance
        }
    }

    /// How a file found elsewhere takes the place of the one a row knew.
    public enum Relocation: Equatable, Sendable {
        /// The same file (name, size and date): everything carries over.
        case same
        /// The same name and size, another date: linked, and then a changed file like any other.
        case changed
        /// Another file chosen by hand: as Locate always did.
        case other

        /// What `url` is to `known`.
        public static func of(_ url: URL, for known: SequenceFile) -> Relocation {
            let identity = Identity.file(size: known.size, modified: known.modified)
            guard url.lastPathComponent.lowercased() == known.fileName.lowercased(), identity.matches(url) else { return .other }
            return identity.sameDate(url) ? .same : .changed
        }
    }

    /// A file not where it was: the path it had and what tells it.
    public struct Wanted: Equatable, Sendable {
        public var path: String
        public var identity: Identity

        public init(path: String, identity: Identity) {
            self.path = path
            self.identity = identity
        }

        public var name: String { (path as NSString).lastPathComponent }
        /// The name of the folder it was in.
        public var folderName: String { ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent }
    }

    public enum Outcome: Equatable, Sendable {
        case found(URL)
        /// A file of that name, but another size (or length): left alone.
        case otherSize
        /// More than one file fits and none is in a folder named as before: left alone.
        case ambiguous
        case notFound

        public var url: URL? { if case let .found(url) = self { return url } else { return nil } }
    }

    /// Every file in `folder` and its subfolders by lower-cased name; hidden files and package contents left out.
    /// `progress` gets the number of files looked at so far (every 200 and at the end); nil when it says stop.
    public static func index(_ folder: URL, progress: (Int) -> Bool = { _ in true }) -> [String: [URL]]? {
        var out: [String: [URL]] = [:]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return out }
        var seen = 0
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            out[url.lastPathComponent.lowercased(), default: []].append(url)
            seen += 1
            if seen % 200 == 0, !progress(seen) { return nil }
        }
        return progress(seen) ? out : nil
    }

    /// Which of the files named like `wanted` is the one: the only one of its size; of several, the only one that also
    /// has its date, else the only one in a folder named as the one it was in.
    public static func pick(_ wanted: Wanted, from candidates: [URL]) -> Outcome {
        let named = candidates.filter { $0.lastPathComponent.lowercased() == wanted.name.lowercased() }
        guard !named.isEmpty else { return .notFound }
        let fits = named.filter { wanted.identity.matches($0) }
        switch fits.count {
        case 0: return .otherSize
        case 1: return .found(fits[0])
        default:
            let sameDate = fits.filter { wanted.identity.sameDate($0) }
            if sameDate.count == 1 { return .found(sameDate[0]) }
            let sameFolder = (sameDate.isEmpty ? fits : sameDate).filter { $0.deletingLastPathComponent().lastPathComponent == wanted.folderName }
            return sameFolder.count == 1 ? .found(sameFolder[0]) : .ambiguous
        }
    }

    /// Looks for each of `wanted` in `folder` and its subfolders; nil when `progress` says stop.
    public static func search(_ wanted: [Wanted], in folder: URL, progress: (Int) -> Bool = { _ in true }) -> [Outcome]? {
        guard let files = index(folder, progress: progress) else { return nil }
        return wanted.map { pick($0, from: files[$0.name.lowercased()] ?? []) }
    }

    /// Where `wanted` may be now that the file once at `oldPath` was found at `newURL`: in the same folder, then the
    /// old folders under the new place (a sibling folder, or one or two levels further up).
    public static func candidates(for wanted: String, located oldPath: String, at newURL: URL) -> [URL] {
        let name = (wanted as NSString).lastPathComponent
        var out = [newURL.deletingLastPathComponent().appendingPathComponent(name)]
        let old = components(oldPath), new = components(newURL.path), target = components(wanted)
        var common = 0
        while common < min(old.count, new.count), old[old.count - 1 - common].lowercased() == new[new.count - 1 - common].lowercased() {
            common += 1
        }
        let oldBase = Array(old.dropLast(max(common, 1))), newBase = Array(new.dropLast(max(common, 1)))
        for up in 0...2 where oldBase.count > up && newBase.count > up {
            let from = oldBase.dropLast(up), to = newBase.dropLast(up)
            guard target.count > from.count, zip(from, target).allSatisfy({ $0.lowercased() == $1.lowercased() }) else { continue }
            out.append(URL(fileURLWithPath: "/" + (Array(to) + target.dropFirst(from.count)).joined(separator: "/")))
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// `wanted` next to a file found at `newURL` that was at `oldPath`, as `candidates` lists the places.
    public static func follow(_ wanted: Wanted, located oldPath: String, at newURL: URL) -> Outcome {
        let existing = candidates(for: wanted.path, located: oldPath, at: newURL).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return .notFound }
        return existing.first { wanted.identity.matches($0) }.map { .found($0) } ?? .otherSize
    }

    /// `path` from `folder` when it is in it or below, the links in either path followed; nil otherwise.
    public static func relativePath(_ path: String, under folder: URL) -> String? {
        let file = URL(fileURLWithPath: path)
        let files = Set([file.standardizedFileURL.path, file.resolvingSymlinksInPath().path])
        let folders = Set([folder.standardizedFileURL.path, folder.resolvingSymlinksInPath().path])
        for f in folders {
            let prefix = f.hasSuffix("/") ? f : f + "/"
            if let p = files.first(where: { $0.hasPrefix(prefix) }) { return String(p.dropFirst(prefix.count)) }
        }
        return nil
    }

    /// The folders of `path`; /private/tmp and /tmp (and /var, /etc) are the same place.
    private static func components(_ path: String) -> [String] {
        var out = URL(fileURLWithPath: path).standardizedFileURL.pathComponents.filter { $0 != "/" }
        if out.count > 1, out[0] == "private", ["tmp", "var", "etc"].contains(out[1]) { out.removeFirst() }
        return out
    }
}

extension PremasterSource {
    /// The same alignment for the same files under new content ids: a file found elsewhere with another date keeps
    /// its offset and confirmations.
    public mutating func carryOver(from old: UUID, to new: UUID) {
        guard old != new else { return }
        alignedVersions = alignedVersions?.map { $0 == old ? new : $0 }
        if let versions = difference?.versions { difference?.versions = versions.map { $0 == old ? new : $0 } }
    }
}

extension SequenceOperations {
    /// The row's master or pre-master is at `file` now: a file found in another place. Title, trims, fades, gap and
    /// note stay; a pre-master keeps its offset.
    /// - `.same`: it takes the file's stamp, and the alignment and confirmations carry over to it.
    /// - `.changed`: only the place changes; the row keeps the stamp it knew, so the check on disk finds a changed
    ///   file and everything a changed file does follows (File changed, aligned or checked again, confirmations gone).
    /// - `.other`: as Locate always did (trims and fades scale on another rate, as Replace File does).
    public static func relocate(_ sequence: inout TapeSequence, id: UUID, version: SequenceVersion, to file: SequenceFile,
                                as kind: FileLocator.Relocation) {
        guard let entry = sequence.entry(id) else { return }
        func placed(_ known: SequenceFile) -> SequenceFile {
            var f = known
            f.path = file.path
            f.bookmark = file.bookmark
            f.relativePath = nil
            f.inPackage = nil
            f.origin = nil
            return f
        }
        switch version {
        case .master:
            let old = entry.file.contentID
            if kind == .changed {
                sequence.updateEntry(id) { $0.file = placed($0.file) }
                return
            }
            replaceFile(&sequence, id: id, with: file)
            if kind == .same { sequence.updateEntry(id) { $0.premaster?.carryOver(from: old, to: file.contentID) } }
        case .premaster:
            guard let p = entry.premaster else { return }
            let old = p.file.contentID
            sequence.updateEntry(id) { e in
                switch kind {
                case .changed: e.premaster?.file = placed(p.file)
                case .same:
                    e.premaster?.file = file
                    e.premaster?.carryOver(from: old, to: file.contentID)
                case .other: e.premaster?.file = file
                }
            }
        }
    }
}

extension Project {
    /// The timeline without where its external files are: the same file at another place is not a change.
    public var timelineWithoutPlaces: Project {
        var p = timeline
        for i in p.sources.indices {
            p.sources[i].relativePath = nil
            if case .external = p.sources[i].location { p.sources[i].location = .external(path: "", bookmark: nil) }
        }
        return p
    }

    /// The project as saved next to `folder` (the folder the `.tape` package is in): every external file in that folder
    /// or below has its place from there; every other has none.
    public func withRelativePaths(under folder: URL) -> Project {
        var p = self
        for i in p.sources.indices {
            if case let .external(path, _) = p.sources[i].location {
                p.sources[i].relativePath = FileLocator.relativePath(path, under: folder)
            } else {
                p.sources[i].relativePath = nil
            }
        }
        guard var s = p.sequence else { return p }
        for e in s.entries {
            s.updateEntry(e.id) { e in
                // A file inside the package itself has `inPackage` instead.
                e.file.relativePath = e.file.inPackage == nil ? FileLocator.relativePath(e.file.path, under: folder) : nil
                if let f = e.premaster?.file { e.premaster?.file.relativePath = f.inPackage == nil ? FileLocator.relativePath(f.path, under: folder) : nil }
            }
        }
        p.sequence = s
        return p
    }
}
