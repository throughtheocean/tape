import AppKit
import TapeCore
import UniformTypeIdentifiers

/// File › Save Self-contained Copy…: a new project that holds every file this one uses. This project stays as it is
/// and keeps using the user's files.
extension MainWindowController {
    enum CopyOutcome { case copied(URL), notStarted, cancelled, failed(String) }

    @objc func saveSelfContainedCopy(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, progressSheet == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(exportedAs: "com.maikbluhm.tape.project")]
        panel.nameFieldStringValue = tapeDocument.package.name + " (self-contained).tape"
        panel.message = "Tape copies every file this project uses into the new project. This project stays as it is."
        panel.prompt = "Continue"
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                DispatchQueue.main.async { self.offerSelfContainedCopy(to: url) }
            }
        }
    }

    /// Says what the copy holds and how big it is, and copies on Copy. Missing files, too little room or a place that
    /// cannot take the copy are said instead, and nothing starts.
    func offerSelfContainedCopy(to destination: URL, then done: ((CopyOutcome) -> Void)? = nil) {
        guard let window else { return }
        tapeDocument.flushSaves()
        let plan = SelfContainedCopy(project: tapeDocument.project, package: tapeDocument.package)
        let size = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
        let files = plan.items.count == 1 ? "1 file" : "\(plan.items.count) files"

        func refuse(_ message: String, _ info: String) {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = info
            alert.addButton(withTitle: "OK")
            openAlert = alert
            alert.beginSheetModal(for: window) { _ in
                MainActor.assumeIsolated {
                    self.openAlert = nil
                    done?(.notStarted)
                }
            }
        }

        let target = destination.standardizedFileURL.path
        let open = (NSApp.delegate as? AppDelegate)?.controllers.map { $0.tapeDocument.package.url.standardizedFileURL.path } ?? []
        if open.contains(where: { target == $0 || target.hasPrefix($0 + "/") }) {
            return refuse("The copy cannot go there.", "“\(destination.lastPathComponent)” is a project open in Tape, or inside one. "
                          + "Choose another name or place.")
        }
        if !plan.missing.isEmpty {
            let n = plan.missing.count
            let shown = plan.missing.prefix(5).joined(separator: ", ") + (n > 5 ? ", …" : "")
            return refuse(n == 1 ? "1 file of this project is missing." : "\(n) files of this project are missing.",
                          "A self-contained copy needs every file: \(shown). Locate \(n == 1 ? "it" : "them") first "
                          + "(File › Locate Missing Files…).")
        }
        if let free = SelfContainedCopy.freeSpace(at: destination), free < plan.totalBytes + (1 << 20) {
            let volume = (try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "the disk"
            return refuse("There is not enough room on “\(volume)”.",
                          "The copy needs \(size); \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) are free. Nothing was copied.")
        }

        let alert = NSAlert()
        alert.messageText = "\(files), \(size)"
        alert.informativeText = "Tape copies \(plan.items.count == 1 ? "it" : "them") into “\(destination.lastPathComponent)” byte for byte, "
            + "with names and dates, and checks every copy against its original. This project stays as it is."
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                guard response == .alertFirstButtonReturn else { return done?(.notStarted) ?? () }
                DispatchQueue.main.async { self.copySelfContained(plan, to: destination, then: done) }
            }
        }
    }

    /// The copy runs in a temporary folder on the destination's disk and moves into place only when every file is in
    /// and checked; Cancel or a failure removes it, so nothing is left at the destination.
    private func copySelfContained(_ plan: SelfContainedCopy, to destination: URL, then done: ((CopyOutcome) -> Void)?) {
        guard let window else { return }
        let count = plan.items.count
        let total = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
        let sheet = ProgressSheet(title: "Copying \(count) file\(count == 1 ? "" : "s") (\(total)) into “\(destination.lastPathComponent)”…")
        sheet.update("Starting.")
        progressSheet = sheet
        sheet.begin(on: window)
        let flag = sheet.flag
        let file = ProjectFile(document: plan.project(at: destination), view: tapeDocument.view)
        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            let temp = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true))
                ?? destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent)-copying-\(UUID().uuidString)")
            let staging = temp.appendingPathComponent(destination.lastPathComponent)
            var outcome: CopyOutcome
            var last = Date.distantPast
            do {
                try fm.createDirectory(at: temp, withIntermediateDirectories: true)
                try plan.copy(into: staging) { p in
                    guard !flag.isCancelled else { return false }
                    let now = Date()
                    if now.timeIntervalSince(last) > 0.1 {
                        last = now
                        let name = plan.items[p.item].original.lastPathComponent
                        let text = "\(p.phase == .copying ? "Copying" : "Checking") \(p.item + 1) of \(count): \(name)"
                        let fraction = Double(p.done) / Double(max(p.total, 1))
                        DispatchQueue.main.async { if !flag.isCancelled { sheet.update(text, fraction: fraction) } }
                    }
                    return true
                }
                try TapePackage(url: staging).save(file)
                guard !flag.isCancelled else { throw CancellationError() }
                if fm.fileExists(atPath: destination.path) { try fm.trashItem(at: destination, resultingItemURL: nil) }
                try fm.moveItem(at: staging, to: destination)
                outcome = .copied(destination)
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            try? fm.removeItem(at: temp)
            let result = outcome
            await MainActor.run {
                sheet.end()
                guard let self else { return }
                self.progressSheet = nil
                self.finishSelfContainedCopy(result, plan: plan)
                done?(result)
            }
        }
    }

    private func finishSelfContainedCopy(_ outcome: CopyOutcome, plan: SelfContainedCopy) {
        guard let window else { return }
        let alert = NSAlert()
        switch outcome {
        case .notStarted, .cancelled:
            return
        case let .failed(message):
            alert.messageText = "The copy could not be made."
            alert.informativeText = "\(message) Nothing was left at the destination."
            alert.addButton(withTitle: "OK")
        case let .copied(url):
            let count = plan.items.count
            alert.messageText = "“\(url.lastPathComponent)” holds every file this project uses."
            var layout = "\(count) file\(count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)), "
                + "each checked against its original."
            if let common = plan.commonFolder {
                layout += " The files you used are in its “files” folder, in the folders they were in below “\(common)”."
            }
            if plan.items.contains(where: { $0.inPackage.hasPrefix("sources/") }) {
                layout += " The project’s own recordings are in “sources”."
            }
            alert.informativeText = layout + " This project still uses your files."
            alert.addButton(withTitle: "Open Copy")
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "Done").keyEquivalent = "\u{1b}"
        }
        openAlert = alert
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.openAlert = nil
                guard case let .copied(url) = outcome else { return }
                switch response {
                case .alertFirstButtonReturn: (NSApp.delegate as? AppDelegate)?.open(packageAt: url)
                case .alertSecondButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([url])
                default: break
                }
            }
        }
    }
}
