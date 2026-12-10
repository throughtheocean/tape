import AppKit
import AVFoundation
import Combine
import TapeCore

/// One open `.tape` package: the undoable project, view state, loaded sources and autosave.
@MainActor
final class TapeDocument: ObservableObject {
    private(set) var package: TapePackage
    @Published private(set) var project: Project {
        didSet { if exportedWhole, project.timelineWithoutPlaces != oldValue.timelineWithoutPlaces { exportedWhole = false } }
    }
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
        let (document, followed) = Self.followingRelativePaths(file.document, package: package.url)
        project = document
        exportedProject = document
        earlierSources = Set(document.sources)
        view = file.view
        if project.sequence != nil { checkSequenceFiles() }
        if followed { scheduleSave() }
        loadMissingSources()
    }

    /// Files in the folder the package is in or below are looked for at their place from there first, so a moved
    /// or copied album folder opens with everything found. Only the same file is taken: a source of the same length,
    /// rate and channels, a sequence file of the same size. Not an edit.
    private static func followingRelativePaths(_ project: Project, package: URL) -> (Project, Bool) {
        let base = package.deletingLastPathComponent()
        var p = project, followed = false
        func there(_ path: String, _ relative: String?, _ identity: FileLocator.Identity) -> URL? {
            guard let relative else { return nil }
            let url = base.appendingPathComponent(relative)
            guard url.standardizedFileURL.path != URL(fileURLWithPath: path).standardizedFileURL.path,
                  FileManager.default.fileExists(atPath: url.path), identity.matches(url) else { return nil }
            return url
        }
        for (i, s) in p.sources.enumerated() {
            guard case let .external(path, _) = s.location,
                  let url = there(path, s.relativePath, .audio(frames: s.frameCount, sampleRate: s.sampleRate, channels: s.channelCount))
            else { continue }
            p.sources[i].location = .external(path: url.path, bookmark: TapePackage.bookmark(for: url))
            followed = true
        }
        let files = p.sequenceFileIDs
        // A file in a self-contained copy is where the copy is now, whatever path was saved. A disk that keeps dates
        // only to the second or two (exFAT, FAT, HFS+) rounds them when the copy is written or moved there: the same
        // size and a date within the tolerance is the same file, taken with the date the disk shows.
        for id in files {
            guard let f = p.facts.files[id], let place = f.inPackage else { continue }
            let url = package.appendingPathComponent(place)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let moved = url.standardizedFileURL.path != URL(fileURLWithPath: f.path).standardizedFileURL.path
            var now = f
            if let disk = try? FileStamp(url: url), disk.size == f.size, !disk.matches(f.stamp),
               abs(disk.modified.timeIntervalSince(f.modified)) <= FileLocator.dateTolerance, let read = try? SequenceFile.read(url) {
                p.relocate(id, to: read, as: .same)
                now = p.facts.files[id] ?? read
                now.inPackage = f.inPackage
                now.origin = f.origin
            } else if !moved {
                continue
            }
            now.path = url.path
            now.bookmark = nil
            p.updateFile(id) { $0 = now }
            followed = true
        }
        for id in files {
            guard let f = p.facts.files[id], let url = there(f.path, f.relativePath, .file(size: f.size, modified: f.modified)),
                  let read = try? SequenceFile.read(url) else { continue }
            p.relocate(id, to: read, as: .of(url, for: f))
            followed = true
        }
        return (p, followed)
    }

    // MARK: Untitled documents

    static var untitledDirectory: URL {
        #if DEBUG
        // Self-tests never create or delete anything in the user's own folder.
        if UserDefaults.standard.string(forKey: "TapeSelfTest") != nil {
            return URL(fileURLWithPath: "/tmp/tape-selftest/Untitled", isDirectory: true)
        }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Tape/Untitled", isDirectory: true)
    }

    static func createUntitled() throws -> TapeDocument {
        try FileManager.default.createDirectory(at: untitledDirectory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        // Two new documents within the same second get their own packages.
        var url = untitledDirectory.appendingPathComponent("Untitled \(stamp).tape")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = untitledDirectory.appendingPathComponent("Untitled \(stamp) \(n).tape")
            n += 1
        }
        let package = try TapePackage.create(at: url)
        let document = try TapeDocument(package: package)
        if case let .acquired(lock) = PackageLock.acquire(package.url) { document.lock = lock }
        return document
    }

    /// Held while this Tape has the package open; nil where the volume takes no locks.
    var lock: PackageLock?

    /// A clean close: the lock file goes with the lock.
    func releaseLock() {
        lock?.release()
        lock = nil
    }

    var isUntitled: Bool {
        package.url.deletingLastPathComponent().standardizedFileURL.path == Self.untitledDirectory.standardizedFileURL.path
    }

    var displayName: String { isUntitled ? "Untitled" : package.name }

    /// The timeline changed since it was opened or its mix last exported. The sequence has its own export and does
    /// not count.
    var hasUnexportedChanges: Bool { project.timelineWithoutPlaces != exportedProject.timelineWithoutPlaces }

    /// A Mix export of the whole timeline finished in this run, the timeline has not changed since, and the file
    /// is not a reduced copy of audio that exists only here. Not kept: after a restart Tape asks again.
    private(set) var exportedWhole = false

    /// A Mix export of the whole timeline finished with `settings`.
    func markExported(_ settings: ExportSettings) {
        exportedProject = project
        exportedWhole = !isReducedCopy(settings)
    }

    /// For audio that exists only in this package, AAC, 16 bit, a lower rate than its sources or fewer channels
    /// than they have keep less than the package holds.
    private func isReducedCopy(_ s: ExportSettings) -> Bool {
        guard ownAudio.count > 0 else { return false }
        let rate = project.sources.map(\.sampleRate).max() ?? 0
        let sourceChannels = project.sources.map(\.channelCount).max() ?? 0
        let channels = s.layout.fileChannels(session: project.mixChannelCount)
        return s.container == .aac || s.sampleFormat == .int16 || s.sampleRate < rate
            || (channels.count == 1 && channels[0] < sourceChannels)
    }

    // MARK: One track

    /// An audio file holds everything that can be heard: no sequence, at least one region, all regions on one
    /// track. Empty tracks are silent; track and master settings are in the mix. Compare only shows tracks.
    var playsAsOneFile: Bool {
        guard project.sequence?.items.isEmpty ?? true, let first = project.regions.first else { return false }
        return project.regions.allSatisfy { $0.trackId == first.trackId }
    }

    /// One file from disk as imported: one region over the whole file from the start, no gain, fades or
    /// processing, the track and master as they come, nothing in `sources/`. Undone edits count as none.
    var isUntouchedFile: Bool {
        let p = project
        guard p.sources.count == 1, p.regions.count == 1, p.sequence?.items.isEmpty ?? true, ownAudioFiles.isEmpty,
              let rate = p.sessionRate, case .external = p.sources[0].location, let track = p.track(p.regions[0].trackId)
        else { return false }
        let r = p.regions[0], s = p.sources[0]
        return r.sourceId == s.id && r.position == 0 && r.sourceIn == 0 && r.sourceOut == s.sessionFrameCount(sessionRate: rate)
            && r.gainDB == 0 && r.fadeIn.length == 0 && r.fadeOut.length == 0
            && track.gainDB == 0 && track.pan == 0 && !track.mute && p.master.gainDB == 0
    }

    /// Closing loses nothing: an untouched file from disk, or a timeline exported whole and unchanged since.
    var nothingToLose: Bool { playsAsOneFile && (isUntouchedFile || exportedWhole) }

    /// The audio files in the package's own `sources/` (recordings, processed and consolidated audio) and, in a
    /// self-contained copy, `files/`: what deleting the package deletes. Files referenced from elsewhere on disk are
    /// never in it.
    var ownAudioFiles: [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: package.sourcesURL.path)) ?? []
        let own = files.filter { !$0.hasPrefix(".") }.sorted().map { package.sourcesURL.appendingPathComponent($0) }
        let copied = package.url.appendingPathComponent(SelfContainedCopy.filesFolder)
        guard let walk = FileManager.default.enumerator(at: copied, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles]) else { return own }
        let inFiles = walk.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.path < $1.path }
        return own + inFiles
    }

    /// What the package's own audio is, for the question on closing an untitled document. A file in `files/` goes
    /// by the name its source has (`../files/…`); a sequence file there by its place and origin.
    var ownAudio: OwnAudio {
        let base = package.url.standardizedFileURL.path + "/"
        let files = ownAudioFiles.map { url -> String in
            let path = url.standardizedFileURL.path
            return url.deletingLastPathComponent().standardizedFileURL == package.sourcesURL.standardizedFileURL
                ? url.lastPathComponent : "../" + path.dropFirst(base.count)
        }
        guard !files.isEmpty else { return OwnAudio() }
        var sources = project.sources, played = Set(project.regions.map(\.sourceId))
        for f in project.allSequenceFiles {
            guard let inside = f.inPackage else { continue }
            let ref = SourceRef(name: f.fileName, location: .package(fileName: "../" + inside), sampleRate: f.sampleRate,
                                channelCount: f.channelCount, frameCount: f.frameCount, origin: f.origin)
            sources.append(ref)
            played.insert(ref.id)
        }
        return OwnAudio(files: files, sources: sources, earlier: Array(earlierSources), played: played) { path, bookmark in
            if let facts = SourceRef.FileFacts(url: URL(fileURLWithPath: path)) { return facts }
            guard let bookmark, let url = TapePackage.resolveBookmark(bookmark) else { return nil }
            return SourceRef.FileFacts(url: url)
        }
    }

    /// Sources the project had since it was opened; undo and redo can take them out while their files stay.
    private var earlierSources = Set<SourceRef>()

    #if DEBUG
    /// The project as a build without `origin` writes it back and opens it again.
    func dropOriginsForSelfTest() {
        for i in project.sources.indices { project.sources[i].origin = nil }
        earlierSources = Set(project.sources)
        changed()
    }
    #endif

    /// Nothing in the project and no audio file in `sources/` (an undone take leaves its file there).
    var isEmpty: Bool { isProjectEmpty && ownAudioFiles.isEmpty }

    private var isProjectEmpty: Bool { project.regions.isEmpty && project.sources.isEmpty && (project.sequence?.items.isEmpty ?? true) }

    /// Moves the package to a user chosen location.
    func move(to url: URL) throws {
        flushSaves()
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.trashItem(at: url, resultingItemURL: nil) }
        try fm.moveItem(at: package.url, to: url)
        package = TapePackage(url: url)
        if let lock {
            self.lock = lock.follow(to: url)
        } else if case let .acquired(lock) = PackageLock.acquire(url) {
            self.lock = lock
        }
        objectWillChange.send()
    }

    func deletePackage() {
        try? FileManager.default.removeItem(at: package.url)
    }

    /// Writes what is pending, then moves the package to the Trash; nothing is saved to its old place afterwards.
    /// Throws, and leaves everything as it was, when the move fails.
    func moveToTrash() throws {
        flushSaves()
        var trashed: NSURL?
        try FileManager.default.trashItem(at: package.url, resultingItemURL: &trashed)
        isTrashed = true
        #if DEBUG
        Self.lastTrashed = trashed as URL?
        #endif
    }

    private(set) var isTrashed = false
    #if DEBUG
    /// Where the last package went in the Trash, for the self-test.
    static var lastTrashed: URL?
    #endif

    // MARK: Undoable changes

    /// Applies one user action as one undo step named `name`. Magnetic tracks and connected regions settle after it.
    func apply(_ name: String, _ change: (inout Project) -> Void) {
        var next = project
        EditOperations.edit(&next, change)
        guard next != project else { return }
        replaceProject(next, actionName: name, shows: .of(project, next))
    }

    /// Which sequence undoing and redoing a step show.
    enum UndoShows {
        /// The one shown then: a step that changed only files or alignments.
        case shown
        /// The sequence whose rows the step changed.
        case sequence(UUID)
        /// As each side of the step had it: New, Duplicate, Rename and Delete.
        case asStored

        static func of(_ old: Project, _ new: Project) -> UndoShows {
            guard new.changesSequence(from: old) else { return .shown }
            return old.sequences == new.sequences && old.activeSequenceID == new.activeSequenceID ? .sequence(old.activeSequenceID) : .asStored
        }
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
        replaceProject(final, actionName: name, shows: .of(base, final))
    }

    /// Rows whose title Replace File left as entered by hand, for "Title kept: entered by hand" in their status line
    /// until the next edit (or undo).
    @Published var titleKept: Set<UUID> = []

    private func replaceProject(_ next: Project, actionName: String, shows: UndoShows) {
        titleKept = []
        var next = next, previous = project
        switch shows {
        case .shown: next.showSequence(project.activeSequenceID)
        case let .sequence(id):
            next.showSequence(id)
            previous.showSequence(id)
        case .asStored: break
        }
        project = next
        earlierSources.formUnion(next.sources)
        undoManager.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.replaceProject(previous, actionName: actionName, shows: shows) }
        }
        undoManager.setActionName(actionName)
        // A source located elsewhere (or back, by undo) is read again from where it is now.
        for s in next.sources where previous.source(s.id).map({ $0.location != s.location }) ?? false {
            loaded[s.id] = nil
            failures[s.id] = nil
        }
        changed()
        if Self.sequenceFiles(previous) != Self.sequenceFiles(next) { checkSequenceFiles() }
        loadMissingSources()
    }

    private static func sequenceFiles(_ p: Project) -> [String] {
        p.allSequenceFiles.map(\.path)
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
        guard newer == nil, !isTrashed else { return }
        let file = ProjectFile(document: project.withRelativePaths(under: package.url.deletingLastPathComponent()), view: view)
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
                            channelCount: result.channelCount, frameCount: result.frames, preRollFrames: result.preRollFrames,
                            origin: .recorded)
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
                            channelCount: result.channelCount, frameCount: result.frames, preRollFrames: result.preRollFrames,
                            origin: .recorded)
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
            // Size and date of each original as it was copied, so a later change to it is noticed.
            let outcome: Result<[UUID: SourceRef.FileFacts], Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try package.ensureDirectories()
                    var facts: [UUID: SourceRef.FileFacts] = [:]
                    for (ref, file) in targets {
                        let original = package.resolve(ref)
                        facts[ref.id] = SourceRef.FileFacts(url: original)
                        try Self.copyAsCAF(from: original, to: file.url)
                    }
                    return .success(facts)
                } catch {
                    for (_, file) in targets { try? FileManager.default.removeItem(at: file.url) }
                    return .failure(error)
                }
            }.value
            if case let .success(facts) = outcome {
                apply("Consolidate") { p in
                    for (ref, file) in targets {
                        if let i = p.sources.firstIndex(where: { $0.id == ref.id }) {
                            if case let .external(path, bookmark) = ref.location {
                                p.sources[i].origin = .consolidated(path: path, bookmark: bookmark, size: facts[ref.id]?.size,
                                                                    modified: facts[ref.id]?.modified)
                            }
                            p.sources[i].location = .package(fileName: file.name)
                        }
                    }
                }
            }
            if case let .failure(error) = outcome { completion(error) } else { completion(nil) }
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
            failures[id] = project.source(id).map(isSourceMissing) == true ? "file not found" : error.localizedDescription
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

    // MARK: Sequences

    /// Shows another sequence. Not an undo step; saved as the shown one.
    func showSequence(_ id: UUID) {
        updateFactsSilently { $0.showSequence(id) }
    }

    /// New Sequence or Duplicate Sequence, one undo step. `activeName`: the shown one's name, when it is the second.
    func addSequence(duplicate: Bool, named name: String, renamingActive activeName: String?) {
        apply(duplicate ? "Duplicate Sequence" : "New Sequence") { p in
            if duplicate { p.duplicateSequence(named: name, renamingActive: activeName) } else {
                p.newSequence(named: name, renamingActive: activeName)
            }
        }
    }

    func renameSequence(_ id: UUID, to name: String) {
        apply("Rename Sequence") { $0.renameSequence(id, to: name) }
    }

    func deleteSequence(_ id: UUID) {
        apply("Delete Sequence") { $0.deleteSequence(id) }
    }

    /// A change of files or alignments that is not an edit and is not undone: a moved file found again, a changed
    /// file taken as played, an offset found in the background.
    func updateFactsSilently(_ change: (inout Project) -> Void) {
        var p = project
        change(&p)
        guard p != project else { return }
        project = p
        changed()
    }

    // MARK: Sequence files on disk

    /// Files of the sequence not as the project knows them, by file id: changed (a new bounce) or missing.
    /// Unchanged ones are absent. Every row that plays a file shares its state.
    @Published private(set) var fileStates: [UUID: SequenceFileState] = [:]

    /// The state of the file `version` of the row plays; nil when it is as known.
    func fileState(_ entry: SequenceEntry, _ version: SequenceVersion = .master) -> SequenceFileState? {
        project.fileID(row: entry.id, version).flatMap { fileStates[$0] }
    }

    /// The entry's file as it is on disk now: the new bounce of a changed file, else the one the entry knows.
    func currentFile(_ entry: SequenceEntry) -> SequenceFile {
        if case let .changed(now) = fileState(entry) { return now }
        return entry.file
    }

    func isMissing(_ entry: SequenceEntry) -> Bool { fileState(entry) == .missing }

    func isChanged(_ entry: SequenceEntry) -> Bool {
        if case .changed = fileState(entry) { return true }
        return false
    }

    /// The entry's file of `version` as it is on disk now, nil without that version.
    func currentFile(_ entry: SequenceEntry, _ version: SequenceVersion) -> SequenceFile? {
        guard version != .master else { return currentFile(entry) }
        guard let p = entry.source(version) else { return nil }
        if case let .changed(now) = fileState(entry, version) { return now }
        return p.file
    }

    /// The entry's pre-master as it is on disk now, nil without one.
    func currentPremaster(_ entry: SequenceEntry) -> SequenceFile? { currentFile(entry, .premaster) }

    func isMissing(_ entry: SequenceEntry, _ version: SequenceVersion) -> Bool { fileState(entry, version) == .missing }

    func isChanged(_ entry: SequenceEntry, _ version: SequenceVersion) -> Bool {
        if case .changed = fileState(entry, version) { return true }
        return false
    }

    func isPremasterMissing(_ entry: SequenceEntry) -> Bool { isMissing(entry, .premaster) }

    func isPremasterChanged(_ entry: SequenceEntry) -> Bool { isChanged(entry, .premaster) }

    /// What `version` of the row plays: the master always; the pre-master or clean version when the row has one that
    /// is there and aligned. Nil otherwise (the row then plays another version in that position).
    func take(_ entry: SequenceEntry, _ version: SequenceVersion) -> SequenceTake? {
        switch version {
        case .master:
            return .master(entry, file: currentFile(entry))
        case .premaster, .clean:
            guard let p = entry.source(version), p.isAligned, let offset = p.offset, let file = currentFile(entry, version),
                  !isMissing(entry, version), p.setByHand || p.alignedVersions == alignmentVersions(entry, version) else { return nil }
            return .aligned(version, entry, master: currentFile(entry), file: file, offset: offset)
        }
    }

    /// Where a row's pre-master or clean version stands, for its row and the inspector.
    enum PremasterStatus: Equatable {
        case none
        case missing
        /// Waiting for, or in, an automatic match.
        case aligning
        /// The last automatic match was weak: the offset is not used until set by hand.
        case notAligned
        /// Set by hand, and a file changed or was replaced since: the offset still plays, but wants a look.
        case check(offset: Double)
        /// The automatic match found two places fitting almost equally: `offset`, the better one, plays until
        /// confirmed or aligned by hand; `other` is the second.
        case closeCall(offset: Double, other: Double)
        case aligned(offset: Double, byHand: Bool)
    }

    /// The status of the row's pre-master, or of `version`.
    func premasterStatus(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> PremasterStatus {
        guard let p = e.source(version) else { return .none }
        if isMissing(e, version) { return .missing }
        if p.isCloseCall, let c = p.closeCall, let offset = p.offset, take(e, version) != nil {
            return .closeCall(offset: offset, other: c.other)
        }
        if needsCheck(e, version), let offset = p.offset { return .check(offset: offset) }
        if take(e, version) != nil, let offset = p.offset { return .aligned(offset: offset, byHand: p.setByHand) }
        if (aligningPair != nil && aligningPair == alignmentVersions(e, version)) || needsAlignment(e, version) { return .aligning }
        return .notAligned
    }

    /// Looks at every file of the sequence, masters, pre-masters and clean versions, once each. A moved file is taken at its new
    /// path; a changed one is marked until it has been played; a missing one is marked until it is there again or
    /// located.
    func checkSequenceFiles() {
        let (states, moved) = project.checkSequenceFiles()
        if !moved.isEmpty {
            // A master under another name retitles its rows as Replace File does; like the new path, not an edit.
            updateFactsSilently { p in for (id, f) in moved { p.moveFile(id, to: f) } }
        }
        if states != fileStates {
            fileStates = states
            revision += 1
        }
    }

    /// Playback went through a changed track in `version`: the new bounce becomes the file the project knows, for
    /// every row that plays it.
    func acknowledgeSequenceFile(_ id: UUID, version: SequenceVersion = .master) {
        guard let file = project.fileID(row: id, version), case let .changed(now) = fileStates[file] else { return }
        updateFactsSilently { $0.updateFile(file) { $0 = now } }
        fileStates[file] = nil
        revision += 1
    }

    // MARK: Pre-masters

    /// The row's pre-master (or clean version) becomes `url`, found anew; an offset set by hand stays and is marked for
    /// checking. Every row of the track gets it; no title changes. One undo step.
    func setPremaster(_ id: UUID, url: URL, version: SequenceVersion = .premaster, actionName: String? = nil) throws {
        let file = try SequenceFile.read(url)
        apply(actionName ?? "Set \(version.title)") { p in Self.setVersion(&p, id, version, file) }
        checkSequenceFiles()
    }

    /// `version` of the row's track becomes `file`, keeping an offset set by hand (marked for checking when the files
    /// changed).
    static func setVersion(_ p: inout Project, _ id: UUID, _ version: SequenceVersion, _ file: SequenceFile) {
        let keep = p.sequence?.entry(id)?.source(version)?.setByHand == true
        if version == .clean { p.setClean(row: id, file, keepAlignment: keep) } else { p.setPremaster(row: id, file, keepAlignment: keep) }
    }

    /// An offset that waits for Confirm: set by hand, with files changed (on disk or replaced) since it was set or
    /// confirmed; or the better place of a close call, for the files as they are.
    func needsCheck(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> Bool {
        guard let p = e.source(version), p.offset != nil, let versions = alignmentVersions(e, version) else { return false }
        if p.setByHand { return p.alignedVersions != versions }
        return p.isCloseCall && p.alignedVersions == versions
    }

    /// The versions of the row that wait for Confirm.
    func versionsNeedingCheck(_ e: SequenceEntry) -> [SequenceVersion] { SequenceVersion.aligned.filter { needsCheck(e, $0) } }

    /// "Check alignment" answered: the offset is right for the files as they are now. With `version` nil, every
    /// version of the rows that waits for it. One undo step.
    func confirmAlignment(_ ids: Set<UUID>, _ version: SequenceVersion? = nil) {
        apply("Confirm Alignment") { p in
            for id in ids {
                guard let e = p.sequence?.entry(id) else { continue }
                for v in version.map({ [$0] }) ?? versionsNeedingCheck(e) {
                    guard let versions = alignmentVersions(e, v) else { continue }
                    p.updateAlignment(row: id, v) {
                        $0.alignedVersions = versions
                        $0.closeCall?.confirmed = true
                    }
                }
            }
        }
    }

    /// Align Pre-master (or Align Clean): the offset set by hand (seconds). Kept until changed by hand or replaced by
    /// Find Again.
    func setPremasterOffset(_ id: UUID, _ version: SequenceVersion = .premaster, offset: Double) {
        guard let e = sequence.entry(id), e.source(version) != nil else { return }
        let versions = alignmentVersions(e, version)
        apply("Align \(version.title)") { p in
            p.updateAlignment(row: id, version) {
                $0.offset = offset
                $0.setByHand = true
                $0.alignedVersions = versions
                $0.closeCall = nil
            }
        }
    }

    /// Find Again, accepted: the automatic match replaces the offset, also one set by hand. One undo step.
    func applyFoundOffset(_ id: UUID, _ version: SequenceVersion = .premaster, _ match: PremasterAlignment.Match) {
        guard let e = sequence.entry(id) else { return }
        let versions = alignmentVersions(e, version)
        apply("Find \(version.title) Offset") { p in p.updateAlignment(row: id, version) { $0.take(match, versions: versions) } }
    }

    /// Runs the automatic match for the row's files as they are now, without changing anything. A clean version is
    /// matched against the master and the aligned pre-master, and the stronger match kept.
    func findOffset(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) async throws -> PremasterAlignment.Match {
        guard let file = currentFile(e, version) else { throw CocoaError(.fileNoSuchFile) }
        let masterURL = currentFile(e).resolvedURL(), url = file.resolvedURL()
        let pre = version == .clean ? cleanReference(e) : nil
        return try await Task.detached(priority: .userInitiated) {
            if version == .clean {
                let m = try PremasterAlignment.envelope(masterURL), c = try PremasterAlignment.envelope(url)
                let p = try pre.map { (envelope: try PremasterAlignment.envelope($0.url), offset: $0.offset) }
                return try PremasterAlignment.matchClean(m, c, premaster: p).match
            }
            return try PremasterAlignment.find(master: masterURL, premaster: url)
        }.value
    }

    /// The row's pre-master as a clean version can be matched against: there and aligned, with its offset.
    func cleanReference(_ e: SequenceEntry) -> (url: URL, offset: Double)? {
        guard let t = take(e, .premaster), let offset = e.premaster?.offset else { return nil }
        return (t.file.resolvedURL(), offset)
    }

    /// A file chosen for a row in Add Versions…, with what the sheet found for it.
    struct PremasterPair {
        var id: UUID
        var version: SequenceVersion = .premaster
        var file: SequenceFile
        var match: PremasterAlignment.Match?
        var difference: PremasterAlignment.Difference?
    }

    /// Add Versions, confirmed: each row gets its files with the match found for each. A row whose offset was set by
    /// hand keeps it with the new file, marked for checking. No title changes. One undo step.
    func addPremasters(_ pairs: [PremasterPair]) {
        guard !pairs.isEmpty else { return }
        let kinds = Set(pairs.map(\.version))
        let name = kinds.count > 1 ? "Add Versions" : pairs.count == 1 ? "Add \(pairs[0].version.title)"
            : kinds.first == .clean ? "Add Cleans" : "Add Pre-masters"
        apply(name) { p in
            for pair in pairs {
                guard let e = p.sequence?.entry(pair.id) else { continue }
                let versions = [currentFile(e).contentID, pair.file.contentID]
                if let old = e.source(pair.version), old.setByHand, old.offset != nil {
                    Self.setVersion(&p, pair.id, pair.version, pair.file)
                    continue
                }
                if pair.version == .clean {
                    p.setClean(row: pair.id, pair.file, keepAlignment: false)
                } else {
                    p.setPremaster(row: pair.id, pair.file, keepAlignment: false)
                }
                guard let m = pair.match else { continue }
                let previous = p.alignment(for: versions)?.difference
                p.updateAlignment(row: pair.id, pair.version) { s in
                    s.take(m, versions: versions)
                    s.difference = m.isClear || m.isCloseCall
                        ? pair.difference?.stored(versions: versions, offset: m.offset, previous: previous) : nil
                }
            }
        }
        checkSequenceFiles()
    }

    func removePremasters(_ ids: Set<UUID>, _ version: SequenceVersion = .premaster) {
        apply(ids.count == 1 ? "Remove \(version.title)" : version == .clean ? "Remove Cleans" : "Remove Pre-masters") { p in
            for id in ids { if version == .clean { p.removeClean(row: id) } else { p.removePremaster(row: id) } }
        }
    }

    /// The pair (master's and pre-master's or clean version's `contentID`) being aligned now.
    @Published private(set) var aligningPair: [UUID]?
    private var alignFailures: Set<[UUID]> = []
    /// What a clean version was last matched against, by pair, for the row's tooltip and the report. Not kept.
    private(set) var cleanMatches: [[UUID]: PremasterAlignment.CleanMatch] = [:]

    /// The versions an automatic match of the row's pre-master (or `version`) would be for, nil when either file is
    /// not there.
    func alignmentVersions(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> [UUID]? {
        guard version != .master, let p = currentFile(e, version), !isMissing(e), !isMissing(e, version) else { return nil }
        return [currentFile(e).contentID, p.contentID]
    }

    /// Whether the row waits for an automatic match of `version`: it has one, not set by hand, and its pair of files
    /// has no alignment yet.
    func needsAlignment(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> Bool {
        guard let p = e.source(version), !p.setByHand, let versions = alignmentVersions(e, version) else { return false }
        return p.alignedVersions != versions && !alignFailures.contains(versions)
    }

    /// Whether any version of the row waits for an automatic match.
    func needsAnyAlignment(_ e: SequenceEntry) -> Bool { SequenceVersion.aligned.contains { needsAlignment(e, $0) } }

    /// Finds the offset of every pair of files that needs it, one at a time in the background, then checks every
    /// aligned pair for where it differs. A pair aligned already (for another row) is taken, not matched again. A
    /// file changed or replaced since is matched and checked again; an offset set by hand is kept, and checked
    /// again when it changes.
    ///
    /// Pre-masters go first, so a clean version can be matched against its row's aligned pre-master as well as
    /// against the master; the stronger match is kept, its offset against the master. Its difference check is against
    /// the master.
    func alignPremasters() {
        takeKnownAlignments()
        guard aligningPair == nil, checkingPair == nil else { return }
        let rows = SequenceVersion.aligned.flatMap { v in sequence.entries.map { ($0, v) } }
        if let (e, v) = rows.first(where: { needsAlignment($0.0, $0.1) }), let versions = alignmentVersions(e, v),
           let file = currentFile(e, v) {
            let masterURL = currentFile(e).resolvedURL(), url = file.resolvedURL()
            let pre = v == .clean ? cleanReference(e) : nil
            aligningPair = versions
            revision += 1
            Task.detached(priority: .utility) { [weak self] in
                let result = Result { () -> (PremasterAlignment.Match, PremasterAlignment.Difference?, PremasterAlignment.CleanMatch?) in
                    let m = try PremasterAlignment.envelope(masterURL), p = try PremasterAlignment.envelope(url)
                    var clean: PremasterAlignment.CleanMatch?
                    let match: PremasterAlignment.Match
                    if v == .clean {
                        let reference = try pre.map { (envelope: try PremasterAlignment.envelope($0.url), offset: $0.offset) }
                        clean = try PremasterAlignment.matchClean(m, p, premaster: reference)
                        match = clean!.match
                    } else {
                        match = try PremasterAlignment.match(m, p)
                    }
                    let plays = match.isClear || match.isCloseCall
                    return (match, plays ? PremasterAlignment.difference(m, p, offset: match.offset) : nil, clean)
                }
                await self?.finishAlignment(versions, v, result)
            }
        } else if let (e, v) = rows.first(where: { needsDifferenceCheck($0.0, $0.1) }), let versions = alignmentVersions(e, v),
                  let offset = e.source(v)?.offset, let file = currentFile(e, v) {
            let masterURL = currentFile(e).resolvedURL(), url = file.resolvedURL()
            checkingPair = versions
            revision += 1
            Task.detached(priority: .utility) { [weak self] in
                let result = Result { () -> PremasterAlignment.Difference in
                    let m = try PremasterAlignment.envelope(masterURL), p = try PremasterAlignment.envelope(url)
                    return PremasterAlignment.difference(m, p, offset: offset)
                }
                await self?.finishCheck(versions, v, offset: offset, result)
            }
        }
    }

    /// Rows whose files are a pair with an alignment kept (found or confirmed for another row) take it.
    private func takeKnownAlignments() {
        let known = sequence.entries.flatMap { e in
            SequenceVersion.aligned.compactMap { v -> (UUID, SequenceVersion, [UUID])? in
                guard let p = e.source(v), let versions = alignmentVersions(e, v), p.alignedVersions != versions,
                      project.alignment(for: versions) != nil else { return nil }
                return (e.id, v, versions)
            }
        }
        guard !known.isEmpty else { return }
        updateFactsSilently { p in for (id, v, versions) in known { p.adoptAlignment(row: id, v, pair: versions) } }
    }

    /// The match for `versions` is kept for the pair, so every row that plays it has it.
    private func finishAlignment(_ versions: [UUID], _ version: SequenceVersion,
                                 _ result: Result<(PremasterAlignment.Match, PremasterAlignment.Difference?, PremasterAlignment.CleanMatch?), Error>) {
        aligningPair = nil
        switch result {
        case let .success((match, difference, clean)):
            if let clean {
                cleanMatches[versions] = clean
                NSLog("Tape: clean matched against the %@: master %.3f, pre-master %@", clean.against.word, clean.masterScore,
                      clean.premasterScore.map { String(format: "%.3f", $0) } ?? "none")
            }
            if let e = sequence.entries.first(where: { alignmentVersions($0, version) == versions && $0.source(version)?.setByHand == false }) {
                updateFactsSilently { p in
                    p.updateAlignment(row: e.id, version) {
                        let previous = $0.difference
                        $0.take(match, versions: versions)
                        if let difference {
                            $0.difference = difference.stored(versions: versions, offset: match.offset, previous: previous)
                        }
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

    // MARK: Where master and pre-master differ

    /// The pair being checked for differences now.
    @Published private(set) var checkingPair: [UUID]?
    private var checkFailures: Set<String> = []

    private func checkKey(_ versions: [UUID], _ offset: Double) -> String { "\(versions) \(offset)" }

    /// Whether the row's pre-master (or `version`) plays and its difference check is not for these files at this
    /// offset yet.
    func needsDifferenceCheck(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> Bool {
        guard let p = e.source(version), let offset = p.offset, take(e, version) != nil,
              let versions = alignmentVersions(e, version) else { return false }
        if let d = p.difference, d.holds(versions: versions, offset: offset) { return false }
        return !checkFailures.contains(checkKey(versions, offset))
    }

    enum DifferenceState: Equatable {
        case checking
        /// The check could not read a file; the row then has no answer and the export waits.
        case failed
        case clean
        case differs(PremasterDifference)
    }

    /// The difference check of a row whose pre-master (or `version`) plays; nil for any other row.
    func premasterDifference(_ e: SequenceEntry, _ version: SequenceVersion = .premaster) -> DifferenceState? {
        guard let p = e.source(version), let offset = p.offset, take(e, version) != nil,
              let versions = alignmentVersions(e, version) else { return nil }
        if let d = p.difference, d.holds(versions: versions, offset: offset) { return d.differs ? .differs(d) : .clean }
        return checkFailures.contains(checkKey(versions, offset)) ? .failed : .checking
    }

    private func finishCheck(_ versions: [UUID], _ version: SequenceVersion, offset: Double,
                             _ result: Result<PremasterAlignment.Difference, Error>) {
        checkingPair = nil
        switch result {
        case let .success(difference):
            if let e = sequence.entries.first(where: { alignmentVersions($0, version) == versions && $0.source(version)?.offset == offset }) {
                updateFactsSilently { p in
                    p.updateAlignment(row: e.id, version) {
                        $0.difference = difference.stored(versions: versions, offset: offset, previous: $0.difference)
                    }
                }
            }
        case let .failure(error):
            NSLog("Tape: difference check failed: \(error)")
            checkFailures.insert(checkKey(versions, offset))
        }
        revision += 1
        alignPremasters()
    }

    /// "Differs from the master" answered for one row: heard and meant. Holds until either file changes. One undo step.
    func confirmDifference(_ id: UUID, _ version: SequenceVersion = .premaster) {
        guard let e = sequence.entry(id), case .differs(let d)? = premasterDifference(e, version), !d.confirmed else { return }
        apply("Confirm Difference") { p in p.updateAlignment(row: id, version) { $0.difference?.confirmed = true } }
    }

    /// The pre-master and the clean differ from the master over the same spans (each end within half a second): one
    /// finding, and perhaps the master is the odd one.
    func sharedDifference(_ e: SequenceEntry) -> (premaster: PremasterDifference, clean: PremasterDifference)? {
        guard case let .differs(p)? = premasterDifference(e, .premaster), case let .differs(c)? = premasterDifference(e, .clean),
              p.spans.count == c.spans.count, p.toEnd == c.toEnd,
              zip(p.spans, c.spans).allSatisfy({ abs($0.start - $1.start) <= 0.5 && abs($0.end - $1.end) <= 0.5 }) else { return nil }
        return (p, c)
    }

    /// Confirm on a shared finding: both versions in one undo step.
    func confirmDifferences(_ id: UUID, _ versions: [SequenceVersion]) {
        guard let e = sequence.entry(id) else { return }
        let open = versions.filter { if case let .differs(d)? = premasterDifference(e, $0) { return !d.confirmed } else { return false } }
        guard !open.isEmpty else { return }
        apply(open.count > 1 ? "Confirm Differences" : "Confirm Difference") { p in
            for v in open { p.updateAlignment(row: id, v) { $0.difference?.confirmed = true } }
        }
    }

    // MARK: What a difference looks like

    /// What each differing span looks like, by pair, offset and span; read on demand, not kept.
    @Published private(set) var explanations: [String: DifferenceExplanation] = [:]
    private var explaining: Set<String> = []
    private var explainFailures: Set<String> = []

    /// Span `span` of the row's `version` difference explained; nil while it is read (started here) or when the row
    /// has no such difference.
    func explanation(_ e: SequenceEntry, _ version: SequenceVersion, span index: Int) -> DifferenceExplanation? {
        guard case let .differs(d)? = premasterDifference(e, version), d.spans.indices.contains(index),
              let versions = alignmentVersions(e, version), let file = currentFile(e, version) else { return nil }
        let span = d.spans[index]
        let key = "\(versions) \(d.offset) \(span.start) \(span.end)"
        if let x = explanations[key] { return x }
        guard !explaining.contains(key), !explainFailures.contains(key) else { return nil }
        explaining.insert(key)
        let masterURL = currentFile(e).resolvedURL(), url = file.resolvedURL()
        let spans = d.spans.map { $0.start...$0.end }, toEnd = d.toEnd && index == d.spans.count - 1
        let offset = d.offset, word = version.word
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { () -> DifferenceExplanation in
                let m = try PremasterAlignment.envelope(masterURL), p = try PremasterAlignment.envelope(url)
                return DifferenceExplanation.explain(m, p, offset: offset, span: span.start...span.end, spans: spans, toEnd: toEnd, version: word)
            }
            await self?.finishExplanation(key, result)
        }
        return nil
    }

    func isExplaining(_ e: SequenceEntry, _ version: SequenceVersion, span index: Int) -> Bool {
        guard case let .differs(d)? = premasterDifference(e, version), d.spans.indices.contains(index),
              let versions = alignmentVersions(e, version) else { return false }
        return explaining.contains("\(versions) \(d.offset) \(d.spans[index].start) \(d.spans[index].end)")
    }

    private func finishExplanation(_ key: String, _ result: Result<DifferenceExplanation, Error>) {
        explaining.remove(key)
        switch result {
        case let .success(x): explanations[key] = x
        case let .failure(error):
            NSLog("Tape: explaining a difference failed: \(error)")
            explainFailures.insert(key)
        }
        revision += 1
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

    /// Every take the list can show: each master, and each aligned pre-master and clean version that holds some of its
    /// range.
    func measurableTakes() -> [SequenceTake] {
        sequence.entries.flatMap { e -> [SequenceTake] in
            var out: [SequenceTake] = []
            if !isMissing(e) { out.append(.master(e, file: currentFile(e))) }
            for v in SequenceVersion.aligned { if let t = take(e, v), !t.range.isEmpty { out.append(t) } }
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
        for v in SequenceVersion.aligned { files += sequence.entries.filter { !isMissing($0, v) }.compactMap { currentFile($0, v) } }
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
