import AppKit
import SwiftUI
import TapeCore
import UniformTypeIdentifiers

/// Sequence view commands that need the window: in-place editing, the open panel for Replace and Locate.
extension MainWindowController {
    @objc func editSequenceTitle(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        timeline.sequenceView.list.beginEditing(.title(e.id))
    }

    @objc func editSequenceGap(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        timeline.sequenceView.list.beginEditing(.gap(e.id))
    }

    @objc func zoomSequenceStart(_ sender: Any?) { editor.toggleSequenceZoom(atEnd: false) }
    @objc func zoomSequenceEnd(_ sender: Any?) { editor.toggleSequenceZoom(atEnd: true) }
    @objc func toggleSideBreak(_ sender: Any?) { editor.toggleSideBreak() }
    @objc func toggleMatchLoudness(_ sender: Any?) { editor.matchLoudness.toggle() }

    /// Replace File…: the file of the version the switch shows (with the switch on Pre-master, a row without one gets one).
    @objc func replaceSequenceFile(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        locateSequenceFile(e.id, version: editor.sequenceVersion)
    }

    @objc func replaceSequenceMaster(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        locateSequenceFile(e.id, version: .master)
    }

    @objc func setSequencePremaster(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        locateSequenceFile(e.id, version: .premaster)
    }

    @objc func removeSequencePremaster(_ sender: Any?) { editor.removeSelectedPremasters() }

    @objc func alignSequencePremaster(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        presentAlign(e.id)
    }

    @objc func confirmSequenceAlignment(_ sender: Any?) {
        let ids = Set(editor.selectedSequenceEntries.filter { tapeDocument.needsCheck($0) }.map(\.id))
        guard !ids.isEmpty else { return NSSound.beep() }
        tapeDocument.confirmAlignment(ids)
    }

    /// A button on a row's status line.
    func rowAction(_ id: UUID, _ action: SequenceListView.RowAction) {
        switch action {
        case let .locate(version): locateSequenceFile(id, version: version)
        case .confirm: tapeDocument.confirmAlignment([id])
        case .align: presentAlign(id)
        case .goToDifference: editor.goToDifference(id)
        case .confirmDifference: tapeDocument.confirmDifference(id)
        }
    }

    func presentAlign(_ id: UUID) {
        guard let window, window.attachedSheet == nil, let session = AlignSession(editor: editor, entryID: id) else { return NSSound.beep() }
        timeline.sequenceView.list.commitEditing()
        let view = AlignPremasterSheet(session: session) { [weak self] _ in self?.closeAlign() }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.appearance = NSAppearance(named: .darkAqua)
        alignSheet = sheet
        alignSession = session
        window.beginSheet(sheet)
    }

    func closeAlign() {
        guard let window, let sheet = alignSheet else { return }
        window.endSheet(sheet)
        alignSheet = nil
        alignSession = nil
    }

    // MARK: Add Pre-masters

    @objc func addSequencePremasters(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .folder]
        panel.prompt = "Pair"
        panel.message = "Choose pre-master files, or a folder of them. Tape pairs them with the tracks by name, then by sound; "
            + "nothing changes until you confirm."
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK else { return }
                self.presentPairing(panel.urls)
            }
        }
    }

    func presentPairing(_ urls: [URL]) {
        guard let window, window.attachedSheet == nil else { return }
        let files = PremasterPairing.audioFiles(urls)
        guard !files.isEmpty else { return NSSound.beep() }
        let session = PairingSession(editor: editor, files: files)
        let view = PairingSheet(session: session) { [weak self] apply in
            if apply { session.apply() }
            self?.closePairing()
        }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.appearance = NSAppearance(named: .darkAqua)
        pairingSheet = sheet
        pairingSession = session
        window.beginSheet(sheet)
        session.start()
    }

    func closePairing() {
        guard let window, let sheet = pairingSheet else { return }
        pairingSession?.cancel()
        window.endSheet(sheet)
        pairingSheet = nil
        pairingSession = nil
    }

    @objc func toggleSequenceVersion(_ sender: Any?) { editor.toggleSequenceVersion() }

    @objc func showSequenceFileInFinder(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        let file = editor.shownVersion(e) == .premaster ? tapeDocument.currentPremaster(e) ?? e.file : tapeDocument.currentFile(e)
        NSWorkspace.shared.activateFileViewerSelecting([file.resolvedURL()])
    }

    /// Locate a missing file, replace a track's file, or give it a pre-master: title, trims, fades, gap and note stay.
    func locateSequenceFile(_ id: UUID, version: SequenceVersion = .master) {
        guard let window, window.attachedSheet == nil, let entry = editor.sequence.entry(id) else { return }
        let known = version == .master ? entry.file : entry.premaster?.file
        let missing = version == .master ? tapeDocument.isMissing(entry) : tapeDocument.isPremasterMissing(entry)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        let what = version == .master ? "master" : "pre-master"
        if let known, missing {
            panel.prompt = "Locate"
            panel.message = "Where is \"\(known.fileName)\" now? It is the \(what) of \"\(entry.title)\"."
                + (tapeDocument.missingFileCount > 1 ? " Tape then looks for the other missing files next to it." : "")
        } else if known == nil {
            panel.prompt = "Set Pre-master"
            panel.message = "Choose the pre-master of \"\(entry.title)\". Tape finds where it lines up with the master."
        } else {
            panel.prompt = "Replace"
            panel.message = "Replace the \(what) of \"\(entry.title)\". Title, trims, fades, gap and note stay."
        }
        panel.directoryURL = URL(fileURLWithPath: (known ?? entry.file).path).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                if known == nil {
                    self.editor.setPremaster(id, url: url)
                } else if missing, self.locateByHand(version == .master ? .master(id) : .premaster(id), at: url) {
                    return
                } else {
                    self.editor.replaceSequenceFile(id, with: url, actionName: missing ? "Locate" : "Replace File", version: version)
                }
            }
        }
    }

    /// One file dropped onto a track row: it becomes the row's pre-master or replaces its master.
    func askDropOnRow(_ id: UUID, url: URL) {
        guard let window, window.attachedSheet == nil, let entry = editor.sequence.entry(id) else { return }
        let alert = NSAlert()
        alert.messageText = "\"\(url.lastPathComponent)\" onto \"\(entry.title)\""
        alert.informativeText = entry.premaster == nil
            ? "Set it as the row's pre-master (Tape lines it up with the master), or replace the master."
            : "Replace the row's pre-master with it (Tape lines it up again), or replace the master."
        alert.addButton(withTitle: entry.premaster == nil ? "Set as Pre-master" : "Replace Pre-master")
        alert.addButton(withTitle: "Replace Master")
        alert.addButton(withTitle: "Cancel")
        openAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.openAlert = nil
                switch response {
                case .alertFirstButtonReturn: self.editor.setPremaster(id, url: url)
                case .alertSecondButtonReturn: self.editor.replaceSequenceFile(id, with: url, actionName: "Replace Master")
                default: break
                }
            }
        }
    }
}
