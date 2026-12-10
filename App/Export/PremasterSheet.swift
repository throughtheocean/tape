import AppKit
import Combine
import SwiftUI
import TapeCore

/// The state of the Export Pre-master sheet: the remembered options, the plan they give, and the running export.
@MainActor
final class PremasterSession: ObservableObject {
    let editor: EditorController
    @Published var options: PremasterOptions {
        didSet {
            options.remember()
            replan()
        }
    }
    @Published var folder: URL? {
        didSet { PremasterOptions.rememberedFolder = folder }
    }
    @Published private(set) var plan: PremasterPlan
    /// "Note to the engineer" as the sheet edits it; goes into the sequence when the export starts.
    @Published var note: String {
        didSet { plan.engineerNote = note }
    }
    /// What the sheet last put into `note` itself; once the note differs, it was edited and is left alone.
    private var offered = ""
    @Published private(set) var isExporting = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var status = ""
    private(set) var exported: URL?
    private let cancelFlag = AtomicInt64(0)

    private var measured: AnyCancellable?

    init(editor: EditorController) {
        self.editor = editor
        let options = PremasterOptions.remembered
        self.options = options
        folder = PremasterOptions.rememberedFolder.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        plan = Self.plan(editor, options)
        note = editor.sequence.engineerNote
        offered = note
        offerNote()
        plan.engineerNote = note
        // While the limited check waits, the plan follows the measurements as they come in.
        measured = editor.document.$sequenceMeasurements.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, !self.isExporting, self.plan.limitedWaiting > 0 else { return }
            self.replan()
        }
    }

    /// Offers the texts for what goes out (the clean text, the reference sentence after it), again whenever the boxes
    /// change, as long as the note has not been edited in the sheet; a stored note of the user's is never changed.
    private func offerNote() {
        guard note == offered else { return }
        note = PremasterPlan.offeredNote(editor.sequence.engineerNote, clean: plan.includesClean, reference: plan.includesReference)
        offered = note
    }

    /// The note describes files this export does not write; shown above Export, never blocks.
    var noteWarnings: [String] {
        PremasterPlan.staleNoteWarnings(note, includesClean: plan.includesClean, includesReference: plan.includesReference)
    }

    private static func plan(_ editor: EditorController, _ options: PremasterOptions) -> PremasterPlan {
        let doc = editor.document
        guard editor.sequence.entries.contains(where: { $0.premaster != nil }) else {
            return PremasterPlan.make(editor.sequence, options: options, timeline: editor.sequenceTimeline, file: doc.currentFile,
                                      missing: doc.isMissing, changed: doc.isChanged, measurement: doc.sequenceMeasurement(for:))
        }
        let clean = PremasterVersionSource(row: { $0.clean == nil ? nil : exportRow(doc, $0, .clean) },
                                         measurement: { doc.sequenceMeasurement(for: $0, .clean) },
                                         changed: { doc.isChanged($0, .clean) })
        return PremasterPlan.make(editor.sequence, options: options, timeline: editor.sequenceTimeline, file: doc.currentFile,
                                  missing: doc.isMissing, changed: doc.isPremasterChanged,
                                  measurement: { doc.sequenceMeasurement(for: $0, .premaster) },
                                  premaster: { exportRow(doc, $0, .premaster) }, clean: clean,
                                  reference: PremasterVersionSource(row: { referenceRow(doc, $0) },
                                                                    measurement: { doc.sequenceMeasurement(for: $0) }))
    }

    /// The master a row writes as reference. A missing master blocks the whole row already; a changed one blocks
    /// until it has been played through, so what goes out is what was heard.
    static func referenceRow(_ doc: TapeDocument, _ e: SequenceEntry) -> PremasterExportRow? {
        if doc.isMissing(e) { return nil }
        if doc.isChanged(e, .master) {
            return .blocked("master changed since the sequence was last played (reference master); play the track through once, "
                            + "or turn off Include my masters as reference")
        }
        return .take(.master(e, file: doc.currentFile(e)))
    }

    /// The pre-master (or clean) a row exports, or why it cannot: an export of pre-masters never holds a master.
    static func exportRow(_ doc: TapeDocument, _ e: SequenceEntry, _ v: SequenceVersion = .premaster) -> PremasterExportRow {
        let word = v.word, prefix = v == .premaster ? "" : "\(word): "
        if doc.isMissing(e) { return .blocked("master missing (\(e.file.path)); its first and last sample set the \(word)'s range") }
        switch doc.premasterStatus(e, v) {
        case .none: return .blocked("no \(word); its master would end up among the \(word)s")
        case .missing: return .blocked("\(word) missing (\(e.source(v)?.file.path ?? ""))")
        case .aligning: return .blocked("\(word) still being aligned")
        case .notAligned:
            return .blocked("\(word) not aligned" + (e.source(v)?.confidence.map { String(format: " (match score %.2f)", $0) } ?? "")
                            + "; align it by hand or replace it")
        case .check: return .blocked(prefix + "file changed, check alignment: Confirm it or align again")
        case let .closeCall(offset, other):
            return .blocked(prefix + String(format: "check alignment: two positions fit almost equally (%+.3f s and %+.3f s); "
                                            + "Confirm the first or align by hand", offset, other))
        case .aligned:
            guard let take = doc.take(e, v) else { return .blocked("\(word) not aligned") }
            switch doc.premasterDifference(e, v) {
            case let .differs(d)? where !d.confirmed:
                return .blocked("\(word) \(d.warning)\(d.warning.hasSuffix(".") ? "" : ";") Go To, listen, then Confirm, or replace it")
            case .checking?: return .blocked("still checking the \(word) against the master")
            case .failed?: return .blocked("the \(word) could not be checked against the master")
            default: return .take(take)
            }
        }
    }

    func replan() {
        plan = Self.plan(editor, options)
        offerNote()
        plan.engineerNote = note
    }

    /// The folder this export would create, for the sheet.
    var folderPreview: String { plan.folderName(folderNumber) + "/" }

    var folderNumber: Int {
        folder.map { plan.nextNumber(in: $0) } ?? 1
    }

    var canStart: Bool { plan.canExport && !isExporting }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "Tape \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }

    /// Asks for a folder when none is set (or `choose`), then exports into it.
    func start(in window: NSWindow, destination: URL? = nil, choose: Bool = false, completion: @escaping @MainActor (URL?) -> Void) {
        if let destination { return run(into: destination, completion: completion) }
        if let folder, !choose { return run(into: folder, completion: completion) }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where the pre-master folder goes. It gets a new folder of its own; nothing is overwritten."
        if let folder { panel.directoryURL = folder }
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                self.folder = url
                self.run(into: url, completion: completion)
            }
        }
    }

    /// Picks the folder without exporting.
    func chooseFolder(in window: NSWindow) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if let folder { panel.directoryURL = folder }
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                if response == .OK, let url = panel.url { self.folder = url }
            }
        }
    }

    private func run(into directory: URL, completion: @escaping @MainActor (URL?) -> Void) {
        if note != editor.sequence.engineerNote {
            let text = note
            editor.document.editSequence("Note to the Engineer") { $0.engineerNote = text }
        }
        replan()
        guard plan.canExport else { return completion(nil) }
        let exporter = PremasterExporter(plan: plan, destination: directory, sequencePath: editor.document.package.url.path,
                                         appVersion: Self.appVersion)
        cancelFlag.store(0)
        let cancelled = cancelFlag
        isExporting = true
        progress = 0
        status = "Exporting"
        let report: @Sendable (Double, String) -> Void = { [self] value, what in
            Task { @MainActor in
                guard self.isExporting else { return }
                self.progress = value
                self.status = what
            }
        }
        let started = Date()
        Task { [self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try exporter.run(isCancelled: { cancelled.load() != 0 }, progress: report) }
            }.value
            isExporting = false
            switch result {
            case let .success(url):
                progress = 1
                exported = url
                status = String(format: "Exported %@ in %.1f s", url.lastPathComponent, Date().timeIntervalSince(started))
                completion(url)
            case let .failure(error):
                progress = 0
                status = error is CancellationError ? "Cancelled. Nothing was written."
                    : "Failed, nothing was written: \(error.localizedDescription)"
                completion(nil)
            }
        }
    }

    func cancel() { cancelFlag.store(1) }
}

/// Export Pre-master: what goes out, numbering, gaps, names, where; every resulting name and every check before it
/// starts. Return starts, Escape cancels.
struct PremasterSheet: View {
    @ObservedObject var session: PremasterSession
    let window: () -> NSWindow?
    let export: () -> Void
    let close: () -> Void

    private var plan: PremasterPlan { session.plan }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export Pre-master").font(.headline)
            Text(plan.version == .premaster
                 ? "Writes every track's pre-master, cut where its master starts and ends, with the row's trims and fades placed "
                    + "through the offset. Never a master among them. "
                    + (plan.includesClean ? "Each clean version is written next to it with the same range, trims and fades. " : "")
                    + (plan.includesReference ? "Your masters go into reference-masters/ as the rows play them, for reference only. " : "")
                 : "Writes the tracks as they are; no row has a pre-master. ")
                .font(.system(size: 11, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Text("WAV at each source's own rate, depth and channels. No conversion, normalising, limiting, dither or gain; "
                 + "untouched samples are copied exactly. Match Loudness is ignored.")
                .font(.system(size: 11))
                .foregroundStyle(Color.tapeSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                row("What goes out") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 16) {
                            Toggle("Tracks", isOn: $session.options.tracks).toggleStyle(.checkbox)
                            Toggle("Sides", isOn: $session.options.sides).toggleStyle(.checkbox)
                                .disabled(!plan.sided)
                            if !plan.sided {
                                Text("Sides need side breaks.").font(.system(size: 11)).foregroundStyle(Color.tapeSecondary)
                            }
                            Spacer(minLength: 0)
                        }
                        if plan.version == .premaster {
                            HStack(spacing: 16) {
                                if plan.hasClean {
                                    Toggle("Include clean versions", isOn: $session.options.includeClean).toggleStyle(.checkbox)
                                }
                                Toggle("Include my masters as reference", isOn: $session.options.includeReference).toggleStyle(.checkbox)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
                row("Numbering") {
                    Picker("", selection: $session.options.numberBySide) {
                        Text("By side: A1, A2, B1").tag(true)
                        Text("Plain: 01, 02, 03").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(!plan.sided)
                }
                row("Gaps in track files") {
                    Picker("", selection: $session.options.gapMode) {
                        ForEach(PremasterOptions.GapMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                if session.options.tracks {
                    nameRow("Track names", $session.options.trackPattern, tokens: ["{nr}", "{artist}", "{album}", "{title}", "{side}", "{version}"])
                }
                if session.options.sides && plan.sided {
                    nameRow("Side names", $session.options.sidePattern, tokens: ["{artist}", "{album}", "{side}", "{version}"])
                }
                row("Note to the engineer") {
                    TextEditor(text: $session.note)
                        .font(.system(size: 11))
                        .frame(height: 72)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.tapeSecondary.opacity(0.4)))
                }
                row("Into") {
                    HStack {
                        Text(session.folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Asked when you export")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(session.folder == nil ? Color.tapeSecondary : Color.tapePrimary)
                        Spacer()
                        Button("Choose…") { if let w = window() { session.chooseFolder(in: w) } }
                    }
                }
            }
            .disabled(session.isExporting)

            Divider()
            Text("\(session.folderPreview)   \(plan.fileList.count + 1) files")
                .font(.system(size: 11, weight: .semibold).monospaced())
            fileList
            if !plan.blockers.isEmpty || !plan.issues.isEmpty || !plan.withoutClean.isEmpty || !plan.limitedChecks.isEmpty
                || (plan.sides + plan.cleanSides).contains(where: { $0.blockedReason != nil }) {
                checks
            }
            if session.isExporting {
                ProgressView(value: session.progress)
            }
            ForEach(session.noteWarnings, id: \.self) { text in
                Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.system(size: 11))
            }
            HStack {
                Text(session.status).font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.tapeSecondary)
                    .lineLimit(2)
                Spacer()
                Button("Cancel") {
                    if session.isExporting { session.cancel() } else { close() }
                }
                .keyboardShortcut(.cancelAction)
                Button("Export") { export() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!session.canStart)
            }
        }
        .font(.system(size: 12))
        .padding(20)
        .frame(width: 620)
        .onAppear { session.replan() }
    }

    private var fileList: some View {
        let duplicates = Set(plan.duplicates.compactMap { $0.components(separatedBy: " would be written by").first?.lowercased() })
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                line("    " + plan.referenceName(session.folderNumber) + "   (for you, stays out of the delivery)", color: Color.tapeSecondary)
                ForEach(plan.files, id: \.path) { file in
                    let name = (file.path as NSString).lastPathComponent.lowercased()
                    HStack {
                        line("    " + file.path, color: duplicates.contains(name) ? .red : Color.tapePrimary)
                        Spacer(minLength: 8)
                        if let length = file.length { line(length, color: Color.tapeSecondary) }
                    }
                }
                ForEach(plan.sides + plan.cleanSides, id: \.fileName) { side in
                    if side.blockedReason != nil {
                        line("    \(plan.deliveryName)/sides/\(side.fileName)   not written", color: .orange)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .frame(height: 150)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.tapeControl))
    }

    private var checks: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(plan.blockers, id: \.self) { text in
                    Label(text, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                }
                ForEach((plan.sides + plan.cleanSides).compactMap(\.blockedReason), id: \.self) { text in
                    Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if !plan.withoutClean.isEmpty {
                    Label("No clean version, the pre-master goes alone: " + plan.withoutClean.joined(separator: ", "),
                          systemImage: "info.circle").foregroundStyle(Color.tapeSecondary)
                }
                ForEach(plan.issues.filter { !$0.blocks }, id: \.id) { issue in
                    Label(issue.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                ForEach(plan.limitedChecks, id: \.text) { check in
                    if case .warning = check {
                        Label(check.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else {
                        Label(check.text, systemImage: "clock").foregroundStyle(Color.tapeSecondary)
                    }
                }
                if plan.blockers.isEmpty {
                    Text("Warnings only: nothing is changed or fixed. Export goes ahead as you set it.")
                        .foregroundStyle(Color.tapeSecondary)
                }
            }
            .font(.system(size: 11))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .textSelection(.enabled)
        }
        .frame(height: 120)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.tapeControl))
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: 11).monospaced()).foregroundStyle(color).lineLimit(1).truncationMode(.middle)
    }

    private func nameRow(_ title: String, _ pattern: Binding<String>, tokens: [String]) -> some View {
        row(title) {
            VStack(alignment: .leading, spacing: 6) {
                NamePatternField(pattern: pattern).frame(height: 22)
                NameTokenPalette(tokens: tokens, pattern: pattern)
            }
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).frame(width: 130, alignment: .trailing).foregroundStyle(Color.tapeSecondary)
            content()
        }
    }
}
