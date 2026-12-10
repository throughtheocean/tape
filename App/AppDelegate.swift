import AppKit
import TapeCore
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controllers: [MainWindowController] = []
    private var benchmark: Benchmark?
    #if DEBUG
    private var selfTest: SelfTest?
    #endif
    private var launched = false
    /// Files handed over before launch finished; AppKit delivers them ahead of `applicationDidFinishLaunching`.
    private var pendingOpen: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.mainMenu = MainMenu.build()
        launched = true
        if let path = UserDefaults.standard.string(forKey: "TapeBenchmark") {
            benchmark = Benchmark(audioPath: path, app: self)
            benchmark?.start()
            return
        }
        if !isScripted { openAtLaunch(saved: AppSettings.shared.openDocuments) }
        if !pendingOpen.isEmpty {
            openURLs(pendingOpen)
            pendingOpen = []
        }
        if controllers.isEmpty { newDocument(nil) }
        RecordController.shared.start()
        #if DEBUG
        if let script = UserDefaults.standard.string(forKey: "TapeSelfTest") {
            selfTest = SelfTest(scriptPath: script, app: self)
            selfTest?.run()
        }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, controllers.isEmpty { newDocument(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let recorder = RecordController.shared
        if let c = controllers.first(where: { $0.editor === recorder.recordingInto }) {
            c.askToStopRecording(quitting: true) { stop in
                guard stop else { return NSApp.reply(toApplicationShouldTerminate: false) }
                // Finished first, so the quit question counts the take.
                recorder.stopRecording()
                DispatchQueue.main.async { self.quitQuestions { NSApp.reply(toApplicationShouldTerminate: $0) } }
            }
            return .terminateLater
        }
        if recorder.isRecording { recorder.stopRecording() }
        guard !isScripted, controllers.contains(where: \.needsQuitQuestion) else { return .terminateNow }
        quitQuestions { NSApp.reply(toApplicationShouldTerminate: $0) }
        return .terminateLater
    }

    private func quitQuestions(_ done: @escaping (Bool) -> Void) {
        let pending = isScripted ? [] : controllers.filter(\.needsQuitQuestion)
        askBeforeQuit(pending[...], done: done)
    }

    /// One question per document, in turn; Cancel on any of them stops the quit.
    func askBeforeQuit(_ rest: ArraySlice<MainWindowController>, done: @escaping (Bool) -> Void) {
        guard let c = rest.first else { return done(true) }
        c.askBeforeQuit { go in
            if go { self.askBeforeQuit(rest.dropFirst(), done: done) } else { done(false) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        RecordController.shared.shutdown()
        let keep = closeForQuit()
        if !isScripted { AppSettings.shared.openDocuments = keep }
    }

    /// What a quit does with the open documents: everything is written, an empty untitled one is removed, and every
    /// other one, untitled included, stays where it is. Returns the packages to open again at the next start.
    func closeForQuit() -> [String] {
        for c in controllers {
            c.editor.playback.shutdown()
            c.editor.saveView()
            c.tapeDocument.flushSaves()
        }
        let empty = controllers.filter { $0.tapeDocument.isUntitled && $0.tapeDocument.isEmpty }
        for c in empty { c.tapeDocument.deletePackage() }
        for c in controllers { c.tapeDocument.releaseLock() }
        return controllers.filter { c in !empty.contains { $0 === c } }.map(\.tapeDocument.package.url.path)
    }

    /// Untitled packages that could not be opened at the last launch, by name (self-test).
    private(set) var launchFailures: [String] = []

    /// At launch. The Untitled folder is the truth for unsaved projects: every package in it that holds something
    /// opens, listed or not, and an empty one is removed. One another Tape holds is left alone, opened or empty.
    /// Saved projects come from `saved`, the list of the last quit. Packages that fail to open stay where they are
    /// and are named in one alert.
    func openAtLaunch(saved: [String]) {
        let fm = FileManager.default
        let folder = TapeDocument.untitledDirectory
        let untitled = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == TapePackage.fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var failed: [String] = []
        for url in untitled where !isOpen(url) {
            var lock: PackageLock?
            switch PackageLock.acquire(url) {
            case .heldElsewhere: continue
            case let .acquired(l): lock = l
            case .unsupported: break
            }
            do {
                let document = try TapeDocument(package: TapePackage(url: url))
                document.lock = lock
                if document.isEmpty {
                    document.deletePackage()
                    document.releaseLock()
                } else {
                    show(document)
                }
            } catch {
                lock?.release()
                failed.append(url.lastPathComponent)
            }
        }
        let folderPath = folder.standardizedFileURL.path
        for path in saved {
            let url = URL(fileURLWithPath: path)
            guard url.deletingLastPathComponent().standardizedFileURL.path != folderPath,
                  fm.fileExists(atPath: url.appendingPathComponent("project.json").path) else { continue }
            open(packageAt: url, atLaunch: true)
        }
        launchFailures = failed
        guard !failed.isEmpty, !isScripted else { return }
        let alert = NSAlert()
        alert.messageText = failed.count == 1 ? "An unsaved project could not be opened"
                                              : "\(failed.count) unsaved projects could not be opened"
        alert.informativeText = failed.joined(separator: "\n")
            + "\n\n\(failed.count == 1 ? "It stays" : "They stay") in Tape\u{2019}s Untitled folder."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show in Finder")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting(failed.map { folder.appendingPathComponent($0) })
        }
    }

    private func isOpen(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return controllers.contains { $0.tapeDocument.package.url.standardizedFileURL.path == path }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched { openURLs(urls) } else { pendingOpen += urls }
    }

    // MARK: Documents

    @discardableResult
    func show(_ document: TapeDocument) -> MainWindowController {
        let controller = MainWindowController(document: document)
        controller.onClose = { [weak self] c in
            self?.controllers.removeAll { $0 === c }
            self?.rememberOpenDocuments()
        }
        controllers.append(controller)
        controller.showWindow(nil)
        controller.focusTimeline()
        rememberOpenDocuments()
        DispatchQueue.main.async { controller.askAboutMissingFiles() }
        return controller
    }

    /// Drops a scratch document without asking and without saving.
    func discard(_ controller: MainWindowController) {
        controllers.removeAll { $0 === controller }
        controller.editor.playback.shutdown()
        controller.tapeDocument.flushSaves()
        controller.tapeDocument.deletePackage()
        controller.tapeDocument.releaseLock()
        controller.window?.orderOut(nil)
        rememberOpenDocuments()
    }

    #if DEBUG
    /// Self-test: a quit and the next start in one run. The windows go as at a quit (no question, nothing asked about,
    /// nothing written to the settings), then what a start would open is opened. Returns the paths kept.
    func restartForSelfTest(withList: Bool = true) -> [String] {
        let keep = closeForQuit()
        for c in controllers { c.window?.orderOut(nil) }
        controllers.removeAll()
        openAtLaunch(saved: withList ? keep : [])
        if controllers.isEmpty { newDocument(nil) }
        return keep
    }

    /// Self-test: saves, closes the window without discarding the package, and opens the package again.
    /// `closed`: runs while the document is closed (a file renamed then).
    func reopen(_ controller: MainWindowController, closed: () throws -> Void = {}) throws -> MainWindowController {
        let url = controller.tapeDocument.package.url
        controller.editor.playback.shutdown()
        controller.editor.saveView()
        controller.tapeDocument.saveNow()
        controller.tapeDocument.flushSaves()
        controller.tapeDocument.releaseLock()
        controllers.removeAll { $0 === controller }
        controller.window?.orderOut(nil)
        try closed()
        let document = try TapeDocument(package: TapePackage(url: url))
        if case let .acquired(lock) = PackageLock.acquire(url) { document.lock = lock }
        return show(document)
    }
    #endif

    /// A self-test run neither restores nor remembers open documents. Release builds have no self-test.
    private var isScripted: Bool {
        #if DEBUG
        UserDefaults.standard.string(forKey: "TapeSelfTest") != nil
        #else
        false
        #endif
    }

    func rememberOpenDocuments() {
        guard !isScripted else { return }
        AppSettings.shared.openDocuments = controllers.map { $0.tapeDocument.package.url.path }
    }

    @objc func showHelp(_ sender: Any?) { HelpWindow.shared.show() }

    @objc func showAbout(_ sender: Any?) { BuildInfo.showAboutPanel() }

    @objc func newDocument(_ sender: Any?) {
        do {
            show(try TapeDocument.createUntitled())
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(exportedAs: "com.maikbluhm.tape.project"), .audio]
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK else { return }
        openURLs(panel.urls)
    }

    func openURLs(_ urls: [URL]) {
        let packages = urls.filter { $0.pathExtension.lowercased() == TapePackage.fileExtension }
        let audio = urls.filter { $0.pathExtension.lowercased() != TapePackage.fileExtension }
        packages.forEach { open(packageAt: $0) }
        guard !audio.isEmpty else { return }
        // Reuse a frontmost empty untitled document, otherwise start a new one.
        let front = controllers.first { $0.window != nil && $0.window === NSApp.mainWindow } ?? controllers.last
        if let front, front.tapeDocument.isUntitled, front.tapeDocument.isEmpty {
            front.importAudio(urls: audio)
        } else {
            do {
                show(try TapeDocument.createUntitled()).importAudio(urls: audio)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Opens a package, or brings its window to the front. One another Tape holds is not opened: by hand that is
    /// said, at launch it is passed over.
    func open(packageAt url: URL, atLaunch: Bool = false) {
        let path = url.standardizedFileURL.path
        if let existing = controllers.first(where: { $0.tapeDocument.package.url.standardizedFileURL.path == path }) {
            existing.showWindow(nil)
            return
        }
        var lock: PackageLock?
        switch PackageLock.acquire(url) {
        case .heldElsewhere:
            if !atLaunch { showOpenElsewhere(url) }
            return
        case let .acquired(l): lock = l
        case .unsupported: break
        }
        do {
            let document = try TapeDocument(package: TapePackage(url: url))
            document.lock = lock
            show(document)
        } catch {
            lock?.release()
            NSAlert(error: error).runModal()
        }
    }

    /// The last "open in another Tape" message, for the self-test.
    private(set) var lastOpenElsewhere: String?

    private func showOpenElsewhere(_ url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = "\u{201C}\(name)\u{201D} is open in another Tape."
        alert.informativeText = "A project can be open in only one Tape at a time. Close it there first."
        alert.addButton(withTitle: "OK")
        lastOpenElsewhere = alert.messageText
        let front = controllers.first { $0.window === NSApp.mainWindow } ?? controllers.last
        if let front, let window = front.window, window.attachedSheet == nil {
            front.openAlert = alert
            alert.beginSheetModal(for: window) { _ in MainActor.assumeIsolated { front.openAlert = nil } }
        } else {
            alert.runModal()
        }
    }
}
