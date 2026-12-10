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

    static let minTitleWidth: CGFloat = 150

    /// The widest the TRACK column may be dragged or fitted: half the width.
    static func maxTitleWidth(_ width: CGFloat) -> CGFloat { max(minTitleWidth, (width / 2).rounded(.down)) }

    /// `titleWidth`: the TRACK column as dragged, nil for its default.
    init(width: CGFloat, titleWidth: Double? = nil) {
        func column(_ x: inout CGFloat, _ w: CGFloat, space: CGFloat = 10) -> ClosedRange<CGFloat> {
            defer { x += w + space }
            return x...(x + w)
        }
        var x = Self.padding
        number = column(&x, 34)
        let shown = titleWidth.map { min(max(CGFloat($0), Self.minTitleWidth), Self.maxTitleWidth(width)) }
        title = column(&x, shown ?? min(300, max(Self.minTitleWidth, width * 0.22)), space: 14)
        let right: CGFloat = 382 + Self.padding
        wave = column(&x, max(80, width - x - right - 14), space: 14)
        length = column(&x, 92)
        gap = column(&x, 72)
        loudness = column(&x, 88)
        truePeak = column(&x, 80)
    }
}

/// Sequence view: artist and album, the column header, the list of tracks in a scroll view, and a footer with the
/// total length.
@MainActor
final class SequenceView: NSView, NSTextFieldDelegate {
    let editor: EditorController
    let list: SequenceListView
    private let scroll = NSScrollView()
    private var drawnFooter = ""
    /// Artist and album, edited in place with a click: Return confirms, Escape cancels, Tab goes from Artist to Album.
    let artistField = SequenceView.titleField("Artist", weight: .semibold)
    let albumField = SequenceView.titleField("Album", weight: .regular)
    /// The project's sequences and their commands; shown with two or more.
    let sequencePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var shownPopup: [SequenceName] = []
    private var shownPopupActive: UUID?

    static let albumHeight: CGFloat = 36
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
        for f in [artistField, albumField] {
            f.delegate = self
            addSubview(f)
        }
        artistField.nextKeyView = albumField
        sequencePopup.controlSize = .small
        sequencePopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sequencePopup.toolTip = "The sequence shown. Each has its own order, titles, gaps and note; files are shared."
        addSubview(sequencePopup)
        editor.sequenceScroll = (get: { [weak self] in Double(self?.scroll.contentView.bounds.minY ?? 0) },
                                 set: { [weak self] y in
                                     guard let self else { return }
                                     self.list.fitSize(to: self.scroll.contentSize)
                                     let top = min(max(0, y), max(0, self.list.frame.height - self.scroll.contentSize.height))
                                     self.scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
                                     self.scroll.reflectScrolledClipView(self.scroll.contentView)
                                 })
        showAlbum()
    }

    /// The pop-up lists the sequences, the shown one checked, then the commands that make, rename and delete them.
    private func showSequences() {
        let p = editor.document.project
        guard p.sequences != shownPopup || p.activeSequenceID != shownPopupActive || sequencePopup.menu?.items.first?.target == nil else { return }
        shownPopup = p.sequences
        shownPopupActive = p.activeSequenceID
        sequencePopup.isHidden = p.sequences.count < 2
        let menu = NSMenu()
        for s in p.sequences {
            let item = NSMenuItem(title: s.name.isEmpty ? "Untitled" : s.name, action: #selector(MainWindowController.showSequenceItem(_:)),
                                  keyEquivalent: "")
            item.representedObject = s.id
            item.state = s.id == p.activeSequenceID ? .on : .off
            item.target = window?.windowController
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for (title, action) in MainMenu.sequenceCommands {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = window?.windowController
            menu.addItem(item)
        }
        sequencePopup.menu = menu
        sequencePopup.selectItem(at: p.sequences.firstIndex { $0.id == p.activeSequenceID } ?? 0)
        needsLayout = true
    }

    private static func titleField(_ placeholder: String, weight: NSFont.Weight) -> NSTextField {
        let f = NSTextField(string: "")
        f.placeholderString = placeholder
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = .systemFont(ofSize: 15, weight: weight)
        f.textColor = weight == .regular ? Theme.secondaryText : Theme.primaryText
        f.lineBreakMode = .byTruncatingTail
        f.cell?.isScrollable = true
        f.toolTip = "Click to edit. Return confirms, Escape cancels, Tab goes on to the album."
        return f
    }

    /// The fields show the sequence's artist and album, except while one is being edited.
    private func showAlbum() {
        let s = editor.sequence
        if artistField.currentEditor() == nil, artistField.stringValue != s.artist { artistField.stringValue = s.artist }
        if albumField.currentEditor() == nil, albumField.stringValue != s.album { albumField.stringValue = s.album }
    }

    private func commitAlbum(_ field: NSTextField) {
        let v = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if field === artistField, v != editor.sequence.artist { editor.document.editSequence("Artist") { $0.artist = v } }
        if field === albumField, v != editor.sequence.album { editor.document.editSequence("Album") { $0.album = v } }
        field.stringValue = field === artistField ? editor.sequence.artist : editor.sequence.album
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let field = control as? NSTextField else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            field.stringValue = field === artistField ? editor.sequence.artist : editor.sequence.album
            window?.makeFirstResponder(list)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            commitAlbum(field)
            window?.makeFirstResponder(list)
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        commitAlbum(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: The border between TRACK and WAVEFORM

    /// Where the border sits in the column header, with room to grab it.
    var titleBorderRect: NSRect {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        return NSRect(x: cols.title.upperBound + 7 - 4, y: Self.albumHeight, width: 8, height: Self.headerHeight)
    }

    private var borderDrag: (startX: CGFloat, startWidth: CGFloat)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(titleBorderRect, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard titleBorderRect.contains(p) else { return super.mouseDown(with: event) }
        list.commitEditing()
        if event.clickCount == 2 {
            fitTitleColumn()
            return
        }
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        borderDrag = (p.x, cols.title.upperBound - cols.title.lowerBound)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = borderDrag else { return super.mouseDragged(with: event) }
        let p = convert(event.locationInWindow, from: nil)
        setTitleWidth(drag.startWidth + p.x - drag.startX)
    }

    override func mouseUp(with event: NSEvent) {
        guard borderDrag != nil else { return super.mouseUp(with: event) }
        borderDrag = nil
        editor.saveView()
    }

    /// Double-click on the border: as wide as the longest file or export name, up to half the window.
    func fitTitleColumn() {
        setTitleWidth(list.longestNameWidth())
        editor.saveView()
    }

    func setTitleWidth(_ w: CGFloat) {
        let width = min(max(w, SequenceColumns.minTitleWidth), SequenceColumns.maxTitleWidth(bounds.width)).rounded()
        guard editor.sequenceTitleWidth != Double(width) else { return }
        editor.sequenceTitleWidth = Double(width)
        window?.invalidateCursorRects(for: self)
        needsLayout = true
        needsDisplay = true
        list.needsDisplay = true
    }

    override func layout() {
        super.layout()
        let top = Self.albumHeight + Self.headerHeight
        scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top - Self.footerHeight))
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        let artistWidth = min(320, max(140, bounds.width * 0.28))
        artistField.frame = NSRect(x: cols.number.lowerBound - 2, y: 9, width: artistWidth, height: 21)
        sequencePopup.sizeToFit()
        let popupWidth = min(240, max(120, sequencePopup.frame.width))
        sequencePopup.frame = NSRect(x: bounds.width - SequenceColumns.padding - popupWidth, y: 7, width: popupWidth, height: 22)
        let right = sequencePopup.isHidden ? bounds.width - SequenceColumns.padding : sequencePopup.frame.minX - 12
        albumField.frame = NSRect(x: artistField.frame.maxX + 12, y: 9,
                                  width: min(420, max(140, right - artistField.frame.maxX - 12)), height: 21)
        list.fitSize(to: scroll.contentSize)
        if let y = editor.pendingSequenceScroll, list.frame.height > scroll.contentSize.height {
            editor.pendingSequenceScroll = nil
            editor.sequenceScroll?.set(y)
        }
        needsDisplay = true
    }

    /// Called every display frame while the view is shown.
    func refresh() {
        showAlbum()
        showSequences()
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
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                                                    .foregroundColor: Theme.secondaryText]
        func label(_ text: String, _ col: ClosedRange<CGFloat>, right: Bool = false) {
            let size = (text as NSString).size(withAttributes: attrs)
            let x = right ? col.upperBound - size.width : col.lowerBound
            (text as NSString).draw(at: NSPoint(x: x, y: Self.albumHeight + (Self.headerHeight - size.height) / 2), withAttributes: attrs)
        }
        label("#", cols.number)
        label("TRACK", cols.title)
        label("WAVEFORM", cols.wave)
        label("LENGTH", cols.length, right: true)
        label("GAP AFTER", cols.gap, right: true)
        label("LOUDNESS", cols.loudness, right: true)
        label("TRUE PEAK", cols.truePeak, right: true)
        Theme.separator.setFill()
        NSRect(x: 0, y: Self.albumHeight + Self.headerHeight - 1, width: bounds.width, height: 1).fill()
        let border = titleBorderRect
        NSRect(x: border.midX, y: border.minY + 6, width: 1, height: border.height - 12).fill()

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
        if let button = statusButton(at: point) { return button.toolTip }
        if let tip = differenceToolTip(at: point) { return tip }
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
    private var builtFrom: (sequence: TapeSequence, timeline: SequenceTimeline, width: CGFloat, title: Double?, lines: [UUID: Int],
                            panel: EditorController.DifferencePanel?, bars: [UUID: [DifferenceBar]])?
    /// Waveform paths by entry and version: the active one filled, the other as an outline in the zoomed views.
    private var waveforms: [WaveSlot: (key: WaveKey, path: CGPath)] = [:]
    private var drawn: DrawnState?
    private var lastPlayingRow: UUID?
    private var lastCursor: UUID?
    private var lastPanel: EditorController.DifferencePanel?
    private var hoverRow: UUID?
    /// Buttons on a row's status line.
    /// Each but Locate is for the row's pre-master or clean version.
    enum RowAction: Equatable {
        case locate(SequenceVersion)
        /// The offset set by hand is right for the changed files.
        case confirm(SequenceVersion)
        /// Align Pre-master… or Align Clean…
        case align(SequenceVersion)
        /// The playhead a few seconds before where master and pre-master (or clean) differ.
        case goToDifference(SequenceVersion)
        /// The difference is heard and meant (this pair of files only).
        case confirmDifference(SequenceVersion)
        /// Pre-master and clean differ alike: one Go To and one Confirm for both.
        case goToBoth
        case confirmBoth
        /// In the difference view: Replace File… for the version, and Close.
        case replace(SequenceVersion)
        case closeDifference
        /// A click on a span's bar: the difference view of span `span`.
        case showDifference([SequenceVersion], span: Int)

        var title: String {
            switch self {
            case .locate: return "Locate…"
            case .confirm, .confirmDifference, .confirmBoth: return "Confirm"
            case .align: return "Align…"
            case .goToDifference, .goToBoth, .showDifference: return "Go To"
            case let .replace(v): return "Replace \(v.title)…"
            case .closeDifference: return "Close"
            }
        }
    }

    /// Said once in the tooltip of every finding.
    static let comparedText = "Compared with the master every 10 ms: loudness and the balance of the octave bands. "
        + "Limiting, fades and a fixed EQ are ignored."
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
        var aligning: [UUID]?
        var titleKept: Set<UUID>
        var panel: EditorController.DifferencePanel?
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
        let sequence = editor.sequence, timeline = editor.sequenceTimeline, title = editor.sequenceTitleWidth
        let cols = SequenceColumns(width: width, titleWidth: title)
        let lines = Dictionary(sequence.entries.map { ($0.id, statusLineCount($0, width: cols.title.upperBound - cols.title.lowerBound)) },
                               uniquingKeysWith: { a, _ in a })
        let panel = editor.differencePanel
        let barSignature = Dictionary(sequence.entries.map { ($0.id, differenceBars($0)) }, uniquingKeysWith: { a, _ in a })
        if let b = builtFrom, b.sequence == sequence, b.timeline == timeline, b.width == width, b.title == title, b.lines == lines,
           b.panel == panel, b.bars == barSignature { return }
        builtFrom = (sequence, timeline, width, title, lines, panel, barSignature)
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
                // A line more for each status line past the first.
                var height = Self.trackHeight + CGFloat(max(0, (lines[entry.id] ?? 1) - 1)) * Self.statusLineHeight
                if panel?.entryID == entry.id { height += panelHeight(panel!) }
                out.append(Row(kind: .track(entry), itemIndex: i, itemID: item.id,
                               rect: NSRect(x: 0, y: y, width: width, height: height), slot: slots[item.id],
                               number: numbers[item.id] ?? ""))
                y += height
            case .sideBreak:
                out.append(Row(kind: .side(byBreak[item.id]), itemIndex: i, itemID: item.id,
                               rect: NSRect(x: 0, y: y, width: width, height: Self.sideHeight), slot: nil, number: ""))
                y += Self.sideHeight
            }
        }
        rows = out
        removeAllToolTips()
        // The buttons have tooltips of their own, so the row's is put around them.
        for row in out {
            guard let entry = row.entry else { continue }
            let origin = statusOrigin(row.rect)
            var rest = [row.rect]
            for placed in placeStatus(statusLines(entry), width: cols.title.upperBound - cols.title.lowerBound) {
                for b in placed.buttons {
                    let r = b.rect.offsetBy(dx: origin.x, dy: origin.y)
                    addToolTip(r, owner: self, userData: nil)
                    rest = rest.flatMap { Self.subtract(r, from: $0) }
                }
            }
            for bar in placedBars(row, entry) {
                addToolTip(bar.rect, owner: self, userData: nil)
                rest = rest.flatMap { Self.subtract(bar.rect, from: $0) }
            }
            if let panel = panelRect(row) {
                addToolTip(panel, owner: self, userData: nil)
                rest = rest.flatMap { Self.subtract(panel, from: $0) }
            }
            for r in rest where r.width > 0 && r.height > 0 { addToolTip(r, owner: self, userData: nil) }
        }
        if let editing { placeField(for: editing) }
        needsDisplay = true
    }

    /// The row's files and how sure Tape is of its pre-master's and clean version's offsets; nil for a row with
    /// neither.
    func toolTip(_ entry: SequenceEntry) -> String? {
        let versions = SequenceVersion.aligned.filter { entry.source($0) != nil }
        let byHand = Self.titleByHand(entry)
            ? ["Title entered by hand, the file name is \(SequenceEntry.title(for: entry.file)); it stays on Replace File"] : []
        guard !versions.isEmpty else { return byHand.first }
        let doc = editor.document
        var lines = ["Master: \(doc.currentFile(entry).fileName)"]
        for v in versions { lines += toolTip(entry, v) }
        let differs = versions.contains { if case .differs? = doc.premasterDifference(entry, $0) { return true } else { return false } }
        return (lines + byHand + (differs ? [Self.comparedText] : [])).joined(separator: "\n")
    }

    static let exportNameAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10),
                                                                       .foregroundColor: Theme.secondaryText]

    /// The export name as the row shows it in `width`: cut in the middle, so the number at its start and the version
    /// at its end stay.
    static func shownExportName(_ name: String, width: CGFloat) -> String {
        SequenceChecks.middleTruncated(name) { ($0 as NSString).size(withAttributes: exportNameAttributes).width <= width }
    }

    /// A title that is not the master's file name: entered by hand, so Replace File leaves it.
    static func titleByHand(_ entry: SequenceEntry) -> Bool { entry.title != SequenceEntry.title(for: entry.file) }

    /// The quiet mark after a title entered by hand.
    static let byHandMark = "✎"

    private func toolTip(_ entry: SequenceEntry, _ version: SequenceVersion) -> [String] {
        guard let p = entry.source(version) else { return [] }
        let doc = editor.document
        var lines = ["\(version.title): \(p.file.fileName)"]
        switch doc.premasterStatus(entry, version) {
        case .none: break
        case .missing: lines.append("\(version.title) missing")
        case .aligning: lines.append("Finding the offset…")
        case .notAligned: lines.append(version == .clean ? "Not aligned: the row plays another version in Clean" : "Not aligned: the row plays its master")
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
        if version == .clean, let pair = p.alignedVersions, let m = doc.cleanMatches[pair] {
            lines.append(String(format: "Matched against the %@ (master %.2f%@)", m.against.word, m.masterScore,
                                m.premasterScore.map { String(format: ", pre-master %.2f", $0) } ?? ""))
        }
        switch doc.premasterDifference(entry, version) {
        case let .differs(d)?: lines.append(d.confirmed ? "Differs \(d.place), confirmed for these files" : d.warning.prefix(1).uppercased() + d.warning.dropFirst())
        case .clean?: lines.append("Follows the master throughout")
        case .checking?: lines.append("Checking against the master…")
        case .failed?: lines.append("Could not check against the master")
        case nil: break
        }
        return lines
    }

    /// `rect` minus `hole`: up to four rects around it.
    static func subtract(_ hole: NSRect, from rect: NSRect) -> [NSRect] {
        let h = hole.intersection(rect)
        guard !h.isEmpty else { return [rect] }
        return [NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: h.minY - rect.minY),
                NSRect(x: rect.minX, y: h.maxY, width: rect.width, height: rect.maxY - h.maxY),
                NSRect(x: rect.minX, y: h.minY, width: h.minX - rect.minX, height: h.height),
                NSRect(x: h.maxX, y: h.minY, width: rect.maxX - h.maxX, height: h.height)].filter { $0.width > 0 && $0.height > 0 }
    }

    func row(at p: NSPoint) -> Row? { rows.first { $0.rect.minY <= p.y && p.y < $0.rect.maxY } }

    func rowRect(_ id: UUID) -> NSRect? { rows.first { $0.itemID == id }?.rect }

    /// The row of sequence item `index`.
    func row(item index: Int) -> Row? { rows.first { $0.itemIndex == index } }

    func waveRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        return NSRect(x: cols.wave.lowerBound, y: row.minY + 9, width: cols.wave.upperBound - cols.wave.lowerBound,
                      height: Self.trackHeight - 18)
    }

    /// The title field, on line 2 where the export name is.
    func titleRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        return NSRect(x: cols.title.lowerBound - 3, y: row.minY + 27, width: cols.title.upperBound - cols.title.lowerBound + 6, height: 18)
    }

    /// Both lines of the track column, where a double-click edits the title.
    func trackRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        return NSRect(x: cols.title.lowerBound - 3, y: row.minY + 7, width: cols.title.upperBound - cols.title.lowerBound + 6, height: 38)
    }

    /// The row's two lines: the file name (without extension) of the version the switch shows, or of the file the
    /// row plays without it; then the name the export writes for the version on the switch, with the ✎ when the
    /// title was entered by hand, or in orange that the row has no file of that version (`noVersion`).
    func rowLines(_ entry: SequenceEntry, number: String) -> (file: String, exportName: String, noVersion: Bool, byHand: Bool) {
        let name = exportName(entry, number: number)
        return (editor.shownFile(entry).baseName, name ?? Self.noVersionText(editor.sequenceVersion), name == nil, Self.titleByHand(entry))
    }

    /// The TRACK column as wide as its longest line 1 or line 2 (with the ✎) over every row.
    func longestNameWidth() -> CGFloat {
        let fileAttrs = attrs(.systemFont(ofSize: 13, weight: .medium), Theme.primaryText)
        let mark = (Self.byHandMark as NSString).size(withAttributes: Self.exportNameAttributes).width + 4
        var widest: CGFloat = 0
        for row in rows {
            guard let entry = row.entry else { continue }
            let l = rowLines(entry, number: row.number)
            widest = max(widest, (l.file as NSString).size(withAttributes: fileAttrs).width,
                         (l.exportName as NSString).size(withAttributes: Self.exportNameAttributes).width + (l.byHand ? mark : 0))
        }
        return ceil(widest) + 6
    }

    static func noVersionText(_ version: SequenceVersion) -> String { version == .clean ? "no clean" : "no pre-master yet" }

    /// The gap's text, on the line between this track and the next.
    func gapRect(in row: NSRect) -> NSRect {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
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
        if let panel = e.differencePanel, panel != lastPanel {
            fitSize(to: NSSize(width: bounds.width, height: enclosingScrollView?.contentSize.height ?? bounds.height))
            if let r = rowRect(panel.entryID) { scrollToVisible(r) }
        }
        lastPanel = e.differencePanel
    }

    private func currentState() -> DrawnState {
        let e = editor, doc = e.document
        let playingRow = e.isPlaying || e.playhead > 0 ? e.playingSequenceEntry : nil
        return DrawnState(revision: doc.revision, selection: e.sequenceSelection, playing: e.isPlaying,
                          playingRow: playingRow, playheadX: playheadX(), insertion: insertion,
                          loading: doc.sequenceLoading.count, zoom: e.sequenceZoom, matchLoudness: e.matchLoudness,
                          measuring: doc.sequenceMeasuring, measured: doc.sequenceMeasurements.count,
                          version: e.sequenceVersion, aligning: doc.aligningPair, titleKept: doc.titleKept, panel: e.differencePanel)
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
        let gains = e.matchLoudness ? e.shownListeningGains() : [:]
        actionRects = [:]
        var trackIndex = 0
        for row in rows {
            if row.entry != nil { trackIndex += 1 }
            guard row.rect.intersects(dirtyRect) else { continue }
            switch row.kind {
            case let .track(entry):
                drawTrack(row, entry: entry, alternate: trackIndex % 2 == 0, playing: playingRow == row.itemID,
                          gain: gains[entry.id])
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

    private func drawTrack(_ row: Row, entry: SequenceEntry, alternate: Bool, playing: Bool, gain: Double?) {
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
        let cols = SequenceColumns(width: r.width, titleWidth: editor.sequenceTitleWidth)
        let accent = Theme.accent
        let version = editor.shownVersion(entry)
        let file = editor.shownFile(entry)
        let missing = doc.isMissing(entry)

        (row.number as NSString).draw(at: NSPoint(x: cols.number.lowerBound, y: r.minY + 11),
                                      withAttributes: attrs(Theme.monoDigits(13, weight: .semibold), playing ? accent : Theme.primaryText))
        drawVersions(entry, shown: version, at: NSPoint(x: cols.number.lowerBound, y: r.minY + 31))

        let titleWidth = cols.title.upperBound - cols.title.lowerBound
        let lines = rowLines(entry, number: row.number)
        let fileAttrs = attrs(.systemFont(ofSize: 13, weight: .medium), Theme.primaryText)
        let fileName = SequenceChecks.middleTruncated(lines.file) { ($0 as NSString).size(withAttributes: fileAttrs).width <= titleWidth }
        (fileName as NSString).draw(in: NSRect(x: cols.title.lowerBound, y: r.minY + 10, width: titleWidth, height: 18), withAttributes: fileAttrs)
        // While the title is edited, the field holds only the title; the export name comes back on confirm.
        if editing != .title(id) {
            var width = titleWidth
            let m = attrs(.systemFont(ofSize: 10), Theme.secondaryText.withAlphaComponent(0.55))
            if lines.byHand { width -= (Self.byHandMark as NSString).size(withAttributes: m).width + 4 }
            let name = Self.shownExportName(lines.exportName, width: width)
            var nameAttrs = Self.exportNameAttributes
            if lines.noVersion { nameAttrs[.foregroundColor] = Theme.warning }
            (name as NSString).draw(in: NSRect(x: cols.title.lowerBound, y: r.minY + 30, width: width, height: 14),
                                    withAttributes: nameAttrs)
            if lines.byHand {
                let x = cols.title.lowerBound + ceil((name as NSString).size(withAttributes: Self.exportNameAttributes).width) + 4
                (Self.byHandMark as NSString).draw(at: NSPoint(x: x, y: r.minY + 30), withAttributes: m)
            }
        }
        drawStatus(entry, at: statusOrigin(r), width: titleWidth)

        let wave = waveRect(in: r)
        drawWave(row, entry: entry, version: version, wave: wave, playing: playing, missing: missing,
                 handles: selected || hoverRow == id)
        if !missing { drawDifferenceBars(row, entry) }
        if let panel = editor.differencePanel, panel.entryID == id { drawDifferencePanel(row, entry, panel) }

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
            drawRight(SequenceChecks.truePeakText(m.truePeakDB), in: cols.truePeak, y: r.minY + 11,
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

    /// "M P C", "M P", "M C" or "M": the versions the row has; the version heard is bright.
    private func drawVersions(_ entry: SequenceEntry, shown: SequenceVersion, at p: NSPoint) {
        let font = NSFont.systemFont(ofSize: 9, weight: .bold)
        var x = p.x
        for v in SequenceVersion.allCases where v == .master || entry.source(v) != nil {
            let text = v == .master ? "M" : v == .premaster ? "P" : "C"
            let on = v == shown
            let a = attrs(font, on ? Theme.primaryText : Theme.secondaryText.withAlphaComponent(0.6))
            let s = (text as NSString).size(withAttributes: a)
            let r = NSRect(x: x, y: p.y, width: s.width + 6, height: s.height + 1)
            if on {
                (v != .master ? Theme.accent : NSColor(white: 1, alpha: 0.18)).setFill()
                NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
            }
            (text as NSString).draw(at: NSPoint(x: r.minX + 3, y: r.minY), withAttributes: a)
            x = r.maxX + 2
        }
    }

    private var issuesCache: (key: [Int], byEntry: [UUID: [SequenceIssue]])?

    /// The checks' findings by row, worked out again when the document, the switch or a measurement changes.
    private var issuesByEntry: [UUID: [SequenceIssue]] {
        let doc = editor.document
        let key = [doc.revision, SequenceVersion.allCases.firstIndex(of: editor.sequenceVersion) ?? 0, doc.sequenceMeasurements.count,
                   editor.matchLoudness ? 1 : 0]
        if let c = issuesCache, c.key == key { return c.byEntry }
        let byEntry = Dictionary(grouping: editor.shownSequenceIssues().filter { $0.entryID != nil }) { $0.entryID! }
        issuesCache = (key, byEntry)
        return byEntry
    }

    /// The version whose offset the status line shows: the clean version with the switch on Clean, else the pre-master.
    private var focusVersion: SequenceVersion { editor.sequenceVersion == .clean ? .clean : .premaster }

    /// One line of a row's status: the general one (the file, checks, the note; cut at its end), or one version's
    /// after its badge letter.
    struct StatusLine {
        var badge: SequenceVersion?
        /// Wordings from the longest to the shortest. The first that fits beside the buttons shows; the shortest
        /// wraps onto more lines rather than cut a time.
        var wordings: [[(String, NSColor)]]
        var actions: [RowAction]
        /// The whole text, for the buttons' tooltips.
        var full: String
        /// The row's own line (title kept, file missing, warnings): cut at its end rather than wrapped.
        var general = false

        var hasProblem: Bool { !actions.isEmpty || wordings.first?.contains { $0.1 != Theme.secondaryText } == true }
    }

    /// A status line placed in the TRACK column: `lines` lines high from `y` (from the top of the status).
    struct PlacedStatusLine {
        var line: StatusLine
        var text: NSAttributedString
        var y: CGFloat
        var lines: Int
        var textRect: NSRect
        var buttons: [(rect: NSRect, action: RowAction)]
    }

    static let statusTop: CGFloat = 45
    static let statusLineHeight: CGFloat = 14
    private static let statusFont = NSFont.systemFont(ofSize: 10, weight: .medium)
    private static let badgeWidth: CGFloat = 14
    private static let statusTextLineHeight = NSLayoutManager().defaultLineHeight(for: statusFont)

    /// What the row's status says: the general line, then one line per version that has something to say (the one
    /// in focus always, the other one with a problem).
    func statusLines(_ entry: SequenceEntry) -> [StatusLine] {
        var parts: [(String, NSColor)] = []
        var actions: [RowAction] = []
        if editor.document.titleKept.contains(entry.id) { parts.append(("Title kept: entered by hand", Theme.secondaryText)) }
        switch editor.fileState(entry) {
        case .missing:
            parts.append(("File missing", Theme.red))
            actions.append(.locate(.master))
        case let .changed(now):
            parts.append(("File changed, now \(SequenceView.clock(now.frameCount, rate: max(now.sampleRate, 1)))", Theme.warning))
        default:
            break
        }
        var skip: SequenceVersion?
        if let fallback = fallbackParts(entry) {
            parts += fallback.parts
            actions += fallback.actions
            if fallback.done { skip = editor.sequenceVersion }
        }
        for issue in issuesByEntry[entry.id] ?? [] {
            switch issue.kind {
            case .missingFile, .changedSinceListened: continue
            default: parts.append((issue.detail, Theme.warning))
            }
        }
        var versions: [StatusLine] = []
        if skip == nil, let shared = editor.document.sharedDifference(entry) {
            versions.append(sharedLine(shared.premaster, confirmed: shared.premaster.confirmed && shared.clean.confirmed))
        } else {
            for v in [focusVersion, focusVersion == .clean ? .premaster : .clean] where v != skip && entry.source(v) != nil {
                guard let line = versionLine(entry, v), v == focusVersion || line.hasProblem else { continue }
                versions.append(line)
            }
        }
        let warned = parts.contains { $0.1 != Theme.secondaryText } || versions.contains { $0.hasProblem }
        if !entry.note.isEmpty, !warned { parts.append((entry.note, Theme.secondaryText)) }
        let general = parts.isEmpty && actions.isEmpty ? []
            : [StatusLine(badge: nil, wordings: [parts], actions: actions, full: parts.map(\.0).joined(separator: " · "), general: true)]
        return general + versions
    }

    /// What the row says when the switch is on a version it does not play: "Plays master: no pre-master", "Plays
    /// pre-master: no clean", …. `done`: the status of the version asked for needs nothing more.
    private func fallbackParts(_ entry: SequenceEntry) -> (parts: [(String, NSColor)], actions: [RowAction], done: Bool)? {
        let position = editor.sequenceVersion, shown = editor.shownVersion(entry)
        guard position != .master, shown != position else { return nil }
        let plays = "Plays \(shown.word):"
        let what = position == .clean ? "clean" : "pre-master"
        let neither = position == .clean && shown == .master
            ? (entry.premaster == nil ? " or pre-master" : ", pre-master not aligned") : ""
        switch editor.document.premasterStatus(entry, position) {
        case .none: return ([("\(plays) no \(what)\(neither)", Theme.warning)], [], true)
        case .aligning: return ([("\(plays) \(what) not aligned yet", Theme.warning)], [], true)
        case .notAligned, .aligned, .check, .closeCall:
            return ([("\(plays) \(what) not aligned", Theme.warning)], [.align(position)], true)
        case .missing: return ([(plays, Theme.warning)], [], false)
        }
    }

    /// The pre-master and the clean differ from the master alike: said once, with one Go To and one Confirm.
    private func sharedLine(_ d: PremasterDifference, confirmed: Bool) -> StatusLine {
        let short = d.text.replacingOccurrences(of: "from ", with: "")
        let wordings: [[(String, NSColor)]]
        if confirmed {
            let q = Theme.secondaryText
            wordings = [[("P and C both differ \(d.text), confirmed", q)], [("P, C differ \(short), confirmed", q)], [("P, C \(short), confirmed", q)]]
        } else {
            let w = Theme.warning
            wordings = [[("P and C both differ \(d.text). The master may be the odd one.", w)], [("P and C both differ \(d.text)", w)],
                        [("P, C differ \(short)", w)]]
        }
        return StatusLine(badge: nil, wordings: wordings, actions: confirmed ? [.goToBoth] : [.goToBoth, .confirmBoth],
                          full: (wordings.first ?? []).map(\.0).joined())
    }

    /// One version's line, after its badge: how its offset stands and what differs from the master, from the full
    /// words to the fewest. A time range is in every wording whole.
    private func versionLine(_ entry: SequenceEntry, _ version: SequenceVersion) -> StatusLine? {
        let doc = editor.document
        let w = Theme.warning, quiet = Theme.secondaryText
        var wordings: [[(String, NSColor)]] = []
        var actions: [RowAction] = []
        func offset(_ o: Double, _ byHand: Bool, short: Bool) -> String {
            String(format: short ? "%+.3f s" : "offset %+.3f s", o) + (byHand ? (short ? ", by hand" : " (set by hand)") : "")
        }
        switch doc.premasterStatus(entry, version) {
        case .none:
            return nil
        case .missing:
            wordings = [[("missing", Theme.red)]]
            actions = [.locate(version)]
        case .aligning:
            wordings = [[("aligning…", quiet)]]
        case .notAligned:
            wordings = [[("not aligned", w)]]
            actions = [.align(version)]
        case .check:
            wordings = [[("file changed, check alignment", w)], [("changed, check alignment", w)]]
            actions = [.confirm(version), .align(version)]
        case let .closeCall(o, other):
            let both = String(format: "%+.3f s (plays) or %+.3f s", o, other)
            wordings = [[("two positions fit almost equally: \(both)", w)], [("two fits: \(both)", w)], [(both, w)]]
            actions = [.confirm(version), .align(version)]
        case let .aligned(o, byHand):
            var changed: [[(String, NSColor)]] = [[]]
            if case let .changed(now) = doc.fileState(entry, version) {
                let length = SequenceView.clock(now.frameCount, rate: max(now.sampleRate, 1))
                changed = [[("changed, now \(length)", w)], [("now \(length)", w)]]
            }
            switch doc.premasterDifference(entry, version) {
            case let .differs(d)? where !d.confirmed:
                let short = d.text.replacingOccurrences(of: "from ", with: "")
                wordings = [[("differs from the master \(d.place)" + (d.toEnd ? ". Probably a different edit." : ""), w)],
                            [("differs from the master \(d.place)", w)], [("differs \(short)", w)]]
                actions = [.goToDifference(version), .confirmDifference(version)]
            case let .differs(d)?:
                let short = d.text.replacingOccurrences(of: "from ", with: "")
                wordings = [[("difference \(d.text), confirmed", quiet)], [("difference \(short), confirmed", quiet)],
                            [("\(short), confirmed", quiet)]]
                actions = [.goToDifference(version)]
            case .checking?:
                wordings = [[(offset(o, byHand, short: false), quiet), ("checking against the master…", quiet)],
                            [(offset(o, byHand, short: true), quiet), ("checking…", quiet)]]
            case .failed?:
                wordings = [[("could not check against the master", w)], [("could not check", w)]]
            case .clean?, nil:
                wordings = [[(offset(o, byHand, short: false), quiet)], [(offset(o, byHand, short: true), quiet)]]
            }
            // The file's change first, its wordings shortened along with the rest.
            wordings = wordings.indices.map { i in changed[min(i, changed.count - 1)] + wordings[i] }
        }
        let full = "\(version.title) " + (wordings.first ?? []).map(\.0).joined(separator: " · ")
        return StatusLine(badge: version, wordings: wordings, actions: actions, full: full)
    }

    /// Joins parts with " · ".
    private func statusText(_ parts: [(String, NSColor)]) -> NSMutableAttributedString {
        let text = NSMutableAttributedString()
        for (i, part) in parts.enumerated() {
            if i > 0 { text.append(NSAttributedString(string: " · ", attributes: attrs(Self.statusFont, Theme.secondaryText))) }
            text.append(NSAttributedString(string: part.0, attributes: attrs(Self.statusFont, part.1)))
        }
        return text
    }

    /// The status lines placed in a column `width` wide: buttons at the right of their line, the version's badge at
    /// its left, the longest wording that fits between them (the general line is cut at its end instead).
    func placeStatus(_ lines: [StatusLine], width: CGFloat) -> [PlacedStatusLine] {
        var out: [PlacedStatusLine] = []
        var y: CGFloat = 0
        for line in lines {
            var right = width
            var buttons: [(rect: NSRect, action: RowAction)] = []
            for action in line.actions.reversed() {
                let l = NSAttributedString(string: action.title, attributes: attrs(.systemFont(ofSize: 10, weight: .semibold), Theme.accent))
                let lw = l.size().width + 10
                buttons.insert((NSRect(x: right - lw, y: y - 1, width: lw, height: 15), action), at: 0)
                right -= lw + 4
            }
            let left: CGFloat = line.badge == nil ? 0 : Self.badgeWidth + 4
            let room = max(20, right - left)
            var text = statusText(line.wordings.last ?? [])
            var count = 1
            if line.general {
                text = statusText(line.wordings.first ?? [])
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
            } else if let fits = line.wordings.first(where: { statusText($0).size().width <= room }) {
                text = statusText(fits)
            } else {
                // Too narrow beside the buttons: the words take the whole line, the buttons go on the next one.
                let full = max(20, width - left)
                let words = line.wordings.first(where: { statusText($0).size().width <= full }) ?? line.wordings.last ?? []
                text = statusText(words)
                let h = text.boundingRect(with: NSSize(width: full, height: 1000), options: [.usesLineFragmentOrigin]).height
                count = max(1, Int((h / Self.statusTextLineHeight).rounded()))
                let rect = NSRect(x: left, y: y, width: full, height: CGFloat(count) * Self.statusLineHeight)
                if !buttons.isEmpty {
                    for i in buttons.indices { buttons[i].rect.origin.y += CGFloat(count) * Self.statusLineHeight }
                    count += 1
                }
                out.append(PlacedStatusLine(line: line, text: text, y: y, lines: count, textRect: rect, buttons: buttons))
                y += CGFloat(count) * Self.statusLineHeight
                continue
            }
            let rect = NSRect(x: left, y: y, width: room, height: CGFloat(count) * Self.statusLineHeight)
            out.append(PlacedStatusLine(line: line, text: text, y: y, lines: count, textRect: rect, buttons: buttons))
            y += CGFloat(count) * Self.statusLineHeight
        }
        return out
    }

    /// How many status lines the row takes, at least one.
    func statusLineCount(_ entry: SequenceEntry, width: CGFloat) -> Int {
        max(1, placeStatus(statusLines(entry), width: width).reduce(0) { $0 + $1.lines })
    }

    /// The status lines under the export name, placed from `origin`.
    private func drawStatus(_ entry: SequenceEntry, at origin: NSPoint, width: CGFloat) {
        actionRects[entry.id] = []
        for placed in placeStatus(statusLines(entry), width: width) {
            if let v = placed.line.badge {
                let letter = v == .premaster ? "P" : "C"
                let a = attrs(.systemFont(ofSize: 9, weight: .bold), Theme.secondaryText)
                let b = NSRect(x: origin.x, y: origin.y + placed.y, width: Self.badgeWidth, height: 12)
                Theme.secondaryText.withAlphaComponent(0.6).setStroke()
                NSBezierPath(roundedRect: b.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2).stroke()
                let size = (letter as NSString).size(withAttributes: a)
                (letter as NSString).draw(at: NSPoint(x: b.midX - size.width / 2, y: b.midY - size.height / 2), withAttributes: a)
            }
            for (rect, action) in placed.buttons {
                let lr = rect.offsetBy(dx: origin.x, dy: origin.y)
                let l = NSAttributedString(string: action.title, attributes: attrs(.systemFont(ofSize: 10, weight: .semibold), Theme.accent))
                Theme.accent.withAlphaComponent(0.18).setFill()
                NSBezierPath(roundedRect: lr, xRadius: 3, yRadius: 3).fill()
                l.draw(at: NSPoint(x: lr.minX + 5, y: lr.minY + 1))
                actionRects[entry.id, default: []].append((lr, action))
            }
            var options: NSString.DrawingOptions = [.usesLineFragmentOrigin]
            if placed.line.general { options.insert(.truncatesLastVisibleLine) }
            placed.text.draw(with: placed.textRect.offsetBy(dx: origin.x, dy: origin.y), options: options)
        }
    }

    /// A button's tooltip: what it does, for which version, and the line's whole text.
    static func buttonToolTip(_ action: RowAction, line: StatusLine) -> String {
        switch action {
        case let .goToDifference(v): return "Go to where the \(v.word) differs: \(line.full)\n\(Self.comparedText)"
        case let .confirmDifference(v): return "Confirm the \(v.word)'s difference as meant: \(line.full)\n\(Self.comparedText)"
        case .goToBoth: return "Go to where the pre-master and the clean differ: \(line.full)\n\(Self.comparedText)"
        case .confirmBoth: return "Confirm the pre-master's and the clean's difference as meant, both at once: \(line.full)\n\(Self.comparedText)"
        case let .replace(v): return "Replace the \(v.word) with another file…"
        case .closeDifference: return "Close the difference view (Escape)"
        case let .showDifference(versions, _): return "Show the difference of the \(versions.map(\.word).joined(separator: " and the "))"
        case let .confirm(v): return "Confirm the \(v.word)'s offset: \(line.full)"
        case let .align(v): return "Align the \(v.word)…: \(line.full)"
        case let .locate(v): return "Locate the \(v.word)…: \(line.full)"
        }
    }

    /// The button of the row's status at `p`, with its tooltip.
    func statusButton(at p: NSPoint) -> (action: RowAction, toolTip: String)? {
        guard let row = row(at: p), let entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return nil }
        let origin = statusOrigin(row.rect)
        for placed in placeStatus(statusLines(entry), width: titleColumnWidth) {
            for b in placed.buttons where b.rect.offsetBy(dx: origin.x, dy: origin.y).contains(p) {
                return (b.action, Self.buttonToolTip(b.action, line: placed.line))
            }
        }
        return nil
    }

    var titleColumnWidth: CGFloat {
        let cols = SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth)
        return cols.title.upperBound - cols.title.lowerBound
    }

    func statusOrigin(_ row: NSRect) -> NSPoint {
        NSPoint(x: SequenceColumns(width: bounds.width, titleWidth: editor.sequenceTitleWidth).title.lowerBound, y: row.minY + Self.statusTop)
    }

    private func drawRight(_ text: String, in col: ClosedRange<CGFloat>, y: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: col.upperBound - size.width, y: y), withAttributes: attrs)
    }

    /// The export name under a track's title, with the title as typed while it is being edited (a cleared title
    /// as the file's, which is what it becomes); nil when the row has no file of the version on the switch.
    func exportName(for id: UUID) -> String? {
        guard let row = rows.first(where: { $0.itemID == id }), var entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return nil }
        if editing == .title(id), let liveTitle {
            let typed = liveTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.title = typed.isEmpty ? SequenceEntry.title(for: entry.file) : liveTitle
        }
        return exportName(entry, number: row.number)
    }

    /// The file name the export writes for this track's version on the switch, with the export's track pattern: on
    /// Master the reference master's name beside a pre-master, else the pre-master name it is exported under; nil
    /// on Pre-master or Clean for a row without that version.
    private func exportName(_ entry: SequenceEntry, number: String) -> String? {
        let s = editor.sequence, options = PremasterOptions.remembered, version = editor.sequenceVersion
        guard version == .master || entry.source(version) != nil else { return nil }
        let nr = options.numberBySide ? number : (s.numbers(bySide: false)[entry.id] ?? number)
        return PremasterNaming.name(options.trackPattern, version: version, reference: version == .master && entry.premaster != nil,
                                    nr: nr, artist: s.artist, album: s.album, title: entry.title,
                                    side: s.sideLetters[entry.id] ?? "") + ".wav"
    }

    /// The whole file's waveform (or 15 s of it when zoomed); what the trims leave out is dimmed. Fade curves over it,
    /// handles on the selected or hovered row, the playhead while this track plays.
    /// The sequence's playback frames are the master's; a pre-master's waveform is read `offset` later in its own file,
    /// so the same musical moment sits at the same x in both.
    private func shift(_ entry: SequenceEntry, _ version: SequenceVersion) -> Int64 {
        guard let offset = entry.source(version)?.offset else { return 0 }
        return Int64((offset * editor.sequenceTimeline.rate).rounded())
    }

    private func waveFile(_ entry: SequenceEntry, _ version: SequenceVersion) -> SequenceFile? {
        version == .master ? editor.document.currentFile(entry) : editor.document.take(entry, version)?.file
    }

    // MARK: Differing spans and the difference view

    /// A differing span marked on the row's waveform.
    struct DifferenceBar: Equatable {
        /// The versions the finding is about: one, or the pre-master and the clean when they differ alike.
        var versions: [SequenceVersion]
        var span: Int
        /// Master seconds.
        var start: Double
        var end: Double
        /// 0 along the top edge, 1 just under it (on Master, the clean's under the pre-master's).
        var lane: Int
        var confirmed: Bool
    }

    /// The spans the row marks: those of the version on the switch, on Master those of both.
    func differenceBars(_ entry: SequenceEntry) -> [DifferenceBar] {
        let doc = editor.document
        let position = editor.sequenceVersion
        let versions: [SequenceVersion] = position == .master ? [.premaster, .clean]
            : editor.shownVersion(entry) == .master ? [] : [editor.shownVersion(entry)]
        guard !versions.isEmpty else { return [] }
        if let shared = doc.sharedDifference(entry) {
            let confirmed = shared.premaster.confirmed && shared.clean.confirmed
            return shared.premaster.spans.enumerated().map {
                DifferenceBar(versions: [.premaster, .clean], span: $0.offset, start: $0.element.start, end: $0.element.end, lane: 0, confirmed: confirmed)
            }
        }
        var out: [DifferenceBar] = []
        var lane = 0
        for v in versions {
            guard case let .differs(d)? = doc.premasterDifference(entry, v) else { continue }
            out += d.spans.enumerated().map {
                DifferenceBar(versions: [v], span: $0.offset, start: $0.element.start, end: $0.element.end, lane: lane, confirmed: d.confirmed)
            }
            lane += 1
        }
        return out
    }

    /// Each bar where it is drawn (`bar`) and where a click or the pointer finds it (`rect`, a little taller).
    func placedBars(_ row: Row, _ entry: SequenceEntry) -> [(bar: DifferenceBar, drawn: NSRect, rect: NSRect)] {
        guard row.slot != nil else { return [] }
        let wave = waveRect(in: row.rect), w = window(for: row), rate = editor.sequenceTimeline.rate
        return differenceBars(entry).compactMap { bar in
            let a = max(wave.minX, x(Int64(bar.start * rate), window: w, in: wave))
            let b = min(wave.maxX, x(Int64(bar.end * rate), window: w, in: wave))
            guard b > a else { return nil }
            let drawn = NSRect(x: a, y: wave.minY + 1 + CGFloat(bar.lane) * 4, width: max(2, b - a), height: 3)
            return (bar, drawn, drawn.insetBy(dx: 0, dy: -2))
        }
    }

    private func drawDifferenceBars(_ row: Row, _ entry: SequenceEntry) {
        for placed in placedBars(row, entry) {
            (placed.bar.confirmed ? Theme.secondaryText.withAlphaComponent(0.8) : Theme.warning).setFill()
            NSBezierPath(roundedRect: placed.drawn, xRadius: 1, yRadius: 1).fill()
        }
    }

    private func versionNames(_ versions: [SequenceVersion]) -> String {
        versions.count > 1 ? "Pre-master and clean" : versions.first?.title ?? ""
    }

    private func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    /// A bar's tooltip, or the difference view's.
    func differenceToolTip(at p: NSPoint) -> String? {
        guard let row = row(at: p), let entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return nil }
        if let placed = placedBars(row, entry).first(where: { $0.rect.contains(p) }) {
            let b = placed.bar
            return "\(versionNames(b.versions)) differ\(b.versions.count > 1 ? "" : "s") \(clock(b.start))–\(clock(b.end))"
                + (b.confirmed ? ", confirmed" : "") + ". Click to see the difference.\n\(Self.comparedText)"
        }
        if let panel = editor.differencePanel, panel.entryID == entry.id, let rect = panelRect(row), rect.contains(p) {
            return "Click a waveform to move the playhead there. Space plays, 1, 2 and 3 switch, Escape closes.\n\(Self.comparedText)"
        }
        return nil
    }

    static let panelLaneHeight: CGFloat = 50
    static let panelNumbersHeight: CGFloat = 104
    static let panelSeconds = 3.0

    func panelHeight(_ panel: EditorController.DifferencePanel) -> CGFloat {
        let lanes = CGFloat(panel.versions.count + 1)
        return 6 + 24 + lanes * (Self.panelLaneHeight + 4) + 8 + CGFloat(panel.versions.count) * Self.panelNumbersHeight + 30 + 14
    }

    /// The difference view under its row.
    func panelRect(_ row: Row) -> NSRect? {
        guard let panel = editor.differencePanel, panel.entryID == row.itemID else { return nil }
        let h = panelHeight(panel)
        // Clear of the gap's text on the row's bottom edge.
        return NSRect(x: SequenceColumns.padding, y: row.rect.maxY - h, width: row.rect.width - 2 * SequenceColumns.padding, height: h - 14)
    }

    /// The span shown, in master frames: the differing span with `panelSeconds` either side.
    func panelWindow(_ row: Row) -> ClosedRange<Int64>? {
        guard let panel = editor.differencePanel, let entry = row.entry.flatMap({ editor.sequence.entry($0.id) }),
              let v = panel.versions.first, case let .differs(d)? = editor.document.premasterDifference(entry, v),
              d.spans.indices.contains(panel.span) else { return nil }
        let rate = editor.sequenceTimeline.rate, span = d.spans[panel.span]
        let lo = Int64(((span.start - Self.panelSeconds) * rate).rounded()), hi = Int64(((span.end + Self.panelSeconds) * rate).rounded())
        return lo...max(hi, lo + 1)
    }

    /// The panel's lanes: the master on top, then each version; each lane's rect and the frames it shows (its own
    /// file's, at the playback rate: the master's window moved by the version's offset).
    func panelLanes(_ row: Row) -> [(version: SequenceVersion, rect: NSRect, window: ClosedRange<Int64>)] {
        guard let panel = editor.differencePanel, let rect = panelRect(row), let w = panelWindow(row),
              let entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return [] }
        var y = rect.minY + 30
        return ([SequenceVersion.master] + panel.versions).map { v in
            let s = v == .master ? 0 : shift(entry, v)
            defer { y += Self.panelLaneHeight + 4 }
            return (v, NSRect(x: rect.minX + 96, y: y, width: rect.width - 106, height: Self.panelLaneHeight), (w.lowerBound + s)...(w.upperBound + s))
        }
    }

    /// The master frame under `p` in the panel's lanes.
    func panelFrame(at p: NSPoint, row: Row) -> Int64? {
        guard let lane = panelLanes(row).first(where: { $0.rect.insetBy(dx: 0, dy: -2).contains(p) }), let w = panelWindow(row) else { return nil }
        let t = Double((p.x - lane.rect.minX) / max(lane.rect.width, 1))
        return w.lowerBound + Int64(t * Double(w.upperBound - w.lowerBound))
    }

    /// A file's lowest and highest sample per column over `w` (its frames at the playback rate).
    private func lanePeaks(_ file: SequenceFile, window w: ClosedRange<Int64>, columns: Int) -> (lo: [Float], hi: [Float])? {
        guard let peaks = editor.document.sequenceSources[file.versionID]?.peaks, peaks.frameCount > 0, columns > 0 else { return nil }
        let fpc = Double(w.upperBound - w.lowerBound) / Double(columns)
        let level = peaks.levelIndex(framesPerColumn: fpc) ?? 0
        var mins = [Float](repeating: 0, count: columns), maxs = [Float](repeating: 0, count: columns)
        var lo = [Float](repeating: .greatestFiniteMagnitude, count: columns), hi = [Float](repeating: -.greatestFiniteMagnitude, count: columns)
        for c in 0..<peaks.channelCount {
            peaks.columns(start: Double(w.lowerBound), framesPerColumn: fpc, count: columns, channel: c, level: level, mins: &mins, maxs: &maxs)
            for i in 0..<columns where mins[i] <= maxs[i] {
                lo[i] = min(lo[i], mins[i])
                hi[i] = max(hi[i], maxs[i])
            }
        }
        return (lo, hi)
    }

    /// Peaks as a filled waveform, `gain` times as tall.
    private func lanePath(_ lo: [Float], _ hi: [Float], size: CGSize, gain: Float) -> CGPath {
        let mid = size.height / 2
        let path = CGMutablePath()
        for i in 0..<min(lo.count, Int(size.width)) where lo[i] <= hi[i] {
            let top = mid - CGFloat(min(hi[i] * gain, 1)) * mid * 0.95, bottom = mid - CGFloat(max(lo[i] * gain, -1)) * mid * 0.95
            path.addRect(CGRect(x: CGFloat(i), y: top, width: 1, height: max(0.5, bottom - top)))
        }
        return path
    }

    /// Each lane's loudest column against the master's: how far (in columns) the version's waveform sits from the
    /// master's where they line up best, for the self-test. 0: the same moment at the same x.
    func panelColumnShifts(_ row: Row) -> [(version: SequenceVersion, shift: Int)] {
        guard let entry = row.entry.flatMap({ editor.sequence.entry($0.id) }) else { return [] }
        let lanes = panelLanes(row)
        func envelope(_ lane: (version: SequenceVersion, rect: NSRect, window: ClosedRange<Int64>)) -> [Float] {
            guard let file = lane.version == .master ? editor.document.currentFile(entry) : waveFile(entry, lane.version),
                  let peaks = editor.document.sequenceSources[file.versionID]?.peaks else { return [] }
            let columns = Int(lane.rect.width), fpc = Double(lane.window.upperBound - lane.window.lowerBound) / Double(max(columns, 1))
            var mins = [Float](repeating: 0, count: columns), maxs = [Float](repeating: 0, count: columns)
            peaks.columns(start: Double(lane.window.lowerBound), framesPerColumn: fpc, count: columns, channel: 0,
                          level: peaks.levelIndex(framesPerColumn: fpc) ?? 0, mins: &mins, maxs: &maxs)
            return (0..<columns).map { mins[$0] <= maxs[$0] ? maxs[$0] - mins[$0] : 0 }
        }
        guard let master = lanes.first.map(envelope), !master.isEmpty else { return [] }
        return lanes.dropFirst().map { lane in
            let v = envelope(lane)
            var best = 0, bestR = -Double.infinity
            for lag in -20...20 {
                var s = 0.0
                for i in 0..<min(master.count, v.count) where i + lag >= 0 && i + lag < v.count { s += Double(master[i] * v[i + lag]) }
                if s > bestR { bestR = s; best = lag }
            }
            return (lane.version, best)
        }
    }

    private func drawDifferencePanel(_ row: Row, _ entry: SequenceEntry, _ panel: EditorController.DifferencePanel) {
        guard let rect = panelRect(row), let w = panelWindow(row), let ctx = NSGraphicsContext.current?.cgContext else { return }
        let doc = editor.document, rate = editor.sequenceTimeline.rate
        Theme.chrome.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        Theme.separator.setStroke()
        NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).stroke()
        guard case let .differs(d)? = doc.premasterDifference(entry, panel.versions[0]), d.spans.indices.contains(panel.span) else { return }
        let span = d.spans[panel.span]
        let toEnd = d.toEnd && panel.span == d.spans.count - 1
        let names = panel.versions.count > 1 ? "Pre-master and clean" : panel.versions[0].title
        let head = "\(names) against the master, \(toEnd ? "from \(clock(span.start)) to the end" : "\(clock(span.start))–\(clock(span.end))"), "
            + "\(Int(Self.panelSeconds)) s either side. The versions are level-matched for the picture."
        (head as NSString).draw(in: NSRect(x: rect.minX + 10, y: rect.minY + 8, width: rect.width - 20, height: 16),
                                withAttributes: attrs(.systemFont(ofSize: 11, weight: .semibold), Theme.primaryText, truncate: true))

        // The lanes, the differing stretch shaded, the playhead through all of them.
        let lanes = panelLanes(row)
        let explanations = panel.versions.map { doc.explanation(entry, $0, span: panel.span) }
        func laneX(_ frame: Int64, _ lane: NSRect) -> CGFloat {
            lane.minX + lane.width * CGFloat(Double(frame - w.lowerBound) / Double(max(w.upperBound - w.lowerBound, 1)))
        }
        // Level-matched (the versions brought to the master's loudness), then all scaled alike so the tallest fits.
        let gains = lanes.indices.map { $0 == 0 ? Float(1) : Float(pow(10, (explanations[$0 - 1]?.versionGain ?? 0) / 20)) }
        let peaks = lanes.map { lane -> (lo: [Float], hi: [Float])? in
            let file = lane.version == .master ? doc.currentFile(entry) : waveFile(entry, lane.version)
            return file.flatMap { lanePeaks($0, window: lane.window, columns: Int(lane.rect.width)) }
        }
        var tall: [Float] = []
        for (i, p) in peaks.enumerated() {
            guard let p else { continue }
            var heights = zip(p.lo, p.hi).compactMap { $0 <= $1 ? max(abs($0), abs($1)) * gains[i] : nil }
            heights.sort()
            if !heights.isEmpty { tall.append(heights[Int(Double(heights.count - 1) * 0.98)]) }
        }
        let fit = 1 / max(tall.max() ?? 1, 1e-3)
        for (i, lane) in lanes.enumerated() {
            let label = lane.version.title
            (label as NSString).draw(at: NSPoint(x: rect.minX + 10, y: lane.rect.midY - 7),
                                     withAttributes: attrs(.systemFont(ofSize: 11, weight: .medium), lane.version == .master ? Theme.primaryText : Theme.accent))
            Theme.control.setFill()
            NSBezierPath(roundedRect: lane.rect, xRadius: 3, yRadius: 3).fill()
            let a = laneX(Int64(span.start * rate), lane.rect), b = laneX(Int64(span.end * rate), lane.rect)
            Theme.warning.withAlphaComponent(0.16).setFill()
            NSRect(x: a, y: lane.rect.minY, width: max(1, b - a), height: lane.rect.height).intersection(lane.rect).fill()
            if let p = peaks[i] {
                let path = lanePath(p.lo, p.hi, size: lane.rect.size, gain: gains[i] * fit)
                ctx.saveGState()
                ctx.clip(to: lane.rect)
                ctx.translateBy(x: lane.rect.minX, y: lane.rect.minY)
                ctx.addPath(path)
                ctx.setFillColor((lane.version == .master ? NSColor(white: 1, alpha: 0.6) : Theme.accent.blended(withFraction: 0.35, of: .white) ?? Theme.accent).cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
        if let slot = row.slot, editor.playhead >= slot.position, editor.playhead < slot.end, let first = lanes.first, let last = lanes.last {
            let f = slot.sourceIn + editor.playhead - slot.position
            if w.contains(f) {
                let px = laneX(f, first.rect)
                Theme.accent.setFill()
                NSRect(x: px.rounded() - 0.5, y: first.rect.minY, width: 1.5, height: last.rect.maxY - first.rect.minY).fill()
            }
        }

        // Per version: how far the master departs from it here, per octave band and in loudness; and the guess.
        var y = (lanes.last?.rect.maxY ?? rect.minY) + 10
        for (i, v) in panel.versions.enumerated() {
            let x = explanations[i]
            let title = "Master against the \(v.word) here, compared with the rest of the track (dB):"
            (title as NSString).draw(at: NSPoint(x: rect.minX + 10, y: y), withAttributes: attrs(.systemFont(ofSize: 10, weight: .medium), Theme.secondaryText))
            let values: [Double?] = (x?.bands ?? Array(repeating: nil, count: 8)) + [x?.loudness]
            let labels = DifferenceExplanation.bandNames + ["Level"]
            let cell: CGFloat = 50, chartTop = y + 16, chart: CGFloat = 40
            for (k, value) in values.enumerated() {
                let cx = rect.minX + 10 + CGFloat(k) * cell + (k == 8 ? 12 : 0)
                let zero = chartTop + chart / 2
                Theme.separator.setFill()
                NSRect(x: cx, y: zero, width: cell - 10, height: 1).fill()
                let limit = k == 8 ? DifferenceExplanation.levelDeparture : DifferenceExplanation.bandDeparture
                if let value {
                    let h = CGFloat(max(-1, min(1, value / 9))) * chart / 2
                    (abs(value) >= limit ? Theme.warning : Theme.secondaryText).setFill()
                    NSRect(x: cx + 8, y: min(zero, zero - h), width: cell - 26, height: max(1, abs(h))).fill()
                }
                let text = value.map { String(format: "%+.1f", $0) } ?? "–"
                (text as NSString).draw(at: NSPoint(x: cx + 2, y: chartTop + chart + 1),
                                        withAttributes: attrs(Theme.monoDigits(10), value.map { abs($0) >= limit } == true ? Theme.warning : Theme.primaryText))
                (labels[k] as NSString).draw(at: NSPoint(x: cx + 2, y: chartTop + chart + 14),
                                             withAttributes: attrs(.systemFont(ofSize: 9), Theme.secondaryText))
            }
            let sentence = x?.sentence ?? (doc.isExplaining(entry, v, span: panel.span) ? "Reading both files…" : "Cannot read the files.")
            let lead = panel.versions.count > 1 ? "\(v.title): " : ""
            ((lead + sentence) as NSString).draw(in: NSRect(x: rect.minX + 10, y: chartTop + chart + 30, width: rect.width - 20, height: 16),
                                                 withAttributes: attrs(.systemFont(ofSize: 12, weight: .medium), x == nil ? Theme.secondaryText : Theme.primaryText, truncate: true))
            y += Self.panelNumbersHeight
        }

        // Confirm, Replace File… for each version, Close.
        var actions: [RowAction] = []
        let open = panel.versions.contains { if case let .differs(d)? = doc.premasterDifference(entry, $0) { return !d.confirmed } else { return false } }
        if open { actions.append(panel.versions.count > 1 ? .confirmBoth : .confirmDifference(panel.versions[0])) }
        actions += panel.versions.map { .replace($0) }
        actions.append(.closeDifference)
        var right = rect.maxX - 10
        for action in actions.reversed() {
            let l = NSAttributedString(string: action.title, attributes: attrs(.systemFont(ofSize: 11, weight: .semibold), Theme.accent))
            let bw = l.size().width + 14
            let br = NSRect(x: right - bw, y: rect.maxY - 26, width: bw, height: 19)
            Theme.accent.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: br, xRadius: 4, yRadius: 4).fill()
            l.draw(at: NSPoint(x: br.minX + 7, y: br.minY + 2))
            actionRects[entry.id, default: []].append((br, action))
            right -= bw + 6
        }
    }

    /// The difference view as drawn, for the self-test: the lanes, the numbers and guesses, and the buttons.
    func panelButtons(_ id: UUID) -> [(rect: NSRect, action: RowAction)] {
        guard let panel = editor.differencePanel, panel.entryID == id else { return [] }
        return (actionRects[id] ?? []).filter {
            switch $0.action {
            case .replace, .closeDifference: return true
            case .confirmBoth, .confirmDifference: return $0.rect.minY > (rowRect(id)?.maxY ?? 0) - panelHeight(panel)
            default: return false
            }
        }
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
        let other: SequenceVersion = version != .master ? .master : editor.sequenceVersion == .clean && entry.clean != nil ? .clean : .premaster
        if zoomed, let otherFile = waveFile(entry, other), entry.source(version == .master ? other : version)?.offset != nil,
           let outline = waveform(row, file: otherFile, version: other, outline: true, size: wave.size,
                                  window: (w.lowerBound + shift(entry, other))...(w.upperBound + shift(entry, other))) {
            ctx.saveGState()
            ctx.clip(to: wave)
            ctx.translateBy(x: wave.minX, y: wave.minY)
            ctx.addPath(outline)
            ctx.setStrokeColor((other != .master ? Theme.accent : NSColor.white).withAlphaComponent(0.7).cgColor)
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
            let tint = version != .master ? Theme.accent.blended(withFraction: 0.45, of: .white) ?? Theme.accent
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
        if let v = [focusVersion, focusVersion == .clean ? .premaster : .clean].first(where: {
            if case .closeCall = doc.premasterStatus(entry, $0) { return true } else { return false }
        }), case let .closeCall(offset, other) = doc.premasterStatus(entry, v) {
            let label = String(format: "Check %@alignment: two positions fit almost equally · %+.3f s (plays) or %+.3f s",
                               v == .clean ? "clean " : "", offset, other)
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
            if let bar = placedBars(row, entry).first(where: { $0.rect.contains(p) }) {
                press = .none
                onRowAction(id, .showDifference(bar.bar.versions, span: bar.bar.span))
                return
            }
            if let panel = editor.differencePanel, panel.entryID == id, let rect = panelRect(row), rect.contains(p) {
                press = .none
                if let f = panelFrame(at: p, row: row), let slot = row.slot {
                    editor.locate(slot.position + min(max(f - slot.sourceIn, 0), max(slot.length - 1, 0)))
                }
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
            if event.clickCount >= 2, trackRect(in: row.rect).contains(p) {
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
            if !editor.rowsToRetitle(editor.sequenceSelection).isEmpty {
                add("Use File Name as Title", #selector(menuUseFileName(_:)))
            }
            add("Edit Gap", #selector(menuEditGap(_:)))
            menu.addItem(.separator())
            add(editor.document.isMissing(entry) ? "Locate Master…" : "Replace Master…", #selector(menuLocate(_:)))
            for v in SequenceVersion.aligned {
                func addFor(_ title: String, _ action: Selector) {
                    menu.addItem(withTitle: title, action: action, keyEquivalent: "").representedObject = RowVersion(id: entry.id, version: v)
                    menu.items.last?.target = self
                }
                if entry.source(v) == nil {
                    addFor("Set \(v.title)…", #selector(menuLocatePremaster(_:)))
                } else {
                    let missing = editor.document.isMissing(entry, v)
                    addFor(missing ? "Locate \(v.title)…" : "Replace \(v.title)…", #selector(menuLocatePremaster(_:)))
                    if !missing { addFor("Align \(v.title)…", #selector(menuAlign(_:))) }
                    if editor.document.needsCheck(entry, v) {
                        addFor(v == .clean ? "Confirm Clean Alignment" : "Confirm Alignment", #selector(menuConfirm(_:)))
                    }
                    addFor("Remove \(v.title)", #selector(menuRemovePremaster(_:)))
                }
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
    @objc private func menuUseFileName(_ sender: NSMenuItem) { editor.useFileNameAsTitle(editor.sequenceSelection) }
    @objc private func menuEditGap(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { beginEditing(.gap($0)) } }
    @objc private func menuLocate(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { onLocate($0, .master) } }
    /// A row and one of its versions, on a context menu item.
    final class RowVersion: NSObject {
        let id: UUID
        let version: SequenceVersion
        init(id: UUID, version: SequenceVersion) { self.id = id; self.version = version }
    }

    @objc private func menuLocatePremaster(_ sender: NSMenuItem) { (sender.representedObject as? RowVersion).map { onLocate($0.id, $0.version) } }
    @objc private func menuRemovePremaster(_ sender: NSMenuItem) {
        (sender.representedObject as? RowVersion).map { editor.removeSelectedPremasters($0.version) }
    }
    @objc private func menuAlign(_ sender: NSMenuItem) { (sender.representedObject as? RowVersion).map { onRowAction($0.id, .align($0.version)) } }
    @objc private func menuConfirm(_ sender: NSMenuItem) { (sender.representedObject as? RowVersion).map { onRowAction($0.id, .confirm($0.version)) } }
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
            field.font = NSFont.systemFont(ofSize: 11)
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
