import AppKit
import SwiftUI
import TapeCore

/// Add Versions…: the offered files sorted into slots (a name with “clean” in it is a clean version, the rest
/// pre-masters), paired with the tracks per slot by name and revision, then by sound; every pair aligned to show its
/// offset, score and where it differs from the master. A clean is matched against the master and the row's pre-master
/// (the one chosen here, or the one it has) and keeps the stronger match. Nothing changes until Add.
@MainActor
final class PairingSession: ObservableObject {
    /// A file aligned with a master: the full match and where the music differs at that offset. For a clean, what it
    /// was matched against.
    struct Found: Equatable {
        var match: PremasterAlignment.Match
        var difference: PremasterAlignment.Difference
        var clean: PremasterAlignment.CleanMatch?
        var differs: [ClosedRange<Double>] { difference.ranges }
    }

    enum Result: Equatable {
        case aligning
        case found(Found)
        case failed(String)
    }

    /// One slot of a row: the file chosen for it and how it was found.
    struct Slot {
        let had: Bool
        var choice: URL?
        var how: PremasterPairing.How
        var candidates: [PremasterPairing.Candidate]
        /// Chosen in the popup rather than proposed.
        var byHand = false
    }

    struct Row: Identifiable {
        let id: UUID
        let title: String
        let masterName: String
        let masterDate: Date
        var slots: [SequenceVersion: Slot]
    }

    let editor: EditorController
    let files: [URL]
    let fileDates: [URL: Date]
    /// The offered files by slot, and the slots that have any (one column each).
    let slotFiles: [SequenceVersion: [URL]]
    let versions: [SequenceVersion]
    @Published var rows: [Row]
    @Published private(set) var results: [UUID: [URL: Result]] = [:]
    /// Still reading, scoring or aligning.
    @Published private(set) var searching = false
    /// Every master's score against every file, once scored.
    private(set) var scores: [UUID: [URL: Double]] = [:]

    private var envelopes: [URL: PremasterAlignment.Envelope] = [:]
    private var masterURLs: [UUID: URL] = [:]
    /// For a clean's result: the pre-master it was matched against (nil: none), so a new pre-master choice redoes it.
    private var cleanBasis: [UUID: [URL: URL?]] = [:]
    private var work: Task<Void, Never>?

    init(editor: EditorController, files: [URL]) {
        self.editor = editor
        self.files = files
        var dates: [URL: Date] = [:]
        for url in files {
            dates[url] = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        }
        fileDates = dates
        let bySlot = Dictionary(grouping: files) { PremasterPairing.slot($0.lastPathComponent) }
        slotFiles = bySlot
        let offered = SequenceVersion.aligned.filter { bySlot[$0]?.isEmpty == false }
        let versions: [SequenceVersion] = offered.isEmpty ? [.premaster] : offered
        self.versions = versions
        let doc = editor.document
        let entries = editor.sequence.entries.filter { !doc.isMissing($0) }
        let masters = entries.map { ($0.id, doc.currentFile($0).fileName) }
        let proposals = Dictionary(uniqueKeysWithValues: versions.map {
            ($0, PremasterPairing.propose(masters: masters, files: bySlot[$0] ?? [], scores: [:]))
        })
        rows = entries.map { e in
            let file = doc.currentFile(e)
            var slots: [SequenceVersion: Slot] = [:]
            for v in versions {
                let p = proposals[v]?[e.id]
                slots[v] = Slot(had: e.source(v) != nil, choice: p?.choice, how: p?.how ?? .none, candidates: p?.candidates ?? [])
            }
            return Row(id: e.id, title: e.title, masterName: file.fileName, masterDate: file.modified, slots: slots)
        }
        for e in entries { masterURLs[e.id] = doc.currentFile(e).resolvedURL() }
    }

    /// Files no row has chosen.
    var unmatched: [URL] {
        let used = Set(rows.flatMap { $0.slots.values.compactMap(\.choice) })
        return files.filter { !used.contains($0) }
    }

    var chosenCount: Int { rows.reduce(0) { $0 + $1.slots.values.filter { $0.choice != nil }.count } }

    func chosenCount(_ v: SequenceVersion) -> Int { rows.filter { $0.slots[v]?.choice != nil }.count }

    func result(_ row: Row, _ v: SequenceVersion = .premaster) -> Result? {
        row.slots[v]?.choice.flatMap { results[row.id]?[$0] }
    }

    func result(_ id: UUID, _ url: URL) -> Result? { results[id]?[url] }

    /// Something still aligning.
    var busy: Bool {
        searching || rows.contains { row in
            versions.contains { if case .aligning? = result(row, $0) { return true } else { return false } }
        }
    }

    /// Reads every file once, scores every master against every file of its slot, proposes, then aligns each row's
    /// candidates: pre-masters first, so a clean can be matched against the pre-master chosen for it.
    func start() {
        searching = true
        for row in rows {
            for v in versions { if let url = row.slots[v]?.choice { results[row.id, default: [:]][url] = .aligning } }
        }
        let masterURLs = masterURLs, files = files
        work = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> [URL: Swift.Result<PremasterAlignment.Envelope, Error>] in
                var out: [URL: Swift.Result<PremasterAlignment.Envelope, Error>] = [:]
                for url in Set(masterURLs.values).union(files) {
                    if Task.isCancelled { break }
                    out[url] = Swift.Result { try PremasterAlignment.envelope(url) }
                }
                return out
            }.value
            guard let self, !Task.isCancelled else { return }
            for (url, r) in read { if case let .success(e) = r { envelopes[url] = e } }
            let envelopes = envelopes
            let scores = await Task.detached(priority: .userInitiated) { () -> [UUID: [URL: Double]] in
                var out: [UUID: [URL: Double]] = [:]
                for (id, murl) in masterURLs {
                    guard let m = envelopes[murl] else { continue }
                    for url in files { if let p = envelopes[url] { out[id, default: [:]][url] = PremasterAlignment.score(m, p).confidence } }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            self.scores = scores
            let masters = rows.map { (id: $0.id, fileName: $0.masterName) }
            for v in versions {
                let proposals = PremasterPairing.propose(masters: masters, files: slotFiles[v] ?? [], scores: scores)
                for i in rows.indices {
                    guard let p = proposals[rows[i].id] else { continue }
                    if rows[i].slots[v]?.byHand != true {
                        rows[i].slots[v]?.choice = p.choice
                        rows[i].slots[v]?.how = p.how
                    }
                    rows[i].slots[v]?.candidates = p.candidates
                }
            }
            for v in versions {
                for row in rows {
                    guard let slot = row.slots[v] else { continue }
                    var urls = slot.candidates.filter { $0.isClear || $0.name != nil }.map(\.url)
                    if let c = slot.choice, !urls.contains(c) { urls.append(c) }
                    for url in urls {
                        if Task.isCancelled { return }
                        await align(row.id, url, v)
                    }
                }
            }
            for (url, r) in read { if case let .failure(error) = r { markFailed(url, error) } }
            searching = false
        }
    }

    private func markFailed(_ url: URL, _ error: Error) {
        for row in rows where row.slots.values.contains(where: { $0.choice == url }) {
            results[row.id, default: [:]][url] = .failed(error.localizedDescription)
        }
    }

    func cancel() { work?.cancel() }

    /// The popup: a file chosen by hand is aligned when it has not been. The file's slot is the one it was sorted into.
    /// A new pre-master redoes the row's clean.
    func choose(_ id: UUID, _ url: URL?, _ version: SequenceVersion? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        let v = version ?? url.map { PremasterPairing.slot($0.lastPathComponent) } ?? .premaster
        guard rows[i].slots[v] != nil else { return }
        rows[i].slots[v]?.choice = url
        rows[i].slots[v]?.byHand = true
        let clean = v == .premaster ? rows[i].slots[.clean]?.choice : nil
        Task {
            if let url, results[id]?[url] == nil { await align(id, url, v) }
            if let clean { await align(id, clean, .clean) }
        }
    }

    /// The pre-master a row's clean is matched against: the one chosen here once aligned clearly, else the one the
    /// row has.
    private func premasterBasis(_ id: UUID) -> (url: URL, offset: Double)? {
        if let row = rows.first(where: { $0.id == id }), let slot = row.slots[.premaster], slot.choice != nil || !slot.had {
            guard let url = slot.choice, case let .found(f)? = results[id]?[url], f.match.isClear else { return nil }
            return (url, f.match.offset)
        }
        return editor.sequence.entry(id).flatMap { editor.document.cleanReference($0) }
    }

    private func align(_ id: UUID, _ url: URL, _ version: SequenceVersion) async {
        let basis = version == .clean ? premasterBasis(id) : nil
        if case .found? = results[id]?[url], version != .clean || cleanBasis[id]?[url] == basis?.url { return }
        guard let murl = masterURLs[id] else { return }
        results[id, default: [:]][url] = .aligning
        do {
            let m = try await envelope(murl), p = try await envelope(url)
            let reference = try await basis.asyncMap { (envelope: try await envelope($0.url), offset: $0.offset) }
            let found = try await Task.detached(priority: .userInitiated) { () -> Found in
                if version == .clean {
                    let c = try PremasterAlignment.matchClean(m, p, premaster: reference)
                    return Found(match: c.match, difference: PremasterAlignment.difference(m, p, offset: c.match.offset), clean: c)
                }
                let match = try PremasterAlignment.match(m, p)
                return Found(match: match, difference: PremasterAlignment.difference(m, p, offset: match.offset))
            }.value
            results[id, default: [:]][url] = .found(found)
            if version == .clean { cleanBasis[id, default: [:]][url] = basis?.url }
        } catch {
            results[id, default: [:]][url] = .failed(error.localizedDescription)
        }
    }

    private func envelope(_ url: URL) async throws -> PremasterAlignment.Envelope {
        if let e = envelopes[url] { return e }
        let e = try await Task.detached(priority: .userInitiated) { try PremasterAlignment.envelope(url) }.value
        envelopes[url] = e
        return e
    }

    /// Adds every chosen file in one undo step, with the match found for it (none when still aligning or failed: the
    /// row then aligns in the background as usual).
    func apply() {
        var pairs: [TapeDocument.PremasterPair] = []
        for v in versions {
            for row in rows {
                guard let url = row.slots[v]?.choice, let file = try? SequenceFile.read(url) else { continue }
                var found: Found?
                if case let .found(f) = results[row.id]?[url] { found = f }
                pairs.append(.init(id: row.id, version: v, file: file, match: found?.match, difference: found?.difference))
            }
        }
        editor.document.addPremasters(pairs)
    }

    // MARK: Text

    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func date(_ d: Date?) -> String { d.map { dateFormat.string(from: $0) } ?? "" }

    /// How a slot was paired, for its "Paired" column.
    static func howText(_ slot: Slot) -> String {
        if slot.byHand { return slot.choice == nil ? "none chosen" : "chosen" }
        switch slot.how {
        case .name: return "by name"
        case let .differentRevision(file, master): return "different revision: \(file) against \(master)"
        case .sound: return "matched by sound"
        case let .candidates(n): return n == 1 ? "1 candidate" : "\(n) candidates"
        case .none: return ""
        }
    }

    static func differsText(_ f: Found) -> String { f.difference.stored(versions: [], offset: 0, previous: nil).warning }

    static func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    /// What a clean was matched against, with both scores.
    static func cleanText(_ c: PremasterAlignment.CleanMatch) -> String {
        String(format: "against the %@ (master %.3f", c.against.word, c.masterScore)
            + (c.premasterScore.map { String(format: ", pre-master %.3f)", $0) } ?? ", no pre-master)")
    }

    /// A file in a row's popup: its name, and for this master its score and how its name relates.
    func popupTitle(_ row: Row, _ v: SequenceVersion, _ url: URL) -> String {
        var t = url.lastPathComponent
        guard let c = row.slots[v]?.candidates.first(where: { $0.url == url }) else { return t }
        var notes: [String] = []
        if case let .found(f)? = results[row.id]?[url] { notes.append(String(format: "score %.2f", f.match.confidence)) } else if let s = c.score {
            notes.append(String(format: "score %.2f", s))
        }
        if case let .differentRevision(file, _)? = c.name { notes.append("revision \(file)") }
        if !notes.isEmpty { t += "  —  " + notes.joined(separator: ", ") }
        return t
    }

    /// One line per track and slot (the clean's prefixed "clean:") and per unmatched file, for the self-test log and
    /// the report.
    func reportLines() -> [String] {
        var out: [String] = []
        for row in rows {
            for v in versions {
                guard let slot = row.slots[v] else { continue }
                var line = (v == .clean ? "clean: " : "") + "\(row.masterName) [\(Self.date(row.masterDate))] -> "
                    + (slot.choice?.lastPathComponent ?? "none")
                if let c = slot.choice { line += " [\(Self.date(fileDates[c]))]" }
                line += " (\(Self.howText(slot)))"
                switch result(row, v) {
                case let .found(f)?:
                    line += String(format: " offset %+.4f s score %.3f%@", f.match.offset, f.match.confidence,
                                   f.match.isClear ? "" : f.match.alternative.map { String(format: " CLOSE CALL or %+.4f s", $0) } ?? " NOT ALIGNED")
                    if let c = f.clean { line += " " + Self.cleanText(c) }
                    if !f.differs.isEmpty { line += "; " + Self.differsText(f) }
                case .aligning?: line += " aligning"
                case let .failed(text)?: line += " failed: \(text)"
                case nil: break
                }
                let shown = slot.candidates.filter { $0.isClear || $0.name != nil }
                if shown.count > 1 || shown.first?.url != slot.choice {
                    line += " | candidates: " + shown.map { c -> String in
                        var s = c.url.lastPathComponent
                        if case let .found(f)? = results[row.id]?[c.url] {
                            s += String(format: " %.3f at %+.4f s", f.match.confidence, f.match.offset)
                            if !f.differs.isEmpty { s += " (" + Self.differsText(f) + ")" }
                        } else if let sc = c.score { s += String(format: " %.3f", sc) }
                        return s
                    }.joined(separator: "; ")
                }
                out.append(line)
            }
        }
        for url in unmatched {
            let best = scores.values.compactMap { $0[url] }.max()
            out.append("unmatched: \(url.lastPathComponent)" + (best.map { String(format: " (best score against any master %.3f)", $0) } ?? ""))
        }
        return out
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}

struct PairingSheet: View {
    @ObservedObject var session: PairingSession
    let close: (Bool) -> Void

    private var wide: Bool { session.versions.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Versions").font(.headline)
            Text("A file with “clean” in its name is offered as the clean version, every other file as the pre-master. Paired by "
                 + "title and revision (the number before “master”), ignoring “master”, “premaster”, “pre-master”, “clean”, “mst” "
                 + "and what follows; then by sound. Where more than one file sounds right, nothing is picked silently. "
                 + "Nothing changes until you press Add.")
                .font(.system(size: 11)).foregroundStyle(Color.tapeSecondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Track")
                        ForEach(session.versions, id: \.self) { v in
                            Text(v.title); Text("Paired"); Text("Offset"); Text("Score")
                        }
                    }
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tapeSecondary)
                    ForEach(session.rows) { row in
                        GridRow(alignment: .top) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.title).lineLimit(1)
                                Text(row.masterName).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary).lineLimit(1)
                                Text(PairingSession.date(row.masterDate)).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary)
                            }
                            .frame(width: wide ? 180 : 210, alignment: .leading)
                            ForEach(session.versions, id: \.self) { v in slotColumns(row, v) }
                        }
                        .font(.system(size: 12))
                    }
                }
                .padding(.vertical, 4)
                if !session.unmatched.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Unmatched files").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tapeSecondary)
                        ForEach(session.unmatched, id: \.self) { url in
                            Text(url.lastPathComponent + "   " + PairingSession.date(session.fileDates[url])).font(.system(size: 12))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                }
            }
            .frame(height: 460)
            HStack {
                if session.searching {
                    ProgressView().controlSize(.small)
                    Text("Pairing…").font(.system(size: 11)).foregroundStyle(Color.tapeSecondary)
                }
                Text(String(format: "Score: clear from %.2f; below that a pair is “not aligned” and plays its master until aligned by hand.",
                            PremasterAlignment.clearConfidence))
                    .font(.system(size: 11)).foregroundStyle(Color.tapeSecondary)
                Spacer()
                Button("Cancel") { close(false) }.keyboardShortcut(.cancelAction)
                Button(addTitle) { close(true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.chosenCount == 0)
            }
        }
        .padding(18)
        .frame(width: wide ? 1560 : 1140)
    }

    private var addTitle: String {
        if wide { return session.chosenCount == 1 ? "Add 1 Version" : "Add \(session.chosenCount) Versions" }
        let v = session.versions[0], n = session.chosenCount
        return n == 1 ? "Add 1 \(v.title)" : "Add \(n) \(v.title)s"
    }

    @ViewBuilder private func slotColumns(_ row: PairingSession.Row, _ v: SequenceVersion) -> some View {
        let slot = row.slots[v]
        VStack(alignment: .leading, spacing: 2) {
            popup(row, v)
            if let c = slot?.choice {
                Text(PairingSession.date(session.fileDates[c])).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary)
            }
            if case let .found(f)? = session.result(row, v) {
                if let c = f.clean {
                    Text(PairingSession.cleanText(c)).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary).lineLimit(1)
                }
                if !f.differs.isEmpty {
                    Label(PairingSession.differsText(f), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
            if case .candidates? = slot?.how {
                ForEach((slot?.candidates ?? []).filter { $0.isClear && $0.url != slot?.choice }, id: \.url) { c in
                    Text("also: " + session.popupTitle(row, v, c.url))
                        .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
                }
            }
        }
        Text(slot.map(PairingSession.howText) ?? "")
            .foregroundStyle(warns(slot) ? Color.orange : Color.tapeSecondary)
            .frame(width: wide ? 120 : 170, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        resultView(row, v, offset: true)
        resultView(row, v, offset: false)
    }

    private func warns(_ slot: PairingSession.Slot?) -> Bool {
        guard let slot, !slot.byHand else { return false }
        switch slot.how {
        case .differentRevision, .candidates: return true
        default: return false
        }
    }

    private func popup(_ row: PairingSession.Row, _ v: SequenceVersion) -> some View {
        Picker("", selection: Binding(get: { row.slots[v]?.choice }, set: { session.choose(row.id, $0, v) })) {
            Text(row.slots[v]?.had == true ? "No change" : "None").tag(URL?.none)
            Divider()
            ForEach(session.slotFiles[v] ?? [], id: \.self) { url in Text(session.popupTitle(row, v, url)).tag(URL?.some(url)) }
        }
        .labelsHidden()
        .frame(width: wide ? 360 : 430)
    }

    @ViewBuilder
    private func resultView(_ row: PairingSession.Row, _ v: SequenceVersion, offset: Bool) -> some View {
        switch session.result(row, v) {
        case let .found(f)?:
            let m = f.match
            if offset {
                if let other = m.alternative {
                    Text(String(format: "%+.3f s or %+.3f s", m.offset, other))
                        .monospacedDigit().foregroundStyle(.orange)
                        .help("Check alignment: two positions fit almost equally. The first plays until confirmed in the sequence.")
                } else {
                    Text(m.isClear ? String(format: "%+.3f s", m.offset) : "not aligned")
                        .monospacedDigit().foregroundStyle(m.isClear ? Color.primary : .orange)
                }
            } else {
                Text(String(format: "%.2f", m.confidence)).monospacedDigit().foregroundStyle(m.isClear ? Color.primary : .orange)
            }
        case .aligning?:
            if offset { Text("aligning…").foregroundStyle(Color.tapeSecondary) } else { Text("") }
        case let .failed(text)?:
            if offset { Text("unreadable").foregroundStyle(.red).help(text) } else { Text("") }
        case nil:
            Text("")
        }
    }
}
