import AppKit
import SwiftUI
import TapeCore

/// New, Duplicate, Rename and Delete Sequence, and showing another one.
extension MainWindowController {
    @objc func newSequence(_ sender: Any?) { addSequence(duplicate: false) }

    @objc func duplicateSequence(_ sender: Any?) { addSequence(duplicate: true) }

    /// The second sequence names both in a sheet; later ones are named "Sequence N" or "X copy" at once.
    private func addSequence(duplicate: Bool) {
        guard window?.attachedSheet == nil else { return }
        timeline.sequenceView.list.commitEditing()
        let p = tapeDocument.project
        if p.sequences.count == 1 {
            let names = p.namesForSecondSequence
            presentNaming(SequenceNaming(message: "This project now has two sequences. Name them.",
                                         labels: ["This one", duplicate ? "The copy" : "The new one"],
                                         names: [names.existing, duplicate ? names.copy : names.new],
                                         confirmTitle: duplicate ? "Duplicate" : "Create")) { [weak self] names in
                self?.tapeDocument.addSequence(duplicate: duplicate, named: names[1], renamingActive: names[0])
            }
            return
        }
        let name = duplicate ? p.copyName(of: p.activeSequenceName) : p.nextSequenceName
        tapeDocument.addSequence(duplicate: duplicate, named: name, renamingActive: nil)
    }

    @objc func renameSequence(_ sender: Any?) {
        guard window?.attachedSheet == nil else { return }
        let p = tapeDocument.project, id = p.activeSequenceID
        presentNaming(SequenceNaming(message: "Rename the sequence.", labels: ["Name"], names: [p.activeSequenceName],
                                     confirmTitle: "Rename")) { [weak self] names in
            self?.tapeDocument.renameSequence(id, to: names[0])
        }
    }

    @objc func deleteSequence(_ sender: Any?) {
        guard window?.attachedSheet == nil, tapeDocument.project.sequences.count > 1 else { return }
        let p = tapeDocument.project, id = p.activeSequenceID
        confirm("Delete the sequence \u{201C}\(p.activeSequenceName)\u{201D}?", "Its files stay in the project.", "Delete") { [weak self] in
            self?.tapeDocument.deleteSequence(id)
        }
    }

    /// A sequence chosen in the Sequence menu or the header pop-up.
    @objc func showSequenceItem(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID else { return }
        showSequence(id)
    }

    func showSequence(_ id: UUID) {
        guard id != tapeDocument.project.activeSequenceID else { return }
        timeline.sequenceView.list.commitEditing()
        tapeDocument.showSequence(id)
    }

    func presentNaming(_ naming: SequenceNaming, _ done: @escaping ([String]) -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let view = SequenceNamingSheet(naming: naming) { [weak self] ok in self?.namingDone?(ok) }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.appearance = NSAppearance(named: .darkAqua)
        namingSheet = sheet
        self.naming = naming
        namingDone = { [weak self] ok in
            self?.closeNaming()
            if ok, naming.canConfirm { done(naming.trimmed) }
        }
        window.beginSheet(sheet)
    }

    func closeNaming() {
        guard let window, let sheet = namingSheet else { return }
        window.endSheet(sheet)
        namingSheet = nil
        naming = nil
        namingDone = nil
    }

    /// The window title names the shown sequence in the Sequence view when there is more than one.
    var sequenceTitleSuffix: String {
        let p = tapeDocument.project
        return editor.sequenceMode && p.sequences.count > 1 ? " \u{2014} \(p.activeSequenceName)" : ""
    }
}
