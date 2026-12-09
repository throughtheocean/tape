import Foundation

/// Add Pre-masters: which file belongs to which row. Names first, then sound; never a silent pick between two.
///
/// A name is read as title, revision, and what follows: in "First Patch 09 Rev Sep26 Master" the title is "First
/// Patch", the revision 09 (the last plain number before the version word, not the first word, which is a track
/// number), and "Rev Sep26 Master" is ignored. The version words are master, premaster, pre-master, pre master,
/// pre_master, mst and clean, as whole words in any case; whatever follows them is ignored too. A name without a
/// version word is read whole the same way.
///
/// Add Versions… offers a file with "clean" in its name (a whole word) for the clean slot, every other for the
/// pre-master slot.
public enum PremasterPairing {
    static let versionWords = ["pre-master", "pre_master", "pre master", "premaster", "master", "mst", "clean"]

    /// The slot a file is offered for, by its name.
    public static func slot(_ fileName: String) -> SequenceVersion {
        let words = ((fileName as NSString).deletingPathExtension).lowercased().split { !$0.isLetter }
        return words.contains("clean") ? .clean : .premaster
    }

    /// Audio file extensions a folder is searched for.
    public static let audioExtensions: Set<String> = ["wav", "wave", "aif", "aiff", "aifc", "flac", "caf", "m4a", "mp3"]

    /// One way to read a file name: the title (lowercased letters and digits only) and the revision, if any.
    public struct Name: Hashable, Sendable {
        public var title: String
        public var revision: String?
    }

    /// Every reading of a name: cut before each version word, and whole. Several, because a title may itself hold
    /// such a word ("Master of Puppets premaster").
    public static func names(_ fileName: String) -> Set<Name> {
        let base = ((fileName as NSString).deletingPathExtension).lowercased()
        var prefixes = [base]
        let chars = Array(base)
        for word in versionWords {
            let w = Array(word)
            var i = 0
            while i + w.count <= chars.count {
                if Array(chars[i..<(i + w.count)]) == w,
                   i == 0 || !chars[i - 1].isLetter,
                   i + w.count == chars.count || !chars[i + w.count].isLetter {
                    prefixes.append(String(chars[..<i]))
                }
                i += 1
            }
        }
        var out: Set<Name> = []
        for p in prefixes {
            let words = p.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            guard !words.isEmpty else { continue }
            if let r = words.indices.dropFirst().last(where: { words[$0].allSatisfy(\.isNumber) }) {
                out.insert(Name(title: words[..<r].joined(), revision: Int(words[r]).map(String.init) ?? words[r]))
            } else {
                out.insert(Name(title: words.joined(), revision: nil))
            }
        }
        return out
    }

    /// How a file's name relates to a master's.
    public enum NameMatch: Equatable, Sendable {
        /// The same title and revision (or neither has one).
        case same
        /// The same title; only one of them names a revision.
        case unknownRevision
        /// The same title, another revision: the file's, then the master's, as written.
        case differentRevision(file: String, master: String)

        var rank: Int {
            switch self {
            case .same: return 0
            case .unknownRevision: return 1
            case .differentRevision: return 2
            }
        }
    }

    /// The files whose title matches the master's, on the longest shared title, with how their revisions relate.
    public static func nameMatches(master: String, files: [URL]) -> [URL: NameMatch] {
        let mine = names(master)
        var best: [URL: (length: Int, match: NameMatch)] = [:]
        for url in files {
            for f in names(url.lastPathComponent) {
                for m in mine where m.title == f.title && !m.title.isEmpty {
                    let match: NameMatch
                    switch (f.revision, m.revision) {
                    case let (a?, b?) where a != b: match = .differentRevision(file: raw(url.lastPathComponent, a), master: raw(master, b))
                    case (nil, nil), (_?, _?): match = .same
                    default: match = .unknownRevision
                    }
                    let length = m.title.count
                    if let b = best[url], b.length > length || (b.length == length && b.match.rank <= match.rank) { continue }
                    best[url] = (length, match)
                }
            }
        }
        guard let longest = best.values.map(\.length).max() else { return [:] }
        return best.filter { $0.value.length == longest }.mapValues(\.match)
    }

    /// The revision as written in the name ("08", not "8").
    static func raw(_ fileName: String, _ revision: String) -> String {
        let words = ((fileName as NSString).deletingPathExtension).split { !$0.isLetter && !$0.isNumber }
        return words.last { $0.allSatisfy(\.isNumber) && Int($0).map(String.init) == revision }.map(String.init) ?? revision
    }

    /// One file offered for a master: how its name relates, and how it sounds against it.
    public struct Candidate: Equatable, Sendable {
        public var url: URL
        public var name: NameMatch?
        /// The match score; nil until scored.
        public var score: Double?
        public var isClear: Bool { (score ?? 0) >= PremasterAlignment.clearConfidence }

        public init(url: URL, name: NameMatch?, score: Double?) {
            self.url = url
            self.name = name
            self.score = score
        }
    }

    public enum How: Equatable, Sendable {
        case name
        case differentRevision(file: String, master: String)
        case sound
        /// More than one file is clear by sound: nothing is picked unless exactly one of them also matches by name and
        /// revision, and the row says so either way.
        case candidates(Int)
        case none
    }

    public struct Proposal: Equatable, Sendable {
        public var choice: URL?
        public var how: How
        /// Every file worth showing for this master, the likeliest first.
        public var candidates: [Candidate]
    }

    /// Proposes a file per master from names and scores (`scores[master][file]`, absent where not scored).
    ///
    /// - A file whose name matches another master by title and revision belongs there and is not offered here by sound.
    /// - Two or more clear files: `.candidates(n)`; the one also matching by name and revision is chosen, else none.
    /// - One clear file: chosen, by name, as a different revision, or by sound.
    /// - None clear: the best name match is still chosen (it shows as not aligned), a different revision marked so.
    /// - Each file is chosen for one master at most, the clearer pair first.
    public static func propose(masters: [(id: UUID, fileName: String)], files: [URL],
                               scores: [UUID: [URL: Double]]) -> [UUID: Proposal] {
        let names = Dictionary(masters.map { ($0.id, nameMatches(master: $0.fileName, files: files)) }, uniquingKeysWith: { a, _ in a })
        var claimed: [URL: Set<UUID>] = [:]
        for (id, matches) in names { for (url, m) in matches where m == .same { claimed[url, default: []].insert(id) } }
        var out: [UUID: Proposal] = [:]
        for m in masters {
            let byName = names[m.id] ?? [:]
            var list: [Candidate] = []
            for url in files {
                let name = byName[url]
                let score = scores[m.id]?[url]
                let othersByName = (claimed[url] ?? []).subtracting([m.id])
                let clear = (score ?? 0) >= PremasterAlignment.clearConfidence
                guard name != nil || (clear && othersByName.isEmpty) else { continue }
                list.append(Candidate(url: url, name: name, score: score))
            }
            list.sort { a, b in
                if a.isClear != b.isClear { return a.isClear }
                if (a.name?.rank ?? 9) != (b.name?.rank ?? 9) { return (a.name?.rank ?? 9) < (b.name?.rank ?? 9) }
                return (a.score ?? 0) > (b.score ?? 0)
            }
            let clear = list.filter(\.isClear)
            var p = Proposal(choice: nil, how: .none, candidates: list)
            if clear.count > 1 {
                let named = clear.filter { $0.name == .same }
                p.choice = named.count == 1 ? named[0].url : nil
                p.how = .candidates(clear.count)
            } else if let c = clear.first ?? best(byName: list) {
                p.choice = c.url
                switch c.name {
                case .same?, .unknownRevision?: p.how = .name
                case let .differentRevision(file, master)?: p.how = .differentRevision(file: file, master: master)
                case nil: p.how = .sound
                }
            }
            out[m.id] = p
        }
        // One file, one master: where two chose the same, the clearer keeps it, the other is left to choose.
        let chosen = out.compactMap { id, p in p.choice.map { (id, $0, scores[id]?[$0] ?? 0) } }
        for (url, group) in Dictionary(grouping: chosen, by: { $0.1 }) where group.count > 1 {
            let keep = group.max { $0.2 < $1.2 }!.0
            for g in group where g.0 != keep {
                let left = out[g.0]?.candidates.filter { $0.isClear && $0.url != url }.count ?? 0
                out[g.0]?.choice = nil
                out[g.0]?.how = left > 0 ? .candidates(left) : .none
            }
        }
        return out
    }

    /// The single best name match when none is clear; nil when the best rank is shared.
    static func best(byName list: [Candidate]) -> Candidate? {
        let named = list.filter { $0.name != nil }
        guard let top = named.map({ $0.name!.rank }).min() else { return nil }
        let at = named.filter { $0.name!.rank == top }
        return at.count == 1 ? at[0] : nil
    }

    /// The audio files of `urls`: files as given, folders searched one level deep, sorted by name.
    public static func audioFiles(_ urls: [URL]) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var dir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &dir) else { continue }
            if dir.boolValue {
                let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                out += items.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            } else if audioExtensions.contains(url.pathExtension.lowercased()) {
                out.append(url)
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.standardizedFileURL.path).inserted }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
