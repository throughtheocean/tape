import AppKit
import TapeCore

/// Sequence view: selection and list edits. Rows are the sequence's items (tracks and side breaks), top to bottom.
extension EditorController {
    var sequence: TapeSequence { document.sequence }

    /// Row ids in list order.
    var sequenceRowIDs: [UUID] { sequence.items.map(\.id) }

    /// The selected rows in list order.
    var selectedSequenceRows: [UUID] { sequenceRowIDs.filter { sequenceSelection.contains($0) } }

    /// Up and Down: the row above or below the selection (the first row when nothing is selected).
    /// With `extend`, the selection grows from the last row clicked toward it.
    func selectAdjacentSequenceRow(by delta: Int, extend: Bool = false) {
        let rows = sequenceRowIDs
        guard !rows.isEmpty else { return }
        let indices = rows.indices.filter { sequenceSelection.contains(rows[$0]) }
        let anchor = sequenceAnchor.flatMap { rows.firstIndex(of: $0) }
        let cursor = sequenceCursor.flatMap { rows.firstIndex(of: $0) }
        let from = cursor ?? (delta < 0 ? indices.first : indices.last)
        let target = from.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta < 0 ? rows.count - 1 : 0)
        if extend, let anchor {
            sequenceSelection = Set(rows[min(anchor, target)...max(anchor, target)])
        } else {
            sequenceSelection = [rows[target]]
            sequenceAnchor = rows[target]
        }
        sequenceCursor = rows[target]
    }

    /// A click on a row: alone, with Command added or removed, with Shift the range from the last click.
    func clickSequenceRow(_ id: UUID, command: Bool, shift: Bool) {
        let rows = sequenceRowIDs
        if shift, let anchor = sequenceAnchor.flatMap({ rows.firstIndex(of: $0) }), let i = rows.firstIndex(of: id) {
            sequenceSelection = Set(rows[min(anchor, i)...max(anchor, i)])
        } else if command {
            if sequenceSelection.contains(id) { sequenceSelection.remove(id) } else { sequenceSelection.insert(id) }
            sequenceAnchor = id
        } else {
            sequenceSelection = [id]
            sequenceAnchor = id
        }
        sequenceCursor = id
    }

    func selectAllSequenceRows() { sequenceSelection = Set(sequenceRowIDs) }

    func deselectSequenceRows() {
        sequenceSelection = []
        sequenceAnchor = nil
        sequenceCursor = nil
    }

    /// Option Up and Down: the selected rows one place up or down.
    func moveSelectedSequenceRows(by delta: Int) {
        let ids = sequenceSelection
        guard !ids.isEmpty else { return }
        document.editSequence(delta < 0 ? "Move Up" : "Move Down") { SequenceOperations.move(&$0, ids: ids, by: delta) }
    }

    /// A drag of the selected rows to before row `index`.
    func moveSelectedSequenceRows(to index: Int) {
        let ids = sequenceSelection
        guard !ids.isEmpty else { return }
        document.editSequence(ids.count == 1 ? "Move Track" : "Move Tracks") { SequenceOperations.move(&$0, ids: ids, to: index) }
    }

    func removeSelectedSequenceRows() {
        let ids = sequenceSelection
        guard !ids.isEmpty else { return }
        let rows = sequenceRowIDs
        let next = rows.indices.last { ids.contains(rows[$0]) }.flatMap { i in
            rows[(i + 1)...].first { !ids.contains($0) } ?? rows[..<i].last { !ids.contains($0) }
        }
        document.editSequence(ids.count == 1 ? "Remove Track" : "Remove \(ids.count) Tracks") {
            SequenceOperations.remove(&$0, ids: ids)
        }
        sequenceSelection = next.map { [$0] } ?? []
        sequenceAnchor = next
        sequenceCursor = next
    }

    /// Adds files before row `index`, or after the selection (at the end when nothing is selected), and selects them.
    func addToSequence(_ urls: [URL], at index: Int? = nil) {
        let rows = sequenceRowIDs
        let after = rows.indices.last { sequenceSelection.contains(rows[$0]) }.map { $0 + 1 }
        do {
            let ids = try document.addToSequence(urls, at: index ?? after)
            if !ids.isEmpty {
                sequenceSelection = Set(ids)
                sequenceAnchor = ids.first
                sequenceCursor = ids.last
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The track row playback is in (or in whose gap), nil when stopped outside the sequence.
    var playingSequenceEntry: UUID? {
        sequenceTimeline.slotIndex(at: playhead).map { sequenceTimeline.slots[$0].entryID }
    }

    /// Selected tracks (not side breaks), in list order.
    var selectedSequenceEntries: [SequenceEntry] {
        sequence.entries.filter { sequenceSelection.contains($0.id) }
    }

    /// The one selected track, for the commands that work on one row.
    var singleSelectedEntry: SequenceEntry? {
        let entries = selectedSequenceEntries
        if entries.count == 1 { return entries[0] }
        return sequenceCursor.flatMap { id in entries.first { $0.id == id } }
    }

    /// Clears "File changed" of a track once playback has run past its end.
    func notePlayedThrough(_ position: Int64) {
        let slots = sequenceTimeline.slots
        let now = sequenceTimeline.slotIndex(at: position)
        if let last = lastPlayedSlot, last != now, slots.indices.contains(last), position >= slots[last].end,
           let entry = sequence.entry(slots[last].entryID) {
            document.acknowledgeSequenceFile(entry.id, version: shownVersion(entry))
        }
        lastPlayedSlot = now
    }

    // MARK: Editing

    /// An empty title is the one from the master file, which then follows the file again.
    func renameSequenceEntry(_ id: UUID, to title: String) {
        guard let entry = sequence.entry(id) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? SequenceEntry.title(for: entry.file) : trimmed
        guard entry.title != next else { return }
        document.editSequence("Rename") { $0.updateEntry(id) { $0.title = next } }
    }

    func setSequenceNote(_ id: UUID, to note: String) {
        let line = note.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard sequence.entry(id)?.note != line else { return }
        document.editSequence("Note") { $0.updateEntry(id) { $0.note = line } }
    }

    /// Typed gap, seconds. Nothing below 0 for now.
    func setSequenceGap(_ ids: Set<UUID>, seconds: Double) {
        let value = max(0, (seconds * 10).rounded() / 10)
        document.editSequence("Gap") { s in for id in ids { s.updateEntry(id) { $0.gap = value } } }
    }

    /// B: a side break after the selection, or the selected one removed.
    func toggleSideBreak() {
        let selection = sequenceSelection
        let before = sequence.items.count
        document.editSequence("Side Break") { SequenceOperations.toggleSideBreak(&$0, selection: selection) }
        if sequence.items.count == before { NSSound.beep() }
        sequenceSelection = sequenceSelection.filter { sequence.itemIndex($0) != nil }
    }

    /// F: the default fade on both ends of the selected tracks, keeping their shapes.
    func applyDefaultSequenceFades() {
        let entries = selectedSequenceEntries
        guard !entries.isEmpty else { return }
        let seconds = AppSettings.shared.defaultFadeMs / 1000
        let doc = document
        document.editSequence("Default Fades") { s in
            for e in entries {
                let file = doc.currentFile(e)
                let length = Int64((seconds * file.sampleRate).rounded())
                s.updateEntry(e.id) {
                    $0.setFade(.fadeIn, length: length, file: file)
                    $0.setFade(.fadeOut, length: length, file: file)
                }
            }
        }
    }

    /// Sets both fades of the selected tracks from the fade dialog; lengths are frames at `rate`, converted to each
    /// file's own rate.
    func setSequenceFades(fadeIn: Fade, fadeOut: Fade, rate: Double) {
        let entries = selectedSequenceEntries
        guard !entries.isEmpty else { return }
        let doc = document
        document.editSequence("Fades") { s in
            for e in entries {
                let file = doc.currentFile(e)
                let ratio = file.sampleRate / max(rate, 1)
                s.updateEntry(e.id) { entry in
                    entry.fadeIn.shape = fadeIn.shape
                    entry.fadeIn.blend = fadeIn.blend
                    entry.fadeOut.shape = fadeOut.shape
                    entry.fadeOut.blend = fadeOut.blend
                    entry.fadeIn.length = 0
                    entry.fadeOut.length = 0
                    entry.setFade(.fadeIn, length: Int64((Double(fadeIn.length) * ratio).rounded()), file: file)
                    entry.setFade(.fadeOut, length: Int64((Double(fadeOut.length) * ratio).rounded()), file: file)
                }
            }
        }
    }

    // MARK: Drags (trims, fades, gaps): live while dragging, one undo step at the end

    func beginSequenceDrag() { document.beginGesture() }

    /// Applies `change` to the sequence as it was when the drag began.
    func updateSequenceDrag(_ change: @escaping (inout TapeSequence) -> Void) {
        document.updateGesture { p in
            var s = p.sequence ?? TapeSequence()
            change(&s)
            p.sequence = s
        }
    }

    func endSequenceDrag(_ name: String) { document.endGesture(name) }

    /// The sequence as it was when the running drag began.
    var sequenceAtDragStart: TapeSequence { document.gestureBase?.sequence ?? sequence }

    // MARK: Zoom to start and end

    /// S and E: the selected row's waveform shows the first or last 15 seconds; the same key again shows it whole.
    func toggleSequenceZoom(atEnd: Bool) {
        guard let e = singleSelectedEntry ?? selectedSequenceEntries.first else { return NSSound.beep() }
        let next = SequenceZoom(entryID: e.id, atEnd: atEnd)
        sequenceZoom = sequenceZoom == next ? nil : next
    }

    // MARK: Files

    /// Replace File… and Locate: the entry plays `url` from now on, with its title, trims, fades, gap and note.
    /// Locate puts the file the row knew at `url`, for every row that plays it, and keeps the offset; Replace gives
    /// the row's track another file, and finds a pre-master's offset anew unless it was set by hand.
    func replaceSequenceFile(_ id: UUID, with url: URL, actionName: String = "Replace File", version: SequenceVersion = .master) {
        do {
            let file = try SequenceFile.read(url)
            let locating = actionName == "Locate"
            let name = version == .master ? actionName : locating ? "Locate \(version.title)" : "Replace \(version.title)"
            let kept = version == .master && !locating ? document.project.titlesKept(replacing: id, with: file) : []
            document.apply(name) { p in
                if locating { return p.relocate(row: id, version, to: file, as: .other) }
                switch version {
                case .master:
                    p.replaceMaster(row: id, with: file)
                case .premaster, .clean:
                    // A replaced file then asks for a check of an offset set by hand; one found automatically is
                    // found again.
                    TapeDocument.setVersion(&p, id, version, file)
                }
            }
            document.titleKept = Set(kept)
            document.checkSequenceFiles()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Use File Name as Title: the rows of `ids` whose title is not their master's file name.
    func rowsToRetitle(_ ids: Set<UUID>) -> [UUID] { sequence.rowsToRetitle(ids) }

    /// Each of the rows gets its master's file name as title, so it follows the file again. One undo step.
    func useFileNameAsTitle(_ ids: Set<UUID>) {
        guard !rowsToRetitle(ids).isEmpty else { return }
        document.editSequence("Use File Name as Title") { $0.useFileNameAsTitle(ids) }
    }

    /// Paste Titles: with rows selected, text with one title per line sets them in order, after asking. One undo step.
    /// Nil when there is nothing to paste onto: no rows, or no line.
    func pasteTitles(_ text: String) -> (message: String, info: String)? {
        let titles = TapeSequence.pastedTitles(text)
        let (rows, dropped) = sequence.pasteTitles(titles, onto: sequenceSelection)
        guard !rows.isEmpty else { return nil }
        let message = rows.count == 1 ? "Set 1 title?" : "Set \(rows.count) titles?"
        var info: [String] = []
        if dropped > 0 { info.append("The text has \(titles.count) lines for \(rows.count) rows; the last \(dropped == 1 ? "line is" : "\(dropped) lines are") dropped.") }
        let kept = sequenceSelection.count - rows.count
        if kept > 0 { info.append("\(kept == 1 ? "1 selected row keeps its" : "\(kept) selected rows keep their") title\(kept == 1 ? "" : "s").") }
        info.append("Pasted titles count as entered: Replace File keeps them.")
        return (message, info.joined(separator: " "))
    }

    func applyPastedTitles(_ text: String) {
        let titles = TapeSequence.pastedTitles(text), ids = sequenceSelection
        guard !sequence.pasteTitles(titles, onto: ids).rows.isEmpty else { return }
        document.editSequence("Paste Titles") { $0.setPastedTitles(titles, onto: ids) }
    }

    /// The file as it is now and the state on disk, for the row.
    func fileState(_ entry: SequenceEntry) -> SequenceFileState { document.fileState(entry) ?? .unchanged }

    /// Gains in dB that Match Loudness applies to `version` while listening, by entry id; empty when it is off.
    /// Every version that can be heard counts toward the quietest, so both positions of the switch play every track
    /// at the same loudness and switching compares at equal level. A row without that version gets its master's gain.
    func sequenceListeningGains(_ version: SequenceVersion = .master) -> [UUID: Double] {
        guard matchLoudness else { return [:] }
        let doc = document
        func loudness(_ e: SequenceEntry, _ v: SequenceVersion) -> Double? { doc.sequenceMeasurement(for: e, v)?.integratedLUFS }
        var readings: [(UUID, Double)] = []
        for e in sequence.entries {
            if let l = loudness(e, .master) { readings.append((e.id, l)) }
            for v in SequenceVersion.aligned { if let l = loudness(e, v) { readings.append((UUID(), l)) } }
        }
        guard let quietest = readings.map(\.1).filter(\.isFinite).min() else { return [:] }
        var out: [UUID: Double] = [:]
        for e in sequence.entries {
            if let l = loudness(e, shownVersion(e, version)), l.isFinite { out[e.id] = min(0, quietest - l) }
        }
        return out
    }

    /// The file of the version a row plays now.
    func shownFile(_ e: SequenceEntry) -> SequenceFile {
        let v = shownVersion(e)
        return v == .master ? document.currentFile(e) : document.take(e, v)?.file ?? document.currentFile(e)
    }

    /// The checks on what the switch plays now: format, loudness and peaks of the shown version, and the
    /// pre-masters' coverage whatever the switch says.
    func shownSequenceIssues(sides: Bool = false) -> [SequenceIssue] {
        let d = document
        return SequenceChecks.run(sequence, timeline: sides ? sequenceTimeline : nil, file: { shownFile($0) },
                                  measurement: { d.sequenceMeasurement(for: $0, shownVersion($0)) },
                                  missing: d.isMissing,
                                  changed: { d.isChanged($0) || (shownVersion($0) != .master && d.isChanged($0, shownVersion($0))) },
                                  coverage: { e in SequenceVersion.aligned.flatMap { d.take(e, $0)?.coverageWarnings ?? [] } })
    }

    /// The gains of what the switch plays now.
    func shownListeningGains() -> [UUID: Double] { sequenceListeningGains(sequenceVersion) }

    // MARK: Pre-masters

    /// A file dropped onto a row, or chosen: it becomes the row's pre-master (or clean version) and is aligned in the
    /// background.
    func setPremaster(_ id: UUID, url: URL, version: SequenceVersion = .premaster) {
        do {
            try document.setPremaster(id, url: url, version: version)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeSelectedPremasters(_ version: SequenceVersion = .premaster) {
        let ids = Set(selectedSequenceEntries.filter { $0.source(version) != nil }.map(\.id))
        guard !ids.isEmpty else { return NSSound.beep() }
        document.removePremasters(ids, version)
    }

    /// The playhead `differencePreRoll` seconds before the first part where the row's master and pre-master (or
    /// `version`) differ, inside the row, so play and the switch compare them there.
    func goToDifference(_ id: UUID, _ version: SequenceVersion = .premaster) { goToDifference(id, versions: [version]) }

    /// Go To, or a click on a span's bar: the playhead a few seconds before span `span`, and the difference view open
    /// under the row. The same again closes the view.
    func goToDifference(_ id: UUID, versions: [SequenceVersion], span: Int = 0) {
        guard let v = versions.first, let e = sequence.entry(id), case let .differs(d)? = document.premasterDifference(e, v),
              d.spans.indices.contains(span), let slot = sequenceTimeline.slot(id) else { return NSSound.beep() }
        let panel = DifferencePanel(entryID: id, versions: versions, span: span)
        if differencePanel == panel {
            differencePanel = nil
            return
        }
        let rate = sequenceTimeline.rate
        let within = Int64(((d.spans[span].start - Self.differencePreRoll) * rate).rounded()) - slot.sourceIn
        locate(slot.position + min(max(within, 0), max(slot.length - 1, 0)))
        sequenceSelection = [id]
        differencePanel = panel
        for v in versions { _ = document.explanation(e, v, span: span) }
    }

    static let differencePreRoll = 3.0

    /// V: back to the position the switch was in before (Master and Pre-master until another has been chosen).
    func toggleSequenceVersion() {
        sequenceVersion = previousSequenceVersion == sequenceVersion ? (sequenceVersion == .master ? .premaster : .master)
            : previousSequenceVersion
    }
}
