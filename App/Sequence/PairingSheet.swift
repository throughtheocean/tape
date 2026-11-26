import AppKit
import SwiftUI
import TapeCore

/// Add Pre-masters…: the offered files paired with the tracks by name and revision, then by sound; every pair aligned
/// to show its offset, score and where it differs from the master. Nothing changes until Add.
@MainActor
final class PairingSession: ObservableObject {
    /// A file aligned with a master: the full match and where the music differs at that offset.
    struct Found: Equatable {
        var match: PremasterAlignment.Match
        var difference: PremasterAlignment.Difference
        var differs: [ClosedRange<Double>] { difference.ranges }
    }

    enum Result: Equatable {
        case aligning
        case found(Found)
        case failed(String)
    }

    struct Row: Identifiable {
        let id: UUID
        let title: String
        let masterName: String
        let masterDate: Date
        let hadPremaster: Bool
        var choice: URL?
        var how: PremasterPairing.How
        var candidates: [PremasterPairing.Candidate]
        /// Chosen in the popup rather than proposed.
        var byHand = false
    }

    let editor: EditorController
    let files: [URL]
    let fileDates: [URL: Date]
    @Published var rows: [Row]
    @Published private(set) var results: [UUID: [URL: Result]] = [:]
    /// Still reading, scoring or aligning.
    @Published private(set) var searching = false
    /// Every master's score against every file, once scored.
    private(set) var scores: [UUID: [URL: Double]] = [:]

    private var envelopes: [URL: PremasterAlignment.Envelope] = [:]
    private var masterURLs: [UUID: URL] = [:]
    private var work: Task<Void, Never>?

    init(editor: EditorController, files: [URL]) {
        self.editor = editor
        self.files = files
        var dates: [URL: Date] = [:]
        for url in files {
            dates[url] = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        }
        fileDates = dates
        let doc = editor.document
        let entries = editor.sequence.entries.filter { !doc.isMissing($0) }
        let proposals = PremasterPairing.propose(masters: entries.map { ($0.id, doc.currentFile($0).fileName) }, files: files, scores: [:])
        rows = entries.map { e in
            let file = doc.currentFile(e)
            let p = proposals[e.id]
            return Row(id: e.id, title: e.title, masterName: file.fileName, masterDate: file.modified, hadPremaster: e.premaster != nil,
                       choice: p?.choice, how: p?.how ?? .none, candidates: p?.candidates ?? [])
        }
        for e in entries { masterURLs[e.id] = doc.currentFile(e).resolvedURL() }
    }

    /// Files no row has chosen.
    var unmatched: [URL] {
        let used = Set(rows.compactMap(\.choice))
        return files.filter { !used.contains($0) }
    }

    var chosenCount: Int { rows.filter { $0.choice != nil }.count }

    func result(_ row: Row) -> Result? { row.choice.flatMap { results[row.id]?[$0] } }

    func result(_ id: UUID, _ url: URL) -> Result? { results[id]?[url] }

    /// Reads every file once, scores every master against every file, proposes, then aligns each row's candidates.
    func start() {
        searching = true
        for row in rows { if let url = row.choice { results[row.id, default: [:]][url] = .aligning } }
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
            let proposals = PremasterPairing.propose(masters: rows.map { ($0.id, $0.masterName) }, files: files, scores: scores)
            for i in rows.indices where !rows[i].byHand {
                guard let p = proposals[rows[i].id] else { continue }
                rows[i].choice = p.choice
                rows[i].how = p.how
                rows[i].candidates = p.candidates
            }
            for i in rows.indices { if let p = proposals[rows[i].id] { rows[i].candidates = p.candidates } }
            for row in rows {
                var urls = row.candidates.filter { $0.isClear || $0.name != nil }.map(\.url)
                if let c = row.choice, !urls.contains(c) { urls.append(c) }
                for url in urls {
                    if Task.isCancelled { return }
                    await align(row.id, url)
                }
            }
            for (url, r) in read { if case let .failure(error) = r { markFailed(url, error) } }
            searching = false
        }
    }

    private func markFailed(_ url: URL, _ error: Error) {
        for row in rows where row.choice == url { results[row.id, default: [:]][url] = .failed(error.localizedDescription) }
    }

    func cancel() { work?.cancel() }

    /// The popup: a file chosen by hand is aligned when it has not been.
    func choose(_ id: UUID, _ url: URL?) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].choice = url
        rows[i].byHand = true
        if let url, results[id]?[url] == nil { Task { await align(id, url) } }
    }

    private func align(_ id: UUID, _ url: URL) async {
        if case .found? = results[id]?[url] { return }
        guard let murl = masterURLs[id] else { return }
        results[id, default: [:]][url] = .aligning
        do {
            let m = try await envelope(murl), p = try await envelope(url)
            let found = try await Task.detached(priority: .userInitiated) { () -> Found in
                let match = try PremasterAlignment.match(m, p)
                return Found(match: match, difference: PremasterAlignment.difference(m, p, offset: match.offset))
            }.value
            results[id, default: [:]][url] = .found(found)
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

    /// Adds every chosen pair in one undo step, with the match found for it (none when still aligning or failed:
    /// the row then aligns in the background as usual).
    func apply() {
        var pairs: [TapeDocument.PremasterPair] = []
        for row in rows {
            guard let url = row.choice, let file = try? SequenceFile.read(url) else { continue }
            var found: Found?
            if case let .found(f) = results[row.id]?[url] { found = f }
            pairs.append(.init(id: row.id, file: file, match: found?.match, difference: found?.difference))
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

    /// How the row was paired, for its "Paired" column.
    static func howText(_ row: Row) -> String {
        if row.byHand { return row.choice == nil ? "none chosen" : "chosen" }
        switch row.how {
        case .name: return "by name"
        case let .differentRevision(file, master): return "different revision: \(file) against \(master)"
        case .sound: return "matched by sound"
        case let .candidates(n): return n == 1 ? "1 candidate" : "\(n) candidates"
        case .none: return ""
        }
    }

    static func differsText(_ f: Found) -> String { f.difference.stored(versions: [], offset: 0, previous: nil).warning }

    static func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    /// A file in a row's popup: its name, and for this master its score and how its name relates.
    func popupTitle(_ row: Row, _ url: URL) -> String {
        var t = url.lastPathComponent
        guard let c = row.candidates.first(where: { $0.url == url }) else { return t }
        var notes: [String] = []
        if case let .found(f)? = results[row.id]?[url] { notes.append(String(format: "score %.2f", f.match.confidence)) } else if let s = c.score {
            notes.append(String(format: "score %.2f", s))
        }
        if case let .differentRevision(file, _)? = c.name { notes.append("revision \(file)") }
        if !notes.isEmpty { t += "  —  " + notes.joined(separator: ", ") }
        return t
    }

    /// One line per track and per unmatched file, for the self-test log and the report.
    func reportLines() -> [String] {
        var out: [String] = []
        for row in rows {
            var line = "\(row.masterName) [\(Self.date(row.masterDate))] -> \(row.choice?.lastPathComponent ?? "none")"
            if let c = row.choice { line += " [\(Self.date(fileDates[c]))]" }
            line += " (\(Self.howText(row)))"
            switch result(row) {
            case let .found(f)?:
                line += String(format: " offset %+.4f s score %.3f%@", f.match.offset, f.match.confidence,
                               f.match.isClear ? "" : f.match.alternative.map { String(format: " CLOSE CALL or %+.4f s", $0) } ?? " NOT ALIGNED")
                if !f.differs.isEmpty { line += "; " + Self.differsText(f) }
            case .aligning?: line += " aligning"
            case let .failed(text)?: line += " failed: \(text)"
            case nil: break
            }
            let shown = row.candidates.filter { $0.isClear || $0.name != nil }
            if shown.count > 1 || shown.first?.url != row.choice {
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
        for url in unmatched {
            let best = scores.values.compactMap { $0[url] }.max()
            out.append("unmatched: \(url.lastPathComponent)" + (best.map { String(format: " (best score against any master %.3f)", $0) } ?? ""))
        }
        return out
    }
}

struct PairingSheet: View {
    @ObservedObject var session: PairingSession
    let close: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Pre-masters").font(.headline)
            Text("Paired by title and revision (the number before “master”), ignoring “master”, “premaster”, “pre-master”, “mst” "
                 + "and what follows; then by sound. Where more than one file sounds right, nothing is picked silently. "
                 + "Nothing changes until you press Add.")
                .font(.system(size: 11)).foregroundStyle(Color.tapeSecondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Track"); Text("Pre-master"); Text("Paired"); Text("Offset"); Text("Score")
                    }
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tapeSecondary)
                    ForEach(session.rows) { row in
                        GridRow(alignment: .top) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.title).lineLimit(1)
                                Text(row.masterName).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary).lineLimit(1)
                                Text(PairingSession.date(row.masterDate)).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary)
                            }
                            .frame(width: 210, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                popup(row)
                                if let c = row.choice {
                                    Text(PairingSession.date(session.fileDates[c])).font(.system(size: 10)).foregroundStyle(Color.tapeSecondary)
                                }
                                if case let .found(f)? = session.result(row), !f.differs.isEmpty {
                                    Label(PairingSession.differsText(f), systemImage: "exclamationmark.triangle.fill")
                                        .font(.system(size: 10)).foregroundStyle(.orange)
                                }
                                if case .candidates = row.how {
                                    ForEach(row.candidates.filter { $0.isClear && $0.url != row.choice }, id: \.url) { c in
                                        Text("also: " + session.popupTitle(row, c.url))
                                            .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
                                    }
                                }
                            }
                            Text(PairingSession.howText(row))
                                .foregroundStyle(warns(row) ? Color.orange : Color.tapeSecondary)
                                .frame(width: 170, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            resultView(row, offset: true)
                            resultView(row, offset: false)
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
                Button(session.chosenCount == 1 ? "Add 1 Pre-master" : "Add \(session.chosenCount) Pre-masters") { close(true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.chosenCount == 0)
            }
        }
        .padding(18)
        .frame(width: 1140)
    }

    private func warns(_ row: PairingSession.Row) -> Bool {
        guard !row.byHand else { return false }
        switch row.how {
        case .differentRevision, .candidates: return true
        default: return false
        }
    }

    private func popup(_ row: PairingSession.Row) -> some View {
        Picker("", selection: Binding(get: { row.choice }, set: { session.choose(row.id, $0) })) {
            Text(row.hadPremaster ? "No change" : "None").tag(URL?.none)
            Divider()
            ForEach(session.files, id: \.self) { url in Text(session.popupTitle(row, url)).tag(URL?.some(url)) }
        }
        .labelsHidden()
        .frame(width: 430)
    }

    @ViewBuilder
    private func resultView(_ row: PairingSession.Row, offset: Bool) -> some View {
        switch session.result(row) {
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
