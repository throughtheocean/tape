import AppKit
import Combine
import SwiftUI
import TapeCore
import UniformTypeIdentifiers

/// One document window: inspector sidebar on the left, transport bar and timeline to its right.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let tapeDocument: TapeDocument
    let editor: EditorController
    let timeline: TimelineView
    private var subscriptions: Set<AnyCancellable> = []
    var onClose: ((MainWindowController) -> Void)?

    init(document: TapeDocument) {
        tapeDocument = document
        editor = EditorController(document: document)
        timeline = TimelineView(editor: editor)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 860),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.chrome
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 820, height: 520)
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("TapeMainWindow")
        buildLayout()
        updateTitle()

        editor.$errorMessage.compactMap { $0 }.sink { [weak self] message in
            self?.showError(message)
        }.store(in: &subscriptions)
        editor.focusRegionName.sink { [weak self] in self?.revealInspector() }.store(in: &subscriptions)
        editor.confirm = { [weak self] message, info, button, action in self?.confirm(message, info, button, action) }
        tapeDocument.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateTitle() }
        }.store(in: &subscriptions)
        tapeDocument.$newer.removeDuplicates().compactMap { $0 }.sink { [weak self] newer in
            DispatchQueue.main.async { self?.showNewerDocument(newer) }
        }.store(in: &subscriptions)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildLayout() {
        guard let window else { return }
        let transport = NSHostingView(rootView: TopBar(editor: editor, document: tapeDocument))
        topBar = transport
        transport.sizingOptions = []
        let inspector = NSHostingView(rootView: InspectorPanel(editor: editor, document: tapeDocument))
        inspector.sizingOptions = []
        inspectorView = inspector

        sidebar.wantsLayer = true
        sidebar.layer?.masksToBounds = true
        sidebar.layer?.backgroundColor = Theme.chrome.cgColor
        sidebarLine.wantsLayer = true
        sidebarLine.layer?.backgroundColor = Theme.separator.cgColor
        sidebarHandle.onDrag = { [weak self] dx in self?.resizeInspector(by: dx) }

        sidebarButton.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Inspector")
        sidebarButton.isBordered = false
        sidebarButton.contentTintColor = Theme.secondaryText
        sidebarButton.toolTip = "Show or hide the inspector (Option Command I)"
        sidebarButton.target = self
        sidebarButton.action = #selector(toggleInspector(_:))

        let content = FileDropView()
        content.onDrop = { [weak self] urls, point, option in self?.dropFiles(urls, at: point, keepBoth: option) ?? false }
        content.canDrop = { RecordController.shared.isRecording == false }
        timeline.compareView.onDrop = { [weak self] urls, slot in self?.dropIntoCompare(urls, slot: slot) ?? false }
        timeline.sequenceView.onDrop = { [weak self] urls, index in self?.dropIntoSequence(urls, at: index) ?? false }
        timeline.sequenceView.list.onLocate = { [weak self] id, version in self?.locateSequenceFile(id, version: version) }
        timeline.sequenceView.list.onDropOnRow = { [weak self] id, url in self?.askDropOnRow(id, url: url) }
        timeline.sequenceView.list.onRowAction = { [weak self] id, action in self?.rowAction(id, action) }
        content.wantsLayer = true
        content.layer?.backgroundColor = Theme.chrome.cgColor
        for v in [sidebar, sidebarLine, transport, timeline, sidebarHandle] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        inspector.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(inspector)

        let titlebar: CGFloat = 28
        let transportHeight = transport.heightAnchor.constraint(equalToConstant: Self.transportHeight)
        editor.$sequenceMode.removeDuplicates().sink { [weak self] on in
            transportHeight.constant = on ? Self.sequenceTransportHeight : Self.transportHeight
            DispatchQueue.main.async { self?.updateTitle() }
        }.store(in: &subscriptions)
        editor.sequenceShown = { [weak self] in self?.updateTitle() }
        let width = min(max(CGFloat(AppSettings.shared.inspectorWidth), Self.inspectorWidths.lowerBound),
                        Self.inspectorWidths.upperBound)
        let visible = AppSettings.shared.inspectorVisible
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: visible ? width : 0)
        inspectorWidth = inspector.widthAnchor.constraint(equalToConstant: width)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor, constant: titlebar),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarWidth,
            inspector.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            inspector.topAnchor.constraint(equalTo: sidebar.topAnchor),
            inspector.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            inspectorWidth,

            sidebarLine.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarLine.topAnchor.constraint(equalTo: sidebar.topAnchor),
            sidebarLine.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarLine.widthAnchor.constraint(equalToConstant: 1),
            sidebarHandle.centerXAnchor.constraint(equalTo: sidebarLine.centerXAnchor),
            sidebarHandle.topAnchor.constraint(equalTo: sidebar.topAnchor),
            sidebarHandle.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarHandle.widthAnchor.constraint(equalToConstant: 7),

            transport.leadingAnchor.constraint(equalTo: sidebarLine.trailingAnchor),
            transport.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            transport.topAnchor.constraint(equalTo: content.topAnchor, constant: titlebar),
            transportHeight,
            timeline.leadingAnchor.constraint(equalTo: sidebarLine.trailingAnchor),
            timeline.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            timeline.topAnchor.constraint(equalTo: transport.bottomAnchor),
            timeline.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        inspector.isHidden = !visible
        sidebarLine.isHidden = !visible
        sidebarHandle.isHidden = !visible
        window.contentView = content

        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: titlebar))
        sidebarButton.frame = NSRect(x: 6, y: 3, width: 24, height: 22)
        holder.addSubview(sidebarButton)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .leading
        window.addTitlebarAccessoryViewController(accessory)
    }

    /// Record row (44), divider, transport (52); in Sequence the transport alone.
    static let transportHeight: CGFloat = 97
    static let sequenceTransportHeight: CGFloat = 52
    static let inspectorWidths: ClosedRange<CGFloat> = 260...520

    private let sidebar = NSView()
    private let sidebarLine = NSView()
    private let sidebarHandle = SidebarResizeHandle()
    private let sidebarButton = NSButton()
    /// The record strip and transport, for the self-test.
    private(set) var topBar: NSView?

    /// The record strip, a divider and the transport; in Sequence the transport alone, since nothing records there.
    private struct TopBar: View {
        @ObservedObject var editor: EditorController
        let document: TapeDocument

        var body: some View {
            VStack(spacing: 0) {
                if !editor.sequenceMode {
                    RecordRow(editor: editor)
                    Divider().overlay(Color(nsColor: Theme.separator))
                }
                TransportPanel(editor: editor, document: document).frame(height: 52)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.tapeChrome)
        }
    }
    var sidebarToggle: NSButton { sidebarButton }
    private var inspectorView: NSView?
    private var sidebarWidth: NSLayoutConstraint!
    private var inspectorWidth: NSLayoutConstraint!

    var isInspectorVisible: Bool { sidebarWidth.constant > 0 }

    private func resizeInspector(by dx: CGFloat) {
        let w = min(max(inspectorWidth.constant + dx, Self.inspectorWidths.lowerBound), Self.inspectorWidths.upperBound)
        inspectorWidth.constant = w
        sidebarWidth.constant = w
        AppSettings.shared.inspectorWidth = Double(w)
    }

    /// Slides the inspector in or out from the left.
    func setInspectorVisible(_ show: Bool, animated: Bool = true) {
        guard show != isInspectorVisible, let content = window?.contentView else { return }
        AppSettings.shared.inspectorVisible = show
        if show {
            inspectorView?.isHidden = false
            sidebarLine.isHidden = false
            sidebarHandle.isHidden = false
        }
        let target = show ? inspectorWidth.constant : 0
        guard animated else {
            sidebarWidth.constant = target
            finishInspectorSlide(shown: show)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            sidebarWidth.animator().constant = target
            content.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.finishInspectorSlide(shown: show) }
        })
    }

    private func finishInspectorSlide(shown: Bool) {
        guard !shown, !isInspectorVisible else { return }
        inspectorView?.isHidden = true
        sidebarLine.isHidden = true
        sidebarHandle.isHidden = true
    }

    private func updateTitle() {
        window?.title = tapeDocument.displayName + sequenceTitleSuffix
            + (tapeDocument.newer != nil ? " (not saved: newer document)" : "")
        window?.representedURL = tapeDocument.isUntitled ? nil : tapeDocument.package.url
    }

    /// Opened, or found while saving, newer than this build knows: say so once; nothing is saved from now on.
    private func showNewerDocument(_ newer: NewerDocument) {
        updateTitle()
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "\u{201C}\(tapeDocument.displayName)\u{201D} is newer than this Tape"
        alert.informativeText = newer.message + "\n\nYou can look at it, play it and export from it, but this build "
            + "will not save it, so nothing the newer build wrote is lost. Open it with the newer build to keep working on it."
        alert.addButton(withTitle: "OK")
        if window.attachedSheet == nil {
            openAlert = alert
            alert.beginSheetModal(for: window) { [weak self] _ in MainActor.assumeIsolated { self?.openAlert = nil } }
        } else {
            alert.runModal()
        }
    }

    func focusTimeline() {
        window?.makeFirstResponder(timeline.metalView)
    }

    // MARK: Window

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { tapeDocument.undoManager }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if RecordController.shared.recordingInto === editor {
            askToStopRecording(quitting: false) { stop in
                guard stop else { return }
                RecordController.shared.stopRecording()
                // The question's sheet is still attached while this runs.
                DispatchQueue.main.async { if self.windowShouldClose(sender) { sender.close() } }
            }
            return false
        }
        guard tapeDocument.isUntitled else { return true }
        if tapeDocument.isEmpty { return true }
        let ownAudio = tapeDocument.ownAudio
        let audioFirst = tapeDocument.playsAsOneFile
        if tapeDocument.nothingToLose { return closeLosingNothing(sender, ownAudio: ownAudio, now: true) }
        askToSave(ownAudio: ownAudio, audioFirst: audioFirst) { answer in
            switch answer {
            case .export:
                self.exportForClose = { exported in
                    if exported { _ = self.closeLosingNothing(sender, ownAudio: self.tapeDocument.ownAudio, now: false) }
                }
                // The question's sheet is still attached while this runs.
                DispatchQueue.main.async {
                    self.presentExport(scope: .mix, region: nil, start: self.closeExportStart(ownAudio))
                    if self.exportSheet == nil { self.exportForClose = nil }
                }
            case .save: self.runSavePanel { saved in if saved { sender.close() } }
            case .discard: _ = self.closeLosingNothing(sender, ownAudio: ownAudio, now: false)
            case .cancel: break
            }
        }
        return false
    }

    /// Closes without keeping the package: to the Trash when it holds audio that exists nowhere else, removed
    /// otherwise. `now`: from `windowShouldClose`, which closes the window itself when this returns true.
    private func closeLosingNothing(_ window: NSWindow, ownAudio: OwnAudio, now: Bool) -> Bool {
        if ownAudio.count > 0 {
            do {
                try tapeDocument.moveToTrash()
                trashedOnClose = true
            } catch {
                showTrashFailure(error, window: window)
                return false
            }
        } else {
            discardOnClose = true
        }
        if !now { window.close() }
        return true
    }

    /// The package could not go to the Trash: the project stays open, and says why.
    private func showTrashFailure(_ error: Error, window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "The project could not be moved to the Trash"
        alert.informativeText = "\(error.localizedDescription)\n\nIt stays open, with its recordings. Save it, or try again."
        alert.addButton(withTitle: "OK")
        openAlert = alert
        alert.beginSheetModal(for: window) { _ in MainActor.assumeIsolated { self.openAlert = nil } }
    }

    /// Before closing or quitting while a take runs into this window. Keep Recording (Return and Escape) changes
    /// nothing; the take runs on while the question is open.
    static func recordingQuestion(quitting: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "A recording is running."
        alert.informativeText = quitting ? "Stop the recording to quit Tape?" : "Stop the recording to close this project?"
        alert.addButton(withTitle: "Keep Recording")
        alert.addButton(withTitle: "Stop Recording").keyEquivalent = ""
        // A button has one key and Keep Recording's is Return, so Escape goes to an invisible one that answers the same.
        let escape = NSButton(frame: .zero)
        escape.isTransparent = true
        escape.keyEquivalent = "\u{1b}"
        escape.target = alert.buttons[0]
        escape.action = #selector(NSButton.performClick(_:))
        alert.layout()
        alert.window.contentView?.addSubview(escape)
        return alert
    }

    /// Asks `recordingQuestion` as a sheet on this window; `stop` is true for Stop Recording.
    func askToStopRecording(quitting: Bool, _ stop: @escaping (Bool) -> Void) {
        guard let window, window.attachedSheet == nil else { return stop(false) }
        let alert = Self.recordingQuestion(quitting: quitting)
        openAlert = alert
        window.makeKeyAndOrderFront(nil)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                stop(response == .alertSecondButtonReturn)
            }
        }
    }

    enum SaveAnswer { case export, save, discard, cancel }

    /// The question when an untitled project's window closes (never on quitting). `audioFirst` (one track, see
    /// `TapeDocument.playsAsOneFile`) offers an audio file first, the project second; otherwise only the project.
    /// Without audio that exists only in its package, not saving only drops the project; with such audio, the
    /// package goes to the Trash, and the button says so.
    static func saveQuestion(ownAudio: OwnAudio, audioFirst: Bool, originals: Int = 1) -> (NSAlert, [SaveAnswer]) {
        let alert = NSAlert()
        var answers: [SaveAnswer] = []
        if audioFirst {
            alert.messageText = "Export the audio before closing?"
            alert.informativeText = exportQuestionText(ownAudio, originals: originals)
            alert.addButton(withTitle: "Export Audio\u{2026}")
            let save = alert.addButton(withTitle: "Save Project\u{2026}")
            save.keyEquivalent = "s"
            save.keyEquivalentModifierMask = .command
            answers = [.export, .save]
        } else {
            alert.messageText = "Save this project before closing?"
            alert.informativeText = saveQuestionText(ownAudio)
            alert.addButton(withTitle: "Save Project\u{2026}")
            answers = [.save]
        }
        let keeps = ownAudio.count == 0
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let discard = alert.addButton(withTitle: keeps ? "Don\u{2019}t Save" : "Move to Trash")
        discard.keyEquivalent = keeps ? "d" : "\u{8}"
        discard.keyEquivalentModifierMask = .command
        discard.hasDestructiveAction = !keeps
        return (alert, answers + [.cancel, .discard])
    }

    /// Recordings are named as such; once any other audio exists only here (no known origin, a copy whose original
    /// is gone or changed), all of it is "audio files".
    static func saveQuestionText(_ own: OwnAudio) -> String {
        let n = own.count
        if n == 0 {
            return own.processed > 0
                ? "Your audio files stay where they are. The processing you applied in this project is discarded with it."
                : "Your audio files stay where they are. Only the unsaved project is discarded."
        }
        return holdsText(own) + ". If you don\u{2019}t save, \(n == 1 ? "it goes" : "they go") to the Trash."
    }

    static func exportQuestionText(_ own: OwnAudio, originals: Int) -> String {
        let n = own.count
        if n == 0 {
            return (originals > 1 ? "Your original files stay as they are." : "Your original file stays as it is.")
                + " Export Audio\u{2026} writes your edits to a new file. Save Project\u{2026} keeps them editable."
        }
        let noun = own.otherAudio > 0 ? "audio file" : "recording"
        return holdsText(own) + ". Export Audio\u{2026} writes the timeline to a file. Save Project\u{2026} keeps the whole "
            + (n == 1 ? noun : noun + "s") + " and your edits."
    }

    /// "This project holds 3 recordings that exist nowhere else, 1 of them no longer on the timeline".
    private static func holdsText(_ own: OwnAudio) -> String {
        let n = own.count
        let noun = own.otherAudio > 0 ? "audio file" : "recording"
        var text = n == 1 ? "This project holds 1 \(noun) that exists nowhere else"
                          : "This project holds \(n) \(noun)s that exist nowhere else"
        let off = own.offTimeline
        if off > 0 {
            text += n == 1 ? ", no longer on the timeline"
                : off == n ? ", none of them still on the timeline"
                : ", \(off) of them no longer on the timeline"
        }
        return text
    }

    /// Asks `saveQuestion` as a sheet on this window.
    func askToSave(ownAudio: OwnAudio, audioFirst: Bool, _ answer: @escaping (SaveAnswer) -> Void) {
        guard let window else { return answer(.cancel) }
        let originals = Set(tapeDocument.project.sources.compactMap { ref -> String? in
            if case let .external(path, _) = ref.location { return path }
            return nil
        }).count
        let (alert, answers) = Self.saveQuestion(ownAudio: ownAudio, audioFirst: audioFirst, originals: originals)
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                answer(answers.indices.contains(index) ? answers[index] : .cancel)
            }
        }
    }

    /// Export Audio… from the close question. A recording takes the record strip's format; a file from disk its own
    /// format and folder, under a name that is never the original's.
    private func closeExportStart(_ own: OwnAudio) -> ExportSession.Start {
        let s = AppSettings.shared
        let p = tapeDocument.project
        if own.count == 0, let original = originalFile() {
            let base = original.deletingPathExtension().lastPathComponent
            return ExportSession.Start(settings: ExportSession.settings(of: original, fallback: s.exportSettings),
                                       fileName: base + " edit", directory: original.deletingLastPathComponent())
        }
        let settings = ExportSettings(container: s.recordContainer, sampleFormat: s.recordSampleFormat, sampleRate: editor.sessionRate,
                                      layout: .session, bitRate: s.exportSettings.bitRate, dither: s.exportSettings.dither)
        return ExportSession.Start(settings: settings, fileName: p.regions.first?.name ?? "Untitled", directory: nil)
    }

    /// The file on disk the first region plays, through what was processed from it.
    private func originalFile() -> URL? {
        let p = tapeDocument.project
        var ref = p.regions.first.flatMap { p.source($0.sourceId) }
        var seen = Set<UUID>()
        while let r = ref, !seen.contains(r.id) {
            seen.insert(r.id)
            if case .external = r.location { return tapeDocument.package.resolve(r) }
            guard case let .processed(from)? = r.origin else { return nil }
            ref = p.source(from)
        }
        return nil
    }

    private var exportForClose: ((Bool) -> Void)?

    private var discardOnClose = false
    /// The package went to the Trash: nothing may be written to its old place.
    private var trashedOnClose = false

    func windowWillClose(_ notification: Notification) {
        RecordController.shared.editorClosing(editor)
        progressSheet?.flag.cancel()
        editor.playback.shutdown()
        if !trashedOnClose {
            editor.saveView()
            tapeDocument.flushSaves()
        }
        if !trashedOnClose, tapeDocument.isUntitled, tapeDocument.isEmpty || discardOnClose { tapeDocument.deletePackage() }
        tapeDocument.releaseLock()
        onClose?(self)
    }

    // MARK: Save

    private func runSavePanel(completion: @escaping (Bool) -> Void) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(exportedAs: "com.maikbluhm.tape.project")]
        panel.nameFieldStringValue = tapeDocument.isUntitled ? "Untitled.tape" : tapeDocument.package.url.lastPathComponent
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return completion(false) }
                do {
                    try self.tapeDocument.move(to: url)
                    self.updateTitle()
                    (NSApp.delegate as? AppDelegate)?.rememberOpenDocuments()
                    completion(true)
                } catch {
                    self.showError("Could not save: \(error.localizedDescription)")
                    completion(false)
                }
            }
        }
    }

    @objc func saveDocument(_ sender: Any?) {
        if tapeDocument.isUntitled {
            runSavePanel { _ in }
        } else {
            tapeDocument.flushSaves()
        }
    }

    @objc func saveDocumentAs(_ sender: Any?) { runSavePanel { _ in } }

    // MARK: Import

    @objc func importAudio(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK else { return }
                self.importAudio(urls: panel.urls)
            }
        }
    }

    func importAudio(urls: [URL]) {
        if editor.sequenceMode { return editor.addToSequence(urls) }
        do {
            try tapeDocument.importAudio(urls, track: editor.selectedTrackID)
        } catch {
            showError(error.localizedDescription)
        }
    }

    /// Audio dropped on the window. An empty document takes the files from the start (the multitrack view gives
    /// each file a track). Dropped over a lane, the files go onto that track at the drop point, snapped like a
    /// region drag, covering what lies under them unless `keepBoth` (Option). Below the last lane they get new tracks
    /// at the bottom. Elsewhere in the single view they go to the end of the shown track, as Import does.
    /// Tape projects open in their own window.
    @discardableResult
    func dropFiles(_ urls: [URL], at windowPoint: NSPoint?, keepBoth: Bool = false) -> Bool {
        let packages = urls.filter { $0.pathExtension.lowercased() == TapePackage.fileExtension }
        let audio = urls.filter { $0.pathExtension.lowercased() != TapePackage.fileExtension }
        if !packages.isEmpty { (NSApp.delegate as? AppDelegate)?.openURLs(packages) }
        guard !audio.isEmpty else { return !packages.isEmpty }
        if editor.compare { return dropIntoCompare(audio, slot: nil) }
        if editor.sequenceMode { return dropIntoSequence(audio, at: nil) }
        let metal = timeline.metalView
        let p = windowPoint.map { metal.convert($0, from: nil) }
        let inLanes = p.map { metal.bounds.contains($0) && Double($0.y) >= editor.laneViewport.top && Double($0.y) < editor.laneViewport.bottom } ?? false
        let frame = p.map { Int64(max(0, editor.frame(forX: Double($0.x)).rounded())) } ?? 0
        do {
            if !tapeDocument.project.regions.isEmpty, inLanes, let p, let lane = editor.lane(atY: Double(p.y)) {
                let editor = editor
                try tapeDocument.importAudio(audio, onto: lane.track.id, start: { editor.snappedDrop(frame, lengths: $0) },
                                             overwrite: !keepBoth)
                editor.selectTrack(lane.track.id, header: false)
            } else if editor.multitrack {
                let empty = tapeDocument.project.regions.isEmpty
                let ids = try tapeDocument.importAudioAsTracks(audio, position: !empty && p.map { metal.bounds.contains($0) } == true ? frame : 0)
                if let first = ids.first {
                    editor.selectTrack(first, header: true)
                    editor.revealSelectedLane()
                }
            } else {
                try tapeDocument.importAudio(audio, track: editor.selectedTrackID)
            }
        } catch {
            showError(error.localizedDescription)
        }
        return true
    }

    /// Audio dropped in the compare view: from the square it landed on, else from the first empty one (A when all
    /// four hold a version), each file replaces one version. The first one loaded is heard.
    @discardableResult
    func dropIntoCompare(_ urls: [URL], slot: Int?) -> Bool {
        let packages = urls.filter { $0.pathExtension.lowercased() == TapePackage.fileExtension }
        let audio = urls.filter { $0.pathExtension.lowercased() != TapePackage.fileExtension }
        if !packages.isEmpty { (NSApp.delegate as? AppDelegate)?.openURLs(packages) }
        guard !audio.isEmpty else { return !packages.isEmpty }
        let tracks = editor.compareTracks
        let project = tapeDocument.project
        let firstEmpty = (0..<EditorController.compareSlotCount).first { i in
            i >= tracks.count || !project.regions.contains { $0.trackId == tracks[i].id }
        }
        do {
            let filled = try tapeDocument.loadCompareSlots(audio, from: slot ?? firstEmpty ?? 0,
                                                           slotCount: EditorController.compareSlotCount)
            if !filled.isEmpty { editor.selectCompareSlot(filled.lowerBound) }
        } catch {
            showError(error.localizedDescription)
        }
        return true
    }

    /// Audio dropped on the sequence list goes in before row `index` (at the end for nil); Tape projects open.
    @discardableResult
    func dropIntoSequence(_ urls: [URL], at index: Int?) -> Bool {
        let packages = urls.filter { $0.pathExtension.lowercased() == TapePackage.fileExtension }
        let audio = urls.filter { $0.pathExtension.lowercased() != TapePackage.fileExtension }
        if !packages.isEmpty { (NSApp.delegate as? AppDelegate)?.openURLs(packages) }
        guard !audio.isEmpty else { return !packages.isEmpty }
        editor.addToSequence(audio, at: index ?? editor.sequence.items.count)
        return true
    }

    func showError(_ message: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }

    // MARK: Transport and view actions

    @objc func togglePlay(_ sender: Any?) { editor.togglePlay() }
    @objc func shuttleBackward(_ sender: Any?) { editor.shuttleBackward() }
    @objc func stopTransport(_ sender: Any?) { editor.stop() }
    @objc func shuttleForward(_ sender: Any?) { editor.shuttleForward() }
    @objc func setRangeIn(_ sender: Any?) { editor.setRangeIn() }
    @objc func setRangeOut(_ sender: Any?) { editor.setRangeOut() }
    @objc func clearRange(_ sender: Any?) { editor.clearRange() }
    @objc func toggleLoop(_ sender: Any?) { editor.toggleLoop() }
    @objc func goToStart(_ sender: Any?) { editor.goToStart() }
    @objc func goToEnd(_ sender: Any?) { editor.goToEnd() }
    @objc func zoomToFit(_ sender: Any?) { editor.fitAll() }
    @objc func zoomInTimeline(_ sender: Any?) { editor.zoomAroundPlayhead(by: 0.5) }
    @objc func zoomOutTimeline(_ sender: Any?) { editor.zoomAroundPlayhead(by: 2) }

    @objc func toggleRecord(_ sender: Any?) { RecordController.shared.toggleRecord(editor: editor) }

    // MARK: Edit actions

    override func selectAll(_ sender: Any?) {
        if editor.sequenceMode { return editor.selectAllSequenceRows() }
        editor.selectAll()
    }
    @objc func deselectAll(_ sender: Any?) {
        // Escape: the difference view closes first.
        if editor.sequenceMode, editor.differencePanel != nil { return editor.differencePanel = nil }
        if editor.sequenceMode { return editor.deselectSequenceRows() }
        editor.deselectAll()
    }
    @objc func bladeRegions(_ sender: Any?) { editor.blade() }
    @objc func deleteRegions(_ sender: Any?) {
        if editor.sequenceMode { return editor.removeSelectedSequenceRows() }
        if editor.multitrack, editor.headerFocused, editor.selectedIDs.isEmpty {
            removeTrack(sender)
        } else {
            editor.deleteSelection(ripple: true)
        }
    }
    @objc func deleteRegionsLeavingGap(_ sender: Any?) { editor.deleteSelection(ripple: false) }
    @objc func duplicateRegions(_ sender: Any?) { editor.duplicateSelection() }
    @objc func applyDefaultFades(_ sender: Any?) {
        if editor.sequenceMode { return editor.applyDefaultSequenceFades() }
        editor.applyDefaultFades()
    }
    @objc func nudgeLeft(_ sender: Any?) { editor.nudge(-1) }
    @objc func nudgeRight(_ sender: Any?) { editor.nudge(1) }
    @objc func selectTool(_ sender: Any?) { editor.tool = .select }
    @objc func bladeTool(_ sender: Any?) {
        if editor.sequenceMode { return editor.toggleSideBreak() }
        editor.tool = .blade
    }

    private var fadeSheet: NSWindow?

    @objc func showFadeDialog(_ sender: Any?) {
        if editor.sequenceMode { return showSequenceFadeDialog() }
        guard let window, fadeSheet == nil, let first = editor.selectedRegions.first else { return }
        let count = editor.selectedRegions.count
        let dialog = FadeDialog(sessionRate: editor.sessionRate, fadeIn: first.fadeIn, fadeOut: first.fadeOut, regionCount: count) {
            [weak self] result in
            guard let self, let sheet = self.fadeSheet else { return }
            if let result { self.editor.setFades(fadeIn: result.0, fadeOut: result.1) }
            window.endSheet(sheet)
            self.fadeSheet = nil
        }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: dialog))
        sheet.appearance = NSAppearance(named: .darkAqua)
        fadeSheet = sheet
        window.beginSheet(sheet)
    }

    /// Option Cmd F in the Sequence view: the same dialog for the selected tracks, at the first one's rate.
    private func showSequenceFadeDialog() {
        let entries = editor.selectedSequenceEntries
        guard let window, fadeSheet == nil, let first = entries.first else { return }
        let rate = tapeDocument.currentFile(first).sampleRate
        let dialog = FadeDialog(sessionRate: rate, fadeIn: first.fadeIn, fadeOut: first.fadeOut, regionCount: entries.count) {
            [weak self] result in
            guard let self, let sheet = self.fadeSheet else { return }
            if let result { self.editor.setSequenceFades(fadeIn: result.0, fadeOut: result.1, rate: rate) }
            window.endSheet(sheet)
            self.fadeSheet = nil
        }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: dialog))
        sheet.appearance = NSAppearance(named: .darkAqua)
        fadeSheet = sheet
        window.beginSheet(sheet)
    }

    // MARK: Process

    private var processSheet: NSWindow?
    private(set) var processSession: ProcessSession?
    var openAlert: NSAlert?
    /// A search for missing files is running.
    var locatingFiles = false
    /// The progress sheet of a folder search or a self-contained copy, while it runs.
    var progressSheet: ProgressSheet?

    @objc func showProcess(_ sender: Any?) {
        guard let window, processSheet == nil,
              let raw = (sender as? NSMenuItem)?.representedObject as? String, let kind = ProcessKind(rawValue: raw) else { return }
        let session = ProcessSession(kind: kind, editor: editor)
        let sheetView = ProcessSheet(session: session) { [weak self] in
            guard let self, let sheet = self.processSheet else { return }
            window.endSheet(sheet)
            self.processSheet = nil
            self.processSession = nil
        }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: sheetView))
        sheet.appearance = NSAppearance(named: .darkAqua)
        processSheet = sheet
        processSession = session
        window.beginSheet(sheet)
    }

    // MARK: Export

    private var exportSheet: NSWindow?
    private(set) var exportSession: ExportSession?
    /// Self-test: export here instead of asking with a panel.
    var exportDestination: URL?
    private(set) var lastExportStatus = ""

    @objc func showExport(_ sender: Any?) {
        if editor.sequenceMode { return presentPremasterExport() }
        presentExport(scope: nil, region: nil)
    }
    @objc func showExportEachRegion(_ sender: Any?) { presentExport(scope: .eachRegion, region: nil) }

    /// Right click on a region: export just that region.
    @objc func exportRegion(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID else { return }
        presentExport(scope: nil, region: id)
    }

    var alignSheet: NSWindow?
    var alignSession: AlignSession?
    var pairingSheet: NSWindow?
    var pairingSession: PairingSession?
    var namingSheet: NSWindow?
    var naming: SequenceNaming?
    /// Return (true) or Cancel on the naming sheet, for the self-test.
    var namingDone: ((Bool) -> Void)?
    private var premasterSheet: NSWindow?
    private(set) var premasterSession: PremasterSession?
    private(set) var lastPremasterFolder: URL?

    /// Cmd E in the Sequence view.
    func presentPremasterExport() {
        guard let window, premasterSheet == nil, window.attachedSheet == nil else { return }
        timeline.sequenceView.list.commitEditing()
        let session = PremasterSession(editor: editor)
        let view = PremasterSheet(session: session, window: { [weak self] in self?.premasterSheet },
                                  export: { [weak self] in self?.runPremasterExport() },
                                  close: { [weak self] in self?.closePremasterSheet() })
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.appearance = NSAppearance(named: .darkAqua)
        premasterSheet = sheet
        premasterSession = session
        window.beginSheet(sheet)
    }

    /// The sheet's Export button (Return).
    func runPremasterExport() {
        guard let session = premasterSession, let sheet = premasterSheet else { return }
        session.start(in: sheet, destination: exportDestination) { [weak self] url in
            guard let self else { return }
            self.lastExportStatus = session.status
            guard let url else { return }
            self.lastPremasterFolder = url
            self.closePremasterSheet()
            if self.exportDestination == nil { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

    func closePremasterSheet() {
        guard let window, let sheet = premasterSheet else { return }
        window.endSheet(sheet)
        premasterSheet = nil
        premasterSession = nil
    }

    private func presentExport(scope: ExportScopeKind?, region: UUID?, start: ExportSession.Start? = nil) {
        guard let window, exportSheet == nil, window.attachedSheet == nil else { return }
        let session = ExportSession(editor: editor, scope: scope, onlyRegion: region, start: start)
        let close: () -> Void = { [weak self] in
            guard let self, let sheet = self.exportSheet else { return }
            window.endSheet(sheet)
            self.exportSheet = nil
            self.exportSession = nil
        }
        let view = ExportSheet(session: session, export: { [weak self] in
            guard let self, let sheet = self.exportSheet else { return }
            session.chooseAndExport(in: sheet, destination: self.exportDestination) { ok in
                self.lastExportStatus = session.status
                guard ok else { return }
                // Only the whole timeline as one mix counts as exported: not a range, a selection or single regions.
                let whole = session.exportsWholeTimeline
                if whole { self.tapeDocument.markExported(session.settings) }
                close()
                self.finishExportForQuit(true)
                self.finishExportForClose(whole)
            }
        }, close: { [weak self] in
            close()
            self?.finishExportForQuit(false)
            self?.finishExportForClose(false)
        })
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.appearance = NSAppearance(named: .darkAqua)
        exportSheet = sheet
        exportSession = session
        window.beginSheet(sheet)
    }

    // MARK: Quit

    /// Something worth keeping that is not saved under a name or not exported since it changed. An untitled
    /// project with nothing to lose (an untouched file from disk, or exported whole and unchanged) is not asked
    /// about; it stays in the folder and opens again all the same.
    var needsQuitQuestion: Bool {
        guard !tapeDocument.isEmpty else { return false }
        if tapeDocument.isUntitled { return !tapeDocument.nothingToLose }
        return tapeDocument.hasUnexportedChanges
    }

    private var exportForQuit: ((Bool) -> Void)?

    private func finishExportForQuit(_ exported: Bool) {
        let done = exportForQuit
        exportForQuit = nil
        done?(exported)
    }

    private func finishExportForClose(_ exported: Bool) {
        let done = exportForClose
        exportForClose = nil
        done?(exported)
    }

    /// Asks whether to save the project or export its audio first; `done(true)` lets the quit go on.
    func askBeforeQuit(_ done: @escaping (Bool) -> Void) {
        guard let window else { return done(true) }
        window.makeKeyAndOrderFront(nil)
        guard window.attachedSheet == nil else { return done(false) }
        let untitled = tapeDocument.isUntitled
        let alert = NSAlert()
        if untitled {
            alert.messageText = "Save this project or export its audio before quitting?"
            alert.informativeText = "The project has no name yet. It opens again next time, but is kept only until you close it."
            alert.addButton(withTitle: "Save Project\u{2026}")
        } else {
            alert.messageText = "Export the audio of \u{201C}\(tapeDocument.displayName)\u{201D} before quitting?"
            alert.informativeText = "The project is saved. Its changes since it was opened or last exported are not in an audio file yet."
        }
        alert.addButton(withTitle: "Export Audio\u{2026}")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit")
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                switch alert.buttons.indices.contains(index) ? alert.buttons[index].title : "Cancel" {
                case "Save Project\u{2026}": self.runSavePanel { saved in done(saved) }
                case "Export Audio\u{2026}":
                    self.exportForQuit = done
                    // The question's sheet is still attached while this runs.
                    DispatchQueue.main.async {
                        self.presentExport(scope: nil, region: nil)
                        if self.exportSheet == nil { self.finishExportForQuit(false) }
                    }
                case "Quit": done(true)
                default: done(false)
                }
            }
        }
    }

    @objc func consolidate(_ sender: Any?) {
        tapeDocument.consolidate { [weak self] error in
            if let error { self?.showError("Consolidate failed: \(error.localizedDescription)") }
        }
    }

    @objc func cleanUpSources(_ sender: Any?) {
        guard let window else { return }
        let preview = tapeDocument.cleanUpPreview()
        guard preview.sources + preview.files > 0 else {
            showError("There are no unused sources.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Clean up sources?"
        alert.informativeText = "\(preview.sources) unused source\(preview.sources == 1 ? "" : "s") and \(preview.files) file\(preview.files == 1 ? "" : "s") "
            + "(\(ByteCountFormatter.string(fromByteCount: preview.bytes, countStyle: .file))) that no region uses will be deleted. "
            + "This clears undo and cannot be undone."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                if response == .alertFirstButtonReturn { self.tapeDocument.cleanUpSources() }
            }
        }
    }

    /// A sheet with `button` and Cancel; `action` runs on `button`.
    func confirm(_ message: String, _ info: String, _ button: String, _ action: @escaping () -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                if response == .alertFirstButtonReturn { action() }
            }
        }
    }

    /// Shows the inspector if hidden, for double click on a region.
    func revealInspector() {
        setInspectorVisible(true)
    }

    // MARK: Tracks

    @objc func toggleMultitrack(_ sender: Any?) { editor.multitrack.toggle() }
    @objc func toggleCompare(_ sender: Any?) { editor.viewMode = editor.compare ? .single : .compare }
    @objc func toggleSequence(_ sender: Any?) {
        editor.viewMode = editor.sequenceMode ? .single : .sequence
        if editor.sequenceMode { window?.makeFirstResponder(timeline.sequenceView.list) }
    }
    @objc func nextTransition(_ sender: Any?) { editor.nextTransition() }
    @objc func previousTransition(_ sender: Any?) { editor.previousTransition() }
    @objc func moveSequenceRowsUp(_ sender: Any?) { editor.moveSelectedSequenceRows(by: -1) }
    @objc func moveSequenceRowsDown(_ sender: Any?) { editor.moveSelectedSequenceRows(by: 1) }
    @objc func extendSequenceSelectionUp(_ sender: Any?) { editor.selectAdjacentSequenceRow(by: -1, extend: true) }
    @objc func extendSequenceSelectionDown(_ sender: Any?) { editor.selectAdjacentSequenceRow(by: 1, extend: true) }
    /// Menu items Version A to D carry the slot in their tag.
    /// In the Sequence view the same keys move the version switch (Play Master, Pre-master, Clean).
    @objc func hearCompareVersion(_ sender: Any?) {
        guard let slot = (sender as? NSMenuItem)?.tag else { return }
        if editor.sequenceMode { return playSequenceVersion(sender) }
        editor.selectCompareSlot(slot)
    }
    @objc func toggleOnlyTrack(_ sender: Any?) { editor.onlyTrack.toggle() }
    @objc func toggleMagnetic(_ sender: Any?) { editor.toggleMagnetic(editor.selectedTrackID) }
    @objc func addTrack(_ sender: Any?) { editor.addTrack() }
    @objc func cycleLaneHeight(_ sender: Any?) { editor.cycleLaneHeight() }
    @objc func selectPreviousTrack(_ sender: Any?) {
        if editor.sequenceMode { return editor.selectAdjacentSequenceRow(by: -1) }
        if editor.compare { return editor.selectCompareSlot((editor.compareSlot ?? 0) - 1) }
        editor.selectAdjacentTrack(by: -1)
    }
    @objc func selectNextTrack(_ sender: Any?) {
        if editor.sequenceMode { return editor.selectAdjacentSequenceRow(by: 1) }
        if editor.compare { return editor.selectCompareSlot((editor.compareSlot ?? -1) + 1) }
        editor.selectAdjacentTrack(by: 1)
    }
    @objc func toggleExpandTrack(_ sender: Any?) { editor.expandSelected.toggle() }

    /// Removes the selected track, asking first when it holds regions.
    @objc func removeTrack(_ sender: Any?) {
        let track = editor.selectedTrack
        guard let window, editor.project.tracks.count > 1 else { return }
        let count = editor.project.regions(onTrack: track.id).count
        guard count > 0 else {
            editor.removeTrack(track.id)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remove \(track.name)?"
        alert.informativeText = "Its \(count) region\(count == 1 ? "" : "s") will be removed with it. You can undo this."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                if response == .alertFirstButtonReturn { self.editor.removeTrack(track.id) }
            }
        }
    }

    @objc func nextLoudnessReading(_ sender: Any?) {
        AppSettings.shared.loudnessMode = AppSettings.shared.loudnessMode.next
        timeline.loudnessMeter.refresh()
    }

    @objc func resetLoudness(_ sender: Any?) { editor.resetLoudness() }

    @objc func toggleCrossfadeCuts(_ sender: Any?) { AppSettings.shared.crossfadeCuts.toggle() }
    @objc func toggleClickLocates(_ sender: Any?) { editor.clickLocates.toggle() }

    @objc func toggleSnapToZero(_ sender: Any?) {
        AppSettings.shared.snapToZeroCrossing.toggle()
        editor.needsDisplay?()
    }

    @objc func toggleInspector(_ sender: Any?) {
        setInspectorVisible(!isInspectorVisible)
    }

    /// Region and track edits, off in the compare view: there the squares show the versions, not the timeline.
    private static let timelineEdits: Set<Selector> = [
        #selector(bladeRegions(_:)), #selector(deleteRegions(_:)), #selector(deleteRegionsLeavingGap(_:)),
        #selector(duplicateRegions(_:)), #selector(applyDefaultFades(_:)), #selector(showFadeDialog(_:)),
        #selector(nudgeLeft(_:)), #selector(nudgeRight(_:)), #selector(selectAll(_:)), #selector(selectTool(_:)),
        #selector(bladeTool(_:)), #selector(showProcess(_:)), #selector(toggleOnlyTrack(_:)), #selector(toggleMagnetic(_:)),
        #selector(cycleLaneHeight(_:)), #selector(toggleExpandTrack(_:)), #selector(removeTrack(_:)),
    ]

    /// Timeline commands that do nothing in the Sequence view, on top of the region and track edits.
    private static let timelineOnly: Set<Selector> = [
        #selector(setRangeIn(_:)), #selector(setRangeOut(_:)), #selector(clearRange(_:)), #selector(toggleRecord(_:)),
        #selector(toggleClickLocates(_:)), #selector(toggleSnapToZero(_:)), #selector(zoomInTimeline(_:)),
        #selector(zoomOutTimeline(_:)), #selector(zoomToFit(_:)), #selector(exportRegion(_:)),
        #selector(showExportEachRegion(_:)), #selector(addTrack(_:)), #selector(toggleCrossfadeCuts(_:)),
    ]

    /// Commands of the Sequence view, off elsewhere.
    private static let sequenceOnly: Set<Selector> = [
        #selector(nextTransition(_:)), #selector(previousTransition(_:)), #selector(moveSequenceRowsUp(_:)),
        #selector(moveSequenceRowsDown(_:)), #selector(extendSequenceSelectionUp(_:)), #selector(extendSequenceSelectionDown(_:)),
        #selector(editSequenceTitle(_:)), #selector(editSequenceGap(_:)), #selector(zoomSequenceStart(_:)),
        #selector(zoomSequenceEnd(_:)), #selector(toggleSideBreak(_:)), #selector(toggleMatchLoudness(_:)),
        #selector(replaceSequenceFile(_:)), #selector(showSequenceFileInFinder(_:)), #selector(toggleSequenceVersion(_:)),
        #selector(setSequencePremaster(_:)), #selector(removeSequencePremaster(_:)), #selector(addSequencePremasters(_:)),
        #selector(alignSequencePremaster(_:)), #selector(confirmSequenceAlignment(_:)), #selector(setSequenceClean(_:)),
        #selector(removeSequenceClean(_:)), #selector(alignSequenceClean(_:)), #selector(playSequenceVersion(_:)),
        #selector(useFileNameAsTitle(_:)), #selector(newSequence(_:)), #selector(duplicateSequence(_:)),
        #selector(renameSequence(_:)), #selector(deleteSequence(_:)), #selector(showSequenceItem(_:)),
    ]
    /// Region edits that act on tracks in the Sequence view.
    private static let sequenceEdits: Set<Selector> = [
        #selector(deleteRegions(_:)), #selector(selectAll(_:)), #selector(bladeTool(_:)), #selector(applyDefaultFades(_:)),
        #selector(showFadeDialog(_:)),
    ]

    /// Single key shortcuts are disabled while a text field edits, so typing works there.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let editingText = window?.firstResponder is NSTextView
        if editingText, item.keyEquivalentModifierMask.isEmpty || item.keyEquivalentModifierMask == .shift { return false }
        if editor.compare, let action = item.action, Self.timelineEdits.contains(action) { return false }
        if let action = item.action {
            if editor.sequenceMode, Self.timelineOnly.contains(action) { return false }
            if editor.sequenceMode, Self.timelineEdits.contains(action), !Self.sequenceEdits.contains(action) { return false }
            if !editor.sequenceMode, Self.sequenceOnly.contains(action) { return false }
        }
        switch item.action {
        case #selector(locateMissingFiles(_:)):
            return window?.attachedSheet == nil && !locatingFiles && tapeDocument.missingFileCount > 0
        case #selector(locateRegionSource(_:)):
            return window?.attachedSheet == nil && offlineSource(item) != nil
        case #selector(saveSelfContainedCopy(_:)):
            return window?.attachedSheet == nil && progressSheet == nil && !tapeDocument.isEmpty && !RecordController.shared.isRecording
        default: break
        }
        if editor.sequenceMode { return validateSequenceItem(item, editingText: editingText) }
        switch item.action {
        case #selector(togglePlay(_:)):
            if RecordController.shared.isRecording {
                item.title = "Stop Recording"
                return true
            }
            item.title = editor.isPlaying ? "Pause" : "Play"
            return editor.canPlay
        case #selector(toggleRecord(_:)):
            item.title = RecordController.shared.isRecording ? "Stop Recording" : "Record"
            return true
        case #selector(toggleLoop(_:)):
            item.state = editor.loopEnabled ? .on : .off
            return true
        case #selector(toggleSnapToZero(_:)):
            item.state = AppSettings.shared.snapToZeroCrossing ? .on : .off
            return true
        case #selector(toggleClickLocates(_:)):
            item.state = editor.clickLocates ? .on : .off
            return true
        case #selector(toggleCrossfadeCuts(_:)):
            item.state = AppSettings.shared.crossfadeCuts ? .on : .off
            return true
        case #selector(toggleInspector(_:)):
            item.title = AppSettings.shared.inspectorVisible ? "Hide Inspector" : "Show Inspector"
            return true
        case #selector(clearRange(_:)):
            return editor.range != nil
        case #selector(nextLoudnessReading(_:)):
            item.title = "Loudness Reading: \(AppSettings.shared.loudnessMode.title)"
            return true
        case #selector(toggleOnlyTrack(_:)):
            item.state = editor.onlyTrack ? .on : .off
            return !editor.multitrack
        case #selector(toggleMultitrack(_:)):
            item.state = editor.multitrack ? .on : .off
            return true
        case #selector(toggleCompare(_:)):
            item.state = editor.compare ? .on : .off
            return !RecordController.shared.isRecording
        case #selector(toggleSequence(_:)):
            item.state = editor.sequenceMode ? .on : .off
            return !RecordController.shared.isRecording
        case #selector(importAudio(_:)):
            item.title = "Import Audio…"
            return true
        case #selector(hearCompareVersion(_:)):
            item.title = "Hear Version \(EditorController.compareLetters[min(item.tag, EditorController.compareLetters.count - 1)])"
            item.state = editor.compare && editor.compareSlot == item.tag ? .on : .off
            return editor.compare && editor.compareTracks.indices.contains(item.tag)
        case #selector(toggleMagnetic(_:)):
            item.state = editor.selectedTrack.magnetic ? .on : .off
            return window?.attachedSheet == nil
        case #selector(addTrack(_:)):
            return !RecordController.shared.isRecording
        case #selector(selectPreviousTrack(_:)):
            if editor.compare { return (editor.compareSlot ?? 0) > 0 }
            return (editor.project.trackIndex(editor.selectedTrackID) ?? 0) > 0 && !RecordController.shared.isRecording
        case #selector(selectNextTrack(_:)):
            if editor.compare { return (editor.compareSlot ?? -1) < editor.compareTracks.count - 1 }
            return (editor.project.trackIndex(editor.selectedTrackID) ?? 0) < editor.project.tracks.count - 1
                && !RecordController.shared.isRecording
        case #selector(removeTrack(_:)):
            return editor.project.tracks.count > 1 && !RecordController.shared.isRecording
        case #selector(cycleLaneHeight(_:)):
            item.title = "Lane Height: \(Int(editor.laneHeight)) pt"
            return editor.multitrack
        case #selector(toggleExpandTrack(_:)):
            item.state = editor.expandSelected ? .on : .off
            return editor.multitrack
        case #selector(deleteRegions(_:)):
            item.title = editor.canRemoveRange ? "Cut Out Range" : "Delete"
            return editor.canRemoveRange || !editor.selectedIDs.isEmpty
                || (editor.multitrack && editor.headerFocused && editor.project.tracks.count > 1 && !RecordController.shared.isRecording)
        case #selector(deleteRegionsLeavingGap(_:)):
            item.title = editor.canRemoveRange ? "Delete Range Leaving Gap" : "Delete Leaving Gap"
            return editor.canRemoveRange || !editor.selectedIDs.isEmpty
        case #selector(duplicateRegions(_:)),
             #selector(applyDefaultFades(_:)), #selector(showFadeDialog(_:)), #selector(nudgeLeft(_:)), #selector(nudgeRight(_:)):
            return !editor.selectedIDs.isEmpty
        case #selector(deselectAll(_:)):
            return window?.attachedSheet == nil && !(window?.firstResponder is NSText)
                && (!editor.selectedIDs.isEmpty || editor.range != nil)
        case #selector(bladeRegions(_:)), #selector(selectAll(_:)):
            return !tapeDocument.project.regions.isEmpty
        case #selector(showExport(_:)), #selector(exportRegion(_:)), #selector(showExportEachRegion(_:)):
            if item.action == #selector(showExport(_:)) { item.title = "Export…" }
            return window?.attachedSheet == nil && !RecordController.shared.isRecording && !editor.project.regions.isEmpty
        case #selector(showProcess(_:)):
            return processSheet == nil && fadeSheet == nil && !RecordController.shared.isRecording && ProcessSession.canProcess(editor)
        case #selector(consolidate(_:)):
            return tapeDocument.project.sources.contains {
                if case .external = $0.location { return true }
                return false
            }
        case #selector(cleanUpSources(_:)):
            return !RecordController.shared.isRecording
        case #selector(selectTool(_:)):
            item.state = editor.tool == .select ? .on : .off
            return true
        case #selector(bladeTool(_:)):
            item.title = "Blade Tool"
            item.state = editor.tool == .blade ? .on : .off
            return true
        default:
            return true
        }
    }

    /// Menu state in the Sequence view.
    private func validateSequenceItem(_ item: NSMenuItem, editingText: Bool) -> Bool {
        let rows = editor.sequenceRowIDs
        switch item.action {
        case #selector(togglePlay(_:)):
            item.title = editor.isPlaying ? "Pause" : "Play"
            return editor.canPlay
        case #selector(toggleSequence(_:)):
            item.state = .on
            return true
        case #selector(toggleMultitrack(_:)), #selector(toggleCompare(_:)):
            item.state = .off
            return true
        case #selector(importAudio(_:)):
            item.title = "Add Files…"
            return window?.attachedSheet == nil
        case #selector(nextTransition(_:)), #selector(previousTransition(_:)):
            return editor.sequenceTimeline.slots.count > 1
        case #selector(moveSequenceRowsUp(_:)), #selector(moveSequenceRowsDown(_:)):
            return !editingText && !editor.sequenceSelection.isEmpty
        case #selector(selectPreviousTrack(_:)), #selector(selectNextTrack(_:)), #selector(selectAll(_:)),
             #selector(extendSequenceSelectionUp(_:)), #selector(extendSequenceSelectionDown(_:)):
            return !rows.isEmpty
        case #selector(deleteRegions(_:)):
            item.title = editor.sequenceSelection.count > 1 ? "Remove Tracks" : "Remove Track"
            return !editor.sequenceSelection.isEmpty
        case #selector(deselectAll(_:)):
            return window?.attachedSheet == nil && !(window?.firstResponder is NSText)
                && (!editor.sequenceSelection.isEmpty || editor.differencePanel != nil)
        case #selector(hearCompareVersion(_:)), #selector(playSequenceVersion(_:)):
            guard SequenceVersion.allCases.indices.contains(item.tag) else { return false }
            let version = SequenceVersion.allCases[item.tag]
            item.title = "Play \(version.title)"
            item.state = editor.sequenceVersion == version ? .on : .off
            return !editingText
        case #selector(toggleOnlyTrack(_:)), #selector(toggleMagnetic(_:)),
             #selector(cycleLaneHeight(_:)), #selector(toggleExpandTrack(_:)), #selector(removeTrack(_:)),
             #selector(showProcess(_:)), #selector(deleteRegionsLeavingGap(_:)):
            return false
        case #selector(toggleLoop(_:)):
            item.state = editor.loopEnabled ? .on : .off
            return true
        case #selector(toggleInspector(_:)):
            item.title = AppSettings.shared.inspectorVisible ? "Hide Inspector" : "Show Inspector"
            return true
        case #selector(nextLoudnessReading(_:)):
            item.title = "Loudness Reading: \(AppSettings.shared.loudnessMode.title)"
            return true
        case #selector(bladeTool(_:)), #selector(toggleSideBreak(_:)):
            item.title = sideBreakTitle
            item.state = .off
            return !editingText && !editor.sequenceSelection.isEmpty
        case #selector(selectTool(_:)):
            item.state = .off
            return false
        case #selector(applyDefaultFades(_:)), #selector(showFadeDialog(_:)):
            return !editingText && !editor.selectedSequenceEntries.isEmpty && window?.attachedSheet == nil
        case #selector(editSequenceTitle(_:)):
            return !editingText && editor.singleSelectedEntry != nil
        case #selector(editSequenceGap(_:)):
            guard !editingText, let e = editor.singleSelectedEntry, let slot = editor.sequenceTimeline.slot(e.id) else { return false }
            return slot.index < editor.sequenceTimeline.slots.count - 1
        case #selector(zoomSequenceStart(_:)), #selector(zoomSequenceEnd(_:)):
            let atEnd = item.action == #selector(zoomSequenceEnd(_:))
            let zoom = editor.sequenceZoom
            item.state = zoom != nil && zoom?.atEnd == atEnd && zoom?.entryID == editor.singleSelectedEntry?.id ? .on : .off
            return !editingText && editor.singleSelectedEntry.map { !tapeDocument.isMissing($0) } == true
        case #selector(newSequence(_:)), #selector(duplicateSequence(_:)):
            return window?.attachedSheet == nil && tapeDocument.project.sequence != nil
        case #selector(renameSequence(_:)), #selector(deleteSequence(_:)):
            return window?.attachedSheet == nil && tapeDocument.project.sequences.count > 1
        case #selector(showSequenceItem(_:)):
            return window?.attachedSheet == nil
        case #selector(toggleMatchLoudness(_:)):
            item.state = editor.matchLoudness ? .on : .off
            return !editingText && !editor.sequence.entries.isEmpty
        case #selector(replaceSequenceFile(_:)):
            let e = editor.singleSelectedEntry
            let v = editor.sequenceVersion
            if v != .master {
                let missing = e.map { tapeDocument.isMissing($0, v) } == true
                item.title = e?.source(v) == nil ? "Set \(v.title)…" : missing ? "Locate \(v.title)…" : "Replace \(v.title)…"
            } else {
                let missing = e.map { tapeDocument.isMissing($0) } == true
                item.title = missing ? "Locate Master…" : "Replace Master…"
            }
            return e != nil && window?.attachedSheet == nil
        case #selector(toggleSequenceVersion(_:)):
            let back = editor.previousSequenceVersion != editor.sequenceVersion ? editor.previousSequenceVersion
                : editor.sequenceVersion == .master ? .premaster : .master
            item.title = "Switch Back to \(back.title)"
            item.state = .off
            return !editingText
        case #selector(setSequencePremaster(_:)), #selector(setSequenceClean(_:)):
            let v: SequenceVersion = item.action == #selector(setSequenceClean(_:)) ? .clean : .premaster
            let e = editor.singleSelectedEntry
            item.title = e?.source(v) == nil ? "Set \(v.title)…" : "Replace \(v.title)…"
            return e != nil && window?.attachedSheet == nil
        case #selector(removeSequencePremaster(_:)):
            return !editingText && editor.selectedSequenceEntries.contains { $0.premaster != nil }
        case #selector(removeSequenceClean(_:)):
            return !editingText && editor.selectedSequenceEntries.contains { $0.clean != nil }
        case #selector(paste(_:)):
            return editor.sequenceMode && !editingText && window?.attachedSheet == nil
                && NSPasteboard.general.string(forType: .string).map { editor.pasteTitles($0) != nil } == true
        case #selector(useFileNameAsTitle(_:)):
            return !editingText && !editor.rowsToRetitle(editor.sequenceSelection).isEmpty
        case #selector(addSequencePremasters(_:)):
            return !editor.sequence.entries.isEmpty && window?.attachedSheet == nil
        case #selector(alignSequencePremaster(_:)), #selector(alignSequenceClean(_:)):
            let v: SequenceVersion = item.action == #selector(alignSequenceClean(_:)) ? .clean : .premaster
            let e = editor.singleSelectedEntry
            return e.map { tapeDocument.currentFile($0, v) != nil && !tapeDocument.isMissing($0, v) } == true
                && window?.attachedSheet == nil
        case #selector(confirmSequenceAlignment(_:)):
            return !editingText && editor.selectedSequenceEntries.contains { !tapeDocument.versionsNeedingCheck($0).isEmpty }
        case #selector(showSequenceFileInFinder(_:)):
            return editor.singleSelectedEntry.map { !tapeDocument.isMissing($0) } == true
        case #selector(showExport(_:)):
            item.title = "Export Pre-master…"
            return window?.attachedSheet == nil && !editor.sequence.entries.isEmpty
        default:
            return true
        }
    }

    /// Insert or Remove, as the side break command would do at the selection.
    private var sideBreakTitle: String {
        let items = editor.sequence.items, selection = editor.sequenceSelection
        if items.contains(where: { selection.contains($0.id) && $0.entry == nil }) { return "Remove Side Break" }
        if let last = items.indices.last(where: { selection.contains(items[$0].id) }), last + 1 < items.count,
           items[last + 1].entry == nil { return "Remove Side Break" }
        return "Insert Side Break"
    }
}
