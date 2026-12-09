import Foundation
import TapeCore

/// Files of the project that are not where they were, and linking them where they are now. The same file at another
/// place is not a change: offsets, confirmations, trims, fades, gaps and titles stay. Nothing is written to the files.
extension TapeDocument {
    enum FileSlot: Hashable {
        case source(UUID)
        case master(UUID)
        case premaster(UUID)
        case clean(UUID)

        /// The slot of `version` of row `id`.
        static func of(_ id: UUID, _ version: SequenceVersion) -> FileSlot {
            switch version {
            case .master: return .master(id)
            case .premaster: return .premaster(id)
            case .clean: return .clean(id)
            }
        }
    }

    struct MissingFile {
        var slot: FileSlot
        var wanted: FileLocator.Wanted
    }

    /// What a search or Locate found, for the report.
    struct LocateReport: Equatable {
        /// Missing files counted by the place they were: one file used twice counts once.
        var total = 0
        var found = 0
        var notFound: [String] = []
        var otherSize: [String] = []
        var ambiguous: [String] = []
        /// Found with the same name and size but another date: linked as changed files.
        var otherDate: [String] = []

        var title: String { "Found \(found) of \(total)." }

        var details: String {
            var parts: [String] = []
            if !otherDate.isEmpty {
                parts.append(otherDate.count == 1 ? "1 file has another date and is checked again: \(otherDate[0])."
                             : "\(otherDate.count) files have another date and are checked again: " + otherDate.joined(separator: ", ") + ".")
            }
            if !notFound.isEmpty { parts.append("Not found: " + notFound.joined(separator: ", ") + ".") }
            if !otherSize.isEmpty {
                parts.append("Left alone, a file of that name has another size: " + otherSize.joined(separator: ", ") + ".")
            }
            if !ambiguous.isEmpty {
                parts.append("Left alone, more than one file fits: " + ambiguous.joined(separator: ", ") + ".")
            }
            if !otherSize.isEmpty || !ambiguous.isEmpty { parts.append("Locate those by hand where they show as missing.") }
            return parts.joined(separator: "\n\n")
        }
    }

    /// A timeline source whose file is not there: neither at its path nor where its bookmark leads.
    func isSourceMissing(_ s: SourceRef) -> Bool {
        guard case let .external(path, _) = s.location else { return false }
        if FileManager.default.fileExists(atPath: path) { return false }
        return !FileManager.default.fileExists(atPath: package.resolve(s).path)
    }

    /// Timeline sources not there, then masters, pre-masters and clean versions the last check of the sequence found
    /// missing.
    var missingFiles: [MissingFile] {
        var out: [MissingFile] = []
        for s in project.sources where isSourceMissing(s) {
            guard case let .external(path, _) = s.location else { continue }
            out.append(MissingFile(slot: .source(s.id), wanted: .init(path: path, identity: .audio(frames: s.frameCount,
                                                                                                   sampleRate: s.sampleRate,
                                                                                                   channels: s.channelCount))))
        }
        for e in sequence.entries {
            if isMissing(e) { out.append(MissingFile(slot: .master(e.id), wanted: .init(path: e.file.path, identity: .file(size: e.file.size, modified: e.file.modified)))) }
            for v in SequenceVersion.aligned {
                guard isMissing(e, v), let p = e.source(v) else { continue }
                out.append(MissingFile(slot: .of(e.id, v), wanted: .init(path: p.file.path, identity: .file(size: p.file.size, modified: p.file.modified))))
            }
        }
        return out
    }

    /// How many files are missing; one file used twice counts once.
    var missingFileCount: Int { Set(missingFiles.map(\.wanted.path)).count }

    /// Looks for every missing file in `folder` and its subfolders. Runs off the main thread; nil when `progress`
    /// says stop.
    nonisolated static func search(_ missing: [MissingFile], in folder: URL,
                                   progress: (Int) -> Bool = { _ in true }) -> [String: FileLocator.Outcome]? {
        var unique: [FileLocator.Wanted] = []
        for m in missing where !unique.contains(where: { $0.path == m.wanted.path }) { unique.append(m.wanted) }
        guard let outcomes = FileLocator.search(unique, in: folder, progress: progress) else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(unique.map(\.path), outcomes))
    }

    /// Links every file found and reports on all of them, as one undo step `actionName`. `byHand` is a file chosen
    /// by hand for the place `byHand.path` (as today's Locate: another file is taken, and then checked as a change).
    /// A sequence file of the same name, size and date carries everything over; another date is linked as a changed
    /// file (`FileLocator.Relocation`).
    @discardableResult
    func relink(_ missing: [MissingFile], outcomes: [String: FileLocator.Outcome], byHand: (path: String, url: URL)? = nil,
                actionName: String) -> LocateReport {
        var report = LocateReport()
        var links: [FileSlot: URL] = [:]
        var seen = Set<String>()
        for m in missing {
            let path = m.wanted.path
            let first = seen.insert(path).inserted
            if first { report.total += 1 }
            if let byHand, byHand.path == path {
                links[m.slot] = byHand.url
                if first {
                    report.found += 1
                    let sameName = byHand.url.lastPathComponent.lowercased() == m.wanted.name.lowercased()
                    if sameName, m.wanted.identity.matches(byHand.url), !m.wanted.identity.sameDate(byHand.url) {
                        report.otherDate.append(m.wanted.name)
                    }
                }
                continue
            }
            switch outcomes[path] ?? .notFound {
            case let .found(url):
                links[m.slot] = url
                if first {
                    report.found += 1
                    if !m.wanted.identity.sameDate(url) { report.otherDate.append(m.wanted.name) }
                }
            case .otherSize: if first { report.otherSize.append(m.wanted.name) }
            case .ambiguous: if first { report.ambiguous.append(m.wanted.name) }
            case .notFound: if first { report.notFound.append(m.wanted.name) }
            }
        }
        guard !links.isEmpty else { return report }
        var files: [FileSlot: SequenceFile] = [:]
        for (slot, url) in links {
            if case .source = slot { continue }
            files[slot] = try? SequenceFile.read(url)
        }
        apply(actionName) { p in
            for (slot, url) in links {
                switch slot {
                case let .source(id):
                    guard let i = p.sources.firstIndex(where: { $0.id == id }) else { continue }
                    p.sources[i].location = .external(path: url.path, bookmark: TapePackage.bookmark(for: url))
                case let .master(id), let .premaster(id), let .clean(id):
                    guard let f = files[slot], let entry = p.sequence?.entry(id) else { continue }
                    let version: SequenceVersion = slot == .master(id) ? .master : slot == .premaster(id) ? .premaster : .clean
                    guard let was = version == .master ? entry.file : entry.source(version)?.file else { continue }
                    p.relocate(row: id, version, to: f, as: .of(url, for: was))
                }
            }
        }
        return report
    }

    struct NotTheSameSource: LocalizedError {
        var name: String
        var errorDescription: String? { "\"\(name)\" is not the file this region plays." }
        var recoverySuggestion: String? { "It has another length, sample rate or channel count. Choose the file the region was made from." }
    }

    /// One missing file located by hand at `url`; the others are looked for next to it and in the old folders under
    /// its new place. One undo step. Nil when `slot` is not missing. A timeline source must be the same audio.
    @discardableResult
    func locateByHand(_ slot: FileSlot, at url: URL, actionName: String = "Locate") throws -> LocateReport? {
        let missing = missingFiles
        guard let mine = missing.first(where: { $0.slot == slot }) else { return nil }
        if case .source = slot, !mine.wanted.identity.matches(url) { throw NotTheSameSource(name: url.lastPathComponent) }
        var outcomes: [String: FileLocator.Outcome] = [:]
        for m in missing where m.wanted.path != mine.wanted.path && outcomes[m.wanted.path] == nil {
            outcomes[m.wanted.path] = FileLocator.follow(m.wanted, located: mine.wanted.path, at: url)
        }
        return relink(missing, outcomes: outcomes, byHand: (mine.wanted.path, url), actionName: actionName)
    }
}
