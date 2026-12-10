import AVFoundation
import AppKit
import WebKit
import HardwarePresets
import TapeCore

#if DEBUG
/// Scripted UI run, started with `-TapeSelfTest <script>`. Drives the front window through its
/// menu key equivalents and synthesized mouse events, logs state and renders snapshots offscreen,
/// so the UI can be exercised while no display is available. A test harness, not a user feature.
@MainActor
final class SelfTest {
    private let scriptPath: String
    private weak var app: AppDelegate?
    private var log = ""
    /// `-TapeSelfTestLog <file>` gives a second Tape running at the same time its own log.
    private let logURL = URL(fileURLWithPath: UserDefaults.standard.string(forKey: "TapeSelfTestLog") ?? "/tmp/tape-selftest.log")

    init(scriptPath: String, app: AppDelegate) {
        self.scriptPath = scriptPath
        self.app = app
    }

    /// The byte range of a WAV file's data chunk.
    /// Waits (up to 2 minutes) until the document runs no alignment or difference check and none is waiting.
    /// Returns the seconds waited.
    @MainActor
    static func settle(_ c: MainWindowController) async throws -> Double {
        let d = c.tapeDocument, e = c.editor, started = Date()
        func busy() -> Bool {
            d.aligningPair != nil || d.checkingPair != nil || e.sequence.entries.contains(where: d.needsAnyAlignment)
                || e.sequence.entries.contains { en in SequenceVersion.aligned.contains { d.needsDifferenceCheck(en, $0) } }
        }
        for _ in 0..<2400 where busy() { try await Task.sleep(nanoseconds: 50_000_000) }
        return Date().timeIntervalSince(started)
    }

    /// The paths of the leaves where two values print differently, for a log line.
    static func differences(_ a: Any, _ b: Any, _ path: String) -> [String] {
        if let da = a as? Data, let db = b as? Data { return da == db ? [] : ["\(path): \(da.count) bytes / \(db.count) bytes"] }
        let ma = Mirror(reflecting: a), mb = Mirror(reflecting: b)
        if ma.children.isEmpty || ma.children.count != mb.children.count {
            let sa = String(describing: a), sb = String(describing: b)
            return sa == sb ? [] : ["\(path): \(sa.prefix(120)) / \(sb.prefix(120))"]
        }
        return zip(ma.children, mb.children).enumerated().flatMap { i, pair in
            differences(pair.0.value, pair.1.value, path + "." + (pair.0.label ?? "\(i)"))
        }
    }

    static func dataRange(_ d: Data) -> Range<Int>? {
        var i = d.startIndex + 12
        while i + 8 <= d.endIndex {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" { return (i + 8)..<min(d.endIndex, i + 8 + size) }
            i += 8 + size + size % 2
        }
        return nil
    }

    func run() {
        Task { @MainActor in
            do {
                let script = try String(contentsOfFile: scriptPath, encoding: .utf8)
                for raw in script.split(separator: "\n", omittingEmptySubsequences: true) {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    if line.isEmpty || line.hasPrefix("#") { continue }
                    write("> \(line)")
                    try await execute(line)
                    // A real event per command, so undo groups close the way they do for user input.
                    if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                        NSApp.postEvent(e, atStart: false)
                    }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                write("done")
            } catch {
                write("error: \(error)")
            }
            flushLog()
        }
    }

    /// Packages reported by `untitled`, for `package` to look at after they closed.
    private var packages: [String] = []
    /// The helper process started by `spawn`.
    private var spawned: Process?
    private var lastRecState: (frames: Int64, at: TimeInterval)?

    private func stampLine(_ url: URL) -> String {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let data = (try? Data(contentsOf: url)) ?? Data()
        var sum: UInt64 = 1469598103934665603
        for b in data { sum = (sum ^ UInt64(b)) &* 1099511628211 }
        return String(format: "stamp %@: %d bytes, modified %.3f, checksum %016llx", url.lastPathComponent, v?.fileSize ?? -1,
                      v?.contentModificationDate?.timeIntervalSince1970 ?? 0, sum)
    }

    private var front: MainWindowController? {
        app?.controllers.first { $0.window === NSApp.mainWindow } ?? app?.controllers.last
    }

    private func write(_ s: String) {
        log += s + "\n"
        flushLog()
    }

    private func flushLog() {
        try? log.write(to: logURL, atomically: true, encoding: .utf8)
    }

    // MARK: Commands

    private func execute(_ line: String) async throws {
        // Words split at spaces; "a quoted path" is one word.
        var parts: [String] = [], word = "", quoted = false
        for ch in line {
            if ch == "\"" { quoted.toggle() } else if ch == " ", !quoted {
                if !word.isEmpty { parts.append(word) }
                word = ""
            } else { word.append(ch) }
        }
        if !word.isEmpty { parts.append(word) }
        let args = Array(parts.dropFirst())
        guard let command = parts.first else { return }
        // After the last window closed, the commands that need none still run.
        guard let c = front else {
            if Self.windowless.contains(command) {
                try await windowless(command, args)
            } else {
                write("\(command): no window")
            }
            return
        }
        let editor = c.editor
        switch command {
        case "import":
            c.importAudio(urls: args.map { URL(fileURLWithPath: $0) })
        case "drop":
            // drop [opt] <x or f<frame>> <y in the track view, or lane<n>, or below> <file>...: as a Finder drop there.
            var rest = Array(args)
            let keep = rest.first == "opt"
            if keep { rest.removeFirst() }
            guard rest.count >= 3 else { break }
            let metal = c.timeline.metalView
            let y: CGFloat
            if rest[1].hasPrefix("lane"), let n = Int(rest[1].dropFirst(4)), let lane = c.editor.lanes().first(where: { $0.index == n - 1 }) {
                y = CGFloat(lane.top + lane.height / 2)
            } else if rest[1] == "below" {
                y = CGFloat((c.editor.lanes().last?.bottom ?? 0) + 10)
            } else {
                y = CGFloat(Double(rest[1]) ?? Double(metal.bounds.midY))
            }
            let point = metal.convert(NSPoint(x: x(rest[0], c.editor), y: y), to: nil)
            write("drop accepted \(c.dropFiles(rest.dropFirst(2).map { URL(fileURLWithPath: $0) }, at: point, keepBoth: keep))")
        case "waitLoaded":
            for _ in 0..<600 {
                let d = c.tapeDocument
                if d.loading.isEmpty, d.loaded.count + d.failures.count >= d.project.sources.count { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        case "key":
            key(args.joined(separator: " "), controller: c)
        case "keyevent":
            // keyevent <up|down|esc|1|2|3|v>: a real key event through the main menu's key equivalent matching.
            let plain: [String: UInt16] = ["1": 18, "2": 19, "3": 20, "v": 9]
            let char = plain[args.first ?? ""] != nil ? args[0] : Self.named[args.first ?? ""] ?? ""
            let esc = args.first == "esc"
            let code: UInt16 = plain[args.first ?? ""] ?? (esc ? 53 : args.first == "up" ? 126 : 125)
            let flags: NSEvent.ModifierFlags = esc || plain[args.first ?? ""] != nil ? [] : [.numericPad, .function]
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.window?.windowNumber ?? 0,
                                        context: nil, characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code) {
                write("keyevent \(args.first ?? "") handled \(NSApp.mainMenu?.performKeyEquivalent(with: e) ?? false) keyWindow \(NSApp.keyWindow === c.window) mainWindow \(NSApp.mainWindow === c.window)")
            }
        case "menu":
            menu(title: args.joined(separator: " "), controller: c)
        case "mouse":
            mouse(args, controller: c)
        case "locate":
            editor.locate(frame(args[0], editor))
        case "view":
            editor.setView(start: Double(args[0]) ?? 0, samplesPerPoint: Double(args[1]) ?? 100)
        case "fit":
            editor.fitAll()
        case "tick":
            // Display link callbacks pause while the screen is locked; advance the playhead by hand.
            for _ in 0..<(Int(args.first ?? "1") ?? 1) {
                editor.tick()
                try await Task.sleep(nanoseconds: 16_000_000)
            }
        case "slider":
            // slider wave|lane <0...1>|reset: moves a tool bar slider as a drag (or double click) would.
            let bar = args.first == "lane" ? c.timeline.sideBar.laneBar : c.timeline.amplitudeBar
            if args.count > 1, let v = Double(args[1]) { bar.setValue(v) } else { bar.reset() }
            c.timeline.layoutSubtreeIfNeeded()
            write(String(format: "slider %@: laneHeight %.0f waveform zoom %.2f laneBar %@ %.3f", args.joined(separator: " "),
                         c.editor.laneHeight, c.editor.amplitudeZoom, c.timeline.sideBar.laneBar.isHidden ? "hidden" : "shown",
                         c.editor.laneHeightNormalized))
        case "button":
            switch args.first {
            case "sidebar": c.sidebarToggle.performClick(nil)
            case "select": c.timeline.sideBar.select.toggle()
            case "blade": c.timeline.sideBar.blade.toggle()
            case "snap": c.timeline.sideBar.snap.toggle()
            case "lanesize": c.editor.cycleLaneHeight()
            case "expand": c.timeline.sideBar.expand.toggle()
            case "loudness": c.nextLoudnessReading(nil)
            case "split": c.editor.blade()
            default: write("no button \(args.first ?? "")")
            }
        case "snapshot":
            snapshot(c, to: args[0])
        case "log":
            dump(c, label: args.joined(separator: " "))
        case "set":
            setting(args)
        case "help":
            help(args.first ?? "state")
        case "namefield":
            nameField(args, controller: c)
        case "sheet":
            sheet(args.isEmpty ? "return" : args.joined(separator: " "), controller: c)
        case "preview":
            c.processSession?.setPreview(args.first == "on")
            write("preview \(c.processSession?.previewing == true ? "on" : "off") playing \(editor.isPlaying)")
        case "param":
            param(args, session: c.processSession)
        case "processscope":
            c.processSession?.allTracks = args.first == "all"
            write("process scope all \(c.processSession?.allTracks ?? false) targets \(c.processSession?.targets.count ?? 0)")
        case "waitApply":
            for _ in 0..<600 {
                if c.processSession == nil || c.processSession?.isApplying == false { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            write("apply finished, sheet open \(c.window?.attachedSheet != nil) status '\(c.processSession?.status ?? "")'")
        case "measure":
            measure(c, label: args.joined(separator: " "))
        case "exportto":
            // A path with an extension is a file (its folder is created), otherwise a folder.
            let url = args.first.map { URL(fileURLWithPath: $0) }
            c.exportDestination = url
            if let url {
                let dir = url.pathExtension.isEmpty ? url : url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            write("export destination \(args.first ?? "panel")")
        case "export":
            exportSetting(args, session: c.exportSession)
        case "waitExport":
            for _ in 0..<1200 {
                if c.exportSession == nil || c.exportSession?.isExporting == false { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            write("export finished, sheet open \(c.window?.attachedSheet != nil) status '\(c.exportSession?.status ?? c.lastExportStatus)'")
        case "context":
            context(args, controller: c)
        case "compare":
            compare(args, controller: c)
        case "sequence":
            try await sequence(args, controller: c)
        case "sets":
            sets(args, controller: c)
        case "versions":
            versions(args, controller: c)
        case "header":
            header(args, controller: c)
        case "master":
            master(args, controller: c)
        case "meters":
            meters(c, label: args.joined(separator: " "))
        case "loudness":
            c.editor.updateMeters(now: CACurrentMediaTime())
            c.timeline.loudnessMeter.refresh()
            let l = c.editor.loudness.total
            let bars = c.editor.loudnessChannelReadings
            write(String(format: "loudness %@: momentary %.1f short %.1f integrated %.1f shown %@ %.1f bars %.1f %.1f target %.0f",
                         args.joined(separator: " "), l.momentary, l.shortTerm, l.integrated,
                         AppSettings.shared.loudnessMode.title, c.editor.loudnessReading, bars[0], bars[1],
                         AppSettings.shared.loudnessTarget))
        case "latency":
            latency()
        case "clicks":
            // clicks <path> <seconds> <interval seconds>: a 48 kHz mono click track, the first click at 0.25 s.
            guard args.count == 3, let seconds = Double(args[1]), let interval = Double(args[2]) else { break }
            write(clickFile(args[0], seconds: seconds, interval: interval))
        case "loopback":
            // loopback <click track> <recorded track>: where each played click landed in the recording.
            guard args.count == 2, let a = Int(args[0]), let b = Int(args[1]) else { break }
            loopback(c, clickTrack: a, recordedTrack: b)
        case "topbar":
            // topbar: the top bar's height, whether the record strip shows, and the AppKit controls in it (segmented
            // switches, popups, sliders); the SwiftUI buttons only show in the image, /tmp/tape-topbar-<name or mode>.png.
            guard let bar = c.topBar else { return write("topbar: none") }
            bar.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            var seen: [String] = []
            func views(_ v: NSView) {
                guard !v.isHiddenOrHasHiddenAncestor else { return }
                if let s = v as? NSSegmentedControl {
                    seen.append("[" + (0..<s.segmentCount).map { s.label(forSegment: $0) ?? "" }.joined(separator: ", ") + "]")
                } else if let b = v as? NSPopUpButton {
                    seen.append("popup " + (b.titleOfSelectedItem ?? ""))
                } else if let b = v as? NSButton, !b.title.isEmpty {
                    seen.append(b.title + (b.state == .on ? " on" : ""))
                } else if v is NSSlider {
                    seen.append("slider")
                }
                v.subviews.forEach(views)
            }
            views(bar)
            let record = seen.contains { $0.contains("Pre-roll") }
            if let rep = bar.bitmapImageRepForCachingDisplay(in: bar.bounds) {
                bar.cacheDisplay(in: bar.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/tape-topbar-\(args.first ?? "\(c.editor.viewMode)").png"))
            }
            write("topbar \(c.editor.viewMode): height \(Int(bar.frame.height)), record strip \(record ? "shown" : "hidden"); "
                  + seen.joined(separator: " | "))
        case "pasteboard":
            // pasteboard <line>|<line>|…: the text on the clipboard, one line per "|" (an empty part is an empty line).
            let text = args.joined(separator: " ").replacingOccurrences(of: "|", with: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            write("pasteboard: \(text.components(separatedBy: "\n").count) lines")
        case "askquit":
            let pending = (app?.controllers ?? []).filter(\.needsQuitQuestion)
            write("askquit: \(pending.count) document(s) to ask about; front untitled \(c.tapeDocument.isUntitled) changed since export \(c.tapeDocument.hasUnexportedChanges)")
            app?.askBeforeQuit(pending[...]) { [weak self] go in self?.write("askquit: quit \(go ? "goes on" : "cancelled")") }
        case "alert":
            guard let alert = app?.controllers.lazy.compactMap(\.openAlert).first else { return write("alert none") }
            func key(_ b: NSButton) -> String {
                // On a sheet AppKit takes Return off the first button and gives it to the window as its default button.
                if alert.window.defaultButtonCell === b.cell { return "Return" }
                let k = b.keyEquivalent
                let name = k == "\r" ? "Return" : k == "\u{1b}" ? "Escape" : k == "\u{8}" ? "Delete" : k.uppercased()
                return k.isEmpty ? "no key" : (b.keyEquivalentModifierMask.contains(.command) ? "Command " : "") + name
            }
            var line = "alert '\(alert.messageText)' text '\(alert.informativeText)' buttons "
                + alert.buttons.map { "[\($0.title): \(key($0))\($0.hasDestructiveAction ? ", destructive" : "")]" }.joined(separator: " ")
            for case let hidden as NSButton in alert.window.contentView?.subviews ?? [] where hidden.isTransparent {
                if let to = hidden.target as? NSButton { line += " hidden key [\(key(hidden)) clicks \(to.title)]" }
            }
            write(line)
            if let path = args.first {
                let view = alert.window.contentView!
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    write("alert picture \(path): \(Int(view.bounds.width))x\(Int(view.bounds.height))")
                }
            }
        case "alertbutton":
            // alertbutton <title>: clicks that button of the open alert, whichever window it is on.
            let title = args.joined(separator: " ")
            guard let owner = app?.controllers.first(where: { $0.openAlert != nil }),
                  let button = owner.openAlert?.buttons.first(where: { $0.title == title }) else { return write("alertbutton: no '\(title)'") }
            button.performClick(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            write("alertbutton '\(title)': alert now \(app?.controllers.lazy.compactMap(\.openAlert).first.map { "'\($0.messageText)'" } ?? "closed")")
        case "alertkey":
            // alertkey return|escape|cmd-d|cmd-delete: the key pressed in the open alert.
            guard let owner = app?.controllers.first(where: { $0.openAlert != nil }), let alert = owner.openAlert,
                  let arg = args.first else { return write("alertkey: no alert") }
            let (chars, flags): (String, NSEvent.ModifierFlags) = switch arg {
            case "return": ("\r", [])
            case "escape": ("\u{1b}", [])
            case "cmd-d": ("d", .command)
            case "cmd-s": ("s", .command)
            case "cmd-delete": ("\u{8}", .command)
            default: ("", [])
            }
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: alert.window.windowNumber, context: nil, characters: chars,
                                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0)!
            let handled: Bool
            if arg == "return", let cell = alert.window.defaultButtonCell {
                cell.performClick(nil)
                handled = true
            } else {
                handled = alert.window.performKeyEquivalent(with: event)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            write("alertkey \(arg): handled \(handled); alert now \(owner.openAlert.map { "'\($0.messageText)'" } ?? "closed"); "
                  + "sheet \(owner.window?.attachedSheet.map { String(describing: type(of: $0)) } ?? "none")")
        case "alertpress":
            // alertpress return|escape: a real key down sent through the app to the open alert, as typed.
            guard let owner = app?.controllers.first(where: { $0.openAlert != nil }), let alert = owner.openAlert,
                  let arg = args.first else { return write("alertpress: no alert") }
            let (chars, code): (String, UInt16) = arg == "escape" ? ("\u{1b}", 53) : ("\r", 36)
            // As when the user works in Tape: the sheet is the key window (a self-test Tape is often not active).
            NSApp.activate(ignoringOtherApps: true)
            for _ in 0..<40 where NSApp.keyWindow !== alert.window {
                alert.window.makeKey()
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let keyBefore = NSApp.keyWindow === alert.window ? "the alert" : NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: alert.window.windowNumber, context: nil, characters: chars,
                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                    NSApp.sendEvent(e)
                }
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            write("alertpress \(arg): key window was \(keyBefore), alert now \(owner.openAlert.map { "'\($0.messageText)'" } ?? "closed"); "
                  + "recording \(RecordController.shared.isRecording); \(app?.controllers.count ?? 0) window(s)")
        case "recstate":
            // recstate: frames the running take has, against the time since the first recstate of this take. The
            // frames grow in blocks, so "off" swings by a block (about 100 ms) either way; a gap adds up and stays.
            let r = RecordController.shared, s = r.engine.currentStatus()
            let now = ProcessInfo.processInfo.systemUptime
            var line = "recstate: recording \(r.isRecording), frames \(s.recordedFrames), dropouts \(s.dropouts)"
            if let (frames, at) = lastRecState, r.isRecording, s.sampleRate > 0 {
                let got = s.recordedFrames - frames, expected = (now - at) * s.sampleRate
                line += String(format: "; +%lld in %.3f s since the first, expected %.0f, off %.1f ms", got, now - at, expected,
                               (Double(got) - expected) / s.sampleRate * 1000)
            } else if r.isRecording {
                lastRecState = (s.recordedFrames, now)
            }
            if !r.isRecording { lastRecState = nil }
            write(line)
        case "windowshot":
            // windowshot <title> <png>: a picture of the app's window with that title (the About panel has none: "").
            guard args.count > 1 else { break }
            let title = args[0] == "\"\"" ? "" : args[0]
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title == title && !($0.windowController is MainWindowController) }),
                  let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return write("windowshot: no window '\(title)'") }
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[1]))
            write("windowshot \(args[1]): \(Int(view.bounds.width))x\(Int(view.bounds.height))")
        case "quitkey":
            // quitkey: Command Q, sent so the script runs on while the quit waits for an answer.
            // From the run loop, as a key press comes: inside a main queue block, the main queue (this script) would
            // stall while the quit waits.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            try await Task.sleep(nanoseconds: 300_000_000)
            write("quitkey: alert \(app?.controllers.lazy.compactMap(\.openAlert).first.map { "'\($0.messageText)'" } ?? "none")")
        case "savepanel":
            // savepanel [cancel]: what the save panel left open by Save Project… offers; cancel closes it.
            if let panel = c.window?.attachedSheet as? NSSavePanel {
                write("savepanel: name '\(panel.nameFieldStringValue)' types \(panel.allowedContentTypes.map(\.identifier))")
                if args.first == "cancel" { panel.cancel(nil) }
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            write("savepanel: sheet \(c.window?.attachedSheet.map { String(describing: type(of: $0)) } ?? "none")")
        case "restart":
            // restart [nolist]: a quit and the next start; nolist starts as if the settings had no list at all.
            guard let app else { break }
            let keep = app.restartForSelfTest(withList: args.first != "nolist")
            try await Task.sleep(nanoseconds: 500_000_000)
            write("restart: kept \(keep.map { ($0 as NSString).lastPathComponent }); open now "
                  + "\(app.controllers.map { "\($0.tapeDocument.package.url.lastPathComponent) (\($0.tapeDocument.ownAudioFiles.count) own audio)" }); "
                  + "could not open \(app.launchFailures)")
        case "makepackage":
            // makepackage empty|broken <name>: a package in the Untitled folder that no Tape has open.
            guard args.count >= 2 else { break }
            let url = TapeDocument.untitledDirectory.appendingPathComponent(args.dropFirst().joined(separator: " ") + ".tape")
            if args[0] == "empty" {
                _ = try TapePackage.create(at: url)
            } else {
                try FileManager.default.createDirectory(at: url.appendingPathComponent("sources"), withIntermediateDirectories: true)
                try Data("not a project".utf8).write(to: url.appendingPathComponent("project.json"))
            }
            if !packages.contains(url.path) { packages.append(url.path) }
            write("makepackage \(args[0]) \(url.lastPathComponent)")
        case "marker":
            // marker <file>: writes the front package's path there, for another process to read.
            guard let path = args.first else { break }
            try c.tapeDocument.package.url.path.write(toFile: path, atomically: true, encoding: .utf8)
            write("marker \(path)")
        case "openpackage":
            // openpackage <path|@file>: opened by hand, as from the Finder; @file reads the path from a marker.
            guard let app, var path = args.first else { break }
            if path.hasPrefix("@") { path = (try? String(contentsOfFile: String(path.dropFirst()), encoding: .utf8)) ?? "" }
            let url = URL(fileURLWithPath: path)
            let before = app.lastOpenElsewhere
            app.openURLs([url])
            try await Task.sleep(nanoseconds: 300_000_000)
            let open = app.controllers.contains { $0.tapeDocument.package.url.standardizedFileURL.path == url.standardizedFileURL.path }
            write("openpackage \(url.lastPathComponent): open here \(open); message "
                  + "\(app.lastOpenElsewhere != before ? "'\(app.lastOpenElsewhere ?? "")'" : "none"); \(app.controllers.count) window(s)")
        case "moveproject":
            // moveproject <path.tape>: the front project saved to that place (as Save As does with an untitled one).
            guard let path = args.first else { break }
            try c.tapeDocument.move(to: URL(fileURLWithPath: path))
            c.tapeDocument.saveNow()
            c.tapeDocument.flushSaves()
            write("moveproject: now \(c.tapeDocument.package.url.path)")
        case "missing":
            // missing: what the front project misses, the count the question gives, and whether the menu item is on.
            let d = c.tapeDocument
            let item = NSMenuItem(title: "Locate Missing Files…", action: #selector(MainWindowController.locateMissingFiles(_:)), keyEquivalent: "")
            write("missing: \(d.missingFileCount) file(s); menu item \(c.validateMenuItem(item) ? "on" : "off"); "
                  + "\(d.failures.count) source(s) offline, \(d.loaded.count) loaded")
            for m in d.missingFiles {
                let kind: String
                switch m.slot {
                case .source: kind = "source"
                case .master: kind = "master"
                case .premaster: kind = "pre-master"
                case .clean: kind = "clean"
                }
                write("  \(kind) \(m.wanted.path)")
            }
        case "locatefolder":
            // locatefolder <folder> [cancel [png]]: Choose Folder… with that folder; waits for the report. With cancel,
            // Cancel is clicked once the progress sheet has counted files (its picture to png first).
            guard let path = args.first else { break }
            var finished = false
            var done: TapeDocument.LocateReport?
            c.searchForMissingFiles(in: URL(fileURLWithPath: path)) { done = $0; finished = true }
            if args.count > 1, args[1] == "cancel" {
                for _ in 0..<2000 where !(c.progressSheet?.detailText.contains("files looked at") ?? true) {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                guard let sheet = c.progressSheet else { return write("locatefolder: finished before Cancel") }
                write("locatefolder progress: '\(sheet.detailText)' on sheet "
                      + "\(c.window?.attachedSheet === sheet.panel)")
                if args.count > 2 {
                    try await Task.sleep(nanoseconds: 400_000_000)
                    if c.progressSheet === sheet { snapshot(c, to: args[2]) }
                }
                sheet.cancelButton.performClick(nil)
            }
            for _ in 0..<2400 where !finished { try await Task.sleep(nanoseconds: 50_000_000) }
            guard finished else { return write("locatefolder: nothing to look for or no answer") }
            guard let done else {
                return write("locatefolder: cancelled, nothing linked: \(c.tapeDocument.missingFileCount) missing; "
                             + "undo '\(c.tapeDocument.undoManager.undoActionName)'; sheet \(c.window?.attachedSheet == nil ? "none" : "open")")
            }
            write("locatefolder: '\(done.title)' '\(done.details)'; undo '\(c.tapeDocument.undoManager.undoActionName)'")
        case "selfcontained":
            // selfcontained <dest.tape> [cancel [png]]: Save Self-contained Copy… to that place. Logs the sheet before
            // the start and presses its first button (Copy, or OK when it refuses). With cancel, Cancel is clicked once
            // a fifth is done (its picture to png first). Then what is at the destination and the closing message.
            guard let path = args.first else { break }
            let destination = URL(fileURLWithPath: path)
            var outcome: MainWindowController.CopyOutcome?
            c.offerSelfContainedCopy(to: destination) { outcome = $0 }
            try await Task.sleep(nanoseconds: 300_000_000)
            guard let plan = c.openAlert else { return write("selfcontained: no sheet") }
            write("selfcontained plan: '\(plan.messageText)' '\(plan.informativeText)' buttons \(plan.buttons.map(\.title))")
            plan.buttons[0].performClick(nil)
            if args.count > 1, args[1] == "cancel" {
                for _ in 0..<4000 where outcome == nil && (c.progressSheet?.fraction ?? 0) < 0.2 {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                guard let sheet = c.progressSheet else { return write("selfcontained: finished before Cancel") }
                write(String(format: "selfcontained progress: '%@' %.0f%% on sheet %@", sheet.detailText, (sheet.fraction ?? 0) * 100,
                             "\(c.window?.attachedSheet === sheet.panel)"))
                if args.count > 2 { snapshot(c, to: args[2]) }
                sheet.cancelButton.performClick(nil)
            }
            for _ in 0..<12000 where outcome == nil { try await Task.sleep(nanoseconds: 50_000_000) }
            let siblings = (try? FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)) ?? []
            let staging = (try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory() + "TemporaryItems")) ?? []
            let leftovers = siblings.filter { $0.contains("copying") } + staging.filter { $0.contains("Tape") }
            let state = switch outcome {
            case .copied?: "copied"
            case .cancelled?: "cancelled"
            case let .failed(message)?: "failed: \(message)"
            case .notStarted?: "not started"
            case nil: "no answer"
            }
            write("selfcontained: \(state); at the destination \(FileManager.default.fileExists(atPath: path) ? "a package" : "nothing"); "
                  + "temporary folders left \(leftovers.count)")
            try await Task.sleep(nanoseconds: 200_000_000)
            if let done = c.openAlert { write("selfcontained done: '\(done.messageText)' '\(done.informativeText)' buttons \(done.buttons.map(\.title))") }
        case "locatehand":
            // locatehand master|premaster <track number> <file>, or source <region index> <file>: Locate… chosen there.
            guard args.count >= 3 else { break }
            let d = c.tapeDocument
            let slot: TapeDocument.FileSlot
            if args[0] == "source" {
                let regions = d.project.regions.sorted { $0.position < $1.position }
                guard let i = Int(args[1]), regions.indices.contains(i - 1) else { return write("locatehand: no region \(args[1])") }
                slot = .source(regions[i - 1].sourceId)
            } else {
                let entries = d.sequence.entries
                guard let i = Int(args[1]), entries.indices.contains(i - 1) else { return write("locatehand: no track \(args[1])") }
                let id = entries[i - 1].id
                slot = args[0] == "premaster" ? .premaster(id) : args[0] == "clean" ? .clean(id) : .master(id)
            }
            let handled = c.locateByHand(slot, at: URL(fileURLWithPath: args[2]))
            try await Task.sleep(nanoseconds: 200_000_000)
            write("locatehand: handled \(handled); undo '\(d.undoManager.undoActionName)'; report "
                  + (c.openAlert.map { "'\($0.messageText)' '\($0.informativeText)'" } ?? "none"))
        case "spawn":
            // spawn <command> <args>...: a helper process that runs on its own (a file watcher); `spawned` waits for it.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = args
            try p.run()
            spawned = p
            write("spawned \(args.first ?? "")")
        case "closestate":
            let d = c.tapeDocument
            write("closestate: one file \(d.playsAsOneFile), untouched file \(d.isUntouchedFile), exported whole \(d.exportedWhole), "
                  + "nothing to lose \(d.nothingToLose), quit question \(c.needsQuitQuestion)")
        case "takeinfo":
            // takeinfo: each recording in the project: frames in its file against the frames the project knows.
            for ref in c.tapeDocument.project.sources where ref.origin == .recorded {
                let url = c.tapeDocument.package.resolve(ref)
                let frames = (try? AVAudioFile(forReading: url))?.length ?? -1
                write("takeinfo \(ref.name): file \(frames) frames, project \(ref.frameCount) frames, complete \(frames == ref.frameCount && frames > 0)")
                if args.first == "copy", args.count > 1 {
                    // takeinfo copy <folder>: the take kept outside the package, which the runner removes.
                    let to = URL(fileURLWithPath: args[1]).appendingPathComponent(ref.name)
                    try? FileManager.default.createDirectory(atPath: args[1], withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: to)
                    try FileManager.default.copyItem(at: url, to: to)
                    write("take copied to \(to.path)")
                }
            }
        case "stampown":
            // stampown: size, date and checksum of each audio file in the front document's own sources/.
            for url in c.tapeDocument.ownAudioFiles { write(stampLine(url)) }
        case "closewindow":
            c.window?.performClose(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            write("closewindow: \(app?.controllers.contains { $0 === c } == true ? "still open" : "closed")")
        case "testrecording":
            // testrecording <audio file>: a recording made of a copy of the file, as if just recorded, at the start of track 1.
            guard let path = args.first, let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return write("testrecording: no file") }
            let target = c.tapeDocument.newSourceFile(base: "Take", ext: (path as NSString).pathExtension)
            try? FileManager.default.createDirectory(at: c.tapeDocument.package.sourcesURL, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: target.url)
            let rec = RecordEngine.Recording(url: target.url, frames: f.length, preRollFrames: 0, sampleRate: f.fileFormat.sampleRate,
                                             channelCount: Int(f.fileFormat.channelCount), dropouts: 0)
            c.tapeDocument.addRecording(fileName: target.name, result: rec, at: 0, track: c.tapeDocument.project.tracks[0].id)
            write("testrecording: \(target.name); own audio \(c.tapeDocument.ownAudioFiles.count)")
        case "untitled":
            let d = c.tapeDocument
            if !packages.contains(d.package.url.path) { packages.append(d.package.url.path) }
            write("untitled \(d.isUntitled): package \(d.package.url.lastPathComponent) own audio \(d.ownAudioFiles.map(\.lastPathComponent)); "
                  + "\(app?.controllers.count ?? 0) window(s)")
        case "ownaudio":
            let o = c.tapeDocument.ownAudio
            write("ownaudio: \(o.count) exist nowhere else (\(o.recordings) recordings, \(o.otherAudio) other audio), "
                  + "\(o.offTimeline) off the timeline; \(o.processed) processed, \(o.copies) copies with their original; "
                  + "origins \(c.tapeDocument.project.sources.map { $0.origin.map { "\($0)".components(separatedBy: "(").first! } ?? "none" })")
        case "droporigins":
            // droporigins: the document as an older build saves it back, without the origin of its sources.
            c.tapeDocument.dropOriginsForSelfTest()
            write("origins dropped")
        default:
            if Self.windowless.contains(command) {
                try await windowless(command, args)
            } else {
                write("unknown command \(command)")
            }
        }
    }

    private static let windowless: Set<String> = ["new", "wait", "files", "fileinfo", "launch", "waitfile", "trashed", "package",
                                                  "stamp", "removefile", "spawned", "shell", "quit"]

    /// Commands that need no window, so they run after the last one closed too.
    private func windowless(_ command: String, _ args: [String]) async throws {
        switch command {
        case "shell":
            // shell <command> <args>...: runs it, waits, and logs what it prints.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") { write("  | " + line) }
            write("shell status \(p.terminationStatus)")
        case "spawned":
            // spawned [seconds]: waits for the helper to finish.
            let limit = Double(args.first ?? "30") ?? 30
            var waited = 0.0
            while spawned?.isRunning == true, waited < limit {
                try await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
            }
            write("spawned finished \(spawned?.isRunning == false), status \(spawned?.terminationStatus ?? -1)")
        case "new":
            app?.newDocument(nil)
        case "wait":
            try await Task.sleep(nanoseconds: UInt64((Double(args.first ?? "1") ?? 1) * 1e9))
        case "fileinfo":
            for path in args { fileInfo(path) }
        case "files":
            let dir = args.first ?? "/tmp"
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            write("files in \(dir): \(names.count): \(names.joined(separator: ", "))")
        case "launch":
            // launch: what a start opens from the Untitled folder, run in this Tape (a self-test start skips it).
            guard let app else { break }
            let before = Set(app.controllers.map { ObjectIdentifier($0) })
            app.openAtLaunch(saved: [])
            try await Task.sleep(nanoseconds: 300_000_000)
            let opened = app.controllers.filter { !before.contains(ObjectIdentifier($0)) }
            let folder = ((try? FileManager.default.contentsOfDirectory(atPath: TapeDocument.untitledDirectory.path)) ?? []).sorted()
            write("launch: opened \(opened.map(\.tapeDocument.package.url.lastPathComponent)); could not open \(app.launchFailures); "
                  + "folder \(folder)")
        case "waitfile":
            // waitfile <file> [seconds]: until another process writes it.
            guard let path = args.first else { break }
            let limit = Double(args.count > 1 ? args[1] : "60") ?? 60
            var waited = 0.0
            while !FileManager.default.fileExists(atPath: path), waited < limit {
                try await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
            }
            write("waitfile \((path as NSString).lastPathComponent): \(FileManager.default.fileExists(atPath: path) ? "there" : "timed out")")
        case "trashed":
            // trashed: where the last package went in the Trash and its audio files; then removed from the Trash.
            guard let url = TapeDocument.lastTrashed else { return write("trashed: none") }
            let inTrash = url.path.contains("/.Trash/")
            write("trashed: \(url.lastPathComponent) in the Trash \(inTrash), project.json \(FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path))")
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent("sources").path)) ?? []).sorted()
            for f in files where !f.hasPrefix(".") { write(stampLine(url.appendingPathComponent("sources").appendingPathComponent(f))) }
            if inTrash { try? FileManager.default.removeItem(at: url) }
        case "package":
            // package: whether each package `untitled` reported is still there.
            for p in packages { write("package \((p as NSString).lastPathComponent): \(FileManager.default.fileExists(atPath: p) ? "exists" : "gone")") }
        case "stamp":
            // stamp <file>...: size, modification date and a checksum, to tell a touched file.
            for p in args { write(stampLine(URL(fileURLWithPath: p))) }
        case "removefile":
            // removefile <path>...: the file is gone from disk, as if deleted in the Finder.
            for p in args { try? FileManager.default.removeItem(atPath: p) }
            write("removed \(args.map { ($0 as NSString).lastPathComponent })")
        case "quit":
            flushLog()
            NSApp.terminate(nil)
        default:
            break
        }
    }

    private func latency() {
        let r = RecordController.shared
        func text(_ l: DeviceLatency?) -> String {
            guard let l else { return "none" }
            return String(format: "device %d safety %d stream %d buffer %d frames at %.0f Hz = %.2f ms + buffer %.2f ms",
                          l.deviceFrames, l.safetyFrames, l.streamFrames, l.bufferFrames, l.sampleRate,
                          l.hardwareSeconds * 1000, l.bufferSeconds * 1000)
        }
        write("latency input \(r.device?.name ?? "none"): \(text(r.inputLatency))")
        write("latency output: \(text(r.outputLatency))")
        write(String(format: "latency monitoring round trip %.2f ms, monitoring %@", r.monitoringLatencyMs ?? -1,
                     AppSettings.shared.inputMonitoring.rawValue))
        let out = r.engine.throughDevice.map { id in AudioDevices.name(id) ?? "\(id)" } ?? "none"
        if let e = r.inputError { write("input error: \(e)") }
        write("through: \(r.engine.throughFrames) frames played on \(out), default output \(AudioDevices.defaultOutputDevice.flatMap { AudioDevices.name($0) } ?? "none"), different devices \(r.monitorDevicesDiffer)")
        if let o = r.lastOverdub {
            write(String(format: "last overdub: render frame %lld at host %.6f, captured %.6f (stamped %@), minus input %.3f ms, output %.3f ms",
                         o.render.position, o.render.hostSeconds, o.captured, o.stamped ? "yes" : "no",
                         o.inputLatency * 1000, o.outputLatency * 1000))
        }
    }

    private func clickFile(_ path: String, seconds: Double, interval: Double) -> String {
        let rate = 48000.0
        let frames = Int(seconds * rate)
        var samples = [Float](repeating: 0, count: frames)
        var t = 0.25
        while t < seconds {
            let i = Int(t * rate)
            for k in 0..<5 where i + k < frames { samples[i + k] = 0.8 }
            t += interval
        }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        guard let file = try? AVAudioFile(forWriting: url, settings: format.settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return "clicks failed" }
        buffer.frameLength = AVAudioFrameCount(frames)
        buffer.floatChannelData![0].update(from: samples, count: frames)
        do { try file.write(from: buffer) } catch { return "clicks failed: \(error.localizedDescription)" }
        return "clicks \(path): \(seconds) s, every \(interval) s"
    }

    /// For every click on `clickTrack` inside the recorded region, the first sample of the recording that rises
    /// above half the window's peak, between 50 ms before and 200 ms after the click. Offsets in ms, + is late.
    private func loopback(_ c: MainWindowController, clickTrack: Int, recordedTrack: Int) {
        let e = c.editor, tracks = e.project.tracks
        guard tracks.indices.contains(clickTrack - 1), tracks.indices.contains(recordedTrack - 1) else { return }
        let rate = e.sessionRate, length = Int(e.documentLength)
        let list = c.tapeDocument.editList()
        func render(_ t: Int) -> [Float] {
            let out = SampleBuffer(channelCount: list.channelCount, capacity: max(length, 1))
            EditListRenderer().render(list.stem(tracks[t - 1].id), start: 0, frames: length, into: out)
            return out.toArrays(count: length)[0]
        }
        let clicks = render(clickTrack), recorded = render(recordedTrack)
        let span = e.project.regions(onTrack: tracks[recordedTrack - 1].id).map(\.timelineRange)
        var onsets: [Int] = []
        var i = 0
        while i < length {
            if abs(clicks[i]) > 0.3 { onsets.append(i); i += Int(0.05 * rate) } else { i += 1 }
        }
        var offsets: [Double] = []
        for o in onsets where span.contains(where: { $0.start <= Int64(o) - Int64(0.05 * rate) && Int64(o) + Int64(0.2 * rate) < $0.end }) {
            let lo = o - Int(0.05 * rate), hi = o + Int(0.2 * rate)
            let peak = recorded[lo..<hi].map(abs).max() ?? 0
            guard peak > 0.01, let hit = (lo..<hi).first(where: { abs(recorded[$0]) >= peak * 0.5 }) else { continue }
            offsets.append(Double(hit - o) / rate * 1000)
        }
        let sorted = offsets.sorted()
        let median = sorted.isEmpty ? .nan : sorted[sorted.count / 2]
        write(String(format: "loopback: %d clicks, %d found, offsets ms %@, median %.3f ms", onsets.count, offsets.count,
                     offsets.map { String(format: "%.3f", $0) }.joined(separator: " "), median))
        latency()
    }

    private func setting(_ args: [String]) {
        guard args.count == 2 else { return }
        let s = AppSettings.shared
        switch args[0] {
        case "snap": s.snapToZeroCrossing = args[1] == "on"
        case "clicksingle": s.clickLocatesSingle = args[1] == "on"
        case "clickmulti": s.clickLocatesMulti = args[1] == "on"
        case "clickcompare": s.clickLocatesCompare = args[1] == "on"
        case "crossfade":
            if let ms = Double(args[1]) { s.crossfadeMs = ms } else { s.crossfadeCuts = args[1] == "on" }
        case "target": s.loudnessTarget = Double(args[1]) ?? 0
        case "transitionpreroll": s.transitionPreRoll = Double(args[1]) ?? 10
        case "preroll": RecordController.shared.setPreRoll(Double(args[1]) ?? 10)
        case "container": RecordController.shared.setContainer(AudioContainer(rawValue: args[1]) ?? .wav)
        case "depth": s.recordSampleFormat = SampleFormat(rawValue: args[1]) ?? .int24
        case "device":
            let r = RecordController.shared
            r.select(device: r.devices.first { $0.name.contains(args[1]) })
        case "monitoring": RecordController.shared.setMonitoring(InputMonitoring(rawValue: args[1]) ?? .off)
        case "monitorvolume": RecordController.shared.engine.monitorVolume = Float(args[1]) ?? 1
        default: write("unknown setting \(args[0])")
        }
    }

    /// `x` is points in the track view, or `f<frame>` for a timeline frame.
    private func frame(_ token: String, _ editor: EditorController) -> Int64 {
        Int64(token.hasPrefix("f") ? Double(token.dropFirst()) ?? 0 : editor.frame(forX: Double(token) ?? 0))
    }

    /// `f<frame>` may carry an offset in points, for example `f216000+5`.
    private func x(_ token: String, _ editor: EditorController) -> CGFloat {
        guard token.hasPrefix("f") else { return CGFloat(Double(token) ?? 0) }
        var body = token.dropFirst()
        var offset = 0.0
        if let i = body.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) {
            offset = Double(body[i...]) ?? 0
            body = body[..<i]
        }
        return CGFloat(editor.x(forFrame: Double(body) ?? 0) + offset)
    }

    /// `y` is points from the top of the track view, or a name: top (fade handle row), strip (region name),
    /// wave (middle of the waveform), minimap. Names refer to the selected track's lane, or to track N with `:N`
    /// (1 based), for example `wave:3`. A name may carry an offset in points, for example `wave-40`.
    private func y(_ token: String, _ editor: EditorController) -> CGFloat {
        var name = token
        var offset: CGFloat = 0
        var trackNumber: Int?
        if let colon = name.firstIndex(of: ":") {
            let rest = name[name.index(after: colon)...]
            let digits = rest.prefix { $0.isNumber }
            trackNumber = Int(digits)
            name = String(name[..<colon]) + rest.dropFirst(digits.count)
        }
        if let i = name.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) {
            offset = CGFloat(Double(name[i...]) ?? 0)
            name = String(name[..<i])
        }
        let tracks = editor.project.tracks
        let id = trackNumber.map { tracks[min(max($0 - 1, 0), tracks.count - 1)].id } ?? editor.selectedTrackID
        let lane = editor.lane(for: id) ?? editor.lanes()[0]
        let top = CGFloat(lane.bodyTop), bottom = CGFloat(lane.bodyBottom)
        switch name {
        case "top": return CGFloat(lane.waveTop) + offset
        case "strip": return top + CGFloat(lane.strip) / 2 + offset
        case "wave": return (CGFloat(lane.waveTop) + bottom) / 2 + offset
        case "below": return bottom + 4 + offset
        case "minimap": return TimelineLayout.minimapHeight / 2 + offset
        default: return CGFloat(Double(token) ?? 0)
        }
    }

    private func modifiers(_ token: String) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for part in token.lowercased().split(separator: "+") {
            switch part {
            case "cmd": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "opt", "alt": flags.insert(.option)
            case "ctrl": flags.insert(.control)
            default: break
            }
        }
        return flags
    }

    // MARK: Keys and menus

    private static let named: [String: String] = [
        "space": " ", "delete": "\u{8}", "fwddelete": String(Character(UnicodeScalar(UInt16(NSDeleteFunctionKey))!)),
        "home": String(Character(UnicodeScalar(UInt16(NSHomeFunctionKey))!)),
        "end": String(Character(UnicodeScalar(UInt16(NSEndFunctionKey))!)),
        "comma": ",", "period": ".", "esc": "\u{1b}", "return": "\r", "tab": "\t",
        "up": String(Character(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!)),
        "down": String(Character(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)),
        "left": String(Character(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!)),
        "right": String(Character(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)),
    ]

    private func key(_ spec: String, controller: MainWindowController) {
        let parts = spec.lowercased().split(separator: "+").map(String.init)
        guard let last = parts.last else { return }
        let char = Self.named[last] ?? last
        let mods = modifiers(parts.dropLast().joined(separator: "+"))
        let match: (NSMenuItem) -> Bool = { item in
            item.keyEquivalent.lowercased() == char
                && item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control, .function]) == mods
        }
        guard let item = findItem(NSApp.mainMenu, match) else {
            write("no menu item for key \(spec)")
            return
        }
        perform(item, controller: controller)
    }

    /// sets log [label] | naming <a>|<b> | naming ok|cancel | show <name> (through the header pop-up) | select <rows> |
    /// scroll <y> | rows: several sequences, what the menu, pop-up and window title show, and each one's place.
    private func sets(_ args: [String], controller c: MainWindowController) {
        let d = c.tapeDocument, e = c.editor, view = c.timeline.sequenceView
        let rest = args.dropFirst().joined(separator: " ")
        switch args.first {
        case "naming":
            guard let naming = c.naming else { return write("sets naming: no sheet") }
            if rest == "ok" || rest == "cancel" {
                c.namingDone?(rest == "ok")
                return write("sets naming \(rest): sheet open \(c.window?.attachedSheet != nil)")
            }
            if !rest.isEmpty { naming.names = rest.components(separatedBy: "|") }
            write("sets naming '\(naming.message)': " + zip(naming.labels, naming.names).map { "\($0) '\($1)'" }.joined(separator: ", ")
                  + ", \(naming.confirmTitle) \(naming.canConfirm ? "on" : "off")")
        case "show":
            view.refresh()
            guard let i = view.sequencePopup.menu?.items.firstIndex(where: { $0.title == rest }) else { return write("sets: no sequence '\(rest)'") }
            view.sequencePopup.menu?.performActionForItem(at: i)
            write("sets show '\(rest)': shown '\(d.project.activeSequenceName)'")
        case "select":
            let entries = e.sequence.entries
            e.sequenceSelection = Set(args.dropFirst().compactMap { Int($0) }.compactMap { $0 >= 1 && $0 <= entries.count ? entries[$0 - 1].id : nil })
            write("sets select \(rest)")
        case "winsize" where args.count >= 3:
            c.window?.setContentSize(NSSize(width: Double(args[1]) ?? 1400, height: Double(args[2]) ?? 860))
            c.window?.contentView?.layoutSubtreeIfNeeded()
            view.refresh()
            write("sets winsize \(rest): list visible \(Int(view.list.visibleRect.height)) of \(Int(view.list.frame.height))")
        case "winsize" where args.count >= 3:
            c.window?.setContentSize(NSSize(width: Double(args[1]) ?? 1400, height: Double(args[2]) ?? 860))
            c.window?.contentView?.layoutSubtreeIfNeeded()
            view.refresh()
            write("sets winsize \(rest): list visible \(Int(view.list.visibleRect.height)) of \(Int(view.list.frame.height))")
        case "scroll":
            e.sequenceScroll?.set(Double(rest) ?? 0)
            write(String(format: "sets scroll: %.0f (list %.0f, visible %.0f)", e.sequenceScroll?.get() ?? -1, view.list.frame.height,
                         view.list.visibleRect.height))
        case "rows":
            write("sets rows '\(d.project.activeSequenceName)': " + e.sequence.entries.enumerated().map { "\($0 + 1) \($1.title)\($1.premaster == nil ? "" : " +pre")" }.joined(separator: ", ")
                  + (e.sequence.engineerNote.isEmpty ? "" : "; note '\(e.sequence.engineerNote)'"))
        default:
            let p = d.project
            view.refresh()
            c.timeline.layoutSubtreeIfNeeded()
            let menu = NSApp.mainMenu?.items.first { $0.title == "Sequence" }?.submenu
            if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
            let listed = menu?.items.prefix { $0.title != "Next Transition" }.map { item -> String in
                item.isSeparatorItem ? "—" : (item.state == .on ? "✓" : "") + item.title + (c.validateMenuItem(item) ? "" : " (off)")
            } ?? []
            let popup = view.sequencePopup.isHidden ? "hidden"
                : (view.sequencePopup.menu?.items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓" : "") + $0.title } ?? []).joined(separator: ", ")
            let selected = e.sequence.entries.enumerated().filter { e.sequenceSelection.contains($0.element.id) }.map { "\($0.offset + 1)" }
            write("sets \(rest): \(p.sequences.count) sequence(s) \(p.sequences.map { "'\($0.name)'" }.joined(separator: " ")), shown '\(p.activeSequenceName)', "
                  + "\(e.sequence.entries.count) rows; window '\(c.window?.title ?? "")'; menu [\(listed.joined(separator: ", "))]; popup [\(popup)]; "
                  + String(format: "playhead %.2f s, ", Double(e.playhead) / max(e.sequenceTimeline.rate, 1))
                  + "selected [\(selected.joined(separator: " "))], scroll \(Int(e.sequenceScroll?.get() ?? -1)), playing \(e.isPlaying); "
                  + "undo '\(d.undoManager.undoActionName)' redo '\(d.undoManager.redoActionName)'")
        }
    }

    private func menu(title: String, controller: MainWindowController) {
        guard let item = findItem(NSApp.mainMenu, { $0.title == title }) else {
            write("no menu item \(title)")
            return
        }
        perform(item, controller: controller)
    }

    private func findItem(_ menu: NSMenu?, _ match: (NSMenuItem) -> Bool) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.action != nil, match(item) { return item }
            if let found = findItem(item.submenu, match) { return found }
        }
        return nil
    }

    private func perform(_ item: NSMenuItem, controller: MainWindowController) {
        guard let action = item.action else { return }
        if controller.responds(to: action) {
            guard controller.validateMenuItem(item) else {
                write("disabled: \(item.title)")
                return
            }
            controller.perform(action, with: item)
            write("performed \(item.title)")
        } else if action == Selector(("undo:")) {
            controller.tapeDocument.undoManager.undo()
            write("performed Undo")
        } else if action == Selector(("redo:")) {
            controller.tapeDocument.undoManager.redo()
            write("performed Redo")
        } else if NSApp.sendAction(action, to: nil, from: item) {
            write("sent \(item.title)")
        } else if let window = controller.window, window.responds(to: action) {
            // A self-test Tape is often not the active app, so it has no key window to send the action to.
            window.perform(action, with: item)
            write("sent \(item.title) to the window")
        } else {
            write("not handled: \(item.title)")
        }
    }

    private func param(_ args: [String], session: ProcessSession?) {
        guard let session, args.count == 2, let v = Double(args[1]) else {
            write("param needs an open process sheet, a name and a value")
            return
        }
        let paths: [String: WritableKeyPath<ProcessParameters, Double>] = [
            "lufs": \.lufsTarget, "ceiling": \.truePeakCeiling, "peak": \.peakTarget, "gain": \.gainDB,
            "threshold": \.compThreshold, "pregain": \.limPreGain, "silence": \.silenceThreshold, "hold": \.silenceHoldMs,
            "rate": \.resampleRate,
        ]
        if args[0] == "mode" {
            session.parameters.loudnessMode = args[1] != "0"
        } else if let path = paths[args[0]] {
            session.parameters[keyPath: path] = v
        } else {
            write("unknown param \(args[0])")
            return
        }
        write("param \(args[0]) = \(args[1])")
    }

    /// `export preset <id|none>`, `export scope <kind>`, `export format <container> <int16|int24|float32> <rate> <layout>`,
    /// `export pattern <text>`, `export dither on|off`, `export state`.
    private func exportSetting(_ args: [String], session: ExportSession?) {
        guard let session, let what = args.first else {
            write("export needs an open export sheet")
            return
        }
        switch what {
        case "preset":
            session.applyPreset(args.count > 1 ? ExportPreset.preset(for: args[1]) : nil)
        case "scope":
            if let kind = ExportScopeKind(rawValue: args.count > 1 ? args[1] : ""), session.availableScopes.contains(kind) {
                session.scope = kind
            } else {
                write("scope not available: \(args.dropFirst().joined()) (have \(session.availableScopes.map(\.rawValue)))")
            }
        case "format" where args.count == 5:
            session.settings = ExportSettings(container: AudioContainer(rawValue: args[1]) ?? .wav,
                                              sampleFormat: SampleFormat(rawValue: args[2]) ?? .int24,
                                              sampleRate: Double(args[3]) ?? 48000, layout: ChannelLayout(rawValue: args[4]) ?? .session)
        case "pattern":
            let pattern = args.dropFirst().joined(separator: " ")
            if session.scope == .stems { session.stemPattern = pattern } else { session.pattern = pattern }
        case "start":
            session.startIndex = Int(args.count > 1 ? args[1] : "") ?? 1
        case "dither":
            session.settings.dither = args.count > 1 && args[1] == "on"
        case "state":
            break
        default:
            write("unknown export setting \(what)")
            return
        }
        let s = session.settings
        write("export: preset \(session.preset?.id ?? "none") locked \(session.isLocked) scope \(session.scope.rawValue) "
              + "\(s.container.rawValue) \(s.sampleFormat.rawValue) \(Int(s.sampleRate)) \(s.layout.rawValue) dither \(s.dither) "
              + "pattern '\(session.pattern)' start \(session.startIndex) summary '\(session.summary)' problem '\(session.problem ?? "")'"
              + (session.start.map { " from the close question, folder \($0.directory?.path ?? "panel default")" } ?? ""))
    }

    /// `context <x> <y> [item title]`: opens the timeline context menu there and performs the item.
    private func context(_ args: [String], controller c: MainWindowController) {
        guard args.count >= 2, let window = c.window else { return }
        let view = c.timeline.metalView
        let p = NSPoint(x: x(args[0], c.editor), y: y(args[1], c.editor))
        guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(p, to: nil), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let menu = view.menu(for: e) else {
            write("no context menu")
            return
        }
        write("context menu: \(menu.items.map(\.title))")
        let title = args.dropFirst(2).joined(separator: " ")
        if !title.isEmpty, let item = menu.items.first(where: { $0.title == title }) { perform(item, controller: c) }
    }

    private func fileInfo(_ path: String) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            write("fileinfo \(path): cannot open")
            return
        }
        let d = file.fileFormat.streamDescription.pointee
        let codec = d.mFormatID == kAudioFormatLinearPCM ? ((d.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "float" : "int")
            : d.mFormatID == kAudioFormatFLAC ? "flac" : d.mFormatID == kAudioFormatAppleLossless ? "alac"
            : d.mFormatID == kAudioFormatMPEG4AAC ? "aac" : "other"
        let alacBits: [UInt32: UInt32] = [1: 16, 2: 20, 3: 24, 4: 32]
        let bits = d.mBitsPerChannel > 0 ? d.mBitsPerChannel : d.mFormatID == kAudioFormatAppleLossless ? alacBits[d.mFormatFlags] ?? 0 : 0
        write("fileinfo \((path as NSString).lastPathComponent): \(codec) \(bits) bit \(Int(d.mSampleRate)) Hz \(d.mChannelsPerFrame) ch \(file.length) frames")
    }

    /// `compare <file> [region]`: the file against the edit list render (whole document, or the selected region alone).
    private func compare(_ args: [String], controller c: MainWindowController) {
        guard let path = args.first, let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            write("compare: cannot open \(args.first ?? "")")
            return
        }
        var list = c.tapeDocument.editList()
        var span = SampleRange(start: 0, end: list.length)
        if args.count > 1, args[1] == "region", let r = c.editor.selectedRegions.first {
            list = list.with(regions: [r])
            span = r.timelineRange
        }
        if args.count > 2, args[1] == "stem", let n = Int(args[2]), n >= 1, n <= c.editor.project.tracks.count {
            list = list.stem(c.editor.project.tracks[n - 1].id)
            span = SampleRange(start: 0, end: c.tapeDocument.editList().length)
        }
        let n = Int(span.length)
        let out = SampleBuffer(channelCount: list.channelCount, capacity: max(n, 1))
        EditListRenderer().render(list, start: span.start, frames: n, into: out)
        let expected = out.toArrays(count: n)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(file.length, 1)))!
        try? file.readFully(into: buffer, frameCount: AVAudioFrameCount(file.length))
        var maxDiff: Float = 0
        for ch in 0..<min(Int(buffer.format.channelCount), expected.count) {
            for i in 0..<min(Int(buffer.frameLength), n) { maxDiff = max(maxDiff, abs(buffer.floatChannelData![ch][i] - expected[ch][i])) }
        }
        write("compare \((path as NSString).lastPathComponent): \(buffer.frameLength) frames vs \(n) rendered, max difference \(maxDiff)")
    }

    /// Renders the range, else the selected regions' span, else the whole document, and logs loudness and peaks.
    private func measure(_ c: MainWindowController, label: String) {
        let e = c.editor
        let selected = e.selectedRegions.map(\.timelineRange)
        let span = e.range
            ?? (selected.isEmpty ? nil : SampleRange(start: selected.map(\.start).min()!, end: selected.map(\.end).max()!))
            ?? SampleRange(start: 0, end: e.documentLength)
        guard !span.isEmpty else { return }
        // "measure playback ...": the list playback hears (Only applied); "measure engine [trackN] ...": the list the
        // engine plays now (a preview's), optionally one track's stem; else the document's as export renders it.
        var list = label.hasPrefix("playback") ? e.playbackList()
            : label.hasPrefix("engine") ? e.playback.currentEditList : c.tapeDocument.editList()
        let words = label.split(separator: " ")
        if words.count > 1, words[1].hasPrefix("track"), let n = Int(words[1].dropFirst(5)), e.project.tracks.indices.contains(n - 1) {
            list = list.stem(e.project.tracks[n - 1].id)
        }
        let out = SampleBuffer(channelCount: list.channelCount, capacity: Int(span.length))
        EditListRenderer().render(list, start: span.start, frames: Int(span.length), into: out)
        let buffer = AudioBuffer(channels: out.toArrays(count: Int(span.length)), sampleRate: e.sessionRate)
        let mean = buffer.channels[0].reduce(0, +) / Float(max(1, buffer.frameCount))
        write(String(format: "measure %@: %.3f LUFS, peak %.3f dBFS, true peak %.3f dBTP, mean %.5f over %lld frames", label,
                     Loudness.integrated(buffer), 20 * log10(Double(buffer.peak())), Loudness.truePeakDB(buffer), mean, span.length))
    }

    /// Presses Return or Escape in the attached sheet, or reports that none is open.
    private func sheet(_ key: String, controller: MainWindowController) {
        guard let sheet = controller.window?.attachedSheet else {
            write("no sheet")
            return
        }
        if key != "escape", key != "return" {
            guard let button = controller.openAlert?.buttons.first(where: { $0.title == key }) else {
                write("sheet: no button '\(key)'")
                return
            }
            button.performClick(nil)
            write("sheet clicked '\(key)', sheet open \(controller.window?.attachedSheet != nil)")
            return
        }
        let chars = key == "escape" ? "\u{1b}" : "\r"
        let code: UInt16 = key == "escape" ? 53 : 36
        let buttons = controller.openAlert?.buttons
        let alertButton = key == "escape" ? buttons?.first { $0.title == "Cancel" } ?? buttons?.last : buttons?.first
        if let button = alertButton ?? findButton(sheet.contentView, keyEquivalent: chars) {
            button.performClick(nil)
            write("sheet \(key) clicked '\(button.title)', sheet open \(controller.window?.attachedSheet != nil)")
            return
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: sheet.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                sheet.sendEvent(e)
            }
        }
        write("sheet \(key) sent, sheet open \(controller.window?.attachedSheet != nil)")
    }

    /// AppKit buttons (NSAlert) take a click; SwiftUI sheets get key events instead.
    private func findButton(_ view: NSView?, keyEquivalent: String) -> NSButton? {
        guard let view else { return nil }
        if let b = view as? NSButton, b.keyEquivalent == keyEquivalent { return b }
        for sub in view.subviews {
            if let b = findButton(sub, keyEquivalent: keyEquivalent) { return b }
        }
        return nil
    }

    // MARK: Mouse

    private func mouse(_ args: [String], controller: MainWindowController) {
        guard args.count >= 3, let window = controller.window else { return }
        let view = controller.timeline.metalView
        let p = NSPoint(x: x(args[1], controller.editor), y: y(args[2], controller.editor))
        let mods = args.count > 3 ? modifiers(args[3]) : []
        let clicks = args.count > 4 ? Int(args[4]) ?? 1 : 1
        let location = view.convert(p, to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        switch args[0] {
        case "down": view.mouseDown(with: event(.leftMouseDown))
        case "drag": view.mouseDragged(with: event(.leftMouseDragged))
        case "up": view.mouseUp(with: event(.leftMouseUp))
        case "move": view.mouseMoved(with: event(.mouseMoved))
        case "click":
            view.mouseDown(with: event(.leftMouseDown))
            view.mouseUp(with: event(.leftMouseUp))
        case "right": view.rightMouseDown(with: event(.rightMouseDown))
        case "menu":
            // mouse menu <x> <y>: the context menu a right click there opens, each item and whether it is on.
            let items = view.menu(for: event(.rightMouseDown))?.items ?? []
            write("context menu: " + (items.isEmpty ? "none" : items.map { "[\($0.title)\(controller.validateMenuItem($0) ? "" : ", off")]" }
                .joined(separator: " ")))
        default: write("unknown mouse \(args[0])")
        }
    }

    /// `versions drop <a|b|c|d|none> <file>...`: a Finder drop on that square (none: between the squares).
    /// `versions click <a|b|c|d> [opt]`, `versions scrub <0...1>`: the mouse on a square or on the bar.
    /// `versions wave <a|b|c|d> <0...1>`: a click in that square's waveform at that fraction of the length.
    /// `versions log <label>`: which version is heard, by the editor, the engine and the playback list.
    private func versions(_ args: [String], controller c: MainWindowController) {
        let view = c.timeline.compareView
        let e = c.editor
        c.timeline.layoutSubtreeIfNeeded()
        func slot(_ token: String) -> Int? { EditorController.compareLetters.firstIndex(of: token.uppercased()) }
        func mouse(at p: NSPoint, mods: NSEvent.ModifierFlags = []) {
            guard let window = c.window else { return }
            let location = view.convert(p, to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: location, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            view.mouseDown(with: event(.leftMouseDown))
            view.mouseUp(with: event(.leftMouseUp))
        }
        switch args.first {
        case "drop" where args.count >= 3:
            let urls = args.dropFirst(2).map { URL(fileURLWithPath: $0) }
            write("versions drop accepted \(view.onDrop(urls, slot(args[1])))")
        case "click" where args.count >= 2:
            guard let n = slot(args[1]) else { return write("versions: no square \(args[1])") }
            let square = view.squareRects()[n]
            let opt = args.count > 2 && args[2] == "opt"
            mouse(at: NSPoint(x: opt ? square.midX : square.minX + 20, y: opt ? square.maxY - 30 : square.minY + 20),
                  mods: opt ? [.option] : [])
        case "wave" where args.count >= 3:
            guard let n = slot(args[1]) else { return write("versions: no square \(args[1])") }
            let wave = view.waveRect(in: view.squareRects()[n])
            mouse(at: NSPoint(x: wave.minX + wave.width * CGFloat(Double(args[2]) ?? 0), y: wave.midY))
        case "mute":
            e.playback.outputVolume = 0
            write("versions output muted; meters still read what is played")
        case "scrub" where args.count >= 2:
            let bar = view.scrubRect.insetBy(dx: 12, dy: 0)
            mouse(at: NSPoint(x: bar.minX + bar.width * CGFloat(Double(args[1]) ?? 0), y: view.scrubRect.midY))
        case "log":
            let list = e.playbackList()
            let names = e.compareTracks.enumerated().map { i, t in
                "\(EditorController.compareLetters[i])=\(t.name)(\(e.project.regions(onTrack: t.id).count))"
            }
            let heard = e.compareSlot.map { EditorController.compareLetters[$0] } ?? "none"
            write("versions \(args.dropFirst().joined(separator: " ")): mode \(e.viewMode) heard \(heard) engine lane \(e.playback.compareLane) "
                  + "list lanes \(e.playback.currentEditList.compareTracks.count)/\(list.compareTracks.count) tracks \(e.project.tracks.count) "
                  + "\(names.joined(separator: " ")) playing \(e.isPlaying) playhead \(e.playhead) length \(e.documentLength) "
                  + "compareView \(view.isHidden ? "hidden" : "shown") metal \(c.timeline.metalView.isHidden ? "hidden" : "shown") "
                  + "undo '\(c.tapeDocument.undoManager.undoActionName)'")
        default:
            write("versions: bad arguments \(args)")
        }
    }

    /// `sequence drop <row|end> <file>...`: a Finder drop before that row (1-based, counting side breaks).
    /// `sequence click <row> [cmd|shift]`, `sequence drag <row> <before row|end>`: the mouse on a row's title.
    /// `sequence wave <row> <0...1>`: a click in that row's waveform. `sequence waitloaded`, `sequence mute`.
    /// `sequence log <label>`: order, selection, timeline and what plays.
    private func sequence(_ args: [String], controller c: MainWindowController) async throws {
        let view = c.timeline.sequenceView, list = view.list
        let e = c.editor
        c.timeline.layoutSubtreeIfNeeded()
        view.refresh()
        func rowIndex(_ token: String) -> Int? { token == "end" ? e.sequence.items.count : Int(token).map { $0 - 1 } }
        func listRow(_ n: Int) -> SequenceListView.Row? { list.row(item: n) }
        func title(_ n: Int) -> NSPoint? {
            guard let r = listRow(n)?.rect else { return nil }
            return NSPoint(x: SequenceColumns(width: list.bounds.width, titleWidth: list.editor.sequenceTitleWidth).title.lowerBound + 10, y: r.minY + 14)
        }
        func mouse(_ type: NSEvent.EventType, at p: NSPoint, mods: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            guard let window = c.window else { return }
            let event = NSEvent.mouseEvent(with: type, location: list.convert(p, to: nil), modifierFlags: mods,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
            switch type {
            case .leftMouseDown: list.mouseDown(with: event)
            case .leftMouseDragged: list.mouseDragged(with: event)
            default: list.mouseUp(with: event)
            }
        }
        switch args.first {
        case "drop" where args.count >= 3:
            let urls = args.dropFirst(2).map { URL(fileURLWithPath: $0) }
            write("sequence drop accepted \(view.onDrop(urls, rowIndex(args[1])))")
        case "waitloaded":
            for _ in 0..<600 {
                let d = c.tapeDocument
                let versions = Set(d.sequence.entries.map(\.file.versionID))
                if d.sequenceLoading.isEmpty, versions.allSatisfy({ d.sequenceSources[$0] != nil || d.sequenceFailures[$0] != nil }) { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            view.refresh()
        case "click" where args.count >= 2:
            guard let n = rowIndex(args[1]), let p = title(n) else { return write("sequence: no row \(args[1])") }
            let mods: NSEvent.ModifierFlags = args.count > 2 ? (args[2] == "cmd" ? .command : .shift) : []
            mouse(.leftMouseDown, at: p, mods: mods)
            mouse(.leftMouseUp, at: p, mods: mods)
        case "drag" where args.count >= 3:
            guard let n = rowIndex(args[1]), let from = title(n), let to = rowIndex(args[2]) else {
                return write("sequence: bad drag \(args)")
            }
            let y = listRow(to).map { $0.rect.minY + 2 } ?? (list.rows.last?.rect.maxY ?? 0) + 4
            mouse(.leftMouseDown, at: from)
            mouse(.leftMouseDragged, at: NSPoint(x: from.x, y: from.y + (y > from.y ? 8 : -8)))
            mouse(.leftMouseDragged, at: NSPoint(x: from.x, y: y))
            mouse(.leftMouseUp, at: NSPoint(x: from.x, y: y))
        case "wave" where args.count >= 3:
            guard let n = rowIndex(args[1]), let row = listRow(n) else { return write("sequence: no row \(args[1])") }
            let wave = list.waveRect(in: row.rect)
            let p = NSPoint(x: wave.minX + wave.width * CGFloat(Double(args[2]) ?? 0), y: wave.midY)
            mouse(.leftMouseDown, at: p)
            mouse(.leftMouseUp, at: p)
        case "mute":
            e.playback.outputVolume = 0
            write("sequence output muted")
        case "log":
            let seq = e.sequence, t = e.sequenceTimeline
            let numbers = seq.numbers(bySide: true)
            let order = seq.items.map { item in item.entry.map { "\(numbers[$0.id] ?? "?"):\($0.title)" } ?? "|break|" }
            let selected = e.selectedSequenceRows.compactMap { id in seq.entry(id)?.title }
            let playing = e.playingSequenceEntry.flatMap { seq.entry($0)?.title } ?? "none"
            let slot = t.slotIndex(at: e.playhead).map { String($0 + 1) } ?? "gap"
            let d = c.tapeDocument
            write("sequence \(args.dropFirst().joined(separator: " ")): mode \(e.viewMode) rows \(seq.items.count) "
                  + "order [\(order.joined(separator: " "))] selected [\(selected.joined(separator: " "))] "
                  + String(format: "rate %.0f length %.3f s slots %d playhead %.3f s in slot %@ playing '%@' isPlaying %@ ",
                           t.rate, Double(t.length) / max(t.rate, 1), t.slots.count, Double(e.playhead) / max(t.rate, 1),
                           slot, playing, e.isPlaying ? "yes" : "no")
                  + "loaded \(d.sequenceSources.count) failed \(d.sequenceFailures.count) "
                  + "view \(view.isHidden ? "hidden" : "shown") metal \(c.timeline.metalView.isHidden ? "hidden" : "shown") "
                  + "undo '\(d.undoManager.undoActionName)'")
        case "frames":
            write("sequence frames: view \(view.frame) list \(list.frame) visible \(list.visibleRect) "
                  + "row width \(list.rows.first?.rect.width ?? -1) superview \(list.superview?.frame ?? .zero)")
        case "slots":
            let t = e.sequenceTimeline
            for s in t.slots {
                write(String(format: "slot %d at %.3f s length %.3f s gap after %.3f s source in %d of %d",
                             s.index + 1, Double(s.position) / t.rate, Double(s.length) / t.rate, Double(s.gapAfter) / t.rate,
                             s.sourceIn, s.sourceFrames))
            }
        default:
            try await sequenceSteps(args, controller: c, mouse: mouse, row: { rowIndex($0).flatMap(listRow) })
        }
    }

    /// Steps 2 to 4 of the Sequence view.
    /// `sequence sides`: the list as shown, side headers and tracks with their numbers and export names.
    /// `sequence title <row> <text>`: double click the title and type; `sequence fieldkey tab|backtab|return|esc`.
    /// `sequence handle <row> trimStart|trimEnd|fadeIn|fadeOut|shapeIn|shapeOut <dx> [dy]`: drag a handle.
    /// `sequence gapdrag <row> <dy>`, `sequence gaptype <row> <text>`: change a gap by dragging or typing.
    /// `sequence entry <row>`: a track's trims, fades, gap, note, file state and measurement.
    /// `sequence measured`: waits for every measurement, then the numbers and checks per track.
    /// `sequence premaster <folder> [tracks] [sides] [plain] [silence]`: Export Pre-master into the folder.
    /// `sequence reopen`: save, close and open the document again. `sequence replace <row> <file>`.
    private func sequenceSteps(_ args: [String], controller c: MainWindowController,
                               mouse: (NSEvent.EventType, NSPoint, NSEvent.ModifierFlags, Int) -> Void,
                               row: (String) -> SequenceListView.Row?) async throws {
        let list = c.timeline.sequenceView.list
        let e = c.editor, d = c.tapeDocument
        switch args.first {
        case "sides":
            let seq = e.sequence, t = e.sequenceTimeline
            let target = SequenceView.clock(Int64(seq.sideTarget.seconds * t.rate), rate: t.rate)
            for r in list.rows {
                switch r.kind {
                case let .side(summary):
                    guard let s = summary else { write("  (side break without tracks)"); continue }
                    let over = Double(s.length) / t.rate > seq.sideTarget.seconds
                    write("  Side \(s.letter) \(SequenceView.clock(s.length, rate: t.rate)) of \(target)\(over ? " OVER, orange" : "") "
                          + String(format: "(%.3f s, %d tracks)", Double(s.length) / t.rate, s.entryIDs.count))
                case let .track(entry):
                    write("    \(r.number) \(entry.title)  ->  \(list.exportName(for: entry.id) ?? "?")")
                }
            }
        case "title" where args.count >= 2:
            // title <row> [words…]: double click the title and type; without words the field is cleared.
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            let p = NSPoint(x: list.titleRect(in: r.rect).minX + 12, y: list.titleRect(in: r.rect).midY)
            mouse(.leftMouseDown, p, [], 1)
            mouse(.leftMouseUp, p, [], 1)
            mouse(.leftMouseDown, p, [], 2)
            mouse(.leftMouseUp, p, [], 2)
            guard list.editing == .title(id) else { return write("sequence: title field did not open") }
            if args.count == 2 {
                list.field.stringValue = ""
                list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: list.field))
            }
            for (i, word) in args.dropFirst(2).enumerated() {
                list.field.stringValue = (i == 0 ? "" : list.field.stringValue + " ") + word
                list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: list.field))
            }
            write("sequence typing '\(list.field.stringValue)': export name now \(list.exportName(for: id) ?? "?")")
        case "fieldkey" where args.count >= 2:
            let selectors: [String: Selector] = ["tab": #selector(NSResponder.insertTab(_:)), "backtab": #selector(NSResponder.insertBacktab(_:)),
                                                 "return": #selector(NSResponder.insertNewline(_:)), "esc": #selector(NSResponder.cancelOperation(_:))]
            guard let sel = selectors[args[1]] else { return write("sequence: bad key \(args[1])") }
            _ = list.control(list.field, textView: NSTextView(), doCommandBy: sel)
            write("sequence field \(args[1]): editing \(String(describing: list.editing))")
        case "handle" where args.count >= 4:
            guard let r = row(args[1]) else { return write("sequence: no row \(args[1])") }
            let names: [String: SequenceListView.Handle] = ["trimStart": .trimStart, "trimEnd": .trimEnd, "fadeIn": .fade(.fadeIn),
                                                            "fadeOut": .fade(.fadeOut), "shapeIn": .shape(.fadeIn), "shapeOut": .shape(.fadeOut)]
            guard let h = names[args[2]], let p = list.handlePoints(r)[h] else { return write("sequence: no handle \(args[2])") }
            let dx = CGFloat(Double(args[3]) ?? 0), dy = CGFloat(Double(args.count > 4 ? args[4] : "0") ?? 0)
            let mods: NSEvent.ModifierFlags = args[2].hasPrefix("shape") ? .option : []
            mouse(.leftMouseDown, p, mods, 1)
            mouse(.leftMouseDragged, NSPoint(x: p.x + dx / 2, y: p.y + dy / 2), mods, 1)
            mouse(.leftMouseDragged, NSPoint(x: p.x + dx, y: p.y + dy), mods, 1)
            mouse(.leftMouseUp, NSPoint(x: p.x + dx, y: p.y + dy), mods, 1)
            write("sequence dragged \(args[2]) of row \(args[1]) by \(dx), \(dy); undo '\(d.undoManager.undoActionName)'")
        case "gapdrag" where args.count >= 3:
            guard let r = row(args[1]) else { return write("sequence: no row \(args[1])") }
            let g = list.gapRect(in: r.rect)
            let p = NSPoint(x: g.maxX - 20, y: g.midY), dy = CGFloat(Double(args[2]) ?? 0)
            mouse(.leftMouseDown, p, [], 1)
            mouse(.leftMouseDragged, NSPoint(x: p.x, y: p.y + dy / 2), [], 1)
            mouse(.leftMouseDragged, NSPoint(x: p.x, y: p.y + dy), [], 1)
            mouse(.leftMouseUp, NSPoint(x: p.x, y: p.y + dy), [], 1)
        case "gaptype" where args.count >= 3:
            guard let r = row(args[1]) else { return write("sequence: no row \(args[1])") }
            let g = list.gapRect(in: r.rect)
            let p = NSPoint(x: g.maxX - 20, y: g.midY)
            mouse(.leftMouseDown, p, [], 2)
            mouse(.leftMouseUp, p, [], 2)
            guard case .gap = list.editing else { return write("sequence: gap field did not open") }
            list.field.stringValue = args[2]
            _ = list.control(list.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        case "entry" where args.count >= 2:
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no track \(args[1])") }
            let f = d.currentFile(entry)
            let state: String
            switch e.fileState(entry) {
            case .missing: state = "missing"
            case let .changed(now): state = "changed, now \(now.frameCount) frames"
            default: state = "ok"
            }
            write("sequence entry \(r.number) '\(entry.title)': trim \(entry.trimStart)...\(entry.trimEnd.map(String.init) ?? "end") of \(f.frameCount) "
                  + "fade in \(entry.fadeIn.length) \(entry.fadeIn.shape.displayName) blend \(String(format: "%.2f", entry.fadeIn.blend)) "
                  + "fade out \(entry.fadeOut.length) \(entry.fadeOut.shape.displayName) gap \(entry.gap) note '\(entry.note)' "
                  + "file \(f.fileName) \(state) endTrimPastEnd \(entry.endTrimPastEnd(of: f)) zoom \(e.sequenceZoom.map { $0.atEnd ? "end" : "start" } ?? "none")")
        case "measured":
            for _ in 0..<1200 {
                if e.sequence.entries.allSatisfy({ d.sequenceMeasurement(for: $0, e.shownVersion($0)) != nil || d.isMissing($0) }),
                   d.measurableTakes().allSatisfy({ d.sequenceMeasurements[SequenceMeasurementKey(take: $0)] != nil }) { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let issues = e.shownSequenceIssues(sides: true)
            let gains = e.matchLoudness ? e.shownListeningGains() : [:]
            let numbers = e.sequence.numbers(bySide: true)
            for entry in e.sequence.entries {
                let v = e.shownVersion(entry)
                guard let m = d.sequenceMeasurement(for: entry, v) else { write("  \(numbers[entry.id] ?? "") \(entry.title): not measured"); continue }
                write(String(format: "  %@ %@ (%@): %.1f LUFS %.1f dBTP %.2f dBFS clip %d len %.3f s %@ heard %+.1f dB", numbers[entry.id] ?? "",
                             entry.title, v.title, m.integratedLUFS, m.truePeakDB, m.samplePeakDB, m.clipRuns, m.seconds,
                             SequenceChecks.fullFormatText(e.shownFile(entry)), gains[entry.id] ?? 0))
            }
            for issue in issues { write("  check: \(issue.text)\(issue.blocks ? " (blocks)" : "")") }
            write("sequence measured: \(d.sequenceMeasurements.count) cached, match loudness \(e.matchLoudness ? "on" : "off")")
        case "premaster" where args.count >= 2:
            let folder = URL(fileURLWithPath: args[1])
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var o = PremasterOptions()
            let flags = Set(args.dropFirst(2))
            if flags.contains("tracks") || flags.contains("sides") {
                o.tracks = flags.contains("tracks")
                o.sides = flags.contains("sides")
            }
            o.numberBySide = !flags.contains("plain")
            o.gapMode = flags.contains("silence") ? .silenceAtEnd : .tracklistOnly
            if let p = flags.first(where: { $0.hasPrefix("trackpattern=") }) { o.trackPattern = String(p.dropFirst("trackpattern=".count)) }
            o.includeReference = flags.contains("reference")
            o.remember()
            c.exportDestination = folder
            c.presentPremasterExport()
            guard let session = c.premasterSession else { return write("sequence: no pre-master sheet") }
            session.folder = folder
            if flags.contains("noclean") { session.options.includeClean = false }
            if flags.contains("editnote") { session.note = "My own words for the engineer." }
            if flags.contains("noteoffered") { session.note = PremasterPlan.offeredNote("", clean: true, reference: true) }
            for check in session.plan.limitedChecks { write("  limited: \(check.text)") }
            if flags.contains("limitedwait") {
                // The sheet stays open while the rest is measured; its plan follows on its own.
                let started = Date()
                while session.plan.limitedWaiting > 0, Date().timeIntervalSince(started) < 120 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                write(String(format: "  limited after %.1f s:", Date().timeIntervalSince(started))
                      + (session.plan.limitedChecks.isEmpty ? " no warning" : ""))
                for check in session.plan.limitedChecks { write("  limited: \(check.text)") }
            }
            write("  include my masters as reference \(session.options.includeReference ? "on" : "off") "
                  + "(remembered \(PremasterOptions.remembered.includeReference ? "on" : "off")), \(session.plan.references.count) reference masters")
            for w in session.noteWarnings { write("  above Export: \(w)") }
            write("premaster plan: \(session.plan.fileList.count) files into \(session.folderPreview), can export \(session.plan.canExport)")
            write("  exports \(session.plan.version == .premaster ? "pre-masters" : "masters")"
                  + (session.plan.hasClean ? ", include clean versions \(session.options.includeClean ? "on" : "off"), "
                     + "\(session.plan.cleans.count) cleans" : ""))
            if !session.plan.withoutClean.isEmpty {
                write("  without a clean (\(session.plan.withoutClean.count), not blocking): \(session.plan.withoutClean.joined(separator: ", "))")
            }
            for s in session.plan.cleanSides where s.blockedReason != nil { write("  clean side \(s.letter) skipped: \(s.blockedReason!)") }
            let both = PremasterPlan.offeredNote("", clean: true, reference: true)
            write("  note: " + (session.note.isEmpty ? "(empty)" : session.note == PremasterPlan.cleanNote ? "the offered text"
                                : session.note == both ? "the offered text and the reference sentence"
                                : session.note == PremasterPlan.referenceNote ? "the reference sentence" : session.note))
            for b in session.plan.blockers { write("  blocks: \(b)") }
            for i in session.plan.issues where i.kind == .coverage { write("  short: \(i.text)") }
            for s in session.plan.sides where s.blockedReason != nil { write("  side \(s.letter) not written: \(s.blockedReason!)") }
            for f in session.plan.fileList { write("  \(f)") }
            if flags.contains("snapshot") {
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
                snapshot(c, to: "/tmp/tape-premaster.png")
            }
            guard session.plan.canExport, !flags.contains("plan") else {
                c.closePremasterSheet()
                c.exportDestination = nil
                return
            }
            let before = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            c.runPremasterExport()
            if flags.contains("cancel") {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                write("premaster: cancelling at \(Int(session.progress * 100)) % (\(session.status))")
                session.cancel()
            }
            for _ in 0..<2400 {
                if c.premasterSession == nil || session.isExporting == false && !session.status.isEmpty && session.status != "Exporting" { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            c.exportDestination = nil
            write("premaster: \(session.status)")
            if flags.contains("cancel") {
                let after = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                write("premaster: after cancel \(after.subtracting(before).count) new entries in \(folder.path) \(after.subtracting(before).sorted())")
                c.closePremasterSheet()
                c.exportDestination = nil
                return
            }
            guard let out = c.lastPremasterFolder, !before.contains(out.lastPathComponent) else { return }
            write("premaster folder \(out.lastPathComponent)")
            let fm = FileManager.default
            let files = (fm.enumerator(atPath: out.path)?.allObjects as? [String] ?? []).sorted()
            for f in files where !f.hasSuffix("/") {
                let url = out.appendingPathComponent(f)
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                if isDir.boolValue { continue }
                if f.hasSuffix(".wav"), let info = try? SequenceFile.read(url) {
                    write(String(format: "  %@  %lld frames  %.3f s  %@", f, info.frameCount, Double(info.frameCount) / info.sampleRate,
                                 SequenceChecks.fullFormatText(info)))
                } else {
                    write("  \(f)")
                }
            }
            let plan = session.plan
            let delivery = out.appendingPathComponent(plan.deliveryName)
            let sides = e.sequenceTimeline.sides(e.sequence)
            for side in plan.writtenSides {
                guard let info = try? SequenceFile.read(delivery.appendingPathComponent("sides").appendingPathComponent(side.fileName)) else {
                    write("  side \(side.letter): file not readable")
                    continue
                }
                let listed = sides.first { $0.letter == side.letter }.map { Double($0.length) / e.sequenceTimeline.rate } ?? -1
                write(String(format: "  side %@: %lld frames = %.3f s, plan %lld frames, list header %.3f s: %@", side.letter, info.frameCount,
                             Double(info.frameCount) / info.sampleRate, side.length, listed,
                             info.frameCount == side.length && abs(Double(info.frameCount) / info.sampleRate - listed) < 0.001 ? "match" : "MISMATCH"))
            }
            let referenceURL = (try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "txt" }
            let reference = referenceURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            let tracklist = (try? String(contentsOf: delivery.appendingPathComponent("tracklist.txt"), encoding: .utf8)) ?? ""
            guard plan.version == .premaster else {
                let paths = Set(plan.tracks.map(\.file.path))
                let listedPaths = paths.filter { reference.contains("Source:      \($0)\n") }
                write("  reference \(referenceURL?.lastPathComponent ?? "missing") lists \(listedPaths.count) of \(paths.count) source paths")
                write("  tracklist first line: \(tracklist.split(separator: "\n").first ?? "")")
                return
            }
            let pres = plan.tracks.filter { reference.contains("Pre-master:  \($0.file.path)\n") }.count
            let masters = plan.tracks.filter { reference.contains("Master:      \($0.master.path)\n") }.count
            let offsets = reference.components(separatedBy: "\n").filter { $0.contains("Offset:") }
            write("  reference \(referenceURL?.lastPathComponent ?? "missing") lists \(pres) of \(plan.tracks.count) pre-master paths, "
                  + "\(masters) master paths, \(offsets.count) offsets; tracklist first line: \(tracklist.split(separator: "\n").first ?? "")")
            for line in offsets.prefix(3) { write("   " + line) }
            for line in reference.components(separatedBy: "\n") where line.contains("Differs:") { write("   " + line) }
            let hasRefFolder = fm.fileExists(atPath: delivery.appendingPathComponent("reference-masters").path)
            let refLines = tracklist.components(separatedBy: "\n").filter { $0.contains("reference") }
            write("  reference-masters/ folder: \(hasRefFolder ? "yes" : "no"), tracklist lines with 'reference': \(refLines.count)")
            for line in tracklist.components(separatedBy: "\n").prefix(12) where line.hasPrefix("All files") || line.hasPrefix("reference-masters") {
                write("   tl " + line)
            }
            if plan.includesReference {
                var worst = 0.0, identical = 0
                for r in plan.references {
                    guard let t = plan.tracks.first(where: { $0.entry.id == r.entry.id }),
                          let pw = try? SequenceFile.read(delivery.appendingPathComponent("tracks").appendingPathComponent(t.fileName)) else { continue }
                    let url = delivery.appendingPathComponent("reference-masters").appendingPathComponent(r.fileName)
                    guard let rw = try? SequenceFile.read(url) else { write("  \(r.number) reference: not readable"); continue }
                    let cw = plan.clean(of: t).flatMap { try? SequenceFile.read(delivery.appendingPathComponent("tracks").appendingPathComponent($0.fileName)) }
                    let ps = Double(pw.frameCount) / pw.sampleRate, rs = Double(rw.frameCount) / rw.sampleRate
                    let cs = cw.map { Double($0.frameCount) / $0.sampleRate }
                    let spread = max(abs(ps - rs), cs.map { max(abs($0 - ps), abs($0 - rs)) } ?? 0) * 1000
                    worst = max(worst, spread)
                    let (fi, fo) = r.take.fadeLengths
                    let bpf = rw.channelCount * rw.bitDepth / 8
                    let n = Int(r.length - fi - fo)
                    var same = false
                    if let wd = try? Data(contentsOf: url), let sd = try? Data(contentsOf: r.file.resolvedURL()),
                       let wc = Self.dataRange(wd), let sc = Self.dataRange(sd) {
                        let ws = wc.lowerBound + Int(fi) * bpf, ss = sc.lowerBound + Int(r.range.start + fi) * bpf
                        same = ws + n * bpf <= wc.upperBound && ss + n * bpf <= sc.upperBound && wd[ws..<ws + n * bpf] == sd[ss..<ss + n * bpf]
                    }
                    if same { identical += 1 }
                    write(String(format: "  %@ reference %@: %.4f s (%@), pre-master %.4f s (%@)%@, spread %.3f ms; trim %lld to %lld, fades %lld/%lld; %d samples outside trims and fades equal the master: %@",
                                 r.number, r.fileName, rs, SequenceChecks.formatText(rw), ps, SequenceChecks.formatText(pw),
                                 cs.map { String(format: ", clean %.4f s", $0) } ?? "", spread, r.range.start, r.range.end, fi, fo, n,
                                 same ? "yes" : "NO"))
                }
                write(String(format: "  reference masters: %d written, %d equal the master outside trims and fades, worst spread of a track's files %.3f ms",
                             plan.references.count, identical, worst))
                for line in tracklist.components(separatedBy: "\n") where line.contains("reference only") {
                    write("   tl " + line.replacingOccurrences(of: " +", with: " ", options: .regularExpression))
                }
                let refRef = reference.components(separatedBy: "\n").filter { $0.contains("Reference:") }.count
                write("  reference.txt: \(refRef) 'Reference:' lines")
            }
            if plan.includesClean {
                let cleanPaths = plan.cleans.filter { reference.contains("Clean:       \($0.file.path)\n") }.count
                let refNone = reference.components(separatedBy: "\n").filter { $0.hasSuffix("Clean:       no clean version") }.count
                let listedBoth = plan.cleans.filter { c in
                    tracklist.contains(c.fileName) && plan.tracks.contains { $0.entry.id == c.entry.id && tracklist.contains($0.fileName) }
                }.count
                let none = tracklist.components(separatedBy: "\n").filter { $0.contains("no clean version") }.count
                write("  reference lists \(cleanPaths) of \(plan.cleans.count) clean paths, \(refNone) 'no clean version'; tracklist names "
                      + "both files of \(listedBoth) tracks, \(none) lines 'no clean version'")
                let noteLines = tracklist.components(separatedBy: "\n").prefix(3)
                write("  tracklist top: \(noteLines.joined(separator: " | ").prefix(110))")
                for line in tracklist.components(separatedBy: "\n") where line.contains("Clean") && line.contains(".wav") {
                    write("   tl " + line.replacingOccurrences(of: " +", with: " ", options: .regularExpression))
                }
                for line in reference.components(separatedBy: "\n") where line.contains("Clean") || line.contains("set by hand") {
                    write("   ref " + line.trimmingCharacters(in: .whitespaces))
                }
                var worst = 0.0
                for c in plan.cleans {
                    guard let t = plan.tracks.first(where: { $0.entry.id == c.entry.id }),
                          let pw = try? SequenceFile.read(delivery.appendingPathComponent("tracks").appendingPathComponent(t.fileName)),
                          let cw = try? SequenceFile.read(delivery.appendingPathComponent("tracks").appendingPathComponent(c.fileName)) else {
                        write("  \(c.number) clean: not readable"); continue
                    }
                    let ps = Double(pw.frameCount) / pw.sampleRate, cs = Double(cw.frameCount) / cw.sampleRate
                    worst = max(worst, abs(ps - cs) * 1000)
                    let url = delivery.appendingPathComponent("tracks").appendingPathComponent(c.fileName)
                    let (fi, fo) = c.take.fadeLengths
                    let bpf = cw.channelCount * cw.bitDepth / 8
                    let n = Int(c.length - fi - fo)
                    var same = false
                    if let wd = try? Data(contentsOf: url), let sd = try? Data(contentsOf: c.file.resolvedURL()),
                       let wc = Self.dataRange(wd), let sc = Self.dataRange(sd) {
                        let ws = wc.lowerBound + Int(fi) * bpf, ss = sc.lowerBound + Int(c.range.start + fi) * bpf
                        same = ws + n * bpf <= wc.upperBound && ss + n * bpf <= sc.upperBound && wd[ws..<ws + n * bpf] == sd[ss..<ss + n * bpf]
                    }
                    write(String(format: "  %@ clean %@: %.4f s, pre-master %.4f s, difference %.3f ms: %@; %@ %@ frames outside the fades identical to the clean: %@",
                                 c.number, c.fileName, cs, ps, abs(ps - cs) * 1000, abs(ps - cs) < 0.001 ? "same" : "DIFFERENT",
                                 SequenceChecks.fullFormatText(cw), "\(n)", same ? "yes" : "NO"))
                }
                write(String(format: "  cleans: %d written, worst length difference to the pre-master %.3f ms", plan.cleans.count, worst))
                for side in plan.writtenCleanSides {
                    let url = delivery.appendingPathComponent("sides").appendingPathComponent(side.fileName)
                    guard let info = try? SequenceFile.read(url),
                          let pre = plan.writtenSides.first(where: { $0.letter == side.letter })
                              .flatMap({ try? SequenceFile.read(delivery.appendingPathComponent("sides").appendingPathComponent($0.fileName)) }) else {
                        write("  clean side \(side.letter): not readable"); continue
                    }
                    let cs = Double(info.frameCount) / info.sampleRate, ps = Double(pre.frameCount) / pre.sampleRate
                    write(String(format: "  clean side %@: %.4f s, pre-master side %.4f s, difference %.3f ms, plan %lld frames, file %lld: %@",
                                 side.letter, cs, ps, abs(cs - ps) * 1000, side.length, info.frameCount,
                                 info.frameCount == side.length && abs(cs - ps) < 0.001 ? "match" : "MISMATCH"))
                }
            }
            for t in plan.tracks {
                let url = delivery.appendingPathComponent("tracks").appendingPathComponent(t.fileName)
                guard let w = try? SequenceFile.read(url) else { write("  \(t.number): not readable"); continue }
                let played = t.entry.playedRange(frameCount: t.master.frameCount)
                let masterSeconds = Double(played.length) / t.master.sampleRate
                let (fi, fo) = t.take.fadeLengths
                let bpf = w.channelCount * w.bitDepth / 8
                let n = Int(t.length - fi - fo)
                var same = false
                if let wd = try? Data(contentsOf: url), let sd = try? Data(contentsOf: t.file.resolvedURL()),
                   let wc = Self.dataRange(wd), let sc = Self.dataRange(sd) {
                    let ws = wc.lowerBound + Int(fi) * bpf, ss = sc.lowerBound + Int(t.range.start + fi) * bpf
                    same = ws + n * bpf <= wc.upperBound && ss + n * bpf <= sc.upperBound
                        && wd[ws..<ws + n * bpf] == sd[ss..<ss + n * bpf]
                }
                let line: String
                if let r = try? PremasterAlignment.match(PremasterAlignment.envelope(t.master.resolvedURL()), PremasterAlignment.envelope(url)) {
                    let expected = -Double(played.start) / t.master.sampleRate
                    line = String(format: "offset to master %+.4f s (expected %+.4f, error %.3f ms, score %.2f)", r.offset, expected,
                                  abs(r.offset - expected) * 1000, r.confidence)
                } else { line = "offset not found" }
                write(String(format: "  %@ %@: %.4f s, master's played part %.4f s (%.3f ms); %d frames outside the fades identical to the pre-master: %@; %@%@",
                             t.number, t.entry.title, Double(w.frameCount) / w.sampleRate, masterSeconds,
                             abs(Double(w.frameCount) / w.sampleRate - masterSeconds) * 1000, n, same ? "yes" : "NO", line,
                             t.take.coverageWarnings.isEmpty ? "" : "; short: " + t.take.coverageWarnings.joined(separator: ", ")))
            }
        case "replace" where args.count >= 3:
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            e.replaceSequenceFile(id, with: URL(fileURLWithPath: args[2]))
            write("sequence replaced row \(args[1]); undo '\(d.undoManager.undoActionName)'")
        case "checkfiles":
            d.checkSequenceFiles()
            write("sequence files checked")
        case "setnote":
            // sequence setnote [words…]: the note to the engineer as stored in the sequence; without words, empty.
            let text = args.dropFirst().joined(separator: " ")
            d.editSequence("Note to the Engineer") { $0.engineerNote = text }
            write("sequence note to the engineer: '\(text)'")
        case "albumfield" where args.count >= 2:
            // sequence albumfield <artist|album> <click|type words…|return|escape|tab>: the field in the list header.
            let view = c.timeline.sequenceView
            let field = args[1] == "album" ? view.albumField : view.artistField
            let rest = Array(args.dropFirst(2))
            switch rest.first ?? "" {
            case "click":
                // The mouse-up waits in the queue, for the tracking loop the mouse-down starts.
                let p = field.convert(NSPoint(x: 8, y: field.bounds.midY), to: nil)
                func event(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: c.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
                if let down = event(.leftMouseDown) { c.window?.sendEvent(down) }
            case "type":
                (field.currentEditor() as? NSTextView)?.selectAll(nil)
                (field.currentEditor() as? NSTextView)?.insertText(rest.dropFirst().joined(separator: " "), replacementRange: NSRange(location: NSNotFound, length: 0))
            case "return", "escape", "tab":
                guard let tv = field.currentEditor() as? NSTextView else { return write("sequence albumfield: \(args[1]) is not being edited") }
                let sel = rest[0] == "return" ? #selector(NSResponder.insertNewline(_:))
                    : rest[0] == "escape" ? #selector(NSResponder.cancelOperation(_:)) : #selector(NSResponder.insertTab(_:))
                tv.doCommand(by: sel)
            default:
                return write("sequence albumfield: bad arguments \(args)")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let editing = view.artistField.currentEditor() != nil ? "artist" : view.albumField.currentEditor() != nil ? "album" : "none"
            write("sequence albumfield \(args.dropFirst().joined(separator: " ")): stored artist '\(e.sequence.artist)' album '\(e.sequence.album)', "
                  + "fields '\(view.artistField.stringValue)' '\(view.albumField.stringValue)', editing \(editing)")
        case "lines" where args.count >= 2:
            // sequence lines <row>: the row's two lines as drawn (before cutting to width).
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no track \(args[1])") }
            let l = c.timeline.sequenceView.list.rowLines(entry, number: r.number)
            write("sequence lines \(r.number) (switch \(e.sequenceVersion.title)): line 1 '\(l.file)', line 2 '\(l.exportName)'\(l.noVersion ? " (orange)" : "")\(l.byHand ? " ✎" : "")"
                  + "; title '\(entry.title)', master '\(entry.file.baseName)'")
        case "titlestate" where args.count >= 2:
            // sequence titlestate <row>: the title, whether it follows the file name (the Inspector's line), the
            // list's mark and "Title kept" in the status line.
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no track \(args[1])") }
            let byHand = SequenceListView.titleByHand(entry)
            write("sequence title \(r.number) '\(entry.title)' file '\(entry.file.baseName)': "
                  + (byHand ? "Entered by hand, mark \(SequenceListView.byHandMark)" : "Follows the file name, no mark")
                  + (d.titleKept.contains(entry.id) ? "; status 'Title kept: entered by hand'" : "")
                  + "; Use File Name \(e.rowsToRetitle([entry.id]).isEmpty ? "off" : "on")")
        case "state" where args.count >= 2:
            // sequence state <file>: every row as the project keeps it and the status it shows, without where its
            // files are and their dates (a copy may have new ones), written to <file> to compare before and after the
            // files move. Whether the offset and the difference check still hold for the files as they are now stands
            // in for the content ids.
            func word(_ s: SequenceFileState?) -> String {
                switch s {
                case nil, .unchanged?: return "ok"
                case .changed?: return "FILE CHANGED"
                case .moved?: return "moved"
                case .missing?: return "MISSING"
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var lines: [String] = []
            func placeless(_ f: SequenceFile) -> SequenceFile {
                var f = f
                f.path = f.fileName
                f.bookmark = nil
                f.relativePath = nil
                f.inPackage = nil
                f.origin = nil
                f.modified = .distantPast
                return f
            }
            for entry in e.sequence.entries {
                var holds = ""
                var premaster = entry.premaster
                if var p = premaster {
                    let now = d.alignmentVersions(entry)
                    holds = "offset for these files \(p.alignedVersions == now), difference for these files "
                        + "\(p.difference.map { $0.versions == now } ?? false), "
                    p.file = placeless(p.file)
                    p.alignedVersions = nil
                    p.difference?.versions = []
                    premaster = p
                }
                let kept = SequenceEntry(id: entry.id, file: placeless(entry.file), title: entry.title, trimStart: entry.trimStart,
                                         trimEnd: entry.trimEnd, fadeIn: entry.fadeIn, fadeOut: entry.fadeOut, gap: entry.gap,
                                         note: entry.note, premaster: premaster)
                let json = String(decoding: try encoder.encode(kept), as: UTF8.self)
                lines.append("\(e.sequence.numbers(bySide: true)[entry.id] ?? "") master \(word(d.fileState(entry))), "
                             + "pre-master \(word(d.fileState(entry, .premaster))), \(holds)\(d.premasterStatus(entry)) \(json)")
            }
            try (lines.joined(separator: "\n") + "\n").write(toFile: args[1], atomically: true, encoding: .utf8)
            let flagged = lines.filter { $0.contains("FILE CHANGED") || $0.contains("MISSING") }.count
            write("sequence state \(args[1]): \(lines.count) rows, \(flagged) saying File changed or missing")
        case "target" where args.count >= 3:
            let kind = SideTarget.Kind(rawValue: args[1]) ?? .free
            let minutes = Double(args[2]) ?? kind.standardSeconds / 60
            d.editSequence("Side Target") { $0.sideTarget = SideTarget(kind: kind, seconds: minutes * 60) }
            write("sequence side target \(kind.title) \(minutes) min")
        case "testfile" where args.count >= 3 && args[1] == "write":
            // testfile write <path> <seconds>: a new bounce of a test file (48 kHz 24-bit stereo sine at -20 dBFS).
            let url = URL(fileURLWithPath: args[2])
            let frames = Int((Double(args.count > 3 ? args[3] : "5") ?? 5) * 48000)
            let w = try PremasterWAVWriter(url: url, sampleRate: 48000, bitDepth: 24, isFloat: false, channels: 2)
            let wave = (0..<frames).map { sin(Double($0) * 2 * .pi / 120) * 0.1 }
            try w.write([wave, wave], count: frames)
            try w.finish()
            write("test file \(url.lastPathComponent) written, \(frames) frames")
        case "samedata" where args.count >= 3:
            // samedata <written.wav> <source.wav> [skip frames]: the data chunks byte for byte, the source from `skip` on.
            func chunk(_ path: String) -> Data? {
                guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)), let r = Self.dataRange(d) else { return nil }
                return d[r]
            }
            // ".../LATEST/..." stands for the delivery folder of the last pre-master export.
            func expand(_ path: String) -> String {
                guard let r = path.range(of: "/LATEST/"), let folder = c.lastPremasterFolder,
                      let inner = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first(where: { !$0.hasSuffix(".txt") })
                else { return path }
                return folder.appendingPathComponent(inner).path + "/" + path[r.upperBound...]
            }
            guard let a = chunk(expand(args[1])), let b = chunk(expand(args[2])) else { return write("samedata: cannot read \(expand(args[1]))") }
            let same = a.count == b.count && a.elementsEqual(b)
            let firstDiff = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            write("samedata \((args[1] as NSString).lastPathComponent) vs \((args[2] as NSString).lastPathComponent): "
                  + "\(a.count) and \(b.count) bytes, \(same ? "IDENTICAL" : "differ\(firstDiff.map { " from byte \($0)" } ?? " in length")")")
        case "testfile" where args.count >= 4 && args[1] == "move":
            try? FileManager.default.removeItem(atPath: args[3])
            try FileManager.default.moveItem(atPath: args[2], toPath: args[3])
            write("test file moved to \(args[3])")
        case "testfile" where args.count >= 4 && args[1] == "copy":
            try? FileManager.default.removeItem(atPath: args[3])
            try FileManager.default.copyItem(atPath: args[2], toPath: args[3])
            write("test file copied to \(args[3])")
        case "testfile" where args.count >= 3 && args[1] == "touch":
            // Written again, a second later: a new bounce as far as size and date tell.
            let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
            try data.write(to: URL(fileURLWithPath: args[2]))
            let date = Date().addingTimeInterval(2)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: args[2])
            write("test file rewritten: \((args[2] as NSString).lastPathComponent)")
        case "reopen":
            // Both documents settled first: no alignment or difference check running or waiting, so the comparison
            // sees what each document has, not one caught in the middle.
            guard let app else { return }
            let waitedBefore = try await Self.settle(c)
            let before = e.sequence
            // sequence reopen mv <from> <to>: renames the file while the document is closed.
            let reopened = try app.reopen(c) {
                if args.count >= 4, args[1] == "mv" { try FileManager.default.moveItem(atPath: args[2], toPath: args[3]) }
            }
            reopened.window?.makeKeyAndOrderFront(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            let waitedAfter = try await Self.settle(reopened)
            write(String(format: "sequence reopen: settled %.1f s before, %.1f s after", waitedBefore, waitedAfter))
            reopened.timeline.layoutSubtreeIfNeeded()
            reopened.timeline.sequenceView.refresh()
            write("sequence reopened: mode \(reopened.editor.viewMode), same sequence \(reopened.editor.sequence == before), "
                  + "\(reopened.editor.sequence.entries.count) tracks, \(reopened.editor.sequence.sides.count) sides, "
                  + "switch \(reopened.editor.sequenceVersion.title), note to the engineer \(reopened.editor.sequence.engineerNote.count) characters")
            if reopened.editor.sequence != before {
                for line in Self.differences(before, reopened.editor.sequence, "sequence").prefix(6) { write("  differs: \(line)") }
            }
        default:
            try await premasterSteps(args, controller: c, row: row)
        }
    }

    /// Master and pre-master per track.
    /// `sequence setpre <row> <file>`: the file becomes the row's pre-master (as Set as Pre-master after a drop).
    /// `sequence aligned [truth.json]`: waits for every alignment, then each row's offset, match and status; with a
    /// truth file (master file name to offset in seconds) also the error and whether it is within 1 ms.
    /// `sequence lanes [label]`: what plays now and how far apart the two lanes are where the playhead is.
    /// `sequence status`: each row's status line as drawn.
    private func premasterSteps(_ args: [String], controller c: MainWindowController,
                                row: (String) -> SequenceListView.Row?) async throws {
        let e = c.editor, d = c.tapeDocument
        let numbers = e.sequence.numbers(bySide: true)
        switch args.first {
        case "setpre" where args.count >= 3, "setclean" where args.count >= 3:
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            let v: SequenceVersion = args[0] == "setclean" ? .clean : .premaster
            e.setPremaster(id, url: URL(fileURLWithPath: args[2]), version: v)
            write("sequence \(v.word) of row \(args[1]): \((args[2] as NSString).lastPathComponent); undo '\(d.undoManager.undoActionName)'")
        case "removeclean" where args.count >= 2:
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            e.sequenceSelection = [id]
            c.removeSequenceClean(nil)
            write("sequence removeclean \(args[1]): \(e.sequence.entries.filter { $0.clean != nil }.count) rows with a clean; "
                  + "undo '\(d.undoManager.undoActionName)'")
        case "droprow" where args.count >= 3:
            // droprow <row> <file>: the question a drop onto the row asks; answer it with `sheet <button>`.
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            c.askDropOnRow(id, url: URL(fileURLWithPath: args[2]))
            let buttons = c.openAlert?.buttons.map(\.title) ?? []
            write("sequence droprow \(args[1]): buttons \(buttons.map { "'\($0)'" }.joined(separator: ", ")), default '\(buttons.first ?? "")'")
        case "version" where args.count >= 2:
            // version <master|premaster|clean>: the switch, as the transport's picker sets it.
            guard let v = SequenceVersion(rawValue: args[1]) else { return write("sequence: no version \(args[1])") }
            e.sequenceVersion = v
            write("sequence switch \(v.title), engine lane \(e.playback.compareLane)")
        case "aligned":
            let started = Date()
            for _ in 0..<2400 {
                if d.aligningPair == nil, d.checkingPair == nil, !e.sequence.entries.contains(where: d.needsAnyAlignment),
                   !e.sequence.entries.contains(where: { en in SequenceVersion.aligned.contains { d.needsDifferenceCheck(en, $0) } }) { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            write(String(format: "sequence aligned and checked after %.1f s", Date().timeIntervalSince(started)))
            // Truth: master file name to the pre-master's offset, or to {"offset": …, "clean": …}.
            var truth: [SequenceVersion: [String: Double]] = [:]
            if args.count > 1, let data = FileManager.default.contents(atPath: args[1]),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (k, v) in json {
                    if let n = v as? Double { truth[.premaster, default: [:]][k] = n }
                    if let o = v as? [String: Any] {
                        if let n = o["offset"] as? Double { truth[.premaster, default: [:]][k] = n }
                        if let n = o["clean"] as? Double { truth[.clean, default: [:]][k] = n }
                    }
                }
            }
            var within: [SequenceVersion: Int] = [:], compared: [SequenceVersion: Int] = [:], worst: [SequenceVersion: Double] = [:]
            for entry in e.sequence.entries {
                let n = numbers[entry.id] ?? ""
                if entry.premaster == nil && entry.clean == nil { write("  \(n) \(entry.title): no pre-master"); continue }
                for v in SequenceVersion.aligned {
                    guard let p = entry.source(v) else { continue }
                    let status: String
                    switch d.premasterStatus(entry, v) {
                    case .none: status = "none"
                    case .missing: status = "missing"
                    case .aligning: status = "aligning"
                    case .notAligned: status = "NOT ALIGNED"
                    case .check: status = "CHECK (file changed, set by hand)"
                    case let .closeCall(_, other): status = String(format: "CLOSE CALL (other %+.5f s, gap %.3f)", other, p.closeCall?.gap ?? -1)
                    case let .aligned(_, byHand): status = byHand ? "aligned by hand" : "aligned"
                    }
                    var line = String(format: "  %@ %@: %@ %@ offset %@ match %.2f %@", n, entry.title, v.word, p.file.fileName, p.offset.map { String(format: "%+.5f s", $0) } ?? "none", p.confidence ?? -1, status)
                    if v == .clean, let pair = p.alignedVersions, let m = d.cleanMatches[pair] {
                        line += " " + PairingSession.cleanText(m)
                    }
                    if let t = truth[v]?[entry.file.fileName], let o = p.offset {
                        let err = abs(o - t) * 1000
                        compared[v, default: 0] += 1
                        worst[v] = max(worst[v] ?? 0, err)
                        if err <= 1 { within[v, default: 0] += 1 }
                        line += String(format: " truth %+.5f s error %.3f ms %@", t, err, err <= 1 ? "OK" : "OVER 1 ms")
                    }
                    if let take = d.take(entry, v) {
                        for w in take.coverageWarnings { line += " | \(w)" }
                    }
                    switch d.premasterDifference(entry, v) {
                    case let .differs(diff)?: line += " | " + (diff.confirmed ? "difference \(diff.place) CONFIRMED" : diff.warning.uppercased())
                    case .clean?: line += " | clean"
                    case .checking?: line += " | checking"
                    case .failed?: line += " | check FAILED"
                    case nil: break
                    }
                    write(line)
                }
            }
            for v in SequenceVersion.aligned {
                guard let n = compared[v], n > 0 else { continue }
                write(String(format: "sequence alignment%@: %d of %d within 1 ms, worst %.3f ms", v == .clean ? " (clean)" : "",
                             within[v] ?? 0, n, worst[v] ?? 0))
            }
        case "lanes":
            let list = e.sequenceList, rate = e.sequenceTimeline.rate
            let at = e.isPlaying ? e.playback.position : e.playhead
            let lanes = list.compareTracks
            var lag = "single lane"
            if lanes.count >= 2 {
                // Each lane against the first (the master's): two lanes as before, three with the clean's last.
                let n = Int(rate / 2), pad = Int(rate / 500)
                let renderer = EditListRenderer()
                func samples(_ lane: Int) -> [Float] {
                    let b = SampleBuffer(channelCount: 2, capacity: n)
                    renderer.render(list.isolating(lanes[lane]), start: at, frames: n, into: b)
                    return Array(UnsafeBufferPointer(start: b.channels[0], count: n))
                }
                let ma = samples(0)
                lag = (1..<lanes.count).map { i -> String in
                    let mb = samples(i)
                    guard ma.contains(where: { $0 != 0 }), mb.contains(where: { $0 != 0 }) else { return "silence in a lane here" }
                    let r = PremasterAlignment.correlations(Array(ma[pad..<(n - pad)]), mb, lags: 2 * pad + 1)
                    let best = r.indices.max { r[$0] < r[$1] } ?? pad
                    return String(format: "%@apart %.3f ms (r %.3f)", lanes.count > 2 ? "lane \(i) " : "lanes ",
                                  Double(best - pad) / rate * 1000, r[best])
                }.joined(separator: ", ")
            }
            let playing = e.playingSequenceEntry.flatMap { id in e.sequence.entry(id) }
            write(String(format: "sequence lanes %@: switch %@ engine lane %d playing %@ at %.3f s row '%@' hears %@, %@",
                         args.dropFirst().joined(separator: " "), e.sequenceVersion.title, e.playback.compareLane,
                         e.isPlaying ? "yes" : "no", Double(at) / max(rate, 1), playing?.title ?? "none",
                         playing.map { e.shownVersion($0).title } ?? "-", lag))
        case "align" where args.count >= 3:
            // align <row> <step> [value] [clean]
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            let version: SequenceVersion = args.last == "clean" ? .clean : .premaster
            switch args[2] {
            case "open": c.presentAlign(id, version)
            case "nudge" where args.count > 3: c.alignSession?.nudge(ms: Double(args[3]) ?? 0)
            case "set" where args.count > 3: c.alignSession?.setByHand((Double(args[3]) ?? 0) / 1000)
            case "zoom" where args.count > 3: c.alignSession?.zoom(Int(args[3]) ?? 0)
            case "find":
                c.alignSession?.findAgain()
                for _ in 0..<1200 where c.alignSession?.finding == true { try await Task.sleep(nanoseconds: 50_000_000) }
            case "ok":
                c.alignSession?.apply()
                c.closeAlign()
            case "cancel": c.closeAlign()
            default: break
            }
            if let s = c.alignSession {
                let m = s.match.map { String(format: "%+.4f ms score %.3f", $0.offset * 1000, $0.confidence) } ?? "none"
                write(String(format: "sequence align %@: sheet offset %+.4f ms, button '%@', match %@, check %@", args[2],
                             s.offset * 1000, s.applyTitle, m, s.needsCheck ? "yes" : "no"))
            } else if let entry = e.sequence.entry(id), let p = entry.source(version) {
                write(String(format: "sequence align %@: closed; row offset %@ %@, status %@; undo '%@'", args[2],
                             p.offset.map { String(format: "%+.4f ms", $0 * 1000) } ?? "none", p.setByHand ? "by hand" : "found",
                             "\(d.premasterStatus(entry, version))", d.undoManager.undoActionName))
            }
        case "confirm" where args.count >= 2:
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            let version: SequenceVersion = args.last == "clean" ? .clean : .premaster
            c.rowAction(id, .confirm(version))
            write("sequence confirm \(args[1]): status \(e.sequence.entry(id).map { "\(d.premasterStatus($0, version))" } ?? "?"); undo '\(d.undoManager.undoActionName)'")
        case "goto" where args.count >= 2:
            guard let r = row(args[1]), let id = r.itemID, let slot = e.sequenceTimeline.slot(id) else { return write("sequence: no row \(args[1])") }
            c.rowAction(id, .goToDifference(args.last == "clean" ? .clean : .premaster))
            let rate = e.sequenceTimeline.rate
            write(String(format: "sequence goto %@: playhead %.2f s into the row (%.2f s of the master file)", args[1],
                         Double(e.playhead - slot.position) / rate, Double(e.playhead - slot.position + slot.sourceIn) / rate))
        case "confirmdiff" where args.count >= 2:
            guard let r = row(args[1]), let id = r.itemID else { return write("sequence: no row \(args[1])") }
            let version: SequenceVersion = args.last == "clean" ? .clean : .premaster
            c.rowAction(id, .confirmDifference(version))
            let state = e.sequence.entry(id).flatMap { d.premasterDifference($0, version) }.map { "\($0)" } ?? "none"
            write("sequence confirmdiff \(args[1]): \(state); undo '\(d.undoManager.undoActionName)'")
        case "statuslines" where args.count >= 2:
            // sequence statuslines <row>: line 2 and each status line as placed (badge, words, lines, buttons with
            // their tooltips) and the row's height.
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no row \(args[1])") }
            let list = c.timeline.sequenceView.list
            let l = list.rowLines(entry, number: r.number)
            write("sequence statuslines \(r.number) (switch \(e.sequenceVersion.title), column \(Int(list.titleColumnWidth)), row \(Int(r.rect.height))): "
                  + "line 1 '\(l.file)', line 2 '\(l.exportName)'\(l.noVersion ? " (orange)" : "")")
            let origin = list.statusOrigin(r.rect)
            for placed in list.placeStatus(list.statusLines(entry), width: list.titleColumnWidth) {
                let badge = placed.line.badge.map { $0 == .premaster ? "P " : "C " } ?? ""
                let buttons = placed.buttons.map { b -> String in
                    let tip = list.view(list, stringForToolTip: 0, point: NSPoint(x: b.rect.midX + origin.x, y: b.rect.midY + origin.y), userData: nil)
                    return "[\(b.action.title)] (tooltip '\(tip)')"
                }
                write("  \(badge)'\(placed.text.string)'\(placed.lines > 1 ? " on \(placed.lines) lines" : "") \(buttons.joined(separator: " "))")
            }
        case "bars" where args.count >= 2:
            // sequence bars <row>: the differing spans marked on the row's waveform, as drawn.
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no row \(args[1])") }
            let list = c.timeline.sequenceView.list
            let placed = list.placedBars(r, entry)
            write("sequence bars \(r.number) (switch \(e.sequenceVersion.title)): \(placed.count)")
            for (i, p) in placed.enumerated() {
                let b = p.bar
                write(String(format: "  %d: %@ span %d %.1f–%.1f s, lane %d, %@, x %.0f–%.0f", i, b.versions.map(\.title).joined(separator: "+"), b.span,
                             b.start, b.end, b.lane, b.confirmed ? "grey (confirmed)" : "orange", p.drawn.minX, p.drawn.maxX)
                      + "; tooltip '\((list.differenceToolTip(at: NSPoint(x: p.drawn.midX, y: p.drawn.midY)) ?? "none").replacingOccurrences(of: "\n", with: " | "))'")
            }
        case "clickbar" where args.count >= 3:
            // sequence clickbar <row> <i>: a click on the row's i-th bar.
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }), let i = Int(args[2]) else { return write("sequence: no row \(args[1])") }
            let list = c.timeline.sequenceView.list
            let placed = list.placedBars(r, entry)
            guard placed.indices.contains(i), let window = c.window else { return write("sequence clickbar: no bar \(i)") }
            let p = NSPoint(x: placed[i].drawn.midX, y: placed[i].drawn.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: list.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { list.mouseDown(with: event) } else { list.mouseUp(with: event) }
            }
            c.timeline.sequenceView.refresh()
            let slot = e.sequenceTimeline.slot(entry.id)
            write("sequence clickbar \(r.number) \(i): panel \(e.differencePanel.map { "\($0.versions.map(\.title).joined(separator: "+")) span \($0.span)" } ?? "closed")"
                  + String(format: ", playhead %.2f s into the master", slot.map { Double(e.playhead - $0.position + $0.sourceIn) / e.sequenceTimeline.rate } ?? -1))
        case "panel":
            // sequence panel [wait]: the difference view as drawn: lanes, the same moment at the same x, per version
            // the numbers and the guess, and the buttons. `wait` waits for both files to be read first.
            let list = c.timeline.sequenceView.list
            guard let panel = e.differencePanel, let r = list.rows.first(where: { $0.itemID == panel.entryID }),
                  let entry = e.sequence.entry(panel.entryID) else { return write("sequence panel: closed") }
            if args.count > 1, args[1] == "wait" {
                for _ in 0..<2400 {
                    if panel.versions.allSatisfy({ d.explanation(entry, $0, span: panel.span) != nil || !d.isExplaining(entry, $0, span: panel.span) }) { break }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                c.timeline.sequenceView.refresh()
                list.display()
            }
            let rate = e.sequenceTimeline.rate
            write("sequence panel \(r.number): \(panel.versions.map(\.title).joined(separator: " and ")), span \(panel.span); row \(Int(r.rect.height)) high, "
                  + "panel \(Int(list.panelRect(r)?.height ?? 0))")
            for lane in list.panelLanes(r) {
                let file = lane.version == .master ? d.currentFile(entry) : d.currentFile(entry, lane.version)
                write(String(format: "  lane %@: %@ (%.0f Hz), %.2f–%.2f s of its file", lane.version.title, file?.fileName ?? "?",
                             file?.sampleRate ?? 0, Double(lane.window.lowerBound) / rate, Double(lane.window.upperBound) / rate))
            }
            for s in list.panelColumnShifts(r) {
                write("  \(s.version.title) against the master: best fit \(s.shift) column\(abs(s.shift) == 1 ? "" : "s") apart\(s.shift == 0 ? " (the same moment at the same x)" : "")")
            }
            for v in panel.versions {
                guard let x = d.explanation(entry, v, span: panel.span) else { write("  \(v.title): not read yet"); continue }
                let bands = zip(DifferenceExplanation.bandNames, x.bands).map { "\($0) \($1.map { String(format: "%+.1f", $0) } ?? "–")" }
                write("  \(v.title): " + bands.joined(separator: ", ") + String(format: ", level %@", x.loudness.map { String(format: "%+.1f", $0) } ?? "–"))
                write(String(format: "    events %@ inside against %@ in the rest; picture gain %+.1f dB", x.eventsInside.map { String(format: "%.2f", $0) } ?? "–",
                             x.eventsRest.map { String(format: "%.2f", $0) } ?? "–", x.versionGain))
                write("    guess \(x.guess.rawValue): '\(x.sentence)'")
            }
            write("  buttons: " + list.panelButtons(entry.id).sorted { $0.rect.minX < $1.rect.minX }.map { "[\($0.action.title)]" }.joined(separator: " "))
        case "checksections" where args.count >= 3:
            // sequence checksections <row> <premaster|clean>: the check's own 5 s sections around each differing
            // span: the loudness correlation, the median and the limit, how much each file moves (standard deviation,
            // dB) and the level difference master less version.
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no row \(args[1])") }
            let v: SequenceVersion = args[2] == "clean" ? .clean : .premaster
            guard case let .differs(diff)? = d.premasterDifference(entry, v), let file = d.currentFile(entry, v) else { return write("sequence checksections: no difference") }
            let masterURL = d.currentFile(entry).resolvedURL(), url = file.resolvedURL()
            let (m, p) = try await Task.detached { (try PremasterAlignment.envelope(masterURL), try PremasterAlignment.envelope(url)) }.value
            let sections = PremasterAlignment.sections(m, p, offset: diff.offset)
            let rs = sections.compactMap(\.correlation).sorted()
            let median = rs.isEmpty ? 0 : rs[rs.count / 2]
            write(String(format: "sequence checksections %@ %@: %d sections, median r %.2f, limit %.2f", r.number, v.title, sections.count, median,
                         median * PremasterAlignment.sectionAgreement))
            let lag = Int((diff.offset / 0.01).rounded())
            func stats(_ s: PremasterAlignment.Section) -> String {
                let a = Int(s.start / 0.01), b = min(m.values.count, Int(s.end / 0.01))
                var mv: [Double] = [], pv: [Double] = []
                for i in a..<max(a, b) where i + lag >= 0 && i + lag < p.values.count { mv.append(Double(m.values[i])); pv.append(Double(p.values[i + lag])) }
                func sd(_ x: [Double]) -> Double { let mean = x.reduce(0, +) / Double(max(x.count, 1)); return (x.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(max(x.count, 1))).squareRoot() }
                let level = zip(mv, pv).map { $0 - $1 }.reduce(0, +) / Double(max(mv.count, 1))
                return String(format: "master moves %.1f dB, %@ %.1f dB, master less %@ %+.1f dB", sd(mv), v.word, sd(pv), v.word, level)
            }
            for span in diff.spans {
                for s in sections where s.end > span.start - 10.5 && s.start < span.end + 10.5 {
                    let inside = s.start >= span.start - 1e-6 && s.end <= span.end + 1e-6
                    write(String(format: "  %@ %5.1f–%5.1f s r %@  %@", inside ? "*" : " ", s.start, s.end,
                                 s.correlation.map { String(format: "%.2f", $0) } ?? " –  ", stats(s)))
                }
            }
        case "panelbutton" where args.count >= 2:
            // sequence panelbutton <title words…>: a click on that button of the difference view.
            let list = c.timeline.sequenceView.list
            let wanted = args.dropFirst().joined(separator: " ")
            guard let panel = e.differencePanel, let b = list.panelButtons(panel.entryID).first(where: { $0.action.title == wanted }),
                  let window = c.window else { return write("sequence panelbutton: no '\(wanted)'") }
            if case .replace = b.action { return write("sequence panelbutton \(wanted): there (opens the file panel; not clicked)") }
            let p = NSPoint(x: b.rect.midX, y: b.rect.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: list.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { list.mouseDown(with: event) } else { list.mouseUp(with: event) }
            }
            c.timeline.sequenceView.refresh()
            let entry = e.sequence.entry(panel.entryID)
            let states = panel.versions.map { v -> String in
                guard let entry, case let .differs(x)? = d.premasterDifference(entry, v) else { return "\(v.title) none" }
                return "\(v.title) \(x.confirmed ? "confirmed" : "open")"
            }
            write("sequence panelbutton \(wanted): panel \(e.differencePanel == nil ? "closed" : "open"); \(states.joined(separator: ", ")); undo '\(d.undoManager.undoActionName)'")
        case "column" where args.count >= 2:
            // sequence column <drag dx|fit|width>: the border between TRACK and WAVEFORM dragged by dx points, or
            // double-clicked; the width as it is.
            let view = c.timeline.sequenceView
            func send(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1) {
                guard let window = c.window, let event = NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil), modifierFlags: [],
                                                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                                            context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { return }
                switch type {
                case .leftMouseDown: view.mouseDown(with: event)
                case .leftMouseDragged: view.mouseDragged(with: event)
                default: view.mouseUp(with: event)
                }
            }
            let border = NSPoint(x: view.titleBorderRect.midX, y: view.titleBorderRect.midY)
            switch args[1] {
            case "drag" where args.count >= 3:
                let dx = CGFloat(Double(args[2]) ?? 0)
                send(.leftMouseDown, border)
                send(.leftMouseDragged, NSPoint(x: border.x + dx / 2, y: border.y))
                send(.leftMouseDragged, NSPoint(x: border.x + dx, y: border.y))
                send(.leftMouseUp, NSPoint(x: border.x + dx, y: border.y))
            case "fit":
                send(.leftMouseDown, border, clicks: 2)
                send(.leftMouseUp, border, clicks: 2)
            default:
                break
            }
            view.layoutSubtreeIfNeeded()
            view.refresh()
            write("sequence column \(args.dropFirst().joined(separator: " ")): TRACK \(Int(view.list.titleColumnWidth)) of \(Int(view.bounds.width)), "
                  + "saved \(d.view.sequenceTitleWidth.map { String(Int($0)) } ?? "none"), longest name \(Int(view.list.longestNameWidth()))")
        case "tooltip" where args.count >= 2:
            guard let r = row(args[1]), let entry = r.entry.flatMap({ e.sequence.entry($0.id) }) else { return write("sequence: no row \(args[1])") }
            write("sequence tooltip \(args[1]): " + (c.timeline.sequenceView.list.toolTip(entry) ?? "none").replacingOccurrences(of: "\n", with: " | "))
        case "addpre" where args.count >= 2:
            switch args[1] {
            case "ok", "cancel":
                guard let sheet = c.pairingSession else { return write("sequence addpre: no sheet") }
                if args[1] == "ok" { sheet.apply() }
                c.closePairing()
                let cleans = e.sequence.entries.filter { $0.clean != nil }.count
                write("sequence addpre \(args[1]): \(e.sequence.entries.filter { $0.premaster != nil }.count) rows with a pre-master"
                      + (cleans > 0 || sheet.versions.contains(.clean) ? ", \(cleans) with a clean" : "")
                      + "; undo '\(d.undoManager.undoActionName)'")
            case "choose" where args.count >= 4:
                guard let s = c.pairingSession, let r = row(args[2]), let id = r.itemID else { return write("sequence addpre: no sheet or row") }
                s.choose(id, args[3] == "none" ? nil : s.files.first { $0.lastPathComponent == args[3] })
                write("sequence addpre choose \(args[2]): \(args[3])")
            default:
                let started = Date()
                c.presentPairing(args.dropFirst().map { URL(fileURLWithPath: $0) })
                guard let s = c.pairingSession else { return write("sequence addpre: no sheet") }
                for _ in 0..<6000 {
                    if !s.busy { break }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                write(String(format: "sequence addpre: %d files, paired in %.1f s, threshold %.2f", s.files.count,
                             Date().timeIntervalSince(started), PremasterAlignment.clearConfidence))
                for line in s.reportLines() { write("  " + line) }
            }
        case "status":
            for entry in e.sequence.entries {
                let issues = e.shownSequenceIssues().filter { $0.entryID == entry.id }.map(\.detail)
                write("  \(numbers[entry.id] ?? "") \(entry.title) [\(entry.versionBadge)] shows \(e.shownVersion(entry).title) "
                      + "\(SequenceChecks.fullFormatText(e.shownFile(entry))) checks: \(issues.joined(separator: "; "))")
            }
        default:
            write("sequence: bad arguments \(args)")
        }
    }

    // MARK: State

    private func dump(_ c: MainWindowController, label: String) {
        let e = c.editor, d = c.tapeDocument
        var s = "state \(label): playhead \(e.playhead) playing \(e.isPlaying) speed \(e.speed)"
        if let r = e.range { s += " range \(r.start)..<\(r.end)" }
        s += " regions \(d.project.regions.count) rate \(d.project.sessionRate ?? 0) length \(d.project.length)"
        s += " undo '\(d.undoManager.undoActionName)' redo '\(d.undoManager.redoActionName)' groupLevel \(d.undoManager.groupingLevel)"
        let rec = RecordController.shared
        s += " input \(rec.device?.name ?? "none") needsPermission \(rec.needsPermission) recording \(rec.isRecording)"
        if let err = rec.inputError { s += " inputError '\(err)'" }
        s += " tool \(e.tool) sheet \(c.window?.attachedSheet != nil) sources \(d.project.sources.count) unused \(d.unusedSources.count) orphans \(d.cleanUpPreview().files)"
        s += " inspector \(c.isInspectorVisible) timelineHeight \(Int(c.timeline.bounds.height)) snap \(AppSettings.shared.snapToZeroCrossing) crossfade \(AppSettings.shared.crossfadeCuts) \(Int(AppSettings.shared.crossfadeMs))ms"
        if let alert = c.openAlert { s += " alert '\(alert.messageText)'" }
        if let responder = c.window?.firstResponder { s += " focus \(type(of: responder))" }
        write(s)
        for (i, r) in d.project.regions.enumerated() {
            let sel = e.selection.contains(r.id) ? "*" : " "
            var track = d.project.tracks.count > 1 ? " track \((d.project.trackIndex(r.trackId) ?? -1) + 1)" : ""
            if r.isGap { track += " gap" }
            if let a = r.anchor {
                let name = d.project.regions.first { $0.id == a.regionId }?.name ?? "?"
                track += " anchor '\(name)' \(a.offset >= 0 ? "+" : "")\(a.offset)"
            }
            write(String(format: "  %@%d %@ pos %lld len %lld in %lld out %lld gain %.2f fadeIn %lld %@ %.2f fadeOut %lld %@ %.2f",
                         sel, i, r.name, r.position, r.length, r.sourceIn, r.sourceOut, r.gainDB,
                         r.fadeIn.length, r.fadeIn.shape.rawValue, r.fadeIn.blend, r.fadeOut.length, r.fadeOut.shape.rawValue, r.fadeOut.blend)
                  + track)
        }
        if let p = c.processSession {
            write("  process \(p.kind.title): \(p.targetSummary), allTracks \(p.allTracks), targets \(p.targets.map(\.region.name).joined(separator: ","))")
        }
        guard e.multitrack || d.project.tracks.count > 1 else { return }
        write("  only \(e.onlyTrack) isolated \(e.playbackList().isolatedTrack.flatMap { d.project.trackIndex($0) }.map { "\($0 + 1)" } ?? "none")")
        write(String(format: "  view %@ selectedTrack %d headerFocused %@ laneHeight %.0f expand %@ laneScroll %.0f master %.2f",
                     e.multitrack ? "multi" : "single", (d.project.trackIndex(e.selectedTrackID) ?? -1) + 1,
                     e.headerFocused ? "true" : "false", e.laneHeight, e.expandSelected ? "true" : "false", e.laneScroll,
                     d.project.master.gainDB))
        for (i, t) in d.project.tracks.enumerated() {
            let lane = e.lane(for: t.id).map { String(format: "%.0f+%.0f", $0.top, $0.height) } ?? "hidden"
            write(String(format: "  T%d %@ color %d gain %.2f pan %.2f mute %@ solo %@ regions %d lane %@",
                         i + 1, t.name, t.color, t.gainDB, t.pan, t.mute ? "true" : "false", t.solo ? "true" : "false",
                         d.project.regions(onTrack: t.id).count, lane) + (t.magnetic ? " magnetic from \(t.magneticStart)" : ""))
        }
    }

    /// `header <track> <down|drag|up|click|double> <zone>[@fraction][+dy|-dy]`: mouse on a track header.
    /// Zones: name, swatch, mute, solo, gain, pan, meter, body. The fraction places x along a slider.
    private func header(_ args: [String], controller c: MainWindowController) {
        guard args.count >= 3, let n = Int(args[0]), n >= 1, n <= c.editor.project.tracks.count else {
            write("header: bad arguments")
            return
        }
        let id = c.editor.project.tracks[n - 1].id
        c.timeline.headers.refresh()
        guard let view = c.timeline.headers.header(for: id) else {
            write("header: track \(n) not shown")
            return
        }
        var spec = args[2]
        var dy: CGFloat = 0
        if let i = spec.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) {
            dy = CGFloat(Double(spec[i...]) ?? 0)
            spec = String(spec[..<i])
        }
        let parts = spec.split(separator: "@")
        let fraction = parts.count > 1 ? Double(parts[1]) : nil
        var p = view.point(zone: String(parts[0]), fraction: fraction)
        p.y += dy
        let location = view.convert(p, to: nil)
        func event(_ type: NSEvent.EventType, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: c.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks,
                               pressure: 1)!
        }
        switch args[1] {
        case "down": view.mouseDown(with: event(.leftMouseDown))
        case "drag": view.mouseDragged(with: event(.leftMouseDragged))
        case "up": view.mouseUp(with: event(.leftMouseUp))
        case "tip": write("tip T\(n) \(args[2]): \(view.view(view, stringForToolTip: 0, point: p, userData: nil))")
        case "click":
            view.mouseDown(with: event(.leftMouseDown))
            view.mouseUp(with: event(.leftMouseUp))
        case "double":
            view.mouseDown(with: event(.leftMouseDown, clicks: 2))
            view.mouseUp(with: event(.leftMouseUp, clicks: 2))
        default: write("header: unknown action \(args[1])")
        }
    }

    /// `master <add|gain@fraction|double>`: the master strip. `master tip <zone>` logs its tooltip.
    private func master(_ args: [String], controller c: MainWindowController) {
        let view = c.timeline.headers.master
        if args.first == "tip", args.count > 1 {
            let p = view.point(zone: args[1], fraction: nil)
            write("tip master \(args[1]): \(view.view(view, stringForToolTip: 0, point: p, userData: nil))")
            return
        }
        let spec = args.first ?? ""
        let parts = spec.split(separator: "@")
        let p = view.point(zone: String(parts[0]), fraction: parts.count > 1 ? Double(parts[1]) : nil)
        let location = view.convert(p, to: nil)
        func event(_ type: NSEvent.EventType, clicks: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: c.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks,
                               pressure: 1)!
        }
        let clicks = args.count > 1 && args[1] == "double" ? 2 : 1
        view.mouseDown(with: event(.leftMouseDown, clicks: clicks))
        view.mouseUp(with: event(.leftMouseUp, clicks: clicks))
    }

    /// `namefield state|end|type <text>|drop <text>`: the export sheet's name token field. `drop` puts the text on a
    /// private pasteboard and reads it in at the end, as a drop or paste does.
    private func nameField(_ args: [String], controller c: MainWindowController) {
        func find(_ v: NSView?) -> NSTokenField? {
            guard let v else { return nil }
            if let f = v as? NSTokenField { return f }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        guard let sheet = c.window?.attachedSheet, let field = find(sheet.contentView) else {
            write("namefield: no export sheet with a name field")
            return
        }
        let text = args.dropFirst().joined(separator: " ")
        func editor() -> NSTextView? {
            if field.currentEditor() == nil { sheet.makeFirstResponder(field) }
            let e = field.currentEditor() as? NSTextView
            e?.setSelectedRange(NSRange(location: (e?.string as NSString?)?.length ?? 0, length: 0))
            return e
        }
        switch args.first {
        case "type": editor()?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        case "drop":
            let pb = NSPasteboard(name: NSPasteboard.Name("TapeSelfTest"))
            pb.clearContents()
            pb.setString(text, forType: .string)
            _ = editor()?.readSelection(from: pb, type: .string)
        case "end": sheet.makeFirstResponder(nil)
        default: break
        }
        let objects = (field.objectValue as? [Any]) ?? []
        let shown = objects.map { NamePatternField.isToken($0) ? "[\(NamePatternField.label("\($0)"))]" : "\($0)" }.joined()
        write("namefield: shows '\(shown)' pattern '\(c.exportSession?.pattern ?? "")' summary '\(c.exportSession?.summary ?? "")'")
    }

    /// `help open|close|state`: the help window and the page it shows.
    private func help(_ action: String) {
        let w = HelpWindow.shared
        switch action {
        case "open": w.show()
        case "close": w.close()
        default:
            let web = w.window?.contentView as? WKWebView
            write("help visible \(w.window?.isVisible ?? false) key \(w.window?.isKeyWindow ?? false) title '\(web?.title ?? "")' url \(web?.url?.lastPathComponent ?? "none") loading \(web?.isLoading ?? false)")
        }
    }

    /// Logs the meters as the header column shows them.
    private func meters(_ c: MainWindowController, label: String) {
        let e = c.editor
        var s = "meters \(label):"
        for (i, t) in e.project.tracks.enumerated() {
            let m = e.trackMeters[t.id] ?? MeterBallistics()
            s += String(format: " T%d %.1f/%.1f%@", i + 1, m.levelDB, m.holdDB, m.clipped ? " clip" : "")
        }
        s += " master"
        for m in e.masterMeters { s += String(format: " %.1f/%.1f%@", m.levelDB, m.holdDB, m.clipped ? " clip" : "") }
        write(s)
    }

    private func snapshot(_ c: MainWindowController, to path: String) {
        guard let window = c.window, let content = window.contentView else { return }
        if let sheet = window.attachedSheet {
            // SwiftUI text does not draw through cacheDisplay; the window server's picture of the sheet does.
            let sheetPath = (path as NSString).deletingPathExtension + "-sheet.png"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(sheet.windowNumber)", sheetPath]
            try? p.run()
            p.waitUntilExit()
            write("snapshot of the sheet \(sheetPath), status \(p.terminationStatus)")
        }
        content.layoutSubtreeIfNeeded()
        let scale = window.backingScaleFactor
        let size = content.bounds.size
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
        func drawView(_ v: NSView) {
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            guard let image = rep.cgImage else { return }
            let r = v.convert(v.bounds, to: content)
            ctx.draw(image, in: CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale))
        }
        drawView(content)
        let tl = c.timeline
        let metal = tl.metalView
        if c.editor.compare || c.editor.sequenceMode {
            guard let out = ctx.makeImage() else { return }
            try? NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            return write("snapshot \(path)")
        }
        if let image = tl.renderer?.snapshot(size: CGSize(width: metal.bounds.width * scale, height: metal.bounds.height * scale), scale: scale) {
            let r = metal.convert(metal.bounds, to: content)
            ctx.draw(image, in: CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale))
        }
        drawView(tl.toolStrip)
        drawView(tl.sideBar)
        drawView(tl.ruler)
        tl.labels.update()
        if let layer = tl.labels.layer {
            let r = tl.labels.convert(tl.labels.bounds, to: content)
            ctx.saveGState()
            ctx.translateBy(x: r.minX * scale, y: r.maxY * scale)
            ctx.scaleBy(x: scale, y: -scale)
            layer.render(in: ctx)
            ctx.restoreGState()
        }
        guard let out = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: out)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        write("snapshot \(path)")
    }
}
#endif
