import AppKit
import AVFoundation
import Combine
import TapeCore

/// One open `.tape` package: the undoable project, view state, loaded sources and autosave.
@MainActor
final class TapeDocument: ObservableObject {
    private(set) var package: TapePackage
    @Published private(set) var project: Project
    @Published private(set) var revision = 0
    @Published private(set) var loaded: [UUID: LoadedSource] = [:]
    @Published private(set) var loading: Set<UUID> = []
    @Published private(set) var failures: [UUID: String] = [:]
    @Published private(set) var peakTimes: [UUID: Double] = [:]
    var view: ViewState
    /// The project as opened or last exported; quitting asks about an export when it differs.
    private var exportedProject: Project

    let undoManager = UndoManager()
    private let autosave = Debouncer(delay: 0.5)
    private static let ioQueue = DispatchQueue(label: "tape.document.io", qos: .utility)

    /// Set when the document is newer than this build knows (on open, or found when saving): nothing is saved, so
    /// nothing a newer build wrote is lost. Edits, playback and export still work.
    @Published private(set) var newer: NewerDocument?

    init(package: TapePackage) throws {
        let (file, newer) = try package.open()
        self.package = package
        self.newer = newer
        project = file.document
        exportedProject = file.document
        view = file.view
        loadMissingSources()
    }

    // MARK: Untitled documents

    static var untitledDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Tape/Untitled", isDirectory: true)
    }

    static func createUntitled() throws -> TapeDocument {
        try FileManager.default.createDirectory(at: untitledDirectory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = untitledDirectory.appendingPathComponent("Untitled \(stamp).tape")
        return try TapeDocument(package: TapePackage.create(at: url))
    }

    var isUntitled: Bool {
        package.url.deletingLastPathComponent().standardizedFileURL.path == Self.untitledDirectory.standardizedFileURL.path
    }

    var displayName: String { isUntitled ? "Untitled" : package.name }

    /// The timeline changed since it was opened or exported. The sequence has its own export and does not count.
    var hasUnexportedChanges: Bool {
        var now = project, then = exportedProject
        now.sequence = nil
        then.sequence = nil
        return now != then
    }

    func markExported() { exportedProject = project }

    var isEmpty: Bool { project.regions.isEmpty && project.sources.isEmpty && (project.sequence?.items.isEmpty ?? true) }

    /// Moves the package to a user chosen location.
    func move(to url: URL) throws {
        saveNow()
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.trashItem(at: url, resultingItemURL: nil) }
        try fm.moveItem(at: package.url, to: url)
        package = TapePackage(url: url)
        objectWillChange.send()
    }

    func deletePackage() {
        try? FileManager.default.removeItem(at: package.url)
    }

    // MARK: Undoable changes

    /// Applies one user action as one undo step named `name`. Magnetic tracks and connected regions settle after it.
    func apply(_ name: String, _ change: (inout Project) -> Void) {
        var next = project
        EditOperations.edit(&next, change)
        guard next != project else { return }
        replaceProject(next, actionName: name)
    }

    // MARK: Gestures

    private(set) var gestureBase: Project?

    var isInGesture: Bool { gestureBase != nil }

    /// Starts a drag that changes the project live (audible while playing) without undo steps.
    func beginGesture() {
        gestureBase = project
    }

    /// Replaces the live project with `change` applied to the state at `beginGesture`.
    func updateGesture(_ change: (inout Project) -> Void) {
        guard let base = gestureBase else { return }
        var next = base
        EditOperations.edit(&next, change)
        guard next != project else { return }
        project = next
        revision += 1
    }

    /// Ends the drag as one undo step named `name`, or none if nothing changed.
    func endGesture(_ name: String) {
        guard let base = gestureBase else { return }
        gestureBase = nil
        let final = project
        guard final != base else { return }
        project = base
        replaceProject(final, actionName: name)
    }

    private func replaceProject(_ next: Project, actionName: String) {
        let previous = project
        project = next
        undoManager.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.replaceProject(previous, actionName: actionName) }
        }
        undoManager.setActionName(actionName)
        changed()
        loadMissingSources()
    }

    private func changed() {
        revision += 1
        scheduleSave()
    }

    // MARK: Saving

    func scheduleSave() {
        autosave.schedule { [weak self] in self?.saveNow() }
    }

    func saveNow() {
        guard newer == nil else { return }
        let file = ProjectFile(document: project, view: view)
        let package = package
        Self.ioQueue.async { [weak self] in
            do {
                try package.save(file)
            } catch let error as NewerDocument {
                DispatchQueue.main.async { self?.newer = error }
            } catch {
                NSLog("Tape autosave failed: \(error)")
            }
        }
    }

    /// Blocks until queued writes are on disk.
    func flushSaves() {
        autosave.flush { saveNow() }
        Self.ioQueue.sync {}
    }

    // MARK: Import

    /// Imports each file onto a new track at the bottom, named after the file, starting at `position`.
    /// In a document without regions the first file goes onto the first track instead. One undo step.
    @discardableResult
    func importAudioAsTracks(_ urls: [URL], position: Int64) throws -> [UUID] {
        let refs = try sourceRefs(urls)
        guard !refs.isEmpty else { return [] }
        var trackIDs: [UUID] = []
        let name = refs.count == 1 ? "Import \(refs[0].name) as Track" : "Import \(refs.count) Files as Tracks"
        apply(name) { p in
            if p.sessionRate == nil {
                p.sessionRate = refs[0].sampleRate
                p.channelCount = refs[0].channelCount
            }
            let rate = p.sessionRate!
            let reuseFirst = p.regions.isEmpty
            for (i, ref) in refs.enumerated() {
                let title = (ref.name as NSString).deletingPathExtension
                let trackId = i == 0 && reuseFirst ? p.tracks[0].id : EditOperations.addTrack(&p)
                if let t = p.trackIndex(trackId) { p.tracks[t].name = title }
                p.sources.append(ref)
                p.regions.append(Region(name: title, trackId: trackId, sourceId: ref.id, sourceIn: 0,
                                        sourceOut: ref.sessionFrameCount(sessionRate: rate), position: max(0, position)))
                trackIDs.append(trackId)
            }
        }
        return trackIDs
    }

    /// Version compare: puts each file alone on the track of compare slot `slot`, `slot + 1`, ... from frame 0,
    /// replacing what those tracks held and naming them after the files. Missing tracks up to the last slot are
    /// added. Files past the last slot are left out. One undo step. Returns the slots filled.
    @discardableResult
    func loadCompareSlots(_ urls: [URL], from slot: Int, slotCount: Int) throws -> Range<Int> {
        let refs = Array(try sourceRefs(Array(urls.prefix(max(0, slotCount - slot)))))
        guard !refs.isEmpty else { return slot..<slot }
        let letters = EditorController.compareLetters
        let name = refs.count == 1 ? "Load \(refs[0].name) into \(letters[slot])" : "Load \(refs.count) Versions"
        apply(name) { p in
            if p.sessionRate == nil {
                p.sessionRate = refs[0].sampleRate
                p.channelCount = refs[0].channelCount
            }
            let rate = p.sessionRate!
            for (k, ref) in refs.enumerated() {
                let index = slot + k
                while p.tracks.count <= index { _ = EditOperations.addTrack(&p) }
                let trackId = p.tracks[index].id
                let title = (ref.name as NSString).deletingPathExtension
                p.regions.removeAll { $0.trackId == trackId }
                p.tracks[index].name = title
                p.sources.append(ref)
                p.regions.append(Region(name: title, trackId: trackId, sourceId: ref.id, sourceIn: 0,
                                        sourceOut: ref.sessionFrameCount(sessionRate: rate), position: 0))
            }
        }
        return slot..<(slot + refs.count)
    }

    /// Imports the files onto `track` one after another (a drop over a lane). `start` gets their lengths in session
    /// frames and returns the first region's position. With `overwrite` they cover what lies under them. One undo step.
    func importAudio(_ urls: [URL], onto track: UUID, start: ([Int64]) -> Int64, overwrite: Bool) throws {
        let refs = try sourceRefs(urls)
        guard !refs.isEmpty else { return }
        let rate = project.sessionRate ?? refs[0].sampleRate
        let lengths = refs.map { $0.sessionFrameCount(sessionRate: rate) }
        let position = start(lengths)
        let name = refs.count == 1 ? "Import \(refs[0].name)" : "Import \(refs.count) Files"
        apply(name) { p in
            if p.sessionRate == nil {
                p.sessionRate = refs[0].sampleRate
                p.channelCount = refs[0].channelCount
            }
            let regions = zip(refs, lengths).map { ref, length in
                Region(name: (ref.name as NSString).deletingPathExtension, sourceId: ref.id, sourceIn: 0, sourceOut: length,
                       position: 0)
            }
            p.sources += refs
            EditOperations.place(&p, regions, track: p.track(track)?.id ?? p.tracks[0].id, at: position, overwrite: overwrite)
        }
    }

    private func sourceRefs(_ urls: [URL]) throws -> [SourceRef] {
        try urls.map { url in
            let info = try AudioFileInfo(url: url)
            return SourceRef(name: url.lastPathComponent,
                             location: .external(path: url.path, bookmark: TapePackage.bookmark(for: url)),
                             sampleRate: info.sampleRate, channelCount: info.channelCount, frameCount: info.frameCount)
        }
    }

    /// Imports at the document end, onto `track` (default: the first track).
    func importAudio(_ urls: [URL], track: UUID? = nil) throws {
        var refs: [SourceRef] = []
        for url in urls {
            let info = try AudioFileInfo(url: url)
            refs.append(SourceRef(name: url.lastPathComponent,
                                  location: .external(path: url.path, bookmark: TapePackage.bookmark(for: url)),
                                  sampleRate: info.sampleRate, channelCount: info.channelCount, frameCount: info.frameCount))
        }
        guard !refs.isEmpty else { return }
        let name = refs.count == 1 ? "Import \(refs[0].name)" : "Import \(refs.count) Files"
        apply(name) { p in
            if p.sessionRate == nil {
                p.sessionRate = refs[0].sampleRate
                p.channelCount = refs[0].channelCount
            }
            let rate = p.sessionRate!
            let trackId = track.flatMap { p.track($0)?.id } ?? p.tracks[0].id
            var position = p.length
            for ref in refs {
                p.sources.append(ref)
                let length = ref.sessionFrameCount(sessionRate: rate)
                p.regions.append(Region(name: (ref.name as NSString).deletingPathExtension, trackId: trackId, sourceId: ref.id,
                                        sourceIn: 0, sourceOut: length, position: position))
                position += length
            }
        }
    }

    // MARK: Recording

    /// Adds a finished recording from `sources/` as a region starting at `position`.
    /// Returns the timeline frame where R was pressed, after the pre-roll head.
    @discardableResult
    func addRecording(fileName: String, result: RecordEngine.Recording, at position: Int64, track: UUID) -> Int64 {
        let ref = SourceRef(name: fileName, location: .package(fileName: fileName), sampleRate: result.sampleRate,
                            channelCount: result.channelCount, frameCount: result.frames, preRollFrames: result.preRollFrames)
        var livePoint = position
        apply("Record") { p in
            if p.sessionRate == nil {
                p.sessionRate = result.sampleRate
                p.channelCount = result.channelCount
            }
            let rate = p.sessionRate!
            p.sources.append(ref)
            let trackId = p.track(track)?.id ?? p.tracks[0].id
            p.regions.append(Region(name: (fileName as NSString).deletingPathExtension, trackId: trackId, sourceId: ref.id, sourceIn: 0,
                                    sourceOut: ref.sessionFrameCount(sessionRate: rate), position: position))
            livePoint = position + ref.sessionPreRoll(sessionRate: rate)
        }
        return livePoint
    }

    /// A recording made while playing: its first live frame lands at `liveAt`, the pre-roll stays hidden before the
    /// region's start (trim the start out to reveal it), and it covers what lies under it on `track`. One undo step.
    func addOverdub(fileName: String, result: RecordEngine.Recording, liveAt: Int64, track: UUID) {
        let ref = SourceRef(name: fileName, location: .package(fileName: fileName), sampleRate: result.sampleRate,
                            channelCount: result.channelCount, frameCount: result.frames, preRollFrames: result.preRollFrames)
        apply("Record") { p in
            if p.sessionRate == nil {
                p.sessionRate = result.sampleRate
                p.channelCount = result.channelCount
            }
            let rate = p.sessionRate!
            p.sources.append(ref)
            let trackId = p.track(track)?.id ?? p.tracks[0].id
            let length = ref.sessionFrameCount(sessionRate: rate)
            let early = max(0, -liveAt)
            let sourceIn = min(ref.sessionPreRoll(sessionRate: rate) + early, length)
            let region = Region(name: (fileName as NSString).deletingPathExtension, trackId: trackId, sourceId: ref.id,
                                sourceIn: sourceIn, sourceOut: length, position: max(0, liveAt))
            guard region.length > 0 else { return }
            p.regions.append(region)
            EditOperations.overwrite(&p, by: [region.id])
        }
    }

    // MARK: Processing and source housekeeping

    /// A new file name in `sources/` that does not exist yet.
    func newSourceFile(base: String, ext: String = "caf") -> (name: String, url: URL) {
        let clean = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var name = "\(clean).\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: package.sourcesURL.appendingPathComponent(name).path) {
            name = "\(clean) \(n).\(ext)"
            n += 1
        }
        return (name, package.sourcesURL.appendingPathComponent(name))
    }

    /// Registers a source loaded elsewhere (a process result) so regions can switch to it without a gap.
    func adopt(_ source: LoadedSource) {
        loaded[source.ref.id] = source
        failures[source.ref.id] = nil
    }

    /// Sources no region uses.
    var unusedSources: [SourceRef] {
        let used = Set(project.regions.map(\.sourceId))
        return project.sources.filter { !used.contains($0.id) }
    }

    /// Files in `sources/` that no remaining source points to, plus the unused sources' own package files.
    private func orphanFiles(keeping refs: [SourceRef]) -> [URL] {
        let kept = Set(refs.compactMap { ref -> String? in
            if case let .package(fileName) = ref.location { return fileName }
            return nil
        })
        let files = (try? FileManager.default.contentsOfDirectory(atPath: package.sourcesURL.path)) ?? []
        return files.filter { !kept.contains($0) && !$0.hasPrefix(".") }.map { package.sourcesURL.appendingPathComponent($0) }
    }

    /// What Clean Up Sources would remove: unused sources and their files, in bytes.
    func cleanUpPreview() -> (sources: Int, files: Int, bytes: Int64) {
        let unused = Set(unusedSources.map(\.id))
        let files = orphanFiles(keeping: project.sources.filter { !unused.contains($0.id) })
        let bytes = files.reduce(Int64(0)) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (unused.count, files.count, bytes)
    }

    /// Removes unused sources, their files in `sources/` and their caches. Clears undo, since undo could
    /// point regions back at deleted files.
    func cleanUpSources() {
        let unused = Set(unusedSources.map(\.id))
        var next = project
        next.sources.removeAll { unused.contains($0.id) }
        for url in orphanFiles(keeping: next.sources) { try? FileManager.default.removeItem(at: url) }
        for id in unused {
            try? FileManager.default.removeItem(at: package.peakURL(for: id))
            if let caches = try? FileManager.default.contentsOfDirectory(atPath: package.peaksURL.path) {
                for name in caches where name.hasPrefix(id.uuidString) {
                    try? FileManager.default.removeItem(at: package.peaksURL.appendingPathComponent(name))
                }
            }
            loaded[id] = nil
            failures[id] = nil
        }
        project = next
        undoManager.removeAllActions()
        changed()
    }

    /// Copies every external source into `sources/` as float32 CAF at its own rate and points the
    /// sources there, as one undo step. Runs the copies off the main thread.
    func consolidate(completion: @escaping @MainActor (Error?) -> Void) {
        let externals = project.sources.filter {
            if case .external = $0.location { return true }
            return false
        }
        guard !externals.isEmpty else { return completion(nil) }
        let package = package
        let targets = externals.map { ref in (ref, newSourceFile(base: (ref.name as NSString).deletingPathExtension)) }
        Task {
            let failure: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try package.ensureDirectories()
                    for (ref, file) in targets {
                        try Self.copyAsCAF(from: package.resolve(ref), to: file.url)
                    }
                    return nil
                } catch {
                    for (_, file) in targets { try? FileManager.default.removeItem(at: file.url) }
                    return error
                }
            }.value
            if failure == nil {
                apply("Consolidate") { p in
                    for (ref, file) in targets {
                        if let i = p.sources.firstIndex(where: { $0.id == ref.id }) {
                            p.sources[i].location = .package(fileName: file.name)
                        }
                    }
                }
            }
            completion(failure)
        }
    }

    nonisolated private static func copyAsCAF(from input: URL, to output: URL) throws {
        let inFile = try AVAudioFile(forReading: input)
        let format = inFile.processingFormat
        let outFile = try AVAudioFile(forWriting: output, settings: AudioFileFormat(container: .caf, sampleFormat: .float32,
                                                                                  sampleRate: format.sampleRate,
                                                                                  channelCount: Int(format.channelCount)).settings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536)!
        while inFile.framePosition < inFile.length {
            try inFile.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try outFile.write(from: buffer)
        }
    }

    // MARK: Sources

    private func loadMissingSources() {
        guard let rate = project.sessionRate else { return }
        let package = package
        for ref in project.sources where loaded[ref.id] == nil && !loading.contains(ref.id) && failures[ref.id] == nil {
            loading.insert(ref.id)
            Task.detached(priority: .userInitiated) { [weak self] in
                let result = Result { try SourceLoader.load(ref, in: package, sessionRate: rate) }
                await self?.finishLoading(ref.id, result)
            }
        }
    }

    private func finishLoading(_ id: UUID, _ result: Result<LoadedSource, Error>) {
        loading.remove(id)
        switch result {
        case let .success(source):
            loaded[id] = source
            if let t = source.peakBuildSeconds {
                peakTimes[id] = t
                NSLog("Tape peaks for \(source.ref.name): \(String(format: "%.2f", t)) s")
            }
        case let .failure(error):
            failures[id] = error.localizedDescription
        }
        revision += 1
    }

    /// Snapshot for the renderer; regions whose source is not loaded yet are left out.
    func editList() -> EditList {
        var sources: [UUID: SampleSource] = [:]
        for (id, s) in loaded { sources[id] = s.source }
        return EditList(project: project, sources: sources)
    }

    var sessionRate: Double { project.sessionRate ?? 48000 }

    // MARK: Sequence

    /// Files of the sequence loaded at its playback rate, by `SequenceFile.versionID`. The same file twice loads once.
    @Published private(set) var sequenceSources: [UUID: LoadedSource] = [:]
    @Published private(set) var sequenceLoading: Set<UUID> = []
    @Published private(set) var sequenceFailures: [UUID: String] = [:]
    /// The rate `sequenceSources` are loaded at.
    private var sequenceRate: Double?

    var sequence: TapeSequence { project.sequence ?? TapeSequence() }

    /// One undoable change of the sequence; creates it on first use.
    func editSequence(_ name: String, _ change: (inout TapeSequence) -> Void) {
        apply(name) { p in
            var s = p.sequence ?? TapeSequence()
            change(&s)
            p.sequence = s
        }
    }

    /// Adds the files as tracks before item `index` (at the end for nil), each with the default gap. One undo step.
    @discardableResult
    func addToSequence(_ urls: [URL], at index: Int?) throws -> [UUID] {
        let files = try urls.map { try SequenceFile.read($0) }
        guard !files.isEmpty else { return [] }
        var ids: [UUID] = []
        editSequence(files.count == 1 ? "Add \(files[0].fileName)" : "Add \(files.count) Files") { s in
            let entries = files.map { SequenceEntry(file: $0, gap: s.defaultGap) }
            ids = entries.map(\.id)
            SequenceOperations.insert(&s, entries, at: index)
        }
        return ids
    }

    /// A change of the sequence that is not an edit and is not undone: a moved file found again, a changed file
    /// taken as played.
    func updateSequenceSilently(_ change: (inout TapeSequence) -> Void) {
        guard var s = project.sequence else { return }
        change(&s)
        guard s != project.sequence else { return }
        project.sequence = s
        changed()
    }

    // MARK: Sequence files on disk

    /// Entries whose file is not as the entry knows it: changed (a new bounce) or missing. Unchanged ones are absent.
    @Published private(set) var sequenceFileStates: [UUID: SequenceFileState] = [:]

    /// The entry's file as it is on disk now: the new bounce of a changed file, else the one the entry knows.
    func currentFile(_ entry: SequenceEntry) -> SequenceFile {
        if case let .changed(now) = sequenceFileStates[entry.id] { return now }
        return entry.file
    }

    func isMissing(_ entry: SequenceEntry) -> Bool { sequenceFileStates[entry.id] == .missing }

    func isChanged(_ entry: SequenceEntry) -> Bool {
        if case .changed = sequenceFileStates[entry.id] { return true }
        return false
    }

    /// The same for pre-masters, by entry id.
    @Published private(set) var premasterFileStates: [UUID: SequenceFileState] = [:]

    /// The entry's pre-master as it is on disk now, nil without one.
    func currentPremaster(_ entry: SequenceEntry) -> SequenceFile? {
        guard let p = entry.premaster else { return nil }
        if case let .changed(now) = premasterFileStates[entry.id] { return now }
        return p.file
    }

    func isPremasterMissing(_ entry: SequenceEntry) -> Bool { premasterFileStates[entry.id] == .missing }

    func isPremasterChanged(_ entry: SequenceEntry) -> Bool {
        if case .changed = premasterFileStates[entry.id] { return true }
        return false
    }

    /// What `version` of the row plays: the master always; the pre-master when the row has one that is there and
    /// aligned. Nil otherwise (the row then plays its master in that position).
    func take(_ entry: SequenceEntry, _ version: SequenceVersion) -> SequenceTake? {
        switch version {
        case .master:
            return .master(entry, file: currentFile(entry))
        case .premaster:
            guard let p = entry.premaster, p.isAligned, let offset = p.offset, let file = currentPremaster(entry),
                  !isPremasterMissing(entry), p.setByHand || p.alignedVersions == alignmentVersions(entry) else { return nil }
            return .premaster(entry, master: currentFile(entry), premaster: file, offset: offset)
        }
    }

    /// Where a row's pre-master stands, for its row and the inspector.
    enum PremasterStatus: Equatable {
        case none
        case missing
        /// Waiting for, or in, an automatic match.
        case aligning
        /// The last automatic match was weak: the offset is not used until set by hand.
        case notAligned
        /// Set by hand, and a file changed or was replaced since: the offset still plays, but wants a look.
        case check(offset: Double)
        case aligned(offset: Double, byHand: Bool)
    }

    func premasterStatus(_ e: SequenceEntry) -> PremasterStatus {
        guard let p = e.premaster else { return .none }
        if isPremasterMissing(e) { return .missing }
        if needsCheck(e), let offset = p.offset { return .check(offset: offset) }
        if take(e, .premaster) != nil, let offset = p.offset { return .aligned(offset: offset, byHand: p.setByHand) }
        if aligningEntry == e.id || needsAlignment(e) { return .aligning }
        return .notAligned
    }

    /// Looks at every file of the sequence, masters and pre-masters. A moved file is taken at its new path; a changed
    /// one is marked until it has been played; a missing one is marked until it is there again or located.
    func checkSequenceFiles() {
        var states: [UUID: SequenceFileState] = [:], preStates: [UUID: SequenceFileState] = [:]
        var moved: [UUID: SequenceFile] = [:], preMoved: [UUID: SequenceFile] = [:]
        func look(_ id: UUID, _ file: SequenceFile, states: inout [UUID: SequenceFileState], moved: inout [UUID: SequenceFile]) {
            switch SequenceFileState.check(file) {
            case .unchanged: break
            case let .moved(now): moved[id] = now
            case let .changed(now):
                // Moved and changed: the new path is kept, the change still shows.
                if now.path != file.path {
                    var known = file
                    known.path = now.path
                    moved[id] = known
                }
                states[id] = .changed(now)
            case .missing: states[id] = .missing
            }
        }
        for e in sequence.entries {
            look(e.id, e.file, states: &states, moved: &moved)
            if let p = e.premaster { look(e.id, p.file, states: &preStates, moved: &preMoved) }
        }
        if !moved.isEmpty || !preMoved.isEmpty {
            updateSequenceSilently { s in
                for (id, f) in moved { s.updateEntry(id) { $0.file = f } }
                for (id, f) in preMoved { s.updateEntry(id) { $0.premaster?.file = f } }
            }
        }
        if states != sequenceFileStates || preStates != premasterFileStates {
            sequenceFileStates = states
            premasterFileStates = preStates
            revision += 1
        }
    }

    /// Playback went through a changed track in `version`: the new bounce becomes the file the entry knows.
    func acknowledgeSequenceFile(_ id: UUID, version: SequenceVersion = .master) {
        switch version {
        case .master:
            guard case let .changed(now) = sequenceFileStates[id] else { return }
            updateSequenceSilently { $0.updateEntry(id) { $0.file = now } }
            sequenceFileStates[id] = nil
        case .premaster:
            guard case let .changed(now) = premasterFileStates[id] else { return }
            updateSequenceSilently { $0.updateEntry(id) { $0.premaster?.file = now } }
            premasterFileStates[id] = nil
        }
        revision += 1
    }

    // MARK: Pre-masters

    /// The row's pre-master becomes `url`, found anew; an offset set by hand stays and is marked for checking.
    /// One undo step.
    func setPremaster(_ id: UUID, url: URL, actionName: String = "Set Pre-master") throws {
        let file = try SequenceFile.read(url)
        editSequence(actionName) { s in
            s.updateEntry(id) { e in
                if var p = e.premaster, p.setByHand {
                    p.file = file
                    e.premaster = p
                } else {
                    e.premaster = PremasterSource(file: file)
                }
            }
        }
        premasterFileStates[id] = nil
        checkSequenceFiles()
    }

    /// An offset set by hand whose files changed (on disk or replaced) since it was set or confirmed.
    func needsCheck(_ e: SequenceEntry) -> Bool {
        guard let p = e.premaster, p.setByHand, p.offset != nil, let versions = alignmentVersions(e) else { return false }
        return p.alignedVersions != versions
    }

    /// "Check alignment" answered: the offset is right for the files as they are now. One undo step.
    func confirmAlignment(_ ids: Set<UUID>) {
        editSequence("Confirm Alignment") { s in
            for id in ids {
                guard let e = s.entry(id), let versions = alignmentVersions(e) else { continue }
                s.updateEntry(id) { $0.premaster?.alignedVersions = versions }
            }
        }
    }

    /// Align Pre-master: the offset set by hand (seconds). Kept until changed by hand or replaced by Find Again.
    func setPremasterOffset(_ id: UUID, offset: Double) {
        guard let e = sequence.entry(id), e.premaster != nil else { return }
        let versions = alignmentVersions(e)
        editSequence("Align Pre-master") { s in
            s.updateEntry(id) {
                $0.premaster?.offset = offset
                $0.premaster?.setByHand = true
                $0.premaster?.alignedVersions = versions
            }
        }
    }

    /// Find Again, accepted: the automatic match replaces the offset, also one set by hand. One undo step.
    func applyFoundOffset(_ id: UUID, _ match: PremasterAlignment.Match) {
        guard let e = sequence.entry(id) else { return }
        let versions = alignmentVersions(e)
        editSequence("Find Pre-master Offset") { s in
            s.updateEntry(id) {
                $0.premaster?.offset = match.offset
                $0.premaster?.confidence = match.confidence
                $0.premaster?.setByHand = false
                $0.premaster?.alignedVersions = versions
            }
        }
    }

    /// Runs the automatic match for the row's files as they are now, without changing anything.
    func findOffset(_ e: SequenceEntry) async throws -> PremasterAlignment.Match {
        guard let pre = currentPremaster(e) else { throw CocoaError(.fileNoSuchFile) }
        let masterURL = currentFile(e).resolvedURL(), preURL = pre.resolvedURL()
        return try await Task.detached(priority: .userInitiated) {
            try PremasterAlignment.find(master: masterURL, premaster: preURL)
        }.value
    }

    /// Add Pre-masters, confirmed: each row gets its file with the match found for it. A row whose offset was set by
    /// hand keeps it with the new file, marked for checking. One undo step.
    func addPremasters(_ pairs: [(id: UUID, file: SequenceFile, match: PremasterAlignment.Match?)]) {
        guard !pairs.isEmpty else { return }
        editSequence(pairs.count == 1 ? "Add Pre-master" : "Add Pre-masters") { s in
            for pair in pairs {
                guard let e = s.entry(pair.id) else { continue }
                let versions = [currentFile(e).contentID, pair.file.contentID]
                s.updateEntry(pair.id) { e in
                    if var p = e.premaster, p.setByHand, p.offset != nil {
                        p.file = pair.file
                        e.premaster = p
                    } else {
                        var p = PremasterSource(file: pair.file)
                        if let m = pair.match {
                            p.offset = m.offset
                            p.confidence = m.confidence
                            p.alignedVersions = versions
                        }
                        e.premaster = p
                    }
                }
            }
        }
        for pair in pairs { premasterFileStates[pair.id] = nil }
        checkSequenceFiles()
    }

    func removePremasters(_ ids: Set<UUID>) {
        editSequence(ids.count == 1 ? "Remove Pre-master" : "Remove Pre-masters") { s in
            for id in ids { s.updateEntry(id) { $0.premaster = nil } }
        }
    }

    /// The row whose pre-master is being aligned now.
    @Published private(set) var aligningEntry: UUID?
    private var alignFailures: Set<[UUID]> = []

    /// The versions an automatic match of the row would be for, nil when either file is not there.
    func alignmentVersions(_ e: SequenceEntry) -> [UUID]? {
        guard let p = currentPremaster(e), !isMissing(e), !isPremasterMissing(e) else { return nil }
        return [currentFile(e).contentID, p.contentID]
    }

    /// Whether the row waits for an automatic match: it has a pre-master, not set by hand, not matched for these files.
    func needsAlignment(_ e: SequenceEntry) -> Bool {
        guard let p = e.premaster, !p.setByHand, let versions = alignmentVersions(e) else { return false }
        return p.alignedVersions != versions && !alignFailures.contains(versions)
    }

    /// Finds the offset of every row that needs it, one at a time in the background. A file changed or replaced since
    /// is matched again; an offset set by hand is kept.
    func alignPremasters() {
        guard aligningEntry == nil, let e = sequence.entries.first(where: needsAlignment), let versions = alignmentVersions(e),
              let pre = currentPremaster(e) else { return }
        let masterURL = currentFile(e).resolvedURL(), preURL = pre.resolvedURL()
        aligningEntry = e.id
        revision += 1
        Task.detached(priority: .utility) { [weak self] in
            let result = Result { try PremasterAlignment.find(master: masterURL, premaster: preURL) }
            await self?.finishAlignment(e.id, versions: versions, result)
        }
    }

    private func finishAlignment(_ id: UUID, versions: [UUID], _ result: Result<PremasterAlignment.Match, Error>) {
        aligningEntry = nil
        switch result {
        case let .success(match):
            if let e = sequence.entry(id), alignmentVersions(e) == versions, e.premaster?.setByHand == false {
                updateSequenceSilently { s in
                    s.updateEntry(id) {
                        $0.premaster?.offset = match.offset
                        $0.premaster?.confidence = match.confidence
                        $0.premaster?.alignedVersions = versions
                    }
                }
            }
        case let .failure(error):
            NSLog("Tape: aligning failed: \(error)")
            alignFailures.insert(versions)
        }
        revision += 1
        alignPremasters()
    }

    // MARK: Sequence measurements

    /// Measurements by what they depend on (file version, played part, fades); kept in the package as a cache.
    @Published private(set) var sequenceMeasurements: [SequenceMeasurementKey: SequenceMeasurement] = [:]
    @Published private(set) var sequenceMeasuring: SequenceMeasurementKey?
    private var measurementsRead = false

    func measurementKey(_ entry: SequenceEntry) -> SequenceMeasurementKey {
        SequenceMeasurementKey(entry: entry, file: currentFile(entry))
    }

    func sequenceMeasurement(for entry: SequenceEntry) -> SequenceMeasurement? { sequenceMeasurements[measurementKey(entry)] }

    /// The measurement of one version of the row; nil without that version or before it is measured.
    func sequenceMeasurement(for entry: SequenceEntry, _ version: SequenceVersion) -> SequenceMeasurement? {
        take(entry, version).flatMap { sequenceMeasurements[SequenceMeasurementKey(take: $0)] }
    }

    func isMeasuring(_ entry: SequenceEntry) -> Bool { sequenceMeasuring == measurementKey(entry) }

    func isMeasuring(_ entry: SequenceEntry, _ version: SequenceVersion) -> Bool {
        take(entry, version).map { sequenceMeasuring == SequenceMeasurementKey(take: $0) } ?? false
    }

    /// Every take the list can show: each master, and each aligned pre-master that holds some of its range.
    func measurableTakes() -> [SequenceTake] {
        sequence.entries.flatMap { e -> [SequenceTake] in
            var out: [SequenceTake] = []
            if !isMissing(e) { out.append(.master(e, file: currentFile(e))) }
            if let t = take(e, .premaster), !t.range.isEmpty { out.append(t) }
            return out
        }
    }

    private var measurementsURL: URL { package.peaksURL.appendingPathComponent("sequence-measurements.json") }

    private struct StoredMeasurement: Codable {
        var key: SequenceMeasurementKey
        var value: SequenceMeasurement
        /// Measurements of another version are measured again.
        var version: Int? = SequenceMeasurement.version
    }

    private static func measurementCoder() -> (JSONEncoder, JSONDecoder) {
        let e = JSONEncoder(), d = JSONDecoder()
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return (e, d)
    }

    /// Measures every track that has no measurement for its current state, one at a time in the background.
    /// Nothing starts during a drag; the result of the drag is measured when it ends.
    func measureSequence() {
        if !measurementsRead {
            measurementsRead = true
            if let data = try? Data(contentsOf: measurementsURL),
               let stored = try? Self.measurementCoder().1.decode([StoredMeasurement].self, from: data) {
                for s in stored where s.version == SequenceMeasurement.version { sequenceMeasurements[s.key] = s.value }
            }
        }
        guard sequenceMeasuring == nil, !isInGesture else { return }
        guard let take = measurableTakes().first(where: {
            let key = SequenceMeasurementKey(take: $0)
            return sequenceMeasurements[key] == nil && !measureFailures.contains(key)
        }) else { return }
        let key = SequenceMeasurementKey(take: take)
        let reader = SequenceTrackReader(take: take)
        sequenceMeasuring = key
        Task.detached(priority: .utility) { [weak self] in
            let result = Result { try SequenceMeasurement.measure(reader) }
            await self?.finishMeasurement(key, result)
        }
    }

    private var measureFailures: Set<SequenceMeasurementKey> = []

    private func finishMeasurement(_ key: SequenceMeasurementKey, _ result: Result<SequenceMeasurement, Error>) {
        sequenceMeasuring = nil
        switch result {
        case let .success(m):
            sequenceMeasurements[key] = m
            saveMeasurements()
        case let .failure(error):
            NSLog("Tape: measuring failed: \(error)")
            measureFailures.insert(key)
        }
        revision += 1
        measureSequence()
    }

    /// Keeps the measurements of the entries as they are now.
    private func saveMeasurements() {
        let keys = Set(measurableTakes().map { SequenceMeasurementKey(take: $0) })
        let stored = sequenceMeasurements.filter { keys.contains($0.key) }.map { StoredMeasurement(key: $0.key, value: $0.value) }
        let url = measurementsURL
        let package = package
        Self.ioQueue.async {
            try? package.ensureDirectories()
            if let data = try? Self.measurementCoder().0.encode(stored) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Opens every file of the sequence at `rate` (converted for listening when its own rate differs), with its
    /// waveform, in the package cache. Loads at another rate replace the earlier ones.
    func loadSequenceSources(rate: Double) {
        if sequenceRate != rate {
            sequenceRate = rate
            sequenceSources = [:]
            sequenceFailures = [:]
        }
        let package = package
        var files = sequence.entries.filter { !isMissing($0) }.map { currentFile($0) }
        files += sequence.entries.filter { !isPremasterMissing($0) }.compactMap { currentPremaster($0) }
        for file in files {
            let id = file.versionID
            guard sequenceSources[id] == nil, !sequenceLoading.contains(id), sequenceFailures[id] == nil else { continue }
            sequenceLoading.insert(id)
            let ref = file.sourceRef(id: id)
            Task.detached(priority: .userInitiated) { [weak self] in
                let result = Result { try SourceLoader.load(ref, in: package, sessionRate: rate) }
                await self?.finishSequenceLoad(id, rate: rate, result)
            }
        }
    }

    private func finishSequenceLoad(_ id: UUID, rate: Double, _ result: Result<LoadedSource, Error>) {
        sequenceLoading.remove(id)
        guard rate == sequenceRate else {
            loadSequenceSources(rate: sequenceRate ?? rate)
            return
        }
        switch result {
        case let .success(source): sequenceSources[id] = source
        case let .failure(error): sequenceFailures[id] = error.localizedDescription
        }
        revision += 1
    }

    /// Source length in session frames, the limit for trimming a region's end.
    func sourceLength(_ id: UUID) -> Int64 {
        if id == Region.gapSourceID { return Region.gapOrigin * 2 }
        if let loaded = loaded[id] { return loaded.source.frameCount }
        return project.source(id)?.sessionFrameCount(sessionRate: sessionRate) ?? 0
    }
}
