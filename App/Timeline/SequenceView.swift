import AppKit
import TapeCore

/// Columns of the sequence list, shared by the header and the rows.
struct SequenceColumns {
    static let padding: CGFloat = 16
    var number: ClosedRange<CGFloat>
    var title: ClosedRange<CGFloat>
    var wave: ClosedRange<CGFloat>
    var length: ClosedRange<CGFloat>
    var gap: ClosedRange<CGFloat>
    var loudness: ClosedRange<CGFloat>
    var truePeak: ClosedRange<CGFloat>

    init(width: CGFloat) {
        func column(_ x: inout CGFloat, _ w: CGFloat, space: CGFloat = 10) -> ClosedRange<CGFloat> {
            defer { x += w + space }
            return x...(x + w)
        }
        var x = Self.padding
        number = column(&x, 34)
        title = column(&x, min(300, max(150, width * 0.22)), space: 14)
        let right: CGFloat = 382 + Self.padding
        wave = column(&x, max(80, width - x - right - 14), space: 14)
        length = column(&x, 92)
        gap = column(&x, 72)
        loudness = column(&x, 88)
        truePeak = column(&x, 80)
    }
}

/// Sequence view: header, the list of tracks in a scroll view, and a footer with the total length.
@MainActor
final class SequenceView: NSView {
    let editor: EditorController
    let list: SequenceListView
    private let scroll = NSScrollView()
    private var drawnFooter = ""

    static let headerHeight: CGFloat = 26
    static let footerHeight: CGFloat = 30

    /// Files dropped on the view, before item `index` (nil: at the end).
    var onDrop: ([URL], Int?) -> Bool {
        get { list.onDrop }
        set { list.onDrop = newValue }
    }

    init(editor: EditorController) {
        self.editor = editor
        list = SequenceListView(editor: editor)
        super.init(frame: .zero)
        wantsLayer = true
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.contentView.postsBoundsChangedNotifications = true
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: 0, y: Self.headerHeight, width: bounds.width,
                              height: max(0, bounds.height - Self.headerHeight - Self.footerHeight))
        list.fitSize(to: scroll.contentSize)
        needsDisplay = true
    }

    /// Called every display frame while the view is shown.
    func refresh() {
        list.fitSize(to: scroll.contentSize)
        list.refresh()
        let footer = footerText
        if footer != drawnFooter { setNeedsDisplay(NSRect(x: 0, y: bounds.height - Self.footerHeight, width: bounds.width, height: Self.footerHeight)) }
    }

    /// Left, middle and right of the footer, joined by "|".
    private var footerText: String {
        let seq = editor.sequence
        let n = seq.entries.count
        guard n > 0 else { return "" }
        let t = editor.sequenceTimeline
        let sides = seq.isSided ? " · \(seq.sides.count) sides" : ""
        let doc = editor.document
        let measured = seq.entries.filter { doc.sequenceMeasurement(for: $0) != nil || doc.isMissing($0) }.count
        let measuring = measured < n && doc.sequenceMeasuring != nil ? " · Measuring \(measured + 1) of \(n)" : ""
        let match = editor.matchLoudness ? "MATCH LOUDNESS ON · listening only, numbers and export unchanged" : ""
        return "\(n) track\(n == 1 ? "" : "s")\(sides)\(measuring)|\(match)|Total \(Self.clock(t.length, rate: t.rate)) with gaps"
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.timeline.setFill()
        bounds.fill()
        let cols = SequenceColumns(width: bounds.width)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                                                    .foregroundColor: Theme.secondaryText]
        func label(_ text: String, _ col: ClosedRange<CGFloat>, right: Bool = false) {
            let size = (text as NSString).size(withAttributes: attrs)
            let x = right ? col.upperBound - size.width : col.lowerBound
            (text as NSString).draw(at: NSPoint(x: x, y: (Self.headerHeight - size.height) / 2), withAttributes: attrs)
        }
        label("#", cols.number)
        label("TITLE", cols.title)
        label("WAVEFORM", cols.wave)
        label("LENGTH", cols.length, right: true)
        label("GAP AFTER", cols.gap, right: true)
        label("LOUDNESS", cols.loudness, right: true)
        label("TRUE PEAK", cols.truePeak, right: true)
        Theme.separator.setFill()
        NSRect(x: 0, y: Self.headerHeight - 1, width: bounds.width, height: 1).fill()

        let footer = NSRect(x: 0, y: bounds.height - Self.footerHeight, width: bounds.width, height: Self.footerHeight)
        Theme.chrome.setFill()
        footer.fill()
        Theme.separator.setFill()
        NSRect(x: 0, y: footer.minY, width: bounds.width, height: 1).fill()
        let text = footerText
        drawnFooter = text
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return }
        let left: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Theme.secondaryText]
        let right: [NSAttributedString.Key: Any] = [.font: Theme.monoDigits(12, weight: .medium), .foregroundColor: Theme.primaryText]
        (parts[0] as NSString).draw(at: NSPoint(x: SequenceColumns.padding, y: footer.minY + 8), withAttributes: left)
        let size = (parts[2] as NSString).size(withAttributes: right)
        (parts[2] as NSString).draw(at: NSPoint(x: bounds.width - SequenceColumns.padding - size.width, y: footer.minY + 7),
                                    withAttributes: right)
        if !parts[1].isEmpty {
            let badge: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.white]
            let s = (parts[1] as NSString).size(withAttributes: badge)
            let r = NSRect(x: (bounds.width - s.width) / 2 - 8, y: footer.minY + 6, width: s.width + 16, height: 18)
            Theme.accent.setFill()
            NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9).fill()
            (parts[1] as NSString).draw(at: NSPoint(x: r.minX + 8, y: r.minY + (18 - s.height) / 2), withAttributes: badge)
        }
    }

    /// m:ss, or h:mm:ss from an hour on.
    static func clock(_ frames: Int64, rate: Double) -> String {
        let s = Int64((Double(max(frames, 0)) / max(rate, 1)).rounded(.down))
        return s >= 3600 ? String(format: "%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%lld:%02lld", s / 60, s % 60)
    }
}

/// The rows: one per track, a header per side; selection, reorder by drag, Finder drops, click to play, trims and
/// fades on the waveform, titles and gaps edited in place.
@MainActor
final class SequenceListView: NSView, NSTextFieldDelegate, NSViewToolTipOwner {
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let r = row(at: point), case let .track(e) = r.kind, let entry = editor.sequence.entry(e.id) else { return "" }
        return toolTip(entry) ?? ""
    }

    let editor: EditorController
    var onDrop: ([URL], Int?) -> Bool = { _, _ in false }
    /// Locate or Replace File for a track's master or pre-master (the window shows the open panel).
    var onLocate: (UUID, SequenceVersion) -> Void = { _, _ in }
    /// One file dropped onto the middle of a track row (the window asks: pre-master or new master).
    var onDropOnRow: (UUID, URL) -> Void = { _, _ in }

    static let trackHeight: CGFloat = 66
    static let sideHeight: CGFloat = 32

    struct Row {
        enum Kind {
            /// The header of a side: above side A (no item) or a side break.
            case side(SideSummary?)
            case track(SequenceEntry)
        }
        var kind: Kind
        /// Index in the sequence's items; nil for the header above side A.
        var itemIndex: Int?
        var itemID: UUID?
        var rect: NSRect
        var slot: SequenceTimeline.Slot?
        var number: String
        var entry: SequenceEntry? {
            if case let .track(e) = kind { return e }
            return nil
        }
    }

    private(set) var rows: [Row] = []
    private var builtFrom: (sequence: TapeSequence, timeline: SequenceTimeline, width: CGFloat)?
    /// Waveform paths by entry and version: the active one filled, the other as an outline in the zoomed views.
    private var waveforms: [WaveSlot: (key: WaveKey, path: CGPath)] = [:]
    private var drawn: DrawnState?
    private var lastPlayingRow: UUID?
    private var lastCursor: UUID?
    private var hoverRow: UUID?
    /// Buttons on a row's status line.
    enum RowAction: Equatable {
        case locate(SequenceVersion)
        /// The offset set by hand is right for the changed files.
        case confirm
        /// Align Pre-master…
        case align
        /// The playhead a few seconds before where master and pre-master differ.
        case goToDifference
        /// The difference is heard and meant (this pair of files only).
        case confirmDifference

        var title: String {
            switch self {
            case .locate: return "Locate…"
            case .confirm, .confirmDifference: return "Confirm"
            case .align: return "Align…"
            case .goToDifference: return "Go To"
            }
        }
    }
    private var actionRects: [UUID: [(rect: NSRect, action: RowAction)]] = [:]
    /// Locate, Confirm or Align… on a row's status line (the window does them).
    var onRowAction: (UUID, RowAction) -> Void = { _, _ in }
    /// The row a single dragged file would land on (as its pre-master or new master).
    private var dropRow: UUID? {
        didSet { if oldValue != dropRow { needsDisplay = true } }
    }

    private struct WaveSlot: Hashable {
        var entry: UUID
        var version: SequenceVersion
        var outline: Bool
    }
    /// What a drag on a handle or gap shows next to the pointer.
    private var dragHint: (text: String, at: NSPoint)?

    private struct WaveKey: Equatable {
        var version: UUID
        var size: CGSize
        var window: ClosedRange<Int64>
    }

    private struct DrawnState: Equatable {
        var revision: Int
        var selection: Set<UUID>
        var playing: Bool
        var playingRow: UUID?
        var playheadX: Int
        var insertion: Int?
        var loading: Int
        var zoom: EditorController.SequenceZoom?
        var matchLoudness: Bool
        var measuring: SequenceMeasurementKey?
        var measured: Int
        var version: SequenceVersion
        var aligning: UUID?
    }

    enum Handle: Hashable {
        case trimStart, trimEnd
        case fade(EditOperations.FadeEnd)
        case shape(EditOperations.FadeEnd)
    }

    private enum Press {
        case none
        /// On a row outside the waveform; becomes a reorder once the pointer travels.
        case row(id: UUID, down: NSPoint, collapse: Bool)
        case wave(id: UUID)
        case reorder
        case handle(id: UUID, handle: Handle, down: NSPoint, startValue: Double)
        case gap(id: UUID, down: NSPoint, start: Double, moved: Bool)
    }

    private var press = Press.none
    /// Where a reorder drag or a Finder drop would insert, as an item index.
    private var insertion: Int? {
        didSet { if oldValue != insertion { needsDisplay = true } }
    }

    // In-place editing of a title or a gap.
    enum Editing: Equatable { case title(UUID), gap(UUID) }
    private(set) var editing: Editing?
    let field = NSTextField()
    private var cancelled = false
    /// The title as typed, so the export name under it follows each key.
    private var liveTitle: String?

    init(editor: EditorController) {
        self.editor = editor
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
        field.isBordered = true
        field.bezelStyle = .squareBezel
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = Theme.chrome
        field.textColor = Theme.primaryText
        field.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        field.delegate = self
        field.isHidden = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    // MARK: Layout

    private var contentHeight: CGFloat { (rows.last?.rect.maxY ?? 0) + 24 }

    func fitSize(to size: NSSize) {
        rebuildRowsIfNeeded(width: size.width)
        let target = NSSize(width: size.width, height: max(size.height, contentHeight))
        if frame.size != target { setFrameSize(target) }
    }

    private func rebuildRowsIfNeeded(width: CGFloat) {
        let sequence = editor.sequence, timeline = editor.sequenceTimeline
        if let b = builtFrom, b.sequence == sequence, b.timeline == timeline, b.width == width { return }
        builtFrom = (sequence, timeline, width)
        let numbers = sequence.numbers(bySide: true)
        let slots = Dictionary(timeline.slots.map { ($0.entryID, $0) }, uniquingKeysWith: { a, _ in a })
        let sides = timeline.sides(sequence)
        let byBreak = Dictionary(sides.compactMap { s in s.breakID.map { ($0, s) } }, uniquingKeysWith: { a, _ in a })
        var y: CGFloat = 4
        var out: [Row] = []
        if sequence.isSided, let first = sides.first {
            out.append(Row(kind: .side(first), itemIndex: nil, itemID: nil,
                           rect: NSRect(x: 0, y: y, width: width, height: Self.sideHeight), slot: nil, number: ""))
            y += Self.sideHeight
        }
        for (i, item) in sequence.items.enumerated() {
            switch item {
            case let .track(entry):
                out.append(Row(kind: .track(entry), itemIndex: i, itemID: item.id,
                               rect: NSRect(x: 0, y: y, width: width, height: Self.trackHeight), slot: slots[item.id],
                               number: numbers[item.id] ?? ""))
                y += Self.trackHeight
            case .sideBreak:
                out.append(Row(kind: .side(byBreak[item.id]), itemIndex: i, itemID: item.id,
                               rect: NSRect(x: 0, y: y, width: width, height: Self.sideHeight), slot: nil, number: ""))
                y += Self.sideHeight
            }
        }
        rows = out
        removeAllToolTips()
        for row in out where row.entry != nil { addToolTip(row.rect, owner: self, userData: nil) }
        if let editing { placeField(for: editing) }
        needsDisplay = true
    }

    /// The row's files and how sure Tape is of its pre-master's offset; nil for a row without a pre-master.
    func toolTip(_ entry: SequenceEntry) -> String? {
        guard let p = entry.premaster else { return nil }
        let doc = editor.document
        var lines = ["Master: \(doc.currentFile(entry).fileName)", "Pre-master: \(p.file.fileName)"]
        switch doc.premasterStatus(entry) {
        case .none: break
        case .missing: lines.append("Pre-master missing")
        case .aligning: lines.append("Finding the offset…")
        case .notAligned: lines.append("Not aligned: the row plays its master")
        case let .check(offset):
            lines.append(String(format: "Offset %+.4f s, set by hand; a file changed since: check alignment", offset))
        case let .closeCall(offset, other):
            lines.append(String(format: "Check alignment: two positions fit almost equally, %+.4f s (plays) and %+.4f s", offset, other))
            if let gap = p.closeCall?.gap { lines.append(String(format: "Fit %.3f better at the first", gap)) }
        case let .aligned(offset, byHand):
            lines.append(String(format: "Offset %+.4f s, %@", offset, byHand ? "set by hand" : "found"))
        }
        if let c = p.confidence {
            lines.append(String(format: "%@ score %.2f (clear from %.2f)", p.setByHand ? "Last automatic match:" : "Match",
                                c, PremasterAlignment.clearConfidence))
        }
        switch doc.premasterDifference(entry) {
        case let .differs(d)?: lines.append(d.confirmed ? "Differs \(d.place), confirmed for these files" : d.warning.prefix(1).uppercased() + d.warning.dropFirst())
        case .clean?: lines.append("Follows the master throughout")
        case .checking?: lines.append("Checking against the master…")
        case .failed?: lines.append("Could not check against the master")
        case nil: break
        }
        return lines.joined(separator: "\n")
    }

    func row(at p: NSPoint) -> Row? { rows.first { $0.rect.minY <= p.y && p.y < $0.rect.maxY } }

    func rowRect(_ id: UUID) -> NSRect? { rows.first { $0.itemID == id }?.rect }

    /// The row of sequence item `index`.
    func row(item index: Int) -> Row? { rows.first { $0.itemIndex == index } }

    func waveRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width)
        return NSRect(x: cols.wave.lowerBound, y: row.minY + 9, width: cols.wave.upperBound - cols.wave.lowerBound,
                      height: row.height - 18)
    }

    func titleRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width)
        return NSRect(x: cols.title.lowerBound - 3, y: row.minY + 7, width: cols.title.upperBound - cols.title.lowerBound + 6, height: 22)
    }

    /// The gap's text, on the line between this track and the next.
    func gapRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width)
        return NSRect(x: cols.gap.lowerBound, y: row.maxY - 11, width: cols.gap.upperBound - cols.gap.lowerBound, height: 20)
    }

    /// The item index a drop at `y` inserts before.
    func insertionIndex(atY y: CGFloat) -> Int {
        for row in rows where y < row.rect.midY {
            if let i = row.itemIndex { return i }
            return 0
        }
        return editor.sequence.items.count
    }

    // MARK: Waveform geometry

    /// The part of the file the waveform shows, playback frames: all of it, or 15 s at the start or end of what plays.
    func window(for row: Row) -> ClosedRange<Int64> {
        guard let slot = row.slot else { return 0...1 }
        let total = max(slot.sourceFrames, 1)
        guard let zoom = editor.sequenceZoom, zoom.entryID == row.itemID else { return 0...total }
        let rate = editor.sequenceTimeline.rate
        let span = Int64(EditorController.SequenceZoom.seconds * rate), margin = Int64(2 * rate)
        if zoom.atEnd {
            let hi = min(total, slot.sourceIn + slot.length + margin)
            return max(0, hi - span)...max(hi, 1)
        }
        let lo = max(0, slot.sourceIn - margin)
        return lo...max(min(total, lo + span), lo + 1)
    }

    private func x(_ frame: Int64, window w: ClosedRange<Int64>, in wave: NSRect) -> CGFloat {
        wave.minX + wave.width * CGFloat(Double(frame - w.lowerBound) / Double(max(w.upperBound - w.lowerBound, 1)))
    }

    private func playbackFrame(atX px: CGFloat, window w: ClosedRange<Int64>, in wave: NSRect) -> Int64 {
        let t = Double((px - wave.minX) / max(wave.width, 1))
        return w.lowerBound + Int64((t * Double(w.upperBound - w.lowerBound)).rounded())
    }

    /// Playback frames to the file's own frames.
    private func fileFrame(_ playback: Int64, file: SequenceFile) -> Int64 {
        let ratio = file.sampleRate / max(editor.sequenceTimeline.rate, 1)
        return ratio == 1 ? playback : Int64((Double(playback) * ratio).rounded())
    }

    /// Where a row's handles sit: trim edges and fade corners at the top of the waveform, shape points on the curves.
    func handlePoints(_ row: Row) -> [Handle: NSPoint] {
        guard let slot = row.slot else { return [:] }
        let wave = waveRect(in: row.rect), w = window(for: row)
        let a = x(slot.sourceIn, window: w, in: wave), b = x(slot.sourceIn + slot.length, window: w, in: wave)
        let inset = TimelineLayout.handleSize / 2 + 1
        let fi = x(slot.sourceIn + slot.fadeIn.length, window: w, in: wave)
        let fo = x(slot.sourceIn + slot.length - slot.fadeOut.length, window: w, in: wave)
        var out: [Handle: NSPoint] = [
            .trimStart: NSPoint(x: a, y: wave.midY), .trimEnd: NSPoint(x: b, y: wave.midY),
            .fade(.fadeIn): NSPoint(x: min(max(fi, a + inset), b - inset), y: wave.minY + inset),
            .fade(.fadeOut): NSPoint(x: max(min(fo, b - inset), a + inset), y: wave.minY + inset),
        ]
        if slot.fadeIn.length > 0 {
            let v = CGFloat(FadeCurves.exactValue(slot.fadeIn, at: 0.5))
            out[.shape(.fadeIn)] = NSPoint(x: (a + fi) / 2, y: wave.maxY - v * wave.height)
        }
        if slot.fadeOut.length > 0 {
            let v = CGFloat(FadeCurves.exactValue(slot.fadeOut, at: 0.5))
            out[.shape(.fadeOut)] = NSPoint(x: (fo + b) / 2, y: wave.maxY - v * wave.height)
        }
        return out
    }

    private func handle(at p: NSPoint, row: Row, option: Bool) -> Handle? {
        let points = handlePoints(row)
        let grab = TimelineLayout.handleSize / 2 + 3
        if option {
            for end in [EditOperations.FadeEnd.fadeIn, .fadeOut] {
                if let q = points[.shape(end)], abs(q.x - p.x) <= grab + 2, abs(q.y - p.y) <= grab + 2 { return .shape(end) }
            }
        }
        for end in [EditOperations.FadeEnd.fadeIn, .fadeOut] {
            if let q = points[.fade(end)], abs(q.x - p.x) <= grab, abs(q.y - p.y) <= grab { return .fade(end) }
        }
        let wave = waveRect(in: row.rect)
        guard p.y >= wave.minY, p.y <= wave.maxY else { return nil }
        if let q = points[.trimStart], abs(q.x - p.x) <= TimelineLayout.edgeGrab { return .trimStart }
        if let q = points[.trimEnd], abs(q.x - p.x) <= TimelineLayout.edgeGrab { return .trimEnd }
        return nil
    }

    // MARK: Refresh

    func refresh() {
        let e = editor
        let state = currentState()
        if state != drawn { needsDisplay = true }
        if e.isPlaying, let playingRow = state.playingRow, playingRow != lastPlayingRow, let r = rowRect(playingRow) {
            scrollToVisible(r.insetBy(dx: 0, dy: -8))
        }
        lastPlayingRow = state.playingRow
        if let cursor = e.sequenceCursor, cursor != lastCursor, let r = rowRect(cursor) { scrollToVisible(r) }
        lastCursor = e.sequenceCursor
    }

    private func currentState() -> DrawnState {
        let e = editor, doc = e.document
        let playingRow = e.isPlaying || e.playhead > 0 ? e.playingSequenceEntry : nil
        return DrawnState(revision: doc.revision, selection: e.sequenceSelection, playing: e.isPlaying,
                          playingRow: playingRow, playheadX: playheadX(), insertion: insertion,
                          loading: doc.sequenceLoading.count, zoom: e.sequenceZoom, matchLoudness: e.matchLoudness,
                          measuring: doc.sequenceMeasuring, measured: doc.sequenceMeasurements.count,
                          version: e.sequenceVersion, aligning: doc.aligningEntry)
    }

    /// The playhead's x in its row's waveform, in half points, or -1 outside every track.
    private func playheadX() -> Int {
        guard let id = editor.playingSequenceEntry, let row = rows.first(where: { $0.itemID == id }),
              let x = playheadX(row: row) else { return -1 }
        return Int(x * 2)
    }

    private func playheadX(row: Row) -> CGFloat? {
        guard let slot = row.slot else { return nil }
        let p = editor.playhead
        guard p >= slot.position, p < slot.end, slot.sourceFrames > 0 else { return nil }
        let wave = waveRect(in: row.rect), w = window(for: row)
        let f = slot.sourceIn + p - slot.position
        guard w.contains(f) else { return nil }
        return x(f, window: w, in: wave)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Theme.timeline.setFill()
        dirtyRect.fill()
        let e = editor, doc = e.document
        let playingRow = e.isPlaying || e.playhead > 0 ? e.playingSequenceEntry : nil
        let issues = e.shownSequenceIssues()
        let byEntry = Dictionary(grouping: issues.filter { $0.entryID != nil }) { $0.entryID! }
        let gains = e.matchLoudness ? e.shownListeningGains() : [:]
        actionRects = [:]
        var trackIndex = 0
        for row in rows {
            if row.entry != nil { trackIndex += 1 }
            guard row.rect.intersects(dirtyRect) else { continue }
            switch row.kind {
            case let .track(entry):
                drawTrack(row, entry: entry, alternate: trackIndex % 2 == 0, playing: playingRow == row.itemID,
                          issues: byEntry[entry.id] ?? [], gain: gains[entry.id])
            case let .side(summary):
                drawSide(row, summary: summary)
            }
        }
        if rows.isEmpty {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.secondaryText,
                                                        .paragraphStyle: style]
            ("Drop finished tracks here, or add them with Command I" as NSString)
                .draw(in: NSRect(x: 0, y: max(60, visibleRect.midY - 40), width: bounds.width, height: 20), withAttributes: attrs)
        }
        if let insertion {
            let y = row(item: insertion)?.rect.minY ?? (rows.last?.rect.maxY ?? 4)
            Theme.accent.setFill()
            NSRect(x: SequenceColumns.padding, y: y - 1, width: bounds.width - 2 * SequenceColumns.padding, height: 2).fill()
        }
        if let hint = dragHint { drawHint(hint.text, at: hint.at) }
        drawn = currentState()
    }

    private func drawHint(_ text: String, at p: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.monoDigits(11), .foregroundColor: Theme.primaryText]
        let size = (text as NSString).size(withAttributes: attrs)
        var r = NSRect(x: p.x + 12, y: p.y - 26, width: size.width + 12, height: size.height + 6)
        r.origin.x = min(r.origin.x, bounds.width - r.width - 4)
        Theme.chrome.setFill()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
        Theme.separator.setStroke()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).stroke()
        (text as NSString).draw(at: NSPoint(x: r.minX + 6, y: r.minY + 3), withAttributes: attrs)
    }

    private func attrs(_ font: NSFont, _ color: NSColor, truncate: Bool = false) -> [NSAttributedString.Key: Any] {
        var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if truncate {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            a[.paragraphStyle] = style
        }
        return a
    }

    private func drawSide(_ row: Row, summary: SideSummary?) {
        let r = row.rect
        if let id = row.itemID, editor.sequenceSelection.contains(id) {
            Theme.accent.withAlphaComponent(Theme.selectionFillAlpha).setFill()
            r.fill()
        }
        Theme.separator.setFill()
        NSRect(x: SequenceColumns.padding, y: r.minY + 1, width: r.width - 2 * SequenceColumns.padding, height: 1).fill()
        guard let summary else {
            ("Side break without tracks" as NSString).draw(at: NSPoint(x: SequenceColumns.padding, y: r.minY + 9),
                                                            withAttributes: attrs(.systemFont(ofSize: 11), Theme.secondaryText))
            return
        }
        let seq = editor.sequence, rate = editor.sequenceTimeline.rate
        let seconds = Double(summary.length) / max(rate, 1)
        let over = seconds > seq.sideTarget.seconds
        let color = over ? Theme.warning : Theme.primaryText
        let title = "Side \(summary.letter)"
        let titleAttrs = attrs(.systemFont(ofSize: 13, weight: .bold), color)
        (title as NSString).draw(at: NSPoint(x: SequenceColumns.padding, y: r.minY + 8), withAttributes: titleAttrs)
        let w = (title as NSString).size(withAttributes: titleAttrs).width
        var length = SequenceView.clock(summary.length, rate: rate)
        length += " of " + SequenceView.clock(Int64(seq.sideTarget.seconds * rate), rate: rate)
        let tracks = summary.entryIDs.count
        length += "   \(tracks) track\(tracks == 1 ? "" : "s")"
        if over { length += String(format: "   %@ over target", SequenceView.clock(Int64((seconds - seq.sideTarget.seconds) * rate), rate: rate)) }
        (length as NSString).draw(at: NSPoint(x: SequenceColumns.padding + w + 12, y: r.minY + 9),
                                  withAttributes: attrs(Theme.monoDigits(12, weight: over ? .semibold : .regular), over ? Theme.warning : Theme.secondaryText))
    }

    private func drawTrack(_ row: Row, entry: SequenceEntry, alternate: Bool, playing: Bool, issues: [SequenceIssue], gain: Double?) {
        let r = row.rect
        let id = entry.id
        let doc = editor.document
        let selected = editor.sequenceSelection.contains(id)
        if selected {
            Theme.accent.withAlphaComponent(Theme.selectionFillAlpha).setFill()
            r.fill()
        } else if alternate {
            Theme.rowAlternate.setFill()
            r.fill()
        }
        if dropRow == id {
            Theme.accent.withAlphaComponent(0.25).setFill()
            r.fill()
            Theme.accent.setStroke()
            NSBezierPath(rect: r.insetBy(dx: 1, dy: 1)).stroke()
        }
        let cols = SequenceColumns(width: r.width)
        let accent = Theme.accent
        let version = editor.shownVersion(entry)
        let file = editor.shownFile(entry)
        let missing = doc.isMissing(entry)

        (row.number as NSString).draw(at: NSPoint(x: cols.number.lowerBound, y: r.minY + 11),
                                      withAttributes: attrs(Theme.monoDigits(13, weight: .semibold), playing ? accent : Theme.primaryText))
        drawVersions(entry, shown: version, at: NSPoint(x: cols.number.lowerBound, y: r.minY + 31))

        let titleWidth = cols.title.upperBound - cols.title.lowerBound
        if editing != .title(id) {
            (entry.title as NSString).draw(in: NSRect(x: cols.title.lowerBound, y: r.minY + 10, width: titleWidth, height: 18),
                                           withAttributes: attrs(.systemFont(ofSize: 13, weight: .medium), Theme.primaryText, truncate: true))
        }
        var shown = entry
        if editing == .title(id), let liveTitle { shown.title = liveTitle }
        (exportName(shown, number: row.number) as NSString)
            .draw(in: NSRect(x: cols.title.lowerBound, y: r.minY + 30, width: titleWidth, height: 14),
                  withAttributes: attrs(.systemFont(ofSize: 10), Theme.secondaryText, truncate: true))
        drawStatus(row, entry: entry, file: file, issues: issues, at: NSRect(x: cols.title.lowerBound, y: r.minY + 45, width: titleWidth, height: 14))

        let wave = waveRect(in: r)
        drawWave(row, entry: entry, version: version, wave: wave, playing: playing, missing: missing,
                 handles: selected || hoverRow == id)

        let rate = editor.sequenceTimeline.rate
        let mono = attrs(Theme.monoDigits(12), Theme.primaryText)
        let small = attrs(Theme.monoDigits(10), Theme.secondaryText)
        if let slot = row.slot {
            drawRight(SequenceView.clock(slot.length, rate: rate), in: cols.length, y: r.minY + 11, attrs: mono)
        }
        drawRight(SequenceChecks.fullFormatText(file), in: cols.length, y: r.minY + 29, attrs: small)

        // The gap sits on the line to the next track: it is the time between the two.
        if let slot = row.slot, slot.index < editor.sequenceTimeline.slots.count - 1 {
            let editingGap = editing == .gap(id)
            if !editingGap {
                let g = gapRect(in: r)
                let text = String(format: "gap %.1f s", entry.gap)
                let a = attrs(Theme.monoDigits(11), Theme.secondaryText)
                let size = (text as NSString).size(withAttributes: a)
                let pill = NSRect(x: g.maxX - size.width - 8, y: g.midY - 8, width: size.width + 8, height: 16)
                Theme.timeline.setFill()
                NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
                Theme.separator.setStroke()
                NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).stroke()
                (text as NSString).draw(at: NSPoint(x: pill.minX + 4, y: pill.midY - size.height / 2), withAttributes: a)
            }
        }

        if missing { return }
        if let m = doc.sequenceMeasurement(for: entry, version) {
            drawRight(m.integratedLUFS.isFinite ? String(format: "%.1f LUFS", m.integratedLUFS) : "– LUFS", in: cols.loudness,
                      y: r.minY + 11, attrs: mono)
            let over = m.truePeakDB > 0
            drawRight(m.truePeakDB.isFinite ? String(format: "%.1f dBTP", m.truePeakDB) : "– dBTP", in: cols.truePeak, y: r.minY + 11,
                      attrs: attrs(Theme.monoDigits(12, weight: over ? .semibold : .regular), over ? Theme.warning : Theme.primaryText))
            let clip = m.clipRuns > 0
            drawRight(m.samplePeakDB.isFinite ? String(format: "%.1f dBFS", m.samplePeakDB) : "", in: cols.truePeak, y: r.minY + 29,
                      attrs: attrs(Theme.monoDigits(10), clip ? Theme.warning : Theme.secondaryText))
        } else {
            let text = doc.isMeasuring(entry, version) ? "measuring" : "…"
            drawRight(text, in: cols.loudness, y: r.minY + 11, attrs: attrs(.systemFont(ofSize: 11), Theme.secondaryText))
        }
        if let gain, gain < -0.05 {
            drawRight(String(format: "heard %.1f dB", gain), in: cols.loudness, y: r.minY + 29,
                      attrs: attrs(Theme.monoDigits(10, weight: .semibold), accent))
        }
    }

    /// "M P" when the row has a pre-master, "M" without; the version heard is bright.
    private func drawVersions(_ entry: SequenceEntry, shown: SequenceVersion, at p: NSPoint) {
        let font = NSFont.systemFont(ofSize: 9, weight: .bold)
        var x = p.x
        for v in SequenceVersion.allCases where v == .master || entry.premaster != nil {
            let text = v == .master ? "M" : "P"
            let on = v == shown
            let a = attrs(font, on ? Theme.primaryText : Theme.secondaryText.withAlphaComponent(0.6))
            let s = (text as NSString).size(withAttributes: a)
            let r = NSRect(x: x, y: p.y, width: s.width + 6, height: s.height + 1)
            if on {
                (v == .premaster ? Theme.accent : NSColor(white: 1, alpha: 0.18)).setFill()
                NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
            }
            (text as NSString).draw(at: NSPoint(x: r.minX + 3, y: r.minY), withAttributes: a)
            x = r.maxX + 2
        }
    }

    /// How a row's pre-master stands, for its status line, and the buttons it offers.
    private func premasterParts(_ entry: SequenceEntry) -> (parts: [(String, NSColor)], actions: [RowAction]) {
        let doc = editor.document
        let onPre = editor.sequenceVersion == .premaster
        var parts: [(String, NSColor)] = []
        let status = doc.premasterStatus(entry)
        if onPre, editor.shownVersion(entry) == .master {
            switch status {
            case .none: return ([("Plays master: no pre-master", Theme.warning)], [])
            case .aligning: return ([("Plays master: pre-master not aligned yet", Theme.warning)], [])
            case .notAligned, .aligned, .check, .closeCall: return ([("Plays master: pre-master not aligned", Theme.warning)], [.align])
            case .missing: parts.append(("Plays master:", Theme.warning))
            }
        }
        switch status {
        case .none:
            break
        case .missing:
            parts.append(("Pre-master missing", Theme.red))
            return (parts, [.locate(.premaster)])
        case .aligning:
            parts.append(("Aligning pre-master…", Theme.secondaryText))
        case .notAligned:
            parts.append(("Not aligned", Theme.warning))
            return (parts, [.align])
        case .check:
            parts.append(("File changed, check alignment", Theme.warning))
            return (parts, [.confirm, .align])
        case let .closeCall(offset, other):
            parts.append(("Check alignment: two positions fit almost equally", Theme.warning))
            parts.append((String(format: "%+.3f s (plays) or %+.3f s", offset, other), Theme.warning))
            return (parts, [.confirm, .align])
        case let .aligned(offset, byHand):
            if case let .changed(now) = doc.premasterFileStates[entry.id] {
                parts.append(("Pre-master changed, now \(SequenceView.clock(now.frameCount, rate: max(now.sampleRate, 1)))", Theme.warning))
            }
            switch doc.premasterDifference(entry) {
            case let .differs(d)? where !d.confirmed:
                return (parts + [(d.warning, Theme.warning)], [.goToDifference, .confirmDifference])
            case let .differs(d)?:
                parts.append((String(format: "pre-master %+.3f s", offset) + (byHand ? " (set by hand)" : ""), Theme.secondaryText))
                parts.append(("difference \(d.place), confirmed", Theme.secondaryText))
                return (parts, [.goToDifference])
            case .checking?:
                parts.append((String(format: "pre-master %+.3f s", offset) + (byHand ? " (set by hand)" : ""), Theme.secondaryText))
                parts.append(("checking against the master…", Theme.secondaryText))
            case .failed?:
                parts.append(("Could not check against the master", Theme.warning))
            case .clean?, nil:
                parts.append((String(format: "pre-master %+.3f s", offset) + (byHand ? " (set by hand)" : ""), Theme.secondaryText))
            }
        }
        return (parts, [])
    }

    /// One line under the export name: file problems first, then check warnings, the pre-master, then the note.
    private func drawStatus(_ row: Row, entry: SequenceEntry, file: SequenceFile, issues: [SequenceIssue], at rect: NSRect) {
        let state = editor.fileState(entry)
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        var parts: [(String, NSColor)] = []
        var actions: [RowAction] = []
        switch state {
        case .missing:
            parts.append(("File missing", Theme.red))
            actions.append(.locate(.master))
        case let .changed(now):
            let rate = max(now.sampleRate, 1)
            parts.append(("File changed, now \(SequenceView.clock(now.frameCount, rate: rate))", Theme.warning))
        default:
            break
        }
        let pre = premasterParts(entry)
        actions += pre.actions
        parts += pre.parts
        for issue in issues {
            switch issue.kind {
            case .missingFile, .changedSinceListened: continue
            default: parts.append((issue.detail, Theme.warning))
            }
        }
        if !entry.note.isEmpty, !parts.contains(where: { $0.1 != Theme.secondaryText }) { parts.append((entry.note, Theme.secondaryText)) }
        guard !parts.isEmpty || !actions.isEmpty else { return }
        let text = NSMutableAttributedString()
        for (i, part) in parts.enumerated() {
            if i > 0 { text.append(NSAttributedString(string: " · ", attributes: attrs(font, Theme.secondaryText))) }
            text.append(NSAttributedString(string: part.0, attributes: attrs(font, part.1)))
        }
        var r = rect
        actionRects[entry.id] = []
        for action in actions.reversed() {
            let l = NSAttributedString(string: action.title, attributes: attrs(.systemFont(ofSize: 10, weight: .semibold), Theme.accent))
            let lw = l.size().width + 10
            let lr = NSRect(x: r.maxX - lw, y: r.minY - 1, width: lw, height: 15)
            Theme.accent.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: lr, xRadius: 3, yRadius: 3).fill()
            l.draw(at: NSPoint(x: lr.minX + 5, y: lr.minY + 1))
            actionRects[entry.id, default: []].append((lr, action))
            r.size.width -= lw + 4
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        text.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawRight(_ text: String, in col: ClosedRange<CGFloat>, y: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: col.upperBound - size.width, y: y), withAttributes: attrs)
    }

    /// The export name under a track's title, with the title as typed while it is being edited.
    func exportName(for id: UUID) -> String? {
        guard let row = rows.first(where: { $0.itemID == id }), var entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return nil }
        if editing == .title(id), let liveTitle { entry.title = liveTitle }
        return exportName(entry, number: row.number)
    }

    /// The file name the export writes for this track, with the export's track pattern.
    private func exportName(_ entry: SequenceEntry, number: String) -> String {
        let s = editor.sequence, options = PremasterOptions.remembered
        let nr = options.numberBySide ? number : (s.numbers(bySide: false)[entry.id] ?? number)
        return PremasterNaming.name(options.trackPattern, nr: nr, artist: s.artist, album: s.album,
                                    title: entry.title, side: s.sideLetters[entry.id] ?? "") + ".wav"
    }

    /// The whole file's waveform (or 15 s of it when zoomed); what the trims leave out is dimmed. Fade curves over it,
    /// handles on the selected or hovered row, the playhead while this track plays.
    /// The sequence's playback frames are the master's; a pre-master's waveform is read `offset` later in its own file,
    /// so the same musical moment sits at the same x in both.
    private func shift(_ entry: SequenceEntry, _ version: SequenceVersion) -> Int64 {
        guard version == .premaster, let offset = entry.premaster?.offset else { return 0 }
        return Int64((offset * editor.sequenceTimeline.rate).rounded())
    }

    private func waveFile(_ entry: SequenceEntry, _ version: SequenceVersion) -> SequenceFile? {
        version == .premaster ? editor.document.take(entry, .premaster)?.file : editor.document.currentFile(entry)
    }

    private func drawWave(_ row: Row, entry: SequenceEntry, version: SequenceVersion, wave: NSRect, playing: Bool, missing: Bool,
                          handles: Bool) {
        let doc = editor.document
        let file = waveFile(entry, version) ?? doc.currentFile(entry)
        let id = file.versionID
        Theme.control.setFill()
        NSBezierPath(roundedRect: wave, xRadius: 3, yRadius: 3).fill()
        NSColor(white: 1, alpha: 0.06).setFill()
        NSRect(x: wave.minX, y: wave.midY.rounded(), width: wave.width, height: 1).fill()
        let note = attrs(.systemFont(ofSize: 11), Theme.secondaryText)
        if missing {
            ("File missing: \(entry.file.path)" as NSString).draw(in: wave.insetBy(dx: 8, dy: wave.height / 2 - 8),
                                                                    withAttributes: attrs(.systemFont(ofSize: 11), Theme.red, truncate: true))
            return
        }
        guard let slot = row.slot, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = window(for: row)
        let a = x(slot.sourceIn, window: w, in: wave)
        let b = x(slot.sourceIn + slot.length, window: w, in: wave)
        let zoomed = editor.sequenceZoom?.entryID == row.itemID
        let other: SequenceVersion = version == .master ? .premaster : .master
        if zoomed, let otherFile = waveFile(entry, other), entry.premaster?.offset != nil,
           let outline = waveform(row, file: otherFile, version: other, outline: true, size: wave.size,
                                  window: (w.lowerBound + shift(entry, other))...(w.upperBound + shift(entry, other))) {
            ctx.saveGState()
            ctx.clip(to: wave)
            ctx.translateBy(x: wave.minX, y: wave.minY)
            ctx.addPath(outline)
            ctx.setStrokeColor((other == .premaster ? Theme.accent : NSColor.white).withAlphaComponent(0.7).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
            ctx.restoreGState()
        }
        let s = shift(entry, version)
        if let path = waveform(row, file: file, version: version, outline: false, size: wave.size,
                               window: (w.lowerBound + s)...(w.upperBound + s)) {
            ctx.saveGState()
            ctx.clip(to: wave)
            ctx.translateBy(x: wave.minX, y: wave.minY)
            ctx.addPath(path)
            ctx.setFillColor(NSColor(white: 1, alpha: 0.18).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.clip(to: NSRect(x: a, y: wave.minY, width: max(0, b - a), height: wave.height).intersection(wave))
            ctx.translateBy(x: wave.minX, y: wave.minY)
            ctx.addPath(path)
            let tint = version == .premaster ? Theme.accent.blended(withFraction: 0.45, of: .white) ?? Theme.accent
                : NSColor(white: 1, alpha: 0.55)
            ctx.setFillColor((playing ? Theme.accent : tint).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        } else {
            let text = doc.sequenceLoading.contains(id) ? "Building waveform"
                : doc.sequenceFailures[id].map { "Cannot read: \($0)" } ?? ""
            (text as NSString).draw(at: NSPoint(x: wave.minX + 8, y: wave.midY - 7), withAttributes: note)
        }

        ctx.saveGState()
        ctx.clip(to: wave)
        drawFade(slot.fadeIn, from: a, to: x(slot.sourceIn + slot.fadeIn.length, window: w, in: wave), rising: true, wave: wave, ctx: ctx)
        drawFade(slot.fadeOut, from: x(slot.sourceIn + slot.length - slot.fadeOut.length, window: w, in: wave), to: b, rising: false,
                 wave: wave, ctx: ctx)
        ctx.restoreGState()

        // Trim edges: the played part's bounds.
        let edge = handles ? NSColor.white : NSColor(white: 1, alpha: 0.35)
        edge.setFill()
        for ex in [a, b] where ex >= wave.minX - 1 && ex <= wave.maxX + 1 {
            NSRect(x: ex.rounded() - (ex == b ? 1 : 0), y: wave.minY, width: 1, height: wave.height).fill()
        }
        if handles {
            let points = handlePoints(row)
            let size = TimelineLayout.handleSize
            for key in [Handle.fade(.fadeIn), .fade(.fadeOut)] {
                guard let p = points[key], wave.insetBy(dx: -2, dy: -2).contains(p) else { continue }
                let r = NSRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
                NSColor.white.setFill()
                r.fill()
                NSColor.black.setStroke()
                NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
            if NSEvent.modifierFlags.contains(.option) {
                for key in [Handle.shape(.fadeIn), .shape(.fadeOut)] {
                    guard let p = points[key], wave.contains(p) else { continue }
                    let r = NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
                    NSColor.white.setFill()
                    NSBezierPath(ovalIn: r).fill()
                }
            }
        }

        if let zoom = editor.sequenceZoom, zoom.entryID == row.itemID {
            let label = zoom.atEnd ? "Last 15 s" : "First 15 s"
            let la = attrs(.systemFont(ofSize: 9, weight: .bold), NSColor.black)
            let s = (label as NSString).size(withAttributes: la)
            let r = NSRect(x: wave.maxX - s.width - 10, y: wave.minY + 3, width: s.width + 8, height: s.height + 2)
            Theme.range.setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            (label as NSString).draw(at: NSPoint(x: r.minX + 4, y: r.minY + 1), withAttributes: la)
        }

        // The status line under the title is too narrow for a close call's two offsets.
        if case let .closeCall(offset, other) = doc.premasterStatus(entry) {
            let label = String(format: "Check alignment: two positions fit almost equally · %+.3f s (plays) or %+.3f s", offset, other)
            let la = attrs(.systemFont(ofSize: 10, weight: .semibold), NSColor.black, truncate: true)
            let s = (label as NSString).size(withAttributes: la)
            let r = NSRect(x: wave.minX + 6, y: wave.minY + 3, width: min(s.width + 8, wave.width - 12), height: s.height + 2)
            Theme.warning.setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            (label as NSString).draw(in: r.insetBy(dx: 4, dy: 1), withAttributes: la)
        }

        if let px = playheadX(row: row) {
            Theme.playhead.setFill()
            NSRect(x: px.rounded(), y: wave.minY - 3, width: 1, height: wave.height + 6).fill()
        }
    }

    /// Darkens what a fade takes away and draws its curve, as the timeline does.
    private func drawFade(_ fade: Fade, from x0: CGFloat, to x1: CGFloat, rising: Bool, wave: NSRect, ctx: CGContext) {
        guard fade.length > 0, x1 - x0 >= 1 else { return }
        let steps = max(8, Int(x1 - x0) / 2)
        let curve = CGMutablePath()
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let g = FadeCurves.exactValue(fade, at: rising ? t : 1 - t)
            let p = CGPoint(x: x0 + (x1 - x0) * CGFloat(t), y: wave.maxY - CGFloat(g) * wave.height)
            if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
        }
        let shade = curve.mutableCopy()!
        shade.addLine(to: CGPoint(x: x1, y: wave.minY))
        shade.addLine(to: CGPoint(x: x0, y: wave.minY))
        shade.closeSubpath()
        ctx.addPath(shade)
        ctx.setFillColor(NSColor(white: 0, alpha: 0.45).cgColor)
        ctx.fillPath()
        ctx.addPath(curve)
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.85).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
    }

    /// Filled min and max columns of `window` (playback frames of the file), one per point, at the origin; or their
    /// outline, for the version not heard.
    private func waveform(_ row: Row, file: SequenceFile, version: SequenceVersion, outline: Bool, size: CGSize,
                          window w: ClosedRange<Int64>) -> CGPath? {
        guard let entryID = row.itemID else { return nil }
        let id = file.versionID
        guard let peaks = editor.document.sequenceSources[id]?.peaks else { return nil }
        let key = WaveKey(version: id, size: size, window: w)
        let slot = WaveSlot(entry: entryID, version: version, outline: outline)
        if let cached = waveforms[slot], cached.key == key { return cached.path }
        let columns = Int(size.width)
        guard columns > 0, peaks.frameCount > 0 else { return nil }
        let fpc = Double(w.upperBound - w.lowerBound) / Double(columns)
        let level = peaks.levelIndex(framesPerColumn: fpc) ?? 0
        var mins = [Float](repeating: 0, count: columns), maxs = [Float](repeating: 0, count: columns)
        var lo = [Float](repeating: .greatestFiniteMagnitude, count: columns)
        var hi = [Float](repeating: -.greatestFiniteMagnitude, count: columns)
        for c in 0..<peaks.channelCount {
            peaks.columns(start: Double(w.lowerBound), framesPerColumn: fpc, count: columns, channel: c, level: level, mins: &mins, maxs: &maxs)
            for i in 0..<columns where mins[i] <= maxs[i] {
                lo[i] = min(lo[i], mins[i])
                hi[i] = max(hi[i], maxs[i])
            }
        }
        let mid = size.height / 2
        let path = CGMutablePath()
        func top(_ i: Int) -> CGFloat { mid - CGFloat(min(hi[i], 1)) * mid * 0.95 }
        func bottom(_ i: Int) -> CGFloat { mid - CGFloat(max(lo[i], -1)) * mid * 0.95 }
        if outline {
            // One closed contour per stretch the file covers.
            var i = 0
            while i < columns {
                guard lo[i] <= hi[i] else { i += 1; continue }
                var j = i
                while j + 1 < columns, lo[j + 1] <= hi[j + 1] { j += 1 }
                path.move(to: CGPoint(x: CGFloat(i), y: top(i)))
                for k in i...j { path.addLine(to: CGPoint(x: CGFloat(k) + 0.5, y: top(k))) }
                for k in stride(from: j, through: i, by: -1) { path.addLine(to: CGPoint(x: CGFloat(k) + 0.5, y: bottom(k))) }
                path.closeSubpath()
                i = j + 1
            }
        } else {
            for i in 0..<columns where lo[i] <= hi[i] {
                path.addRect(CGRect(x: CGFloat(i), y: top(i), width: 1, height: max(1, bottom(i) - top(i))))
            }
        }
        waveforms[slot] = (key, path)
        return path
    }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let row = row(at: p)
        let hover = row?.entry != nil ? row?.itemID : nil
        if hover != hoverRow {
            hoverRow = hover
            needsDisplay = true
        }
        if let row, row.entry != nil, let h = handle(at: p, row: row, option: event.modifierFlags.contains(.option)) {
            switch h {
            case .trimStart, .trimEnd: NSCursor.resizeLeftRight.set()
            case .fade: NSCursor.resizeLeftRight.set()
            case .shape: NSCursor.resizeUpDown.set()
            }
        } else if let row, row.entry != nil, gapRect(in: row.rect).contains(p) {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverRow != nil {
            hoverRow = nil
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if editing != nil { commitEditing() }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags
        let command = flags.contains(.command), shift = flags.contains(.shift)
        guard let row = row(at: p), let id = row.itemID else {
            if !command && !shift { editor.deselectSequenceRows() }
            press = .none
            return
        }
        if let entry = row.entry, !command, !shift {
            if let hit = actionRects[id]?.first(where: { $0.rect.contains(p) }) {
                press = .none
                if case let .locate(version) = hit.action { onLocate(id, version) } else { onRowAction(id, hit.action) }
                return
            }
            // Gap on the line below the row: drag up and down, double click to type.
            if row.slot.map({ $0.index < editor.sequenceTimeline.slots.count - 1 }) == true, gapRect(in: row.rect).contains(p) {
                if event.clickCount >= 2 {
                    press = .none
                    beginEditing(.gap(id))
                    return
                }
                editor.beginSequenceDrag()
                press = .gap(id: id, down: p, start: entry.gap, moved: false)
                return
            }
            if row.slot != nil, !editor.document.isMissing(entry), let h = handle(at: p, row: row, option: flags.contains(.option)) {
                if !editor.sequenceSelection.contains(id) { editor.clickSequenceRow(id, command: false, shift: false) }
                let start: Double
                if case let .shape(end) = h { start = EditOperations.continuous(end == .fadeIn ? entry.fadeIn : entry.fadeOut) } else { start = 0 }
                editor.beginSequenceDrag()
                press = .handle(id: id, handle: h, down: p, startValue: start)
                return
            }
            if event.clickCount >= 2, titleRect(in: row.rect).contains(p) {
                press = .none
                editor.clickSequenceRow(id, command: false, shift: false)
                beginEditing(.title(id))
                return
            }
            let wave = waveRect(in: row.rect)
            if let slot = row.slot, wave.contains(p), editor.document.sequenceSources[editor.shownFile(entry).versionID] != nil {
                if !editor.sequenceSelection.contains(id) { editor.clickSequenceRow(id, command: false, shift: false) }
                press = .wave(id: id)
                editor.playSequence(from: frame(at: p, row: row, slot: slot))
                return
            }
        }
        let selected = editor.sequenceSelection.contains(id)
        if !selected || command || shift { editor.clickSequenceRow(id, command: command, shift: shift) }
        press = .row(id: id, down: p, collapse: selected && !command && !shift)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch press {
        case let .wave(id):
            guard let row = rows.first(where: { $0.itemID == id }), let slot = row.slot else { return }
            editor.scrub(to: frame(at: p, row: row, slot: slot))
        case let .row(_, down, _):
            guard hypot(p.x - down.x, p.y - down.y) > 4, !editor.sequenceSelection.isEmpty else { return }
            press = .reorder
            insertion = insertionIndex(atY: p.y)
        case .reorder:
            autoscroll(with: event)
            insertion = insertionIndex(atY: convert(event.locationInWindow, from: nil).y)
        case let .handle(id, handle, down, startValue):
            dragHandle(id: id, handle: handle, down: down, startValue: startValue, to: p, event: event)
        case let .gap(id, down, start, _):
            let value = max(0, ((start + Double(down.y - p.y) * 0.05) * 10).rounded() / 10)
            editor.updateSequenceDrag { $0.updateEntry(id) { $0.gap = value } }
            press = .gap(id: id, down: down, start: start, moved: true)
            dragHint = (String(format: "gap %.1f s", value), p)
            needsDisplay = true
        case .none:
            break
        }
    }

    private func dragHandle(id: UUID, handle: Handle, down: NSPoint, startValue: Double, to p: NSPoint, event: NSEvent) {
        guard let row = rows.first(where: { $0.itemID == id }), let entry = row.entry else { return }
        let file = editor.document.currentFile(entry)
        let wave = waveRect(in: row.rect), w = window(for: row)
        let frame = fileFrame(min(max(playbackFrame(atX: p.x, window: w, in: wave), 0), row.slot?.sourceFrames ?? 0), file: file)
        let rate = max(file.sampleRate, 1)
        func time(_ f: Int64) -> String { String(format: "%.3f s", Double(f) / rate) }
        let base = editor.sequenceAtDragStart.entry(id) ?? entry
        var hint = ""
        switch handle {
        case .trimStart:
            editor.updateSequenceDrag { $0.updateEntry(id) { $0.setTrimStart(frame, file: file) } }
            hint = "Start " + time(editor.sequence.entry(id)?.trimStart ?? frame)
        case .trimEnd:
            editor.updateSequenceDrag { $0.updateEntry(id) { $0.setTrimEnd(frame, file: file) } }
            let e = editor.sequence.entry(id)
            hint = "End " + time(e?.trimEnd ?? file.frameCount) + (e?.trimEnd == nil ? " (file end)" : "")
        case let .fade(end):
            let end0 = base.trimEnd ?? file.frameCount
            let length = end == .fadeIn ? frame - base.trimStart : end0 - frame
            editor.updateSequenceDrag { $0.updateEntry(id) { $0.setFade(end, length: max(0, length), file: file) } }
            let e = editor.sequence.entry(id)
            let f = end == .fadeIn ? e?.fadeIn : e?.fadeOut
            hint = (end == .fadeIn ? "Fade in " : "Fade out ") + String(format: "%.0f ms", Double(f?.length ?? 0) / rate * 1000)
        case let .shape(end):
            let value = min(max(startValue + Double(down.y - p.y) / 40, 0), 3)
            let (shape, blend) = EditOperations.shape(continuous: value)
            editor.updateSequenceDrag {
                $0.updateEntry(id) { e in
                    if end == .fadeIn { e.fadeIn.shape = shape; e.fadeIn.blend = blend } else { e.fadeOut.shape = shape; e.fadeOut.blend = blend }
                }
            }
            hint = TimelineMetalView.shapeText(Fade(length: 1, shape: shape, blend: blend))
        }
        dragHint = (hint, p)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch press {
        case let .wave(id):
            if let row = rows.first(where: { $0.itemID == id }), let slot = row.slot {
                editor.scrub(to: frame(at: p, row: row, slot: slot), final: true)
            }
        case let .row(id, _, collapse):
            if collapse { editor.clickSequenceRow(id, command: false, shift: false) }
        case .reorder:
            if let insertion { editor.moveSelectedSequenceRows(to: insertion) }
            insertion = nil
        case let .handle(_, handle, _, _):
            let name: String
            switch handle {
            case .trimStart, .trimEnd: name = "Trim"
            case .fade(.fadeIn): name = "Fade In"
            case .fade(.fadeOut): name = "Fade Out"
            case .shape: name = "Fade Shape"
            }
            editor.endSequenceDrag(name)
        case let .gap(id, _, _, moved):
            editor.endSequenceDrag("Gap")
            if !moved, !editor.sequenceSelection.contains(id) { editor.clickSequenceRow(id, command: false, shift: false) }
        case .none:
            break
        }
        press = .none
        if dragHint != nil {
            dragHint = nil
            needsDisplay = true
        }
    }

    /// The sequence frame under `p` in a track's waveform, kept inside the played part.
    private func frame(at p: NSPoint, row: Row, slot: SequenceTimeline.Slot) -> Int64 {
        let wave = waveRect(in: row.rect)
        let source = playbackFrame(atX: min(max(p.x, wave.minX), wave.maxX), window: window(for: row), in: wave)
        let within = min(max(source - slot.sourceIn, 0), max(slot.length - 1, 0))
        return slot.position + within
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        guard let row = row(at: p), let id = row.itemID else { return nil }
        if !editor.sequenceSelection.contains(id) { editor.clickSequenceRow(id, command: false, shift: false) }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id
        }
        if let entry = row.entry {
            add("Edit Title", #selector(menuEditTitle(_:)))
            add("Edit Gap", #selector(menuEditGap(_:)))
            menu.addItem(.separator())
            add(editor.document.isMissing(entry) ? "Locate Master…" : "Replace Master…", #selector(menuLocate(_:)))
            if entry.premaster == nil {
                add("Set Pre-master…", #selector(menuLocatePremaster(_:)))
            } else {
                add(editor.document.isPremasterMissing(entry) ? "Locate Pre-master…" : "Replace Pre-master…", #selector(menuLocatePremaster(_:)))
                if !editor.document.isPremasterMissing(entry) { add("Align Pre-master…", #selector(menuAlign(_:))) }
                if editor.document.needsCheck(entry) { add("Confirm Alignment", #selector(menuConfirm(_:))) }
                add("Remove Pre-master", #selector(menuRemovePremaster(_:)))
            }
            add("Show in Finder", #selector(menuShowInFinder(_:)))
            menu.addItem(.separator())
            add(editor.sequence.items.indices.contains((row.itemIndex ?? 0) + 1)
                && editor.sequence.items[(row.itemIndex ?? 0) + 1].entry == nil ? "Remove Side Break After" : "Insert Side Break After",
                #selector(menuSideBreak(_:)))
        } else {
            add("Remove Side Break", #selector(menuSideBreak(_:)))
        }
        menu.addItem(.separator())
        add(row.entry != nil ? "Remove from Sequence" : "Delete", #selector(menuRemove(_:)))
        return menu
    }

    @objc private func menuEditTitle(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { beginEditing(.title($0)) } }
    @objc private func menuEditGap(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { beginEditing(.gap($0)) } }
    @objc private func menuLocate(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { onLocate($0, .master) } }
    @objc private func menuLocatePremaster(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { onLocate($0, .premaster) } }
    @objc private func menuRemovePremaster(_ sender: NSMenuItem) { editor.removeSelectedPremasters() }
    @objc private func menuAlign(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { onRowAction($0, .align) } }
    @objc private func menuConfirm(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { onRowAction($0, .confirm) } }
    @objc private func menuSideBreak(_ sender: NSMenuItem) { editor.toggleSideBreak() }
    @objc private func menuRemove(_ sender: NSMenuItem) { editor.removeSelectedSequenceRows() }
    @objc private func menuShowInFinder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let e = editor.sequence.entry(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([editor.shownFile(e).resolvedURL()])
    }

    // MARK: Editing titles and gaps

    /// Starts typing a title or a gap in place. Return or a click elsewhere keeps it, Escape cancels; Tab and
    /// Shift-Tab move to the next or previous track's title (or gap).
    func beginEditing(_ what: Editing) {
        if editing != nil { commitEditing() }
        let id: UUID
        switch what {
        case let .title(i), let .gap(i): id = i
        }
        guard let entry = editor.sequence.entry(id), let rect = rowRect(id) else { return }
        if case .gap = what, rows.first(where: { $0.itemID == id })?.slot.map({ $0.index < editor.sequenceTimeline.slots.count - 1 }) != true {
            return NSSound.beep()
        }
        editing = what
        cancelled = false
        switch what {
        case .title:
            field.stringValue = entry.title
            field.alignment = .left
            field.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            liveTitle = entry.title
        case .gap:
            field.stringValue = String(format: "%.1f", entry.gap)
            field.alignment = .right
            field.font = Theme.monoDigits(11)
            liveTitle = nil
        }
        placeField(for: what)
        field.isHidden = false
        scrollToVisible(rect)
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    private func placeField(for what: Editing) {
        switch what {
        case let .title(id):
            if let r = rowRect(id) { field.frame = titleRect(in: r) }
        case let .gap(id):
            if let r = rowRect(id) {
                let g = gapRect(in: r)
                field.frame = NSRect(x: g.maxX - 70, y: g.midY - 10, width: 70, height: 20)
            }
        }
    }

    /// Keeps what was typed and closes the field.
    func commitEditing() {
        guard let what = editing else { return }
        let text = field.stringValue
        editing = nil
        liveTitle = nil
        field.isHidden = true
        if !cancelled {
            switch what {
            case let .title(id):
                editor.renameSequenceEntry(id, to: text)
            case let .gap(id):
                let cleaned = text.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "s", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let v = Double(cleaned) { editor.setSequenceGap([id], seconds: v) } else { NSSound.beep() }
            }
        }
        if window?.firstResponder === field.currentEditor() || window?.firstResponder === field { window?.makeFirstResponder(self) }
        needsDisplay = true
    }

    func cancelEditing() {
        cancelled = true
        commitEditing()
    }

    func controlTextDidChange(_ obj: Notification) {
        if case .title = editing {
            liveTitle = field.stringValue
            needsDisplay = true
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if editing != nil { commitEditing() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            cancelEditing()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            commitEditing()
            return true
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            guard let what = editing else { return true }
            let forward = selector == #selector(NSResponder.insertTab(_:))
            commitEditing()
            moveEditing(from: what, forward: forward)
            return true
        default:
            return false
        }
    }

    /// The same kind of field on the next or previous track.
    private func moveEditing(from what: Editing, forward: Bool) {
        let ids = editor.sequence.entries.map(\.id)
        let id: UUID
        switch what {
        case let .title(i), let .gap(i): id = i
        }
        guard let i = ids.firstIndex(of: id) else { return }
        let j = i + (forward ? 1 : -1)
        guard ids.indices.contains(j) else { return }
        if case .gap = what, j == ids.count - 1 { return }
        editor.clickSequenceRow(ids[j], command: false, shift: false)
        switch what {
        case .title: beginEditing(.title(ids[j]))
        case .gap: beginEditing(.gap(ids[j]))
        }
    }

    // MARK: Drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dragOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dragOperation(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        insertion = nil
        dropRow = nil
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        insertion = nil
        dropRow = nil
    }

    /// A single file over the middle of a track row lands on that row; elsewhere, and several files, go between rows.
    private func rowTarget(_ files: [URL], at y: CGFloat) -> UUID? {
        guard files.count == 1, let row = row(at: NSPoint(x: 0, y: y)), row.entry != nil else { return nil }
        let inset = row.rect.height * 0.25
        return y > row.rect.minY + inset && y < row.rect.maxY - inset ? row.itemID : nil
    }

    private func dragOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        let files = FileDropView.droppedFiles(sender)
        guard !files.isEmpty else {
            insertion = nil
            dropRow = nil
            return []
        }
        let y = convert(sender.draggingLocation, from: nil).y
        dropRow = rowTarget(files, at: y)
        insertion = dropRow == nil ? insertionIndex(atY: y) : nil
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = FileDropView.droppedFiles(sender)
        let y = convert(sender.draggingLocation, from: nil).y
        let target = rowTarget(files, at: y)
        let index = insertionIndex(atY: y)
        insertion = nil
        dropRow = nil
        guard !files.isEmpty else { return false }
        if let target, let url = files.first {
            onDropOnRow(target, url)
            return true
        }
        return onDrop(files, index)
    }
}
