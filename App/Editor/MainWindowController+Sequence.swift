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

    /// Replace File…: the file of the version the switch shows (with the switch on Pre-master or Clean, a row without
    /// one gets one).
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

    @objc func setSequenceClean(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        locateSequenceFile(e.id, version: .clean)
    }

    @objc func removeSequencePremaster(_ sender: Any?) { editor.removeSelectedPremasters() }

    @objc func removeSequenceClean(_ sender: Any?) { editor.removeSelectedPremasters(.clean) }
    @objc func useFileNameAsTitle(_ sender: Any?) { editor.useFileNameAsTitle(editor.sequenceSelection) }

    /// Edit > Paste in Sequence with rows selected: Paste Titles. A title field being edited pastes into itself.
    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), let ask = editor.pasteTitles(text) else { return }
        confirm(ask.message, ask.info, "Set Titles") { [weak self] in self?.editor.applyPastedTitles(text) }
    }

    @objc func alignSequencePremaster(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        presentAlign(e.id)
    }

    @objc func alignSequenceClean(_ sender: Any?) {
        guard let e = editor.singleSelectedEntry else { return }
        presentAlign(e.id, .clean)
    }

    @objc func confirmSequenceAlignment(_ sender: Any?) {
        let ids = Set(editor.selectedSequenceEntries.filter { !tapeDocument.versionsNeedingCheck($0).isEmpty }.map(\.id))
        guard !ids.isEmpty else { return NSSound.beep() }
        tapeDocument.confirmAlignment(ids)
    }

    /// 1, 2 and 3 in the Sequence view: the switch on Master, Pre-master or Clean. The menu items carry the position's
    /// index in their tag.
    @objc func playSequenceVersion(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, SequenceVersion.allCases.indices.contains(tag) else { return }
        editor.sequenceVersion = SequenceVersion.allCases[tag]
    }

    /// A button on a row's status line.
    func rowAction(_ id: UUID, _ action: SequenceListView.RowAction) {
        switch action {
        case let .locate(version): locateSequenceFile(id, version: version)
        case let .confirm(version): tapeDocument.confirmAlignment([id], version)
        case let .align(version): presentAlign(id, version)
        case let .goToDifference(version): editor.goToDifference(id, version)
        case let .confirmDifference(version): tapeDocument.confirmDifference(id, version)
        case .goToBoth: editor.goToDifference(id, versions: [.premaster, .clean])
        case .confirmBoth: tapeDocument.confirmDifferences(id, [.premaster, .clean])
        case let .replace(version): locateSequenceFile(id, version: version)
        case .closeDifference: editor.differencePanel = nil
        case let .showDifference(versions, span): editor.goToDifference(id, versions: versions, span: span)
        }
    }

    func presentAlign(_ id: UUID, _ version: SequenceVersion = .premaster) {
        guard let window, window.attachedSheet == nil,
              let session = AlignSession(editor: editor, entryID: id, version: version) else { return NSSound.beep() }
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

    // MARK: Add Versions

    @objc func addSequencePremasters(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .folder]
        panel.prompt = "Pair"
        panel.message = "Choose pre-masters and clean versions, or a folder of them. A file with “clean” in its name is offered as "
            + "the clean version. Tape pairs them with the tracks by name, then by sound; nothing changes until you confirm."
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
        NSWorkspace.shared.activateFileViewerSelecting([editor.shownFile(e).resolvedURL()])
    }

    /// Locate a missing file, replace a track's file, or give it a pre-master or clean version: title, trims, fades,
    /// gap and note stay.
    func locateSequenceFile(_ id: UUID, version: SequenceVersion = .master) {
        guard let window, window.attachedSheet == nil, let entry = editor.sequence.entry(id) else { return }
        let known = version == .master ? entry.file : entry.source(version)?.file
        let missing = version == .master ? tapeDocument.isMissing(entry) : tapeDocument.isMissing(entry, version)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        let what = version == .clean ? "clean version" : version.word
        if let known, missing {
            panel.prompt = "Locate"
            panel.message = "Where is \"\(known.fileName)\" now? It is the \(what) of \"\(entry.title)\"."
                + (tapeDocument.missingFileCount > 1 ? " Tape then looks for the other missing files next to it." : "")
        } else if known == nil {
            panel.prompt = "Set \(version.title)"
            panel.message = "Choose the \(what) of \"\(entry.title)\". Tape finds where it lines up with the master."
        } else {
            panel.prompt = "Replace"
            panel.message = "Replace the \(what) of \"\(entry.title)\". "
                + (version == .master ? "Trims, fades, gap and note stay." : "Title, trims, fades, gap and note stay.")
        }
        let near = known ?? entry.premaster?.file ?? entry.file
        panel.directoryURL = URL(fileURLWithPath: near.path).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                if known == nil {
                    self.editor.setPremaster(id, url: url, version: version)
                } else if missing, self.locateByHand(.of(id, version), at: url) {
                    return
                } else {
                    self.editor.replaceSequenceFile(id, with: url, actionName: missing ? "Locate" : "Replace File", version: version)
                }
            }
        }
    }

    /// One file dropped onto a track row: it becomes the row's pre-master or clean version, or replaces its master.
    /// The button the file's name suggests is the default ("clean" in it: Set as Clean).
    func askDropOnRow(_ id: UUID, url: URL) {
        guard let window, window.attachedSheet == nil, let entry = editor.sequence.entry(id) else { return }
        let alert = NSAlert()
        alert.messageText = "\"\(url.lastPathComponent)\" onto \"\(entry.title)\""
        alert.informativeText = "Set it as the row's pre-master or clean version (Tape lines it up with the master), or replace "
            + "the master."
        let preferred = PremasterPairing.slot(url.lastPathComponent)
        let order: [SequenceVersion] = preferred == .clean ? [.clean, .premaster] : [.premaster, .clean]
        for v in order { alert.addButton(withTitle: entry.source(v) == nil ? "Set as \(v.title)" : "Replace \(v.title)") }
        alert.addButton(withTitle: "Replace Master")
        alert.addButton(withTitle: "Cancel")
        openAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.openAlert = nil
                switch response {
                case .alertFirstButtonReturn: self.editor.setPremaster(id, url: url, version: order[0])
                case .alertSecondButtonReturn: self.editor.setPremaster(id, url: url, version: order[1])
                case .alertThirdButtonReturn: self.editor.replaceSequenceFile(id, with: url, actionName: "Replace Master")
                default: break
                }
            }
        }
    }
}
