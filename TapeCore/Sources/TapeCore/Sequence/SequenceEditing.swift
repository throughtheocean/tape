import Foundation

extension TapeSequence {
    /// Changes the entry `id` in place; nothing happens when there is none.
    public mutating func updateEntry(_ id: UUID, _ change: (inout SequenceEntry) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }), case var .track(e) = items[i] else { return }
        change(&e)
        items[i] = .track(e)
    }

    /// Use File Name as Title: the rows of `ids` whose title is not their master's file name.
    public func rowsToRetitle(_ ids: Set<UUID>) -> [UUID] {
        entries.filter { ids.contains($0.id) && $0.title != SequenceEntry.title(for: $0.file) }.map(\.id)
    }

    /// Each row of `ids` gets its master's file name as title, so it follows the file again.
    public mutating func useFileNameAsTitle(_ ids: Set<UUID>) {
        for id in rowsToRetitle(ids) { updateEntry(id) { $0.title = SequenceEntry.title(for: $0.file) } }
    }

    /// Paste Titles: one title per line, ends trimmed, empty lines skipped.
    public static func pastedTitles(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// What pasting `titles` onto the rows of `ids` does: the rows in list order that get one, and how many lines are
    /// left over. Rows past the last line keep their titles.
    public func pasteTitles(_ titles: [String], onto ids: Set<UUID>) -> (rows: [UUID], dropped: Int) {
        let rows = entries.map(\.id).filter { ids.contains($0) }
        return (Array(rows.prefix(titles.count)), max(titles.count - rows.count, 0))
    }

    /// Sets the titles, one per row in list order. A pasted title counts as entered, as a typed one does.
    public mutating func setPastedTitles(_ titles: [String], onto ids: Set<UUID>) {
        for (id, title) in zip(pasteTitles(titles, onto: ids).rows, titles) { updateEntry(id) { $0.title = title } }
    }
}

extension SequenceEntry {
    /// The shortest a trim leaves a track, in seconds.
    public static let minimumSeconds = 0.1

    private func minimumFrames(_ file: SequenceFile) -> Int64 { Int64(Self.minimumSeconds * file.sampleRate) }

    /// Trims the start to `frame` of `file` (the file as it is now), keeping the minimum length and the fades inside.
    public mutating func setTrimStart(_ frame: Int64, file: SequenceFile) {
        let end = playedRange(frameCount: file.frameCount).end
        trimStart = min(max(frame, 0), max(0, end - minimumFrames(file)))
        clampFades(file: file)
    }

    /// Trims the end to `frame`; at or past the file's end the trim goes and the end follows the file again.
    public mutating func setTrimEnd(_ frame: Int64, file: SequenceFile) {
        let start = min(max(trimStart, 0), file.frameCount)
        let end = max(frame, start + minimumFrames(file))
        trimEnd = end >= file.frameCount ? nil : end
        clampFades(file: file)
    }

    /// Sets a fade's length, at most what the other fade leaves of the played part.
    public mutating func setFade(_ end: EditOperations.FadeEnd, length: Int64, file: SequenceFile) {
        let played = playedRange(frameCount: file.frameCount).length
        switch end {
        case .fadeIn: fadeIn.length = min(max(length, 0), max(0, played - fadeOut.length))
        case .fadeOut: fadeOut.length = min(max(length, 0), max(0, played - fadeIn.length))
        }
    }

    /// Shortens the fades when a trim leaves less than they need, fade out first.
    public mutating func clampFades(file: SequenceFile) {
        let played = playedRange(frameCount: file.frameCount).length
        fadeIn.length = min(max(fadeIn.length, 0), played)
        fadeOut.length = min(max(fadeOut.length, 0), played - fadeIn.length)
    }

    /// Whether a set end trim lies past the end of `file`, as after a shorter bounce over the old one.
    public func endTrimPastEnd(of file: SequenceFile) -> Bool {
        guard let trimEnd else { return false }
        return trimEnd > file.frameCount
    }

    /// Whether the start trim lies past the end of `file`.
    public func startTrimPastEnd(of file: SequenceFile) -> Bool { trimStart >= file.frameCount && file.frameCount > 0 }
}

extension SequenceOperations {
    /// The side break command at the selection: removes selected breaks, else the break right after the last
    /// selected track, else puts one there. Returns the id of a break it added.
    @discardableResult
    public static func toggleSideBreak(_ sequence: inout TapeSequence, selection: Set<UUID>) -> UUID? {
        let items = sequence.items
        let selectedBreaks = items.filter { selection.contains($0.id) && $0.entry == nil }.map(\.id)
        if !selectedBreaks.isEmpty {
            sequence.items.removeAll { selectedBreaks.contains($0.id) }
            return nil
        }
        guard let last = items.indices.last(where: { selection.contains(items[$0].id) && items[$0].entry != nil }),
              last + 1 < items.count else { return nil }
        if items[last + 1].entry == nil {
            sequence.items.remove(at: last + 1)
            return nil
        }
        let id = UUID()
        sequence.items.insert(.sideBreak(id: id), at: last + 1)
        return id
    }

    /// Points the entry at another file and keeps its trims, fades, gap and note, and a title entered by hand; a title
    /// from the file becomes the new file's. Trims and fades keep their time when the new file has another rate. Only for a sequence outside a project: a project's rows change
    /// files through `Project.replaceMaster`.
    static func replaceFile(_ sequence: inout TapeSequence, id: UUID, with file: SequenceFile) {
        sequence.updateEntry(id) { e in
            let ratio = file.sampleRate / max(e.file.sampleRate, 1)
            func scaled(_ f: Int64) -> Int64 { ratio == 1 ? f : Int64((Double(f) * ratio).rounded()) }
            e.trimStart = scaled(e.trimStart)
            e.trimEnd = e.trimEnd.map(scaled)
            e.fadeIn.length = scaled(e.fadeIn.length)
            e.fadeOut.length = scaled(e.fadeOut.length)
            e.title = e.title(replacing: e.file, with: file)
            e.file = file
        }
    }
}

/// A side as the list's header shows it: its letter, tracks and length.
public struct SideSummary: Equatable, Sendable {
    public var letter: String
    /// The break the side starts after; nil for the first side.
    public var breakID: UUID?
    public var entryIDs: [UUID]
    /// From the start of its first track to the end of its last, the gaps inside included, playback frames.
    public var length: Int64
}

extension SequenceTimeline {
    /// Each side with its length. Without side breaks there is one side holding everything.
    public func sides(_ sequence: TapeSequence) -> [SideSummary] {
        sequence.sides.map { side in
            let slots = side.entryIDs.compactMap { slot($0) }
            let length = (slots.last?.end ?? 0) - (slots.first?.position ?? 0)
            return SideSummary(letter: side.letter, breakID: side.breakID, entryIDs: side.entryIDs, length: max(0, length))
        }
    }

    /// Where each track starts within its side, playback frames.
    public func startsWithinSides(_ sequence: TapeSequence) -> [UUID: Int64] {
        var out: [UUID: Int64] = [:]
        for side in sequence.sides {
            guard let first = side.entryIDs.first.flatMap({ slot($0) }) else { continue }
            for id in side.entryIDs { if let s = slot(id) { out[id] = s.position - first.position } }
        }
        return out
    }
}

/// How a sequence entry's file is on disk compared with what the entry knows.
public enum SequenceFileState: Equatable, Sendable {
    /// As the entry knows it.
    case unchanged
    /// Another size or date: a new bounce. Carries the file as it is now.
    case changed(SequenceFile)
    /// The same file under another path (found by its bookmark). Carries it with the new path.
    case moved(SequenceFile)
    /// Not found, or not readable as audio.
    case missing

    /// Looks at `file` on disk: found by its bookmark first, then its path.
    public static func check(_ file: SequenceFile) -> SequenceFileState {
        let url = file.resolvedURL()
        guard FileManager.default.fileExists(atPath: url.path), let stamp = try? FileStamp(url: url) else { return .missing }
        let samePlace = url.resolvingSymlinksInPath().path == URL(fileURLWithPath: file.path).resolvingSymlinksInPath().path
        if stamp.matches(file.stamp), samePlace { return .unchanged }
        guard let now = try? SequenceFile.read(url, bookmark: file.bookmark) else { return .missing }
        if stamp.matches(file.stamp) {
            var moved = now
            moved.path = url.path
            return .moved(moved)
        }
        var changed = now
        if samePlace { changed.path = file.path }
        return .changed(changed)
    }
}
