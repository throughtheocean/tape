import AppKit
import TapeCore

/// Version compare: the first four tracks as squares A to D. All of them play; the selected one is heard.
/// A click on a square (or 1 to 4) switches, the bar at the bottom moves the playhead, files dropped on a square
/// replace that version.
@MainActor
final class CompareView: NSView {
    let editor: EditorController
    /// Files dropped on the view; the slot of the square they landed on, nil between squares.
    var onDrop: ([URL], Int?) -> Bool = { _, _ in false }

    static let padding: CGFloat = 16
    static let gap: CGFloat = 12
    static let scrubHeight: CGFloat = 40
    static let headerHeight: CGFloat = 64

    private var dropSlot: Int? {
        didSet { if oldValue != dropSlot { needsDisplay = true } }
    }
    /// Where the mouse drags the playhead: the bar, or the waveform the drag started in.
    private var scrubArea: NSRect?
    private var waveforms: [Int: (key: WaveKey, path: CGPath)] = [:]
    private var drawn: DrawnState?

    private struct WaveKey: Equatable {
        var revision: Int
        var loaded: Int
        var track: UUID
        var size: CGSize
        var length: Int64
    }

    /// What the last draw showed; a tick redraws only when it changed.
    private struct DrawnState: Equatable {
        var revision: Int
        var slot: Int?
        var playing: Bool
        var playheadX: [Int]
        var range: SampleRange?
    }

    init(editor: EditorController) {
        self.editor = editor
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    func squareRects() -> [NSRect] {
        let p = Self.padding, g = Self.gap
        let area = NSRect(x: p, y: p, width: bounds.width - 2 * p, height: bounds.height - 2 * p - Self.scrubHeight - g)
        let w = max(0, (area.width - g) / 2), h = max(0, (area.height - g) / 2)
        return (0..<EditorController.compareSlotCount).map { i in
            NSRect(x: area.minX + CGFloat(i % 2) * (w + g), y: area.minY + CGFloat(i / 2) * (h + g), width: w, height: h)
        }
    }

    var scrubRect: NSRect {
        NSRect(x: Self.padding, y: bounds.height - Self.padding - Self.scrubHeight,
               width: bounds.width - 2 * Self.padding, height: Self.scrubHeight)
    }

    func waveRect(in square: NSRect) -> NSRect {
        NSRect(x: square.minX + 14, y: square.minY + Self.headerHeight,
               width: max(0, square.width - 28), height: max(0, square.height - Self.headerHeight - 14))
    }

    func slot(at point: NSPoint) -> Int? { squareRects().firstIndex { $0.contains(point) } }

    private var length: Int64 { max(editor.documentLength, 1) }

    private func x(_ frame: Int64, in rect: NSRect) -> CGFloat {
        rect.minX + rect.width * CGFloat(Double(min(max(frame, 0), length)) / Double(length))
    }

    // MARK: Refresh

    /// Called every display frame while the view is shown.
    func refresh() {
        let squares = squareRects()
        let state = DrawnState(revision: editor.document.revision, slot: editor.compareSlot, playing: editor.isPlaying,
                               playheadX: squares.map { Int(x(editor.playhead, in: waveRect(in: $0)) * 2) }
                                   + [Int(x(editor.playhead, in: scrubRect) * 2)],
                               range: editor.range)
        if state != drawn { needsDisplay = true }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Theme.timeline.setFill()
        bounds.fill()
        let tracks = editor.compareTracks
        let active = editor.compareSlot
        let squares = squareRects()
        for (i, rect) in squares.enumerated() {
            drawSquare(i, rect: rect, track: tracks.indices.contains(i) ? tracks[i] : nil, active: active == i)
        }
        drawScrub(active: active.flatMap { tracks.indices.contains($0) && hasAudio(tracks[$0]) ? tracks[$0] : nil })
        drawn = DrawnState(revision: editor.document.revision, slot: active, playing: editor.isPlaying,
                           playheadX: squares.map { Int(x(editor.playhead, in: waveRect(in: $0)) * 2) }
                               + [Int(x(editor.playhead, in: scrubRect) * 2)],
                           range: editor.range)
    }

    private func hasAudio(_ track: Track?) -> Bool {
        guard let track else { return false }
        return editor.project.regions.contains { $0.trackId == track.id && $0.sourceId != Region.gapSourceID }
    }

    private func drawSquare(_ slot: Int, rect: NSRect, track: Track?, active: Bool) {
        let accent = Theme.accent
        let filled = hasAudio(track)
        let body = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        (active && filled ? Theme.selection : Theme.chrome).setFill()
        body.fill()
        if dropSlot == slot {
            accent.withAlphaComponent(Theme.selectionFillAlpha).setFill()
            body.fill()
        }
        let border = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
        if active && filled || dropSlot == slot {
            border.lineWidth = 2
            accent.setStroke()
        } else {
            border.lineWidth = 1
            NSColor(white: 1, alpha: filled ? 0.1 : 0.16).setStroke()
            if !filled { border.setLineDash([6, 4], count: 2, phase: 0) }
        }
        border.stroke()

        let letter = EditorController.compareLetters[slot]
        let letterAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 30, weight: .semibold),
            .foregroundColor: active && filled ? accent : (filled ? Theme.primaryText : Theme.secondaryText),
        ]
        (letter as NSString).draw(at: NSPoint(x: rect.minX + 14, y: rect.minY + 12), withAttributes: letterAttrs)

        let keyAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.monoDigits(10), .foregroundColor: Theme.secondaryText,
        ]
        let key = NSRect(x: rect.maxX - 30, y: rect.minY + 14, width: 18, height: 16)
        Theme.control.setFill()
        NSBezierPath(roundedRect: key, xRadius: 3, yRadius: 3).fill()
        ("\(slot + 1)" as NSString).draw(at: NSPoint(x: key.minX + 6, y: key.minY + 2), withAttributes: keyAttrs)
        if active && filled, editor.isPlaying,
           let speaker = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Heard") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium).applying(.init(paletteColors: [accent]))
            speaker.withSymbolConfiguration(config)?.draw(in: NSRect(x: key.minX - 26, y: key.minY - 1, width: 20, height: 17))
        }

        let textX = rect.minX + 50
        let textWidth = max(0, key.minX - 32 - textX)
        guard filled, let track else {
            let hint = editor.project.sessionRate == nil && slot == 0 ? "Drop up to four versions here" : "Drop a version here"
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.secondaryText, .paragraphStyle: style,
            ]
            (hint as NSString).draw(in: NSRect(x: rect.minX, y: rect.midY - 9, width: rect.width, height: 18), withAttributes: attrs)
            return
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: Theme.primaryText, .paragraphStyle: style,
        ]
        (track.name as NSString).draw(in: NSRect(x: textX, y: rect.minY + 15, width: textWidth, height: 18), withAttributes: nameAttrs)
        let regions = editor.project.regions(onTrack: track.id)
        let end = regions.map(\.end).max() ?? 0
        let detail = "\(Self.duration(end, rate: editor.sessionRate))" + (track.gainDB != 0 ? String(format: "   %+.1f dB", track.gainDB) : "")
        let detailAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.monoDigits(11), .foregroundColor: Theme.secondaryText, .paragraphStyle: style,
        ]
        (detail as NSString).draw(in: NSRect(x: textX, y: rect.minY + 34, width: textWidth, height: 16), withAttributes: detailAttrs)

        let wave = waveRect(in: rect)
        guard wave.width > 4, wave.height > 4 else { return }
        if let range = editor.range {
            let x0 = x(range.start, in: wave), x1 = x(range.end, in: wave)
            Theme.range.withAlphaComponent(0.12).setFill()
            NSRect(x: x0, y: wave.minY, width: max(1, x1 - x0), height: wave.height).fill()
        }
        NSColor(white: 1, alpha: 0.06).setFill()
        NSRect(x: wave.minX, y: wave.midY.rounded(), width: wave.width, height: 1).fill()
        if let path = waveform(slot: slot, track: track, size: wave.size), let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: wave.minX, y: wave.minY)
            ctx.addPath(path)
            ctx.setFillColor((active ? accent : NSColor(white: 1, alpha: 0.4)).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
        let px = x(editor.playhead, in: wave).rounded()
        Theme.playhead.withAlphaComponent(active ? 1 : 0.5).setFill()
        NSRect(x: px, y: wave.minY - 4, width: 1, height: wave.height + 8).fill()
    }

    private func drawScrub(active: Track?) {
        let r = scrubRect
        Theme.chrome.setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        let bar = r.insetBy(dx: 12, dy: 0)
        let track = NSRect(x: bar.minX, y: r.midY - 2, width: bar.width, height: 4)
        Theme.control.setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        if let range = editor.range {
            let x0 = x(range.start, in: bar), x1 = x(range.end, in: bar)
            Theme.range.withAlphaComponent(0.5).setFill()
            NSRect(x: x0, y: track.minY, width: max(1, x1 - x0), height: track.height).fill()
        }
        let px = x(editor.playhead, in: bar)
        Theme.accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(0, px - track.minX), height: track.height),
                     xRadius: 2, yRadius: 2).fill()
        Theme.playhead.setFill()
        NSBezierPath(ovalIn: NSRect(x: px - 6, y: r.midY - 6, width: 12, height: 12)).fill()

        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.monoDigits(10), .foregroundColor: Theme.secondaryText]
        let left = Self.duration(editor.playhead, rate: editor.sessionRate)
        let right = Self.duration(editor.documentLength, rate: editor.sessionRate)
        (left as NSString).draw(at: NSPoint(x: bar.minX, y: r.minY + 3), withAttributes: attrs)
        let size = (right as NSString).size(withAttributes: attrs)
        (right as NSString).draw(at: NSPoint(x: bar.maxX - size.width, y: r.minY + 3), withAttributes: attrs)
        if let active, let slot = editor.compareSlot {
            let label = "Hearing \(EditorController.compareLetters[slot]): \(active.name)"
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingMiddle
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium),
                                                    .foregroundColor: Theme.primaryText, .paragraphStyle: style]
            (label as NSString).draw(in: NSRect(x: bar.minX + 80, y: r.minY + 3, width: max(0, bar.width - 160), height: 14),
                                     withAttributes: a)
        }
    }

    static func duration(_ frames: Int64, rate: Double) -> String {
        let ms = Int64((Double(max(frames, 0)) / max(rate, 1) * 1000).rounded(.down))
        let h = ms / 3_600_000
        return h > 0 ? String(format: "%lld:%02lld:%02lld.%03lld", h, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
            : String(format: "%lld:%02lld.%03lld", ms / 60000, ms / 1000 % 60, ms % 1000)
    }

    /// Filled min and max columns of the track's regions over the whole document, one per point, at the origin.
    private func waveform(slot: Int, track: Track, size: CGSize) -> CGPath? {
        let doc = editor.document
        let key = WaveKey(revision: doc.revision, loaded: doc.loaded.count, track: track.id, size: size, length: length)
        if let cached = waveforms[slot], cached.key == key { return cached.path }
        let columns = Int(size.width)
        guard columns > 0 else { return nil }
        let fpc = Double(length) / Double(columns)
        let mid = size.height / 2
        let path = CGMutablePath()
        var mins = [Float](repeating: 0, count: columns), maxs = [Float](repeating: 0, count: columns)
        var lo = [Float](repeating: 0, count: columns), hi = [Float](repeating: 0, count: columns)
        for region in editor.project.regions(onTrack: track.id) {
            guard let peaks = doc.loaded[region.sourceId]?.peaks else { continue }
            let first = max(0, Int((Double(region.position) / fpc).rounded(.down)))
            let last = min(columns, Int((Double(region.end) / fpc).rounded(.up)))
            let count = last - first
            guard count > 0 else { continue }
            let start = Double(region.sourceIn) + Double(first) * fpc - Double(region.position)
            let level = peaks.levelIndex(framesPerColumn: fpc) ?? 0
            for i in 0..<count {
                lo[i] = .greatestFiniteMagnitude
                hi[i] = -.greatestFiniteMagnitude
            }
            for c in 0..<peaks.channelCount {
                peaks.columns(start: start, framesPerColumn: fpc, count: count, channel: c, level: level,
                              mins: &mins, maxs: &maxs)
                for i in 0..<count where mins[i] <= maxs[i] {
                    lo[i] = min(lo[i], mins[i])
                    hi[i] = max(hi[i], maxs[i])
                }
            }
            let sourceEnd = Double(region.sourceOut)
            for i in 0..<count where lo[i] <= hi[i] {
                let f = start + Double(i) * fpc
                if f >= sourceEnd || f + fpc <= Double(region.sourceIn) { continue }
                let top = mid - CGFloat(min(hi[i], 1)) * mid * 0.95
                let bottom = mid - CGFloat(max(lo[i], -1)) * mid * 0.95
                path.addRect(CGRect(x: CGFloat(first + i), y: top, width: 1, height: max(1, bottom - top)))
            }
        }
        waveforms[slot] = (key, path)
        return path
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if scrubRect.contains(p) {
            scrubArea = scrubRect.insetBy(dx: 12, dy: 0)
            scrub(p)
            return
        }
        guard let slot = slot(at: p) else { return }
        editor.selectCompareSlot(slot)
        let wave = waveRect(in: squareRects()[slot])
        if wave.contains(p), editor.clickLocates || event.modifierFlags.contains(.option),
           editor.compareTracks.indices.contains(slot), hasAudio(editor.compareTracks[slot]) {
            scrubArea = wave
            scrub(p)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard scrubArea != nil else { return }
        scrub(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard scrubArea != nil else { return }
        scrub(convert(event.locationInWindow, from: nil), final: true)
        scrubArea = nil
    }

    private func scrub(_ p: NSPoint, final: Bool = false) {
        guard let rect = scrubArea else { return }
        editor.scrub(to: frame(at: p, in: rect), final: final)
    }

    private func frame(at p: NSPoint, in rect: NSRect) -> Int64 {
        let t = min(max((p.x - rect.minX) / max(rect.width, 1), 0), 1)
        return Int64((Double(t) * Double(editor.documentLength)).rounded())
    }

    // MARK: Drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dragOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dragOperation(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropSlot = nil }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropSlot = nil }

    private func dragOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !RecordController.shared.isRecording, !FileDropView.droppedFiles(sender).isEmpty else {
            dropSlot = nil
            return []
        }
        dropSlot = slot(at: convert(sender.draggingLocation, from: nil))
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = FileDropView.droppedFiles(sender)
        let slot = slot(at: convert(sender.draggingLocation, from: nil))
        dropSlot = nil
        guard !RecordController.shared.isRecording, !files.isEmpty else { return false }
        return onDrop(files, slot)
    }
}
