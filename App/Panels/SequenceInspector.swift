import SwiftUI
import TapeCore

/// Inspector in the Sequence view: the sequence's artist, album, gap and side target, and the selected track: title,
/// note, gap, trims, fades, its file and what was measured.
struct SequenceInspector: View {
    @ObservedObject var editor: EditorController
    @ObservedObject var document: TapeDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            sequenceSection
            if let entry = editor.singleSelectedEntry {
                TrackSection(editor: editor, document: document, entry: entry)
            } else if editor.selectedSequenceEntries.count > 1 {
                Text("\(editor.selectedSequenceEntries.count) tracks selected. Gap, fades (F, Option Cmd F) and side breaks apply to all.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.tapeSecondary)
            }
            SequenceSettings()
        }
    }

    private var sequence: TapeSequence { editor.sequence }

    private var sequenceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SequenceInspectorStyle.header("Sequence")
            CommitField(label: "Artist", value: sequence.artist) { v in document.editSequence("Artist") { $0.artist = v } }
            CommitField(label: "Album", value: sequence.album) { v in document.editSequence("Album") { $0.album = v } }
            SequenceInspectorStyle.number("Gap for new tracks (s)", value: Binding(get: { sequence.defaultGap }, set: { v in
                document.editSequence("Default Gap") { $0.defaultGap = max(0, (v * 10).rounded() / 10) }
            }))
            HStack {
                Text("Side target").foregroundStyle(Color.tapeSecondary)
                Spacer()
                Picker("", selection: Binding(get: { sequence.sideTarget.kind }, set: { kind in
                    document.editSequence("Side Target") { $0.sideTarget = SideTarget(kind: kind, seconds: kind == .free ? $0.sideTarget.seconds : nil) }
                })) {
                    ForEach(SideTarget.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 140)
            }
            .font(.system(size: 12))
            SequenceInspectorStyle.number("Side length (min)", value: Binding(get: { sequence.sideTarget.seconds / 60 }, set: { v in
                document.editSequence("Side Target") { $0.sideTarget.seconds = max(1, v * 60) }
            }))
            .help("How long a side may run before its header turns orange. A warning only.")
            Toggle("Match Loudness while listening (M)", isOn: $editor.matchLoudness)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .help("Turns louder tracks down to the quietest one. Listening only: the numbers and the export stay as they are.")
        }
    }
}

private enum SequenceInspectorStyle {
    static func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.tapeSecondary)
    }

    static func row(_ label: String, _ value: String, color: Color = .tapePrimary) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(Color.tapeSecondary)
            Spacer()
            Text(value).monospacedDigit().lineLimit(1).truncationMode(.middle).foregroundStyle(color).textSelection(.enabled)
        }
        .font(.system(size: 12))
    }

    static func number(_ label: String, value: Binding<Double>, digits: ClosedRange<Int> = 0...3) -> some View {
        HStack {
            Text(label).foregroundStyle(Color.tapeSecondary)
            Spacer()
            TextField("", value: value, format: .number.precision(.fractionLength(digits)))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 90)
        }
        .font(.system(size: 12))
    }
}

/// A text field that keeps its own text while focused and commits on Return or when focus leaves.
private struct CommitField: View {
    let label: String
    let value: String
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Text(label).foregroundStyle(Color.tapeSecondary).frame(width: 46, alignment: .leading)
            TextField(label, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
                .onChange(of: focused) { _, f in if !f { save() } }
        }
        .font(.system(size: 12))
        .onAppear { text = value }
        .onChange(of: value) { _, v in text = v }
    }

    /// The commit may store something else than was typed (a cleared title becomes the file's); the field then
    /// shows what was stored.
    private func save() {
        guard text != value else { return }
        commit(text)
        text = value
    }
}

private struct TrackSection: View {
    @ObservedObject var editor: EditorController
    @ObservedObject var document: TapeDocument
    let entry: SequenceEntry

    private var file: SequenceFile { document.currentFile(entry) }
    private var rate: Double { max(file.sampleRate, 1) }

    /// Whether the title follows the master's file name on Replace File, or stays as entered.
    private var titleState: some View {
        HStack(spacing: 6) {
            if entry.title == SequenceEntry.title(for: entry.file) {
                Text("Follows the file name").lineLimit(1)
            } else {
                Text("Entered by hand").lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                Button("Use File Name") { editor.useFileNameAsTitle([entry.id]) }
                    .controlSize(.mini)
                    .fixedSize()
                    .help("Title: \(SequenceEntry.title(for: entry.file))")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Color.tapeSecondary)
        .padding(.leading, 54)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SequenceInspectorStyle.header("Track " + (editor.sequence.numbers(bySide: true)[entry.id] ?? ""))
            SequenceInspectorStyle.row("File", editor.shownFile(entry).baseName)
                .help("The file of the version the switch shows, as the row's first line")
            CommitField(label: "Title", value: entry.title) { editor.renameSequenceEntry(entry.id, to: $0) }
                .id("title" + entry.id.uuidString)
            titleState
            CommitField(label: "Note", value: entry.note) { editor.setSequenceNote(entry.id, to: $0) }
                .id("note" + entry.id.uuidString)
            SequenceInspectorStyle.number("Gap after (s)", value: Binding(get: { entry.gap }, set: { editor.setSequenceGap([entry.id], seconds: $0) }),
                                          digits: 0...1)
            SequenceInspectorStyle.number("Trim start (s)", value: Binding(get: { Double(entry.trimStart) / rate }, set: { v in
                editTrim { $0.setTrimStart(Int64((v * rate).rounded()), file: file) }
            }))
            SequenceInspectorStyle.number("Trim end (s)", value: Binding(get: { Double(entry.trimEnd ?? file.frameCount) / rate }, set: { v in
                editTrim { $0.setTrimEnd(Int64((v * rate).rounded()), file: file) }
            }))
            fade("Fade in", entry.fadeIn, .fadeIn)
            fade("Fade out", entry.fadeOut, .fadeOut)
        }
        VStack(alignment: .leading, spacing: 6) {
            SequenceInspectorStyle.header("Master")
            status
            SequenceInspectorStyle.row("Name", file.fileName)
            SequenceInspectorStyle.row("Format", SequenceChecks.fullFormatText(file))
            SequenceInspectorStyle.row("File length", SequenceView.clock(file.frameCount, rate: rate))
            Text((file.path as NSString).abbreviatingWithTildeInPath)
                .font(.system(size: 10))
                .foregroundStyle(Color.tapeSecondary)
                .lineLimit(3)
                .textSelection(.enabled)
            HStack {
                Button(document.isMissing(entry) ? "Locate…" : "Replace Master…") {
                    NSApp.sendAction(#selector(MainWindowController.replaceSequenceMaster(_:)), to: nil, from: nil)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([file.resolvedURL()])
                }
                .disabled(document.isMissing(entry))
            }
            .controlSize(.small)
        }
        ForEach(SequenceVersion.aligned, id: \.self) { versionSection($0) }
        VStack(alignment: .leading, spacing: 6) {
            SequenceInspectorStyle.header("Measured, \(version.word) (trimmed and faded)")
            if let m = document.sequenceMeasurement(for: entry, version) {
                SequenceInspectorStyle.row("Length", PremasterPlan.time(m.frames, rate: m.sampleRate))
                SequenceInspectorStyle.row("Loudness", String(format: "%.1f LUFS", m.integratedLUFS))
                SequenceInspectorStyle.row("True peak", String(format: "%.1f dBTP", m.truePeakDB), color: m.truePeakDB > 0 ? .orange : .tapePrimary)
                SequenceInspectorStyle.row("Sample peak", String(format: "%.2f dBFS", m.samplePeakDB), color: m.clipRuns > 0 ? .orange : .tapePrimary)
                if m.clipRuns > 0 { SequenceInspectorStyle.row("Clipping", "\(m.clipRuns) place\(m.clipRuns == 1 ? "" : "s")", color: .orange) }
                if editor.matchLoudness, let g = editor.shownListeningGains()[entry.id] {
                    SequenceInspectorStyle.row("Heard at", String(format: "%.1f dB (Match Loudness)", g), color: .accentColor)
                }
            } else {
                Text(document.isMissing(entry) ? "The file is missing." : "Measuring…")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.tapeSecondary)
            }
        }
    }

    private var version: SequenceVersion { editor.shownVersion(entry) }

    @ViewBuilder private func versionSection(_ v: SequenceVersion) -> some View {
        let setAction = v == .clean ? #selector(MainWindowController.setSequenceClean(_:))
            : #selector(MainWindowController.setSequencePremaster(_:))
        let alignAction = v == .clean ? #selector(MainWindowController.alignSequenceClean(_:))
            : #selector(MainWindowController.alignSequencePremaster(_:))
        VStack(alignment: .leading, spacing: 6) {
            SequenceInspectorStyle.header(v.title)
            if let p = entry.source(v) {
                versionStatus(v, alignAction)
                SequenceInspectorStyle.row("Name", p.file.fileName)
                SequenceInspectorStyle.row("Format", SequenceChecks.fullFormatText(p.file))
                SequenceInspectorStyle.row("File length", SequenceView.clock(p.file.frameCount, rate: max(p.file.sampleRate, 1)))
                if let c = p.confidence {
                    SequenceInspectorStyle.row(p.setByHand ? "Last found" : "Match score",
                                               String(format: "%.2f (clear from %.2f)", c, PremasterAlignment.clearConfidence),
                                               color: c >= PremasterAlignment.clearConfidence ? .tapePrimary : .orange)
                }
                if v == .clean, let pair = p.alignedVersions, let m = document.cleanMatches[pair] {
                    SequenceInspectorStyle.row("Matched against", m.against.word
                        + String(format: " (master %.2f", m.masterScore)
                        + (m.premasterScore.map { String(format: ", pre-master %.2f)", $0) } ?? ")"))
                }
                if let take = document.take(entry, v) {
                    ForEach(take.coverageWarnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                    }
                }
                Text((p.file.path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.tapeSecondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                HStack {
                    Button(document.isMissing(entry, v) ? "Locate…" : "Replace…") {
                        NSApp.sendAction(setAction, to: nil, from: nil)
                    }
                    Button("Align…") { NSApp.sendAction(alignAction, to: nil, from: nil) }
                        .disabled(document.isMissing(entry, v))
                    Button("Remove") { editor.removeSelectedPremasters(v) }
                }
                .controlSize(.small)
            } else {
                Text("None. Drop a file onto the row, or choose one; Tape finds where it lines up with the master.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.tapeSecondary)
                Button("Set \(v.title)…") { NSApp.sendAction(setAction, to: nil, from: nil) }
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder private func versionStatus(_ v: SequenceVersion, _ alignAction: Selector) -> some View {
        switch document.premasterStatus(entry, v) {
        case .none:
            EmptyView()
        case .missing:
            Label("\(v.title) missing. Locate it, or replace it.", systemImage: "xmark.octagon.fill")
                .font(.system(size: 11)).foregroundStyle(.red)
        case .aligning:
            Text("Finding where it lines up with the master…").font(.system(size: 11)).foregroundStyle(Color.tapeSecondary)
        case .notAligned:
            Label("Not aligned: no clear match with the master. The row plays its master.", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.orange)
        case let .check(offset):
            VStack(alignment: .leading, spacing: 4) {
                Label("File changed, check alignment. The offset set by hand still plays.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                SequenceInspectorStyle.row("Offset", String(format: "%+.4f s (by hand)", offset))
                HStack {
                    Button("Confirm") { document.confirmAlignment([entry.id], v) }
                    Button("Align…") { NSApp.sendAction(alignAction, to: nil, from: nil) }
                }
                .controlSize(.small)
            }
        case let .closeCall(offset, other):
            VStack(alignment: .leading, spacing: 4) {
                Label("Check alignment: two positions fit almost equally. The first plays until you confirm it or align by hand.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                SequenceInspectorStyle.row("Offset", String(format: "%+.4f s (plays)", offset))
                SequenceInspectorStyle.row("Or", String(format: "%+.4f s", other))
                HStack {
                    Button("Confirm") { document.confirmAlignment([entry.id], v) }
                    Button("Align…") { NSApp.sendAction(alignAction, to: nil, from: nil) }
                }
                .controlSize(.small)
            }
        case let .aligned(offset, byHand):
            SequenceInspectorStyle.row("Offset", String(format: "%+.4f s", offset) + (byHand ? " (by hand)" : " (found)"))
                .help("Where the master's first sample lies in the \(v.word). Nothing is shifted, stretched or resampled.")
            differenceStatus(v)
        }
    }

    @ViewBuilder private func differenceStatus(_ v: SequenceVersion) -> some View {
        switch document.premasterDifference(entry, v) {
        case let .differs(d)?:
            VStack(alignment: .leading, spacing: 4) {
                if d.confirmed {
                    SequenceInspectorStyle.row("Differs", "\(d.place), confirmed")
                } else {
                    Label(d.warning.prefix(1).uppercased() + d.warning.dropFirst(), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }
                HStack {
                    Button("Go To") { editor.goToDifference(entry.id, v) }
                    if !d.confirmed { Button("Confirm") { document.confirmDifference(entry.id, v) } }
                }
                .controlSize(.small)
            }
        case .checking?:
            Text("Checking against the master…").font(.system(size: 11)).foregroundStyle(Color.tapeSecondary)
        case .failed?:
            Label("Could not check against the master.", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.orange)
        case .clean?:
            SequenceInspectorStyle.row("Against master", "follows it throughout")
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        switch editor.fileState(entry) {
        case .missing:
            Label("File missing. Locate it, or replace it.", systemImage: "xmark.octagon.fill")
                .font(.system(size: 11)).foregroundStyle(.red)
        case let .changed(now):
            VStack(alignment: .leading, spacing: 2) {
                Label("File changed since this sequence last played it. Now \(SequenceView.clock(now.frameCount, rate: now.sampleRate)).",
                      systemImage: "exclamationmark.triangle.fill")
                if entry.endTrimPastEnd(of: now) { Text("The end trim lies past the new end; the track ends with the file.") }
                Text("Clears once you have played the track through.").foregroundStyle(Color.tapeSecondary)
            }
            .font(.system(size: 11)).foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }

    private func editTrim(_ change: @escaping (inout SequenceEntry) -> Void) {
        let id = entry.id
        document.editSequence("Trim") { $0.updateEntry(id, change) }
    }

    private func fade(_ title: String, _ fade: Fade, _ end: EditOperations.FadeEnd) -> some View {
        HStack {
            Text(title).foregroundStyle(Color.tapeSecondary)
            Spacer()
            TextField("", value: fadeLength(fade, end), format: .number.precision(.fractionLength(0...1)))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 56)
            Text("ms").foregroundStyle(Color.tapeSecondary)
            Picker("", selection: fadeShape(fade, end)) {
                ForEach(FadeShape.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .frame(width: 96)
        }
        .font(.system(size: 12))
    }

    private func fadeLength(_ fade: Fade, _ end: EditOperations.FadeEnd) -> Binding<Double> {
        let id = entry.id, file = self.file, rate = self.rate
        let document = self.document
        return Binding(get: { Double(fade.length) / rate * 1000 }, set: { ms in
            let frames = Int64((ms / 1000 * file.sampleRate).rounded())
            document.editSequence(end == .fadeIn ? "Fade In" : "Fade Out") { s in
                s.updateEntry(id) { e in e.setFade(end, length: frames, file: file) }
            }
        })
    }

    private func fadeShape(_ fade: Fade, _ end: EditOperations.FadeEnd) -> Binding<FadeShape> {
        let id = entry.id
        let document = self.document
        return Binding(get: { fade.shape }, set: { shape in
            document.editSequence("Fade Shape") { s in
                s.updateEntry(id) { e in
                    if end == .fadeIn {
                        e.fadeIn.shape = shape
                        e.fadeIn.blend = 0
                    } else {
                        e.fadeOut.shape = shape
                        e.fadeOut.blend = 0
                    }
                }
            }
        })
    }
}
