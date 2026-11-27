import AppKit
import TapeCore

/// Files not where they were: asked about once when the project opens, File › Locate Missing Files… later, and
/// Locate… on a missing row or an offline region.
extension MainWindowController {
    static func missingFilesQuestion(count: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = count == 1 ? "1 file of this project is not where it was."
            : "\(count) files of this project are not where they were."
        alert.informativeText = "Choose the folder \(count == 1 ? "it is" : "they are") in now. Tape looks in it and in its subfolders."
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
        return alert
    }

    /// The question when the project opens with files missing; nothing when none are.
    func askAboutMissingFiles() {
        let count = tapeDocument.missingFileCount
        guard count > 0, let window, window.attachedSheet == nil else { return }
        let alert = Self.missingFilesQuestion(count: count)
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                // The panel waits until the question's sheet is off the window.
                if response == .alertFirstButtonReturn { DispatchQueue.main.async { self.chooseFolderForMissingFiles() } }
            }
        }
    }

    @objc func locateMissingFiles(_ sender: Any?) {
        chooseFolderForMissingFiles()
    }

    func chooseFolderForMissingFiles() {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder the missing files are in now. Tape looks in it and in its subfolders."
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                self.searchForMissingFiles(in: url)
            }
        }
    }

    /// Looks for every missing file in `folder` and its subfolders with progress and Cancel, links what it finds as
    /// one undo step and says what it found. Cancel links nothing; `done` then gets nil.
    func searchForMissingFiles(in folder: URL, then done: ((TapeDocument.LocateReport?) -> Void)? = nil) {
        let missing = tapeDocument.missingFiles
        guard let window, !missing.isEmpty, !locatingFiles else { return }
        locatingFiles = true
        let count = Set(missing.map(\.wanted.path)).count
        let sheet = ProgressSheet(title: "Looking for \(count) missing file\(count == 1 ? "" : "s") in “\(folder.lastPathComponent)”…")
        sheet.update("Looking through the folder and its subfolders.")
        progressSheet = sheet
        sheet.begin(on: window)
        let flag = sheet.flag
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcomes = TapeDocument.search(missing, in: folder) { seen in
                guard !flag.isCancelled else { return false }
                DispatchQueue.main.async { if !flag.isCancelled { sheet.update("\(seen.formatted()) files looked at") } }
                return true
            }
            await MainActor.run {
                guard let self else { return }
                sheet.end()
                self.progressSheet = nil
                self.locatingFiles = false
                guard let outcomes, !flag.isCancelled else { return done?(nil) ?? () }
                let report = self.tapeDocument.relink(missing, outcomes: outcomes, actionName: "Locate Missing Files")
                self.showLocateReport(report)
                done?(report)
            }
        }
    }

    func showLocateReport(_ report: TapeDocument.LocateReport) {
        let alert = NSAlert()
        alert.messageText = report.title
        alert.informativeText = report.details
        alert.addButton(withTitle: "OK")
        guard let window, window.attachedSheet == nil else { return }
        openAlert = alert
        alert.beginSheetModal(for: window) { _ in
            MainActor.assumeIsolated { self.openAlert = nil }
        }
    }

    /// A missing file located by hand at `url`: the others are looked for next to it. Says what was found when more
    /// than this one was missing. False when `slot` was not missing.
    @discardableResult
    func locateByHand(_ slot: TapeDocument.FileSlot, at url: URL) -> Bool {
        do {
            guard let report = try tapeDocument.locateByHand(slot, at: url) else { return false }
            if report.total > 1 { showLocateReport(report) }
        } catch {
            guard let window else { return true }
            let alert = NSAlert(error: error)
            openAlert = alert
            alert.beginSheetModal(for: window) { _ in
                MainActor.assumeIsolated { self.openAlert = nil }
            }
        }
        return true
    }

    /// The source of an offline region (the clicked one, else the selected one), located by hand.
    @objc func locateRegionSource(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, let source = offlineSource(sender),
              case let .external(path, _) = source.location else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        panel.prompt = "Locate"
        panel.message = "Where is \"\((path as NSString).lastPathComponent)\" now?"
            + (tapeDocument.missingFileCount > 1 ? " Tape then looks for the other missing files next to it." : "")
        panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                self.locateByHand(.source(source.id), at: url)
            }
        }
    }

    /// The missing source of the region `sender` names, or of the one selected region.
    func offlineSource(_ sender: Any?) -> SourceRef? {
        let id = (sender as? NSMenuItem)?.representedObject as? UUID ?? (editor.selectedIDs.count == 1 ? editor.selectedIDs.first : nil)
        guard let id, let region = editor.project.regions.first(where: { $0.id == id }),
              let source = editor.project.source(region.sourceId), tapeDocument.isSourceMissing(source) else { return nil }
        return source
    }
}
