import AppKit
import Combine
import TapeCore

/// Playhead readout published at display rate, kept apart so other views do not re-render.
@MainActor
final class PlayheadClock: ObservableObject {
    @Published var position: Int64 = 0
}

/// Zoom readout for the transport slider.
@MainActor
final class ZoomState: ObservableObject {
    /// 0 is fit all, 1 is the closest zoom.
    @Published var normalized: Double = 0
}

/// State and actions of one editor window: transport, zoom, scroll and range.
@MainActor
final class EditorController: ObservableObject {
    let document: TapeDocument
    let playback = PlaybackEngine()
    let clock = PlayheadClock()
    let zoom = ZoomState()

    /// Called when anything the timeline draws has changed.
    var needsDisplay: (() -> Void)?
    /// Asks before a destructive change: message, explanation, the button that goes ahead, what it does.
    var confirm: ((String, String, String, @escaping () -> Void) -> Void)?
    /// Width of the timeline in points, set by the timeline view.
    var timelineWidth: Double = 1000 {
        didSet { if oldValue != timelineWidth { clampView(); updateZoomReadout() } }
    }

    private(set) var viewStart: Double
    private(set) var samplesPerPoint: Double
    private(set) var amplitudeZoom: Double
    @Published private(set) var range: SampleRange?
    @Published private(set) var loopEnabled: Bool
    @Published private(set) var isPlaying = false
    @Published private(set) var speed = 1
    @Published var errorMessage: String?
    /// Selected region ids.
    @Published var selection: Set<UUID> = [] {
        didSet {
            guard oldValue != selection else { return }
            if loopEnabled, range == nil { updateLoop() }
            needsDisplay?()
        }
    }
    private(set) var playhead: Int64
    /// Timeline span of the recording in progress, drawn as a growing block.
    var recordingSpan: SampleRange? {
        didSet { if oldValue != recordingSpan { needsDisplay?() } }
    }
    /// Track the recording in progress goes to.
    var recordingTrack: UUID?

    enum Tool { case select, blade }
    @Published var tool: Tool = .select {
        didSet { needsDisplay?() }
    }
    /// Pointer feedback drawn by the timeline: hovered region (fade handles), hovered trim edge,
    /// blade position, rubber band and a short text next to the pointer while dragging.
    struct PointerOverlay: Equatable {
        var hoverRegion: UUID?
        var hoverEdge: (id: UUID, start: Bool)?
        var bladeFrame: Int64?
        var rubberBand: SampleRange?
        /// Vertical extent of the rubber band in the multitrack view.
        var rubberTop: Double?
        var rubberBottom: Double?
        var hint: String?
        var hintX: Double = 0
        var hintY: Double?
        /// Insertion point of a drag on a magnetic track.
        var insertion: Insertion?
        /// Region an Option Command drag would connect to.
        var connectTarget: UUID?

        struct Insertion: Equatable {
            var track: UUID
            var frame: Int64
        }

        static func == (a: PointerOverlay, b: PointerOverlay) -> Bool {
            a.hoverRegion == b.hoverRegion && a.hoverEdge?.id == b.hoverEdge?.id && a.hoverEdge?.start == b.hoverEdge?.start
                && a.bladeFrame == b.bladeFrame && a.rubberBand == b.rubberBand && a.rubberTop == b.rubberTop
                && a.rubberBottom == b.rubberBottom && a.hint == b.hint && a.hintX == b.hintX && a.hintY == b.hintY
                && a.insertion == b.insertion && a.connectTarget == b.connectTarget
        }
    }
    var pointer = PointerOverlay() {
        didSet { if oldValue != pointer { needsDisplay?() } }
    }
    /// Fires when a double click asks the inspector to focus the region name.
    let focusRegionName = PassthroughSubject<Void, Never>()

    // MARK: Tracks

    /// Multitrack view (lanes with headers) instead of the single track view.
    @Published var multitrack: Bool {
        didSet {
            guard oldValue != multitrack else { return }
            if multitrack {
                onlyTrack = false
                compare = false
                sequenceMode = false
            }
            layoutChanged()
            revealSelectedLane()
        }
    }
    /// Version compare view: the first `compareSlotCount` tracks as squares that all play, one of them heard.
    @Published var compare: Bool {
        didSet {
            guard oldValue != compare else { return }
            if compare {
                multitrack = false
                onlyTrack = false
                sequenceMode = false
                selection = []
                if compareSlot == nil, let first = project.tracks.first { selectTrack(first.id, header: false) }
            }
            playback.setEditList(playbackList())
            updateCompareLane()
            layoutChanged()
        }
    }
    /// The track the single view shows, recordings go to and the inspector's Track section edits.
    /// In the compare view, the version that is heard.
    @Published var selectedTrackID: UUID {
        didSet {
            guard oldValue != selectedTrackID else { return }
            if onlyTrack { playback.setEditList(playbackList()) }
            updateCompareLane()
        }
    }
    /// "Only" in the single view: playback hears the shown track alone. Per window, not saved, not exported.
    @Published var onlyTrack = false {
        didSet { if oldValue != onlyTrack { playback.setEditList(playbackList()) } }
    }

    enum ViewMode: Hashable { case single, multi, compare, sequence }

    var viewMode: ViewMode {
        get { sequenceMode ? .sequence : compare ? .compare : multitrack ? .multi : .single }
        set {
            sequenceMode = newValue == .sequence
            compare = newValue == .compare
            multitrack = newValue == .multi
        }
    }

    // MARK: Sequence

    /// Sequence view: the running order as a list, played as one programme at its own rate with its own playhead.
    @Published var sequenceMode: Bool {
        didSet {
            guard oldValue != sequenceMode else { return }
            if isPlaying {
                playhead = playback.position
                playback.pause()
                pendingScrub = nil
                isPlaying = false
                speed = 1
            }
            swap(&playhead, &otherPlayhead)
            if sequenceMode {
                multitrack = false
                compare = false
                onlyTrack = false
                selection = []
                document.checkSequenceFiles()
            }
            rebuildSequence()
            configureEngineIfNeeded()
            playback.setEditList(playbackList())
            playback.locate(playhead)
            updateLoop()
            setPlayhead(min(playhead, transportLength), follow: false)
            layoutChanged()
            saveView()
        }
    }
    /// Selected sequence rows (track and side break ids).
    @Published var sequenceSelection: Set<UUID> = [] {
        didSet {
            guard oldValue != sequenceSelection else { return }
            if loopEnabled, sequenceMode { updateLoop() }
            needsDisplay?()
        }
    }
    /// The sequence as playback lays it out; rebuilt on every document change.
    private(set) var sequenceTimeline = SequenceTimeline.empty
    private(set) var sequenceList = EditList.empty
    /// The playhead of the mode not shown: the timeline's while the sequence is shown, else the sequence's.
    private var otherPlayhead: Int64 = 0
    /// The sequence the list shows, and where every other one was left.
    private(set) var shownSequence: UUID
    private var sequenceViews: [UUID: SequenceViewState] = [:]
    /// The list's scroll, read and set by the Sequence view.
    var sequenceScroll: (get: () -> Double, set: (Double) -> Void)?
    /// The TRACK column's width as dragged; nil for its default. Per project, saved with the view.
    @Published var sequenceTitleWidth: Double? {
        didSet { if oldValue != sequenceTitleWidth { needsDisplay?() } }
    }
    /// The saved scroll of the shown sequence, set once the list is taller than its view.
    var pendingSequenceScroll: Double?
    /// The row a Shift click or Shift arrow extends from, and the row the arrows move from.
    var sequenceAnchor: UUID?
    var sequenceCursor: UUID?
    /// A row's waveform zoomed to the first or last `SequenceZoom.seconds` of its track (S and E).
    struct SequenceZoom: Equatable {
        static let seconds = 15.0
        var entryID: UUID
        var atEnd: Bool
    }
    @Published var sequenceZoom: SequenceZoom?
    /// The difference view open under a row: one span of one version's difference, or of the pre-master's and the
    /// clean's together when they differ alike. One at a time; not saved.
    struct DifferencePanel: Equatable {
        var entryID: UUID
        var versions: [SequenceVersion]
        var span: Int
    }
    @Published var differencePanel: DifferencePanel? {
        didSet { if oldValue != differencePanel { needsDisplay?() } }
    }
    /// Match Loudness: louder tracks turned down to the quietest one, for listening only.
    @Published var matchLoudness = false {
        didSet {
            guard oldValue != matchLoudness else { return }
            documentChanged()
        }
    }
    /// Master, Pre-master or Clean: what the whole sequence plays and the rows show. Playback keeps running; the engine
    /// crossfades to the other lane like the version compare.
    @Published var sequenceVersion: SequenceVersion = .master {
        didSet {
            guard oldValue != sequenceVersion else { return }
            previousSequenceVersion = oldValue
            updateCompareLane()
            saveView()
            needsDisplay?()
        }
    }
    /// The position the switch was in before: V goes back to it, so any two positions can be compared with one key.
    var previousSequenceVersion: SequenceVersion = .premaster
    /// The track slot playback was in at the last display tick.
    var lastPlayedSlot: Int?

    static let compareSlotCount = PlaybackEngine.maxCompareLanes
    static let compareLetters = ["A", "B", "C", "D"]

    /// The tracks the compare squares show, top left to bottom right; fewer when the document has fewer tracks.
    var compareTracks: [Track] { Array(project.tracks.prefix(Self.compareSlotCount)) }

    /// Index of the heard version among the compare tracks, nil when the selected track is not one of them.
    var compareSlot: Int? { compareTracks.firstIndex { $0.id == selectedTrackID } }

    /// Compare: hear version `slot` (0 is A). Playback keeps running; the switch crossfades in about 10 ms.
    func selectCompareSlot(_ slot: Int) {
        guard compareTracks.indices.contains(slot) else { return }
        selectTrack(compareTracks[slot].id, header: false)
    }

    private func updateCompareLane() {
        if sequenceMode {
            let lanes = sequenceList.compareTracks
            let lane = sequenceVersion == .master ? SequenceTimeline.masterLane
                : sequenceVersion == .premaster ? SequenceTimeline.premasterLane : SequenceTimeline.cleanLane
            playback.compareLane = lanes.firstIndex(of: lane) ?? (sequenceVersion == .master || lanes.isEmpty ? 0 : lanes.count - 1)
        } else {
            playback.compareLane = compareSlot ?? 0
        }
    }

    /// The document's mix as playback hears it, isolated to the shown track while "Only" is on. The compare view
    /// renders every version and the engine plays the selected one.
    func playbackList() -> EditList {
        if sequenceMode { return sequenceList }
        let list = document.editList()
        if compare { return list.comparing(compareTracks.map(\.id)) }
        return list.isolating(onlyTrack && !multitrack ? selectedTrackID : nil)
    }
    /// A track header is selected: Delete removes the track and the inspector shows the track.
    @Published var headerFocused = false {
        didSet { if oldValue != headerFocused { needsDisplay?() } }
    }
    @Published var laneHeight: Double {
        didSet { if oldValue != laneHeight { layoutChanged() } }
    }
    @Published var expandSelected: Bool {
        didSet { if oldValue != expandSelected { layoutChanged() } }
    }
    /// Vertical scroll of the lanes in the multitrack view, points.
    var laneScroll: Double = 0
    /// Height of the Metal timeline in points, set by the timeline view.
    var timelineHeight: Double = 600 {
        didSet { if oldValue != timelineHeight { layoutChanged() } }
    }
    /// Bumped whenever lane geometry changes, so cached waveforms rebuild.
    private(set) var layoutVersion = 0
    func bumpLayout() { layoutVersion += 1 }
    /// Meter state per track id, and the master channels.
    var trackMeters: [UUID: MeterBallistics] = [:]
    var masterMeters: [MeterBallistics] = [MeterBallistics(), MeterBallistics()]
    /// Loudness of what is played; integrated restarts when playback starts or on reset.
    var loudness = ChannelLoudness(sampleRate: 48000, channelCount: 2)
    var loudnessWasPlaying = false
    /// First `{index}` number offered for Each Region; each such export continues it.
    var exportStartIndex = 1

    static let minSamplesPerPoint = 1.0 / 32
    private var subscriptions: Set<AnyCancellable> = []
    private var configuredFormat: (Double, Int)?
    private var lastLatencyLogged = false

    init(document: TapeDocument) {
        self.document = document
        let v = document.view
        viewStart = v.viewStart
        samplesPerPoint = v.samplesPerPoint ?? 0
        amplitudeZoom = v.amplitudeZoom
        sequenceVersion = v.sequenceVersion
        range = v.range
        loopEnabled = v.loopEnabled
        sequenceMode = v.sequence
        playhead = v.sequence ? v.sequencePlayhead : v.playhead
        otherPlayhead = v.sequence ? v.playhead : v.sequencePlayhead
        clock.position = playhead
        multitrack = v.multitrack && !v.compare && !v.sequence
        compare = v.compare && !v.sequence
        selectedTrackID = v.selectedTrack.flatMap { document.project.track($0)?.id } ?? document.project.tracks[0].id
        laneHeight = v.laneHeight > 0 ? min(max(v.laneHeight, Self.minLaneHeight), Self.maxLaneHeight) : Self.defaultLaneHeight
        expandSelected = v.expandSelected
        laneScroll = v.laneScroll
        sequenceTitleWidth = v.sequenceTitleWidth
        shownSequence = document.project.activeSequenceID
        sequenceViews = v.sequenceViews
        if let shown = v.sequenceViews[shownSequence] {
            sequenceSelection = Set(shown.selection)
            pendingSequenceScroll = shown.scroll
        }

        document.$revision
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.documentChanged() }
            }
            .store(in: &subscriptions)
        // A new bounce is usually made in another app; coming back to Tape looks at the files again.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, self.sequenceMode || self.document.project.sequence != nil else { return }
                self.document.checkSequenceFiles()
            }
            .store(in: &subscriptions)
        if v.sequence { DispatchQueue.main.async { [weak self] in self?.document.checkSequenceFiles() } }
    }

    var documentLength: Int64 { document.project.length }
    var sessionRate: Double { document.sessionRate }
    /// What the transport plays through: the sequence in the Sequence view, else the timeline.
    var transportLength: Int64 { sequenceMode ? sequenceTimeline.length : documentLength }
    var transportRate: Double { sequenceMode ? sequenceTimeline.rate : sessionRate }
    /// Something to play in the current view.
    var canPlay: Bool { sequenceMode ? document.sequence.playbackRate != nil : document.project.sessionRate != nil }

    // MARK: Document sync

    private func documentChanged() {
        let shown = document.project.activeSequenceID
        var arrived: SequenceViewState?
        if shown != shownSequence {
            stop()
            sequenceViews[shownSequence] = shownSequenceView
            shownSequence = shown
            arrived = sequenceViews[shown] ?? SequenceViewState()
            sequenceSelection = Set(arrived!.selection)
            sequenceAnchor = nil
            sequenceCursor = nil
            sequenceZoom = nil
        }
        defer {
            if let arrived {
                if sequenceMode { setPlayhead(min(arrived.playhead, transportLength), follow: false) } else { otherPlayhead = arrived.playhead }
                DispatchQueue.main.async { [weak self] in self?.sequenceScroll?.set(arrived.scroll) }
                sequenceShown?()
                saveView()
            }
        }
        if document.project.track(selectedTrackID) == nil {
            selectedTrackID = document.project.tracks[0].id
            headerFocused = false
        }
        if compare, compareSlot == nil { selectedTrackID = document.project.tracks[0].id }
        rebuildSequence()
        layoutVersion += 1
        configureEngineIfNeeded()
        playback.setEditList(playbackList())
        updateCompareLane()
        updateLoop()
        if samplesPerPoint <= 0, documentLength > 0 { fitAll() }
        clampView()
        updateZoomReadout()
        needsDisplay?()
    }

    /// Lays the sequence out again and loads its files at the playback rate. Only the Sequence view loads them.
    private func rebuildSequence() {
        let sequence = document.sequence
        guard sequenceMode, let rate = sequence.playbackRate else {
            sequenceTimeline = .empty
            sequenceList = .empty
            sequenceSelection = sequenceSelection.filter { sequence.itemIndex($0) != nil }
            return
        }
        let doc = document
        doc.loadSequenceSources(rate: rate)
        doc.measureSequence()
        doc.alignPremasters()
        sequenceTimeline = SequenceTimeline(sequence, rate: rate) { doc.currentFile($0) }
        var sources: [UUID: SampleSource] = [:]
        let loaded = doc.sequenceSources
        func source(_ file: SequenceFile) -> UUID? {
            let id = file.versionID
            guard let s = loaded[id] else { return nil }
            sources[id] = s.source
            return id
        }
        let gains = sequenceListeningGains(.master), preGains = sequenceListeningGains(.premaster)
        let withPremasters = sequence.entries.contains { doc.take($0, .premaster) != nil }
        let withCleans = sequence.entries.contains { doc.take($0, .clean) != nil }
        if withPremasters || withCleans {
            // The versions render side by side; the switch picks the lane heard.
            func part(_ v: SequenceVersion, _ gains: [UUID: Double]) -> (SequenceEntry) -> SequenceTimeline.LanePart? {
                { e in
                    guard let take = doc.take(e, v), let id = source(take.file), let offset = e.source(v)?.offset else { return nil }
                    return .init(sourceID: id, offset: offset, gainDB: gains[e.id] ?? 0)
                }
            }
            let cleanGains = withCleans ? sequenceListeningGains(.clean) : [:]
            let regions = sequenceTimeline.laneRegions(sequence, master: { e in
                guard !doc.isMissing(e), let id = source(doc.currentFile(e)) else { return nil }
                return .init(sourceID: id, gainDB: gains[e.id] ?? 0)
            }, premaster: part(.premaster, preGains), clean: withCleans ? part(.clean, cleanGains) : nil)
            var lanes = [SequenceTimeline.masterLane, SequenceTimeline.premasterLane]
            if withCleans { lanes.append(SequenceTimeline.cleanLane) }
            sequenceList = EditList(regions: regions, sources: sources, channelCount: 2, tracks: lanes.map { TrackMix(id: $0) })
                .comparing(lanes)
        } else {
            var regions = sequenceTimeline.regions(sequence) { e in
                guard !doc.isMissing(e) else { return nil }
                return source(doc.currentFile(e))
            }
            for i in regions.indices { regions[i].gainDB = gains[regions[i].id] ?? 0 }
            sequenceList = EditList(regions: regions, sources: sources, channelCount: 2)
        }
        sequenceSelection = sequenceSelection.filter { sequence.itemIndex($0) != nil }
    }

    /// The version a row plays and shows now: the one the switch is on when the row has it aligned; on Clean without
    /// one, its pre-master; else its master.
    func shownVersion(_ entry: SequenceEntry) -> SequenceVersion { shownVersion(entry, sequenceVersion) }

    func shownVersion(_ entry: SequenceEntry, _ position: SequenceVersion) -> SequenceVersion {
        if position == .clean, document.take(entry, .clean) != nil { return .clean }
        if position != .master, document.take(entry, .premaster) != nil { return .premaster }
        return .master
    }

    private func configureEngineIfNeeded() {
        let format: (Double, Int)
        if sequenceMode {
            guard let rate = document.sequence.playbackRate else { return }
            format = (rate, 2)
        } else {
            guard let rate = document.project.sessionRate else { return }
            format = (rate, document.project.mixChannelCount)
        }
        if let configuredFormat, configuredFormat == format { return }
        do {
            try playback.configure(sessionRate: format.0, channelCount: format.1)
            playback.locate(playhead)
            configuredFormat = format
        } catch {
            errorMessage = "Audio output could not start: \(error.localizedDescription)"
        }
    }

    /// Called after another sequence is shown (the window title names it).
    var sequenceShown: (() -> Void)?

    /// Where the shown sequence's list is now.
    private var shownSequenceView: SequenceViewState {
        SequenceViewState(playhead: sequenceMode ? playhead : otherPlayhead, selection: sequenceSelection.sorted { $0.uuidString < $1.uuidString },
                          scroll: sequenceScroll?.get() ?? 0)
    }

    func saveView() {
        var v = document.view
        if document.project.sequences.count > 1 {
            var views = sequenceViews.filter { id, _ in document.project.sequences.contains { $0.id == id } }
            views[shownSequence] = shownSequenceView
            v.sequenceViews = views
        } else {
            v.sequenceViews = [:]
        }
        v.playhead = sequenceMode ? otherPlayhead : playhead
        v.sequencePlayhead = sequenceMode ? playhead : otherPlayhead
        v.sequence = sequenceMode
        v.range = range
        v.loopEnabled = loopEnabled
        v.viewStart = viewStart
        v.samplesPerPoint = samplesPerPoint > 0 ? samplesPerPoint : nil
        v.amplitudeZoom = amplitudeZoom
        v.multitrack = multitrack
        v.compare = compare
        v.sequenceVersion = sequenceVersion
        v.selectedTrack = selectedTrackID
        v.laneHeight = laneHeight
        v.expandSelected = expandSelected
        v.laneScroll = laneScroll
        v.sequenceTitleWidth = sequenceTitleWidth
        guard v != document.view else { return }
        document.view = v
        document.scheduleSave()
    }

    // MARK: Display link

    /// Called once per display frame by the timeline.
    func tick() {
        guard isPlaying else { return }
        if let pending = pendingScrub {
            if ContinuousClock.now - lastScrubJump >= Self.scrubInterval {
                locate(pending)
            } else {
                setPlayhead(pending, follow: false)
            }
            return
        }
        if !lastLatencyLogged {
            playback.updateStartLatency()
            if let ms = playback.lastStartLatencyMs {
                lastLatencyLogged = true
                NSLog("Tape play start latency: \(String(format: "%.1f", ms)) ms")
            }
        }
        var p = playback.position
        if sequenceMode { notePlayedThrough(p) }
        let loop = currentLoop()
        if speed > 0, loop == nil, p >= transportLength {
            p = transportLength
            stopPlayback(at: p)
        } else if speed < 0, loop == nil, p <= 0 {
            p = 0
            stopPlayback(at: p)
        }
        setPlayhead(p, follow: true)
    }

    private func setPlayhead(_ p: Int64, follow: Bool) {
        playhead = p
        if clock.position != p { clock.position = p }
        if follow { followPlayhead() }
        needsDisplay?()
    }

    /// Pages the view when the playhead leaves it during playback.
    private func followPlayhead() {
        guard samplesPerPoint > 0, !sequenceMode else { return }
        let visible = timelineWidth * samplesPerPoint
        let p = Double(playhead)
        if p > viewStart + visible {
            viewStart = p
            clampView()
        } else if p < viewStart {
            viewStart = max(0, p - visible * 0.9)
        }
    }

    // MARK: Transport

    var lastStartLatencyMs: Double? { playback.lastStartLatencyMs }

    func togglePlay() {
        let recorder = RecordController.shared
        if recorder.isRecording {
            recorder.stopRecording()
            return
        }
        if isPlaying {
            stopPlayback(at: playback.position)
        } else {
            var from = playhead
            if let loop = currentLoop() {
                if from < loop.start || from >= loop.end { from = loop.start }
            } else if from >= transportLength {
                from = 0
            }
            startPlayback(from: from, speed: 1)
        }
    }

    func shuttleForward() {
        if isPlaying, speed > 0 {
            startPlayback(from: playback.position, speed: min(speed * 2, 8))
        } else {
            let from = playhead >= transportLength && currentLoop() == nil ? 0 : (isPlaying ? playback.position : playhead)
            startPlayback(from: from, speed: 1)
        }
    }

    func shuttleBackward() {
        if isPlaying, speed < 0 {
            startPlayback(from: playback.position, speed: max(speed * 2, -8))
        } else {
            let from = isPlaying ? playback.position : playhead
            startPlayback(from: from, speed: -1)
        }
    }

    /// Shuttle or reverse back to 1x forward from where playback is.
    func playAtNormalSpeed() {
        guard isPlaying, speed != 1 else { return }
        startPlayback(from: playback.position, speed: 1)
    }

    func stop() {
        guard isPlaying else { return }
        stopPlayback(at: playback.position)
    }

    /// Loops `span` for a process preview; the caller has set the preview edit list or insert.
    func previewPlay(_ span: SampleRange) {
        guard !span.isEmpty else { return }
        playback.setLoop(span)
        let from = (span.start..<span.end).contains(playhead) && isPlaying ? playback.position : span.start
        startPlayback(from: from, speed: 1)
    }

    /// Back to the document's edit list and loop after a preview.
    func endPreview() {
        if isPlaying { stopPlayback(at: playback.position) }
        playback.setEditList(playbackList())
        updateLoop()
    }

    private func startPlayback(from: Int64, speed: Int) {
        guard canPlay else { return }
        configureEngineIfNeeded()
        lastLatencyLogged = false
        playback.play(from: from, speed: speed, declick: isPlaying)
        pendingScrub = nil
        isPlaying = true
        self.speed = speed
        setPlayhead(from, follow: false)
    }

    private func stopPlayback(at position: Int64) {
        playback.pause()
        pendingScrub = nil
        isPlaying = false
        speed = 1
        let p = min(max(position, 0), max(transportLength, 0))
        playback.locate(p)
        setPlayhead(p, follow: false)
        saveView()
    }

    /// Moves the playhead; playback continues from there if running.
    func locate(_ frame: Int64) {
        let p = min(max(frame, 0), max(transportLength, 0))
        if isPlaying {
            playback.play(from: p, speed: speed, declick: true)
        } else {
            playback.locate(p)
        }
        lastScrubJump = .now
        pendingScrub = nil
        setPlayhead(p, follow: false)
        if !isPlaying { saveView() }
    }

    private var lastScrubJump = ContinuousClock.now
    /// A scrub position playback hasn't jumped to yet; `tick` shows it and jumps once `scrubInterval` has passed.
    private var pendingScrub: Int64?

    /// Mouse scrubbing: while playing, playback jumps at most every `scrubInterval` and the playhead follows the
    /// mouse in between, so a drag doesn't chop the audio on every mouse event. `final` (mouse up) always jumps.
    func scrub(to frame: Int64, final: Bool = false) {
        guard isPlaying, ContinuousClock.now - lastScrubJump < Self.scrubInterval else {
            locate(frame)
            return
        }
        let p = min(max(frame, 0), max(transportLength, 0))
        if final {
            if pendingScrub != nil { locate(p) }
            return
        }
        pendingScrub = p
        setPlayhead(p, follow: false)
    }

    static let scrubInterval = Duration.milliseconds(50)

    func goToStart() {
        locate(0)
        revealPlayhead()
    }

    func goToEnd() {
        locate(transportLength)
        revealPlayhead()
    }

    private func revealPlayhead() {
        guard !sequenceMode else { return }
        let visible = timelineWidth * samplesPerPoint
        let p = Double(playhead)
        if p < viewStart || p > viewStart + visible {
            viewStart = p - visible / 2
            clampView()
            viewChanged()
        }
    }

    // MARK: Sequence transport

    /// Plays from `preRoll` seconds before the end of the next track on, through the gap into the track after it.
    func nextTransition() {
        let from = isPlaying ? playback.position : playhead
        guard let t = sequenceTimeline.nextTransition(after: from, preRoll: AppSettings.shared.transitionPreRoll) else {
            return NSSound.beep()
        }
        playSequence(from: t)
    }

    /// The transition before the one playing; pressed again within two seconds, the one before that.
    func previousTransition() {
        let from = isPlaying ? playback.position : playhead
        guard let t = sequenceTimeline.previousTransition(before: from, preRoll: AppSettings.shared.transitionPreRoll) else {
            return NSSound.beep()
        }
        playSequence(from: t)
    }

    /// Starts (or moves) playback at a sequence frame.
    func playSequence(from frame: Int64) {
        guard sequenceMode else { return }
        let p = min(max(frame, 0), transportLength)
        if isPlaying, speed == 1 {
            locate(p)
        } else {
            startPlayback(from: p, speed: 1)
        }
    }

    // MARK: Range and loop

    func setRangeIn() {
        let edge = snapped(playhead)
        let end = range.map { $0.end > edge ? $0.end : documentLength } ?? documentLength
        range = SampleRange(start: edge, end: max(end, edge))
        rangeChanged()
    }

    func setRangeOut() {
        let edge = snapped(playhead)
        let start = range.map { $0.start < edge ? $0.start : 0 } ?? 0
        range = SampleRange(start: min(start, edge), end: edge)
        rangeChanged()
    }

    /// Nearest zero crossing within 4 points (at most 10 ms) when snapping is on.
    func snapped(_ frame: Int64) -> Int64 {
        guard AppSettings.shared.snapToZeroCrossing, documentLength > 0, samplesPerPoint > 0 else { return frame }
        let radius = Int(min(max(4 * samplesPerPoint, 1), sessionRate * 0.01))
        let snapped = ZeroCrossing.nearest(in: document.editList(), around: frame, radius: radius)
        return min(max(snapped, 0), documentLength)
    }

    func clearRange() {
        guard range != nil else { return }
        range = nil
        rangeChanged()
    }

    func toggleLoop() {
        loopEnabled.toggle()
        updateLoop()
        saveView()
    }

    /// Sets the range directly, for Shift click and Shift drag marking.
    func setRange(_ r: SampleRange?) {
        range = r
        rangeChanged()
    }

    private func rangeChanged() {
        if let r = range, r.isEmpty { range = nil }
        updateLoop()
        saveView()
        needsDisplay?()
    }

    /// Set while recording over running playback: the recording runs on in a line, so playback must not wrap.
    var loopSuspended = false {
        didSet { if oldValue != loopSuspended { updateLoop() } }
    }

    private func currentLoop() -> SampleRange? {
        guard loopEnabled, !loopSuspended else { return nil }
        return loopSpan
    }

    /// What Loop plays: the range, else the selected regions from the first start to the last end, else the document.
    var loopSpan: SampleRange? {
        if sequenceMode {
            // The selected tracks from the first start to the last end, else the whole sequence.
            let slots = sequenceTimeline.slots.filter { sequenceSelection.contains($0.entryID) }
            if let start = slots.map(\.position).min(), let end = slots.map(\.end).max(), end > start {
                return SampleRange(start: start, end: end)
            }
            return transportLength > 0 ? SampleRange(start: 0, end: transportLength) : nil
        }
        if let range, !range.isEmpty { return range }
        let selected = project.regions.filter { selection.contains($0.id) }
        if let start = selected.map(\.position).min(), let end = selected.map(\.end).max(), end > start {
            return SampleRange(start: start, end: end)
        }
        return documentLength > 0 ? SampleRange(start: 0, end: documentLength) : nil
    }

    private func updateLoop() {
        playback.setLoop(currentLoop())
    }

    // MARK: Zoom and scroll

    var maxSamplesPerPoint: Double {
        let length = max(Double(documentLength), sessionRate * 10)
        return length / max(timelineWidth, 100) * 1.25
    }

    func fitAll() {
        guard documentLength > 0 else { return }
        samplesPerPoint = max(Self.minSamplesPerPoint, Double(documentLength) / max(timelineWidth - 20, 50))
        viewStart = 0
        viewChanged()
    }

    /// Zooms by `factor` (>1 zooms out) keeping the frame under `anchorX` in place.
    func zoom(by factor: Double, anchorX: Double) {
        guard samplesPerPoint > 0 else { return }
        let anchorFrame = viewStart + anchorX * samplesPerPoint
        samplesPerPoint = min(max(samplesPerPoint * factor, Self.minSamplesPerPoint), maxSamplesPerPoint)
        viewStart = anchorFrame - anchorX * samplesPerPoint
        viewChanged()
    }

    func zoomAroundPlayhead(by factor: Double) {
        let x = (Double(playhead) - viewStart) / max(samplesPerPoint, 1e-9)
        zoom(by: factor, anchorX: (0...timelineWidth).contains(x) ? x : timelineWidth / 2)
    }

    func scroll(byPoints dx: Double) {
        viewStart += dx * samplesPerPoint
        viewChanged()
    }

    func setView(start: Double, samplesPerPoint spp: Double) {
        samplesPerPoint = min(max(spp, Self.minSamplesPerPoint), maxSamplesPerPoint)
        viewStart = start
        viewChanged()
    }

    static let maxAmplitudeZoom = 32.0

    func zoomAmplitude(by factor: Double) {
        amplitudeZoom = min(max(amplitudeZoom * factor, 1), Self.maxAmplitudeZoom)
        viewChanged()
    }

    /// Amplitude zoom as 0 (1x) to 1 (32x), logarithmic.
    var amplitudeNormalized: Double { log(amplitudeZoom) / log(Self.maxAmplitudeZoom) }

    func setAmplitudeNormalized(_ value: Double) {
        zoomAmplitude(by: exp(min(max(value, 0), 1) * log(Self.maxAmplitudeZoom)) / amplitudeZoom)
    }

    /// Slider position 0 (fit) to 1 (closest), logarithmic.
    func setZoomNormalized(_ value: Double) {
        let lo = log(Self.minSamplesPerPoint), hi = log(maxSamplesPerPoint)
        let spp = exp(hi + (lo - hi) * min(max(value, 0), 1))
        let centerX = timelineWidth / 2
        let x = (Double(playhead) - viewStart) / max(samplesPerPoint, 1e-9)
        let anchor = (0...timelineWidth).contains(x) ? x : centerX
        zoom(by: spp / max(samplesPerPoint, 1e-12), anchorX: anchor)
    }

    private func updateZoomReadout() {
        guard samplesPerPoint > 0 else { return }
        let lo = log(Self.minSamplesPerPoint), hi = log(maxSamplesPerPoint)
        let n = (log(samplesPerPoint) - hi) / (lo - hi)
        let v = min(max(n, 0), 1)
        if abs(zoom.normalized - v) > 0.0005 { zoom.normalized = v }
    }

    private func clampView() {
        guard samplesPerPoint > 0 else { return }
        samplesPerPoint = min(samplesPerPoint, maxSamplesPerPoint)
        let visible = timelineWidth * samplesPerPoint
        let maxStart = max(0, Double(documentLength) - visible * 0.5)
        viewStart = min(max(viewStart, 0), maxStart)
    }

    private func viewChanged() {
        clampView()
        updateZoomReadout()
        needsDisplay?()
        saveView()
    }

    // MARK: Geometry

    func x(forFrame frame: Double) -> Double { (frame - viewStart) / samplesPerPoint }
    func frame(forX x: Double) -> Double { viewStart + x * samplesPerPoint }
}
