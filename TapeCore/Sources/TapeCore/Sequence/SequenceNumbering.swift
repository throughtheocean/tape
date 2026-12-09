import Foundation

/// The tracks between two side breaks.
public struct SequenceSide: Equatable, Sendable {
    /// A, B, C ...
    public var letter: String
    public var entryIDs: [UUID]
    /// The side break the side starts after; nil for the first side.
    public var breakID: UUID?
}

extension TapeSequence {
    /// The tracks grouped at the side breaks, lettered from A. A break with no track on one side of it makes no side.
    /// Without breaks, one side holds every track.
    public var sides: [SequenceSide] {
        var groups: [(ids: [UUID], breakID: UUID?)] = [([], nil)]
        for item in items {
            switch item {
            case let .track(e): groups[groups.count - 1].ids.append(e.id)
            case let .sideBreak(id):
                if groups[groups.count - 1].ids.isEmpty {
                    if groups.count > 1 { groups[groups.count - 1].breakID = id }
                } else {
                    groups.append(([], id))
                }
            }
        }
        return groups.filter { !$0.ids.isEmpty }.enumerated().map {
            SequenceSide(letter: Self.sideLetter($0), entryIDs: $1.ids, breakID: $0 == 0 ? nil : $1.breakID)
        }
    }

    /// Whether the tracks fall into more than one side.
    public var isSided: Bool { sides.count > 1 }

    /// A to Z, then AA, AB ...
    public static func sideLetter(_ index: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var n = index, s = ""
        repeat {
            s = String(letters[n % 26]) + s
            n = n / 26 - 1
        } while n >= 0
        return s
    }

    /// Each track's number: A1, A2, B1 by side, or 01, 02, 03 plain (three digits from 100 tracks on).
    /// `bySide` without side breaks numbers plain.
    public func numbers(bySide: Bool) -> [UUID: String] {
        var out: [UUID: String] = [:]
        let sides = self.sides
        if bySide, sides.count > 1 {
            for side in sides {
                for (i, id) in side.entryIDs.enumerated() { out[id] = "\(side.letter)\(i + 1)" }
            }
        } else {
            let all = entries
            let width = all.count >= 100 ? 3 : 2
            for (i, e) in all.enumerated() { out[e.id] = String(format: "%0\(width)d", i + 1) }
        }
        return out
    }

    /// The side letter of each track.
    public var sideLetters: [UUID: String] {
        var out: [UUID: String] = [:]
        for side in sides { for id in side.entryIDs { out[id] = side.letter } }
        return out
    }
}

/// File names of pre-master files: a pattern with `{nr}`, `{artist}`, `{album}`, `{title}`, `{side}` and `{version}`
/// (`premaster` or `clean`).
public enum PremasterNaming {
    public static let trackPattern = "{nr}-{artist}-{title}-{version}"
    public static let sidePattern = "{artist}-{album}-side-{side}-{version}"
    /// The defaults before `{version}`; a remembered one is read as today's default.
    public static let oldTrackPattern = "{nr}-{artist}-{title}-premaster"
    public static let oldSidePattern = "{artist}-{album}-side-{side}-premaster"
    /// The token names a pattern may hold, without braces.
    public static let tokens: Set<String> = ["nr", "artist", "album", "title", "side", "version"]

    /// What `{version}` stands for: `premaster` for the pre-master files (and for an export of masters, whose names
    /// stay as they were), `clean` for the clean ones, `reference-master` for a master written as reference.
    public static func token(_ version: SequenceVersion, reference: Bool = false) -> String {
        reference ? "reference-master" : version == .clean ? "clean" : "premaster"
    }

    /// The name of one file of `version` (or a reference master): a pattern without `{version}` gets "-clean" or
    /// "-reference-master" appended for those files, so no two files share a name.
    public static func name(_ pattern: String, version: SequenceVersion, reference: Bool = false, nr: String = "", artist: String = "",
                            album: String = "", title: String = "", side: String = "") -> String {
        let token = token(version, reference: reference)
        let p = token != "premaster" && !pattern.contains("{version}") ? pattern + "-" + token : pattern
        return name(p, nr: nr, artist: artist, album: album, title: title, side: side, versionToken: token)
    }

    /// The pattern filled in and made safe as a file name, without extension. An empty token takes one separator
    /// next to it along, so "{nr}-{artist}-{title}" without an artist gives "01-Title", not "01--Title".
    public static func name(_ pattern: String, nr: String = "", artist: String = "", album: String = "", title: String = "",
                            side: String = "", versionToken: String = "premaster") -> String {
        let values = ["nr": nr, "artist": artist, "album": album, "title": title, "side": side, "version": versionToken]
        let separators: Set<Character> = ["-", "_", " ", "."]
        var parts: [(text: String, token: Bool)] = []
        var rest = Substring(pattern)
        while let open = rest.firstIndex(of: "{") {
            guard let close = rest[open...].firstIndex(of: "}"), let value = values[String(rest[rest.index(after: open)..<close])] else {
                parts.append((String(rest[...open]), false))
                rest = rest[rest.index(after: open)...]
                continue
            }
            parts.append((String(rest[..<open]), false))
            parts.append((value, true))
            rest = rest[rest.index(after: close)...]
        }
        parts.append((String(rest), false))
        for i in parts.indices where parts[i].token && parts[i].text.isEmpty {
            if i + 1 < parts.count, let c = parts[i + 1].text.first, separators.contains(c) {
                parts[i + 1].text.removeFirst()
            } else if i > 0, let c = parts[i - 1].text.last, separators.contains(c) {
                parts[i - 1].text.removeLast()
            }
        }
        var out = parts.map(\.text).joined()
        while let c = out.first, separators.contains(c), c != "." { out.removeFirst() }
        while let c = out.last, separators.contains(c) { out.removeLast() }
        return sanitize(out)
    }

    /// Characters that do not belong in a file name become "-": path separators, the ones Windows refuses, control
    /// characters. Leading dots (hidden files) and surrounding spaces go.
    public static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var out = String(String.UnicodeScalarView(s.unicodeScalars.map { bad.contains($0) ? "-" : $0 }))
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        return out.isEmpty ? "untitled" : out
    }
}
