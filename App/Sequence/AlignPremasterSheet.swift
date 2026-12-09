import AppKit
import SwiftUI
import TapeCore

/// Align Pre-master… (or Align Clean…): one row's master and pre-master (or clean version) stacked at the same
/// musical time. The lower one is dragged, typed or nudged into place; Find Again runs the automatic match. Nothing
/// changes until Set Offset (or Confirm).
@MainActor
final class AlignSession: ObservableObject {
    let editor: EditorController
    let entryID: UUID
    /// `.premaster` or `.clean`.
    let version: SequenceVersion
    /// Seconds: where the master's first sample lies in the pre-master.
    @Published var offset: Double
    /// The view: master time (seconds from the master's first sample) at the left edge, and seconds across.
    @Published var viewStart: Double
    @Published var span: Double
    @Published private(set) var finding = false
    /// The last automatic match: from the row, or from Find Again in this sheet.
    @Published private(set) var match: (offset: Double, confidence: Double)?
    /// The second place of that match when it was a close call.
    @Published private(set) var other: Double?
    /// Find Again ran here and its offset was taken (until moved by hand again).
    @Published private(set) var usesFound = false
    @Published private(set) var error: String?
    let original: Double?
    let originalByHand: Bool
    let needsCheck: Bool
    private var found: PremasterAlignment.Match?

    static let spans: [Double] = [30, 10, 2, 0.5, 0.1, 0.02]

    init?(editor: EditorController, entryID: UUID, version: SequenceVersion = .premaster) {
        let doc = editor.document
        guard let e = editor.sequence.entry(entryID), let p = e.source(version), doc.currentFile(e, version) != nil else { return nil }
        self.editor = editor
        self.entryID = entryID
        self.version = version
        original = p.offset
        originalByHand = p.setByHand
        needsCheck = doc.needsCheck(e, version)
        offset = p.offset ?? 0
        if let o = p.offset, let c = p.confidence { match = (o, c) }
        if !p.setByHand { other = p.closeCall?.other }
        let rate = max(doc.currentFile(e).sampleRate, 1)
        viewStart = max(0, Double(e.trimStart) / rate - 0.25)
        span = 2
    }

    var entry: SequenceEntry? { editor.sequence.entry(entryID) }
    var masterFile: SequenceFile? { entry.map { editor.document.currentFile($0) } }
    var premasterFile: SequenceFile? { entry.flatMap { editor.document.currentFile($0, version) } }
    var rate: Double { editor.sequenceTimeline.rate }

    func loaded(_ file: SequenceFile?) -> LoadedSource? { file.flatMap { editor.document.sequenceSources[$0.versionID] } }

    var changed: Bool { original.map { abs($0 - offset) > 1e-7 } ?? true }

    /// Set Offset, Confirm or Done.
    var applyTitle: String {
        if changed { return usesFound ? "Use Found Offset" : "Set Offset" }
        return needsCheck ? "Confirm" : "Done"
    }

    func nudge(ms: Double) { setByHand(offset + ms / 1000) }

    func setByHand(_ value: Double) {
        offset = (value * 1e6).rounded() / 1e6
        usesFound = false
    }

    func zoom(_ steps: Int) {
        let i = Self.spans.firstIndex(of: span) ?? 2
        let j = min(max(i + steps, 0), Self.spans.count - 1)
        let center = viewStart + span / 2
        span = Self.spans[j]
        viewStart = center - span / 2
    }

    /// Places the view at the master's start, middle or end (of the played part).
    func show(_ place: Int) {
        guard let e = entry, let m = masterFile else { return }
        let r = max(m.sampleRate, 1)
        let start = Double(e.trimStart) / r, end = Double(e.trimEnd ?? m.frameCount) / r
        switch place {
        case 0: viewStart = start - span * 0.1
        case 1: viewStart = (start + end) / 2 - span / 2
        default: viewStart = end - span * 0.9
        }
    }

    func findAgain() {
        guard let e = entry, !finding else { return }
        finding = true
        error = nil
        Task {
            do {
                let m = try await editor.document.findOffset(e, version)
                found = m
                match = (m.offset, m.confidence)
                other = m.alternative
                offset = m.offset
                usesFound = true
            } catch {
                self.error = error.localizedDescription
            }
            finding = false
        }
    }

    /// Writes the result: the found offset as found, one moved here as set by hand, or a confirmation.
    func apply() {
        let doc = editor.document
        if changed {
            if usesFound, let found { doc.applyFoundOffset(entryID, version, found) } else { doc.setPremasterOffset(entryID, version, offset: offset) }
        } else if usesFound, let found {
            doc.applyFoundOffset(entryID, version, found)
        } else if needsCheck {
            doc.confirmAlignment([entryID], version)
        }
    }

    /// Min and max per column of `file` from `time` (master seconds) for `count` columns, reading `shift` seconds later
    /// in the file: from the peak pyramid when columns are wide, from the samples when they are narrow.
    func columns(_ file: SequenceFile?, shift: Double, count: Int) -> (lo: [Float], hi: [Float], framesPerColumn: Double)? {
        guard let loaded = loaded(file), count > 0 else { return nil }
        let r = rate
        let start = (viewStart + shift) * r
        let fpc = span * r / Double(count)
        var lo = [Float](repeating: .greatestFiniteMagnitude, count: count), hi = [Float](repeating: -.greatestFiniteMagnitude, count: count)
        if fpc >= 64 {
            let peaks = loaded.peaks
            let level = peaks.levelIndex(framesPerColumn: fpc) ?? 0
            var mins = [Float](repeating: 0, count: count), maxs = [Float](repeating: 0, count: count)
            for c in 0..<peaks.channelCount {
                peaks.columns(start: start, framesPerColumn: fpc, count: count, channel: c, level: level, mins: &mins, maxs: &maxs)
                for i in 0..<count where mins[i] <= maxs[i] {
                    lo[i] = min(lo[i], mins[i])
                    hi[i] = max(hi[i], maxs[i])
                }
            }
        } else {
            let first = Int64(start.rounded(.down)), n = Int((fpc * Double(count)).rounded(.up)) + 2
            let buffer = SampleBuffer(channelCount: loaded.source.channelCount, capacity: n)
            loaded.source.read(start: first, count: n, into: buffer, offset: 0)
            for c in 0..<loaded.source.channelCount {
                let ch = buffer.channels[c]
                for i in 0..<count {
                    let a = Int(Double(i) * fpc + (start - Double(first))), b = max(a + 1, Int(Double(i + 1) * fpc + (start - Double(first))))
                    for k in a..<min(b, n) {
                        lo[i] = min(lo[i], ch[k])
                        hi[i] = max(hi[i], ch[k])
                    }
                }
            }
        }
        return (lo, hi, fpc)
    }
}

struct AlignPremasterSheet: View {
    @ObservedObject var session: AlignSession
    let close: (Bool) -> Void
    @State private var dragStart: Double?
    @State private var panStart: Double?
    @State private var typed = ""
    @FocusState private var lanesFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Align \(session.version.title): \(session.entry?.title ?? "")").font(.headline)
            Text("Drag the \(session.version.word) (below) until it lines up with the master (above). Arrow keys move it by 1 ms, "
                 + "with Shift by 10 ms. Nothing is shifted or stretched: this only says where the master's first sample lies in the \(session.version.word).")
                .font(.system(size: 11)).foregroundStyle(Color.tapeSecondary).fixedSize(horizontal: false, vertical: true)
            lanes
            controls
            matchLine
            HStack {
                if let e = session.error { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
                Spacer()
                Button("Cancel") { close(false) }.keyboardShortcut(.cancelAction)
                Button(session.applyTitle) {
                    session.apply()
                    close(true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 920)
        .onAppear {
            typed = Self.ms(session.offset)
            lanesFocused = true
        }
        .onChange(of: session.offset) { _, v in typed = Self.ms(v) }
    }

    static func ms(_ seconds: Double) -> String { String(format: "%+.3f", seconds * 1000) }

    private var lanes: some View {
        GeometryReader { geo in
            Canvas { ctx, size in draw(ctx, size) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let perPoint = session.span / max(geo.size.width, 1)
                    if g.startLocation.y > geo.size.height / 2 {
                        if dragStart == nil { dragStart = session.offset }
                        session.setByHand((dragStart ?? 0) - Double(g.translation.width) * perPoint)
                    } else {
                        if panStart == nil { panStart = session.viewStart }
                        session.viewStart = (panStart ?? 0) - Double(g.translation.width) * perPoint
                    }
                }.onEnded { _ in
                    dragStart = nil
                    panStart = nil
                })
        }
        .frame(height: 300)
        .background(Color(nsColor: Theme.control))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .focusable()
        .focused($lanesFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let step = press.modifiers.contains(.shift) ? 10.0 : 1.0
            // Right moves the pre-master later on screen: its music then meets the master's earlier.
            session.nudge(ms: press.key == .rightArrow ? -step : step)
            return .handled
        }
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let half = size.height / 2
        let count = Int(size.width)
        func lane(_ file: SequenceFile?, shift: Double, top: CGFloat, color: Color, label: String) {
            let mid = top + half / 2
            ctx.fill(Path(CGRect(x: 0, y: mid, width: size.width, height: 0.5)), with: .color(.white.opacity(0.1)))
            if let cols = session.columns(file, shift: shift, count: count) {
                // Each lane at its own peak in view: a master is louder, the shapes are what line up.
                var peak: Float = 0
                for i in 0..<count where cols.lo[i] <= cols.hi[i] { peak = max(peak, abs(cols.lo[i]), abs(cols.hi[i])) }
                let scale = half * 0.45 / CGFloat(max(peak, 1e-4))
                var path = Path()
                if cols.framesPerColumn < 2 {
                    // Single samples: a line through them.
                    for i in 0..<count where cols.lo[i] <= cols.hi[i] {
                        let y = mid - CGFloat((cols.lo[i] + cols.hi[i]) / 2) * scale
                        if path.isEmpty { path.move(to: CGPoint(x: CGFloat(i), y: y)) } else { path.addLine(to: CGPoint(x: CGFloat(i), y: y)) }
                    }
                    ctx.stroke(path, with: .color(color), lineWidth: 1.2)
                } else {
                    for i in 0..<count where cols.lo[i] <= cols.hi[i] {
                        let t = mid - CGFloat(cols.hi[i]) * scale, b = mid - CGFloat(cols.lo[i]) * scale
                        path.addRect(CGRect(x: CGFloat(i), y: t, width: 1, height: max(1, b - t)))
                    }
                    ctx.fill(path, with: .color(color))
                }
            } else {
                ctx.draw(Text("Loading…").font(.system(size: 11)).foregroundColor(.secondary), at: CGPoint(x: size.width / 2, y: mid))
            }
            ctx.draw(Text(label + "  (scaled to its peak)").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary),
                     at: CGPoint(x: 8, y: top + 10), anchor: .leading)
        }
        lane(session.masterFile, shift: 0, top: 0, color: .white.opacity(0.75), label: "MASTER  \(session.masterFile?.fileName ?? "")")
        lane(session.premasterFile, shift: session.offset, top: half, color: Color(nsColor: Theme.accent),
             label: "\(session.version.title.uppercased())  \(session.premasterFile?.fileName ?? "")  (drag)")
        ctx.fill(Path(CGRect(x: 0, y: half, width: size.width, height: 1)), with: .color(.white.opacity(0.25)))
        // Time marks, master time.
        let step = Self.tickStep(session.span)
        var t = (session.viewStart / step).rounded(.up) * step
        while t < session.viewStart + session.span {
            let x = CGFloat((t - session.viewStart) / session.span) * size.width
            ctx.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)), with: .color(.white.opacity(0.08)))
            ctx.draw(Text(Self.timeLabel(t, step: step)).font(.system(size: 9).monospacedDigit()).foregroundColor(.secondary),
                     at: CGPoint(x: x + 3, y: size.height - 8), anchor: .leading)
            t += step
        }
    }

    static func tickStep(_ span: Double) -> Double {
        for s in [0.001, 0.002, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10] where span / s <= 10 { return s }
        return 10
    }

    static func timeLabel(_ t: Double, step: Double) -> String {
        step < 0.01 ? String(format: "%.3f s", t) : step < 0.1 ? String(format: "%.2f s", t) : String(format: "%.1f s", t)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Text("Offset").foregroundStyle(Color.tapeSecondary)
            TextField("", text: $typed)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 100)
                .onSubmit {
                    let cleaned = typed.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "ms", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if let v = Double(cleaned) { session.setByHand(v / 1000) } else { typed = Self.ms(session.offset) }
                    lanesFocused = true
                }
            Text("ms").foregroundStyle(Color.tapeSecondary)
            ForEach([-10.0, -1, 1, 10], id: \.self) { step in
                Button(String(format: "%+.0f", step)) { session.nudge(ms: step) }.help("Move the offset by \(Int(step)) ms")
            }
            Spacer()
            Button("Start") { session.show(0) }
            Button("Middle") { session.show(1) }
            Button("End") { session.show(2) }
            Button { session.zoom(-1) } label: { Image(systemName: "minus.magnifyingglass") }.help("Show more")
            Text(Self.spanText(session.span)).monospacedDigit().frame(width: 52)
            Button { session.zoom(1) } label: { Image(systemName: "plus.magnifyingglass") }.help("Show less, down to single samples")
        }
        .font(.system(size: 12))
        .controlSize(.small)
    }

    static func spanText(_ s: Double) -> String { s >= 1 ? String(format: "%.0f s", s) : String(format: "%.0f ms", s * 1000) }

    private var matchLine: some View {
        HStack(spacing: 10) {
            if session.finding {
                ProgressView().controlSize(.small)
                Text("Finding…").foregroundStyle(Color.tapeSecondary)
            } else if let m = session.match {
                let clear = m.confidence >= PremasterAlignment.clearConfidence
                Text(String(format: "Automatic match: %+.3f ms, score %.2f", m.offset * 1000, m.confidence))
                    .monospacedDigit()
                if let other = session.other {
                    Text(String(format: "two positions fit almost equally; the other is %+.3f ms", other * 1000))
                        .monospacedDigit().foregroundStyle(.orange)
                    Button("Try Other") { session.setByHand(other) }
                        .help("Moves the offset to the second place, to listen. Set Offset keeps it, as set by hand.")
                } else {
                    Text(clear ? String(format: "(clear from %.2f)", PremasterAlignment.clearConfidence)
                             : String(format: "(below %.2f: not trusted)", PremasterAlignment.clearConfidence))
                        .foregroundStyle(clear ? Color.tapeSecondary : .orange)
                }
            } else {
                Text("No automatic match yet.").foregroundStyle(Color.tapeSecondary)
            }
            Spacer()
            if session.needsCheck, !session.changed {
                Text(session.originalByHand ? "A file changed since this offset was set by hand: check it, then Confirm."
                                            : "Check which position is right, then Confirm.").foregroundStyle(.orange)
            } else if session.changed {
                Text(session.usesFound ? "Found again: replaces the offset" : "Set by hand: kept until you change it")
                    .foregroundStyle(Color.tapeSecondary)
            } else if session.originalByHand {
                Text("Set by hand").foregroundStyle(Color.tapeSecondary)
            }
            Button("Find Again") { session.findAgain() }.disabled(session.finding)
                .help("Runs the automatic match again. Its result replaces the offset only when you then press Use Found Offset.")
        }
        .font(.system(size: 12))
        .controlSize(.small)
    }
}
