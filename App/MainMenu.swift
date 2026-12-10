import AppKit
import TapeCore

/// Menu bar. Every editor command lives here with its key, so all of it is keyboard reachable.
@MainActor
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()

        let app = submenu(main, "Tape")
        app.addItem(withTitle: "About Tape", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Tape", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        item(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Tape", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(main, "File")
        item(file, "New", #selector(AppDelegate.newDocument(_:)), "n")
        item(file, "Open…", #selector(AppDelegate.openDocument(_:)), "o")
        file.addItem(.separator())
        item(file, "Import Audio…", #selector(MainWindowController.importAudio(_:)), "i")
        file.addItem(.separator())
        item(file, "Export…", #selector(MainWindowController.showExport(_:)), "e")
        item(file, "Export Each Region…", #selector(MainWindowController.showExportEachRegion(_:)), "e", [.command, .shift])
        file.addItem(.separator())
        item(file, "Consolidate", #selector(MainWindowController.consolidate(_:)), "")
        item(file, "Clean Up Sources…", #selector(MainWindowController.cleanUpSources(_:)), "")
        item(file, "Locate Missing Files…", #selector(MainWindowController.locateMissingFiles(_:)), "")
        file.addItem(.separator())
        item(file, "Close", #selector(NSWindow.performClose(_:)), "w")
        item(file, "Save", #selector(MainWindowController.saveDocument(_:)), "s")
        item(file, "Save As…", #selector(MainWindowController.saveDocumentAs(_:)), "s", [.command, .shift])
        item(file, "Save Self-contained Copy…", #selector(MainWindowController.saveSelfContainedCopy(_:)), "")

        let edit = submenu(main, "Edit")
        item(edit, "Undo", Selector(("undo:")), "z")
        item(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        item(edit, "Cut", #selector(NSText.cut(_:)), "x")
        item(edit, "Copy", #selector(NSText.copy(_:)), "c")
        item(edit, "Paste", #selector(NSText.paste(_:)), "v")
        item(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        item(edit, "Deselect All", #selector(MainWindowController.deselectAll(_:)), "\u{1b}", [])
        edit.addItem(.separator())
        item(edit, "Blade", #selector(MainWindowController.bladeRegions(_:)), "b")
        item(edit, "Delete", #selector(MainWindowController.deleteRegions(_:)), "\u{8}", [])
        item(edit, "Delete Leaving Gap", #selector(MainWindowController.deleteRegionsLeavingGap(_:)), key(NSDeleteFunctionKey), [])
        item(edit, "Duplicate", #selector(MainWindowController.duplicateRegions(_:)), "d")
        item(edit, "Crossfade Cuts", #selector(MainWindowController.toggleCrossfadeCuts(_:)), "")
        edit.addItem(.separator())
        item(edit, "Apply Default Fades", #selector(MainWindowController.applyDefaultFades(_:)), "f", [])
        item(edit, "Fades…", #selector(MainWindowController.showFadeDialog(_:)), "f", [.command, .option])
        edit.addItem(.separator())
        item(edit, "Nudge Left", #selector(MainWindowController.nudgeLeft(_:)), ",", [])
        item(edit, "Nudge Right", #selector(MainWindowController.nudgeRight(_:)), ".", [])
        edit.addItem(.separator())
        item(edit, "Select Tool", #selector(MainWindowController.selectTool(_:)), "a", [])
        item(edit, "Blade Tool", #selector(MainWindowController.bladeTool(_:)), "b", [])

        let view = submenu(main, "View")
        item(view, "Zoom In", #selector(MainWindowController.zoomInTimeline(_:)), "=")
        item(view, "Zoom Out", #selector(MainWindowController.zoomOutTimeline(_:)), "-")
        item(view, "Zoom to Fit", #selector(MainWindowController.zoomToFit(_:)), "z", [.shift])
        view.addItem(.separator())
        item(view, "Multitrack", #selector(MainWindowController.toggleMultitrack(_:)), "m", [.command, .shift])
        item(view, "Hear Only This Track", #selector(MainWindowController.toggleOnlyTrack(_:)), "s", [.option])
        view.addItem(.separator())
        item(view, "Version Compare", #selector(MainWindowController.toggleCompare(_:)), "c", [.command, .shift])
        for (slot, letter) in EditorController.compareLetters.enumerated() {
            item(view, "Hear Version \(letter)", #selector(MainWindowController.hearCompareVersion(_:)), "\(slot + 1)", []).tag = slot
        }
        view.addItem(.separator())
        item(view, "Sequence", #selector(MainWindowController.toggleSequence(_:)), "r", [.command, .shift])
        view.addItem(.separator())
        item(view, "Snap to Zero Crossing", #selector(MainWindowController.toggleSnapToZero(_:)), "n", [])
        view.addItem(.separator())
        item(view, "Next Loudness Reading", #selector(MainWindowController.nextLoudnessReading(_:)), "")
        item(view, "Reset Integrated Loudness", #selector(MainWindowController.resetLoudness(_:)), "")
        view.addItem(.separator())
        item(view, "Hide Inspector", #selector(MainWindowController.toggleInspector(_:)), "i", [.command, .option])
        view.addItem(.separator())
        item(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        let track = submenu(main, "Track")
        item(track, "Add Track", #selector(MainWindowController.addTrack(_:)), "t")
        item(track, "Remove Track…", #selector(MainWindowController.removeTrack(_:)), "")
        track.addItem(.separator())
        item(track, "Select Previous Track", #selector(MainWindowController.selectPreviousTrack(_:)), key(NSUpArrowFunctionKey), [])
        item(track, "Select Next Track", #selector(MainWindowController.selectNextTrack(_:)), key(NSDownArrowFunctionKey), [])
        track.addItem(.separator())
        item(track, "Magnetic", #selector(MainWindowController.toggleMagnetic(_:)), "g", [.command, .shift])
        track.addItem(.separator())
        item(track, "Lane Height", #selector(MainWindowController.cycleLaneHeight(_:)), "")
        item(track, "Expand Selected Track", #selector(MainWindowController.toggleExpandTrack(_:)), "")

        let process = submenu(main, "Process")
        for kind in ProcessKind.allCases {
            let i = item(process, kind.title + "…", #selector(MainWindowController.showProcess(_:)), "")
            i.representedObject = kind.rawValue
            if kind == .reverse || kind == .trimSilence { process.addItem(.separator()) }
        }

        let sequence = submenu(main, "Sequence")
        for (title, action) in sequenceCommands { item(sequence, title, action, "") }
        sequence.addItem(.separator())
        sequence.delegate = sequenceList
        item(sequence, "Next Transition", #selector(MainWindowController.nextTransition(_:)), key(NSRightArrowFunctionKey), [])
        item(sequence, "Previous Transition", #selector(MainWindowController.previousTransition(_:)), key(NSLeftArrowFunctionKey), [])
        sequence.addItem(.separator())
        item(sequence, "Move Up", #selector(MainWindowController.moveSequenceRowsUp(_:)), key(NSUpArrowFunctionKey), [.option])
        item(sequence, "Move Down", #selector(MainWindowController.moveSequenceRowsDown(_:)), key(NSDownArrowFunctionKey), [.option])
        item(sequence, "Extend Selection Up", #selector(MainWindowController.extendSequenceSelectionUp(_:)), key(NSUpArrowFunctionKey), [.shift])
        item(sequence, "Extend Selection Down", #selector(MainWindowController.extendSequenceSelectionDown(_:)), key(NSDownArrowFunctionKey), [.shift])
        sequence.addItem(.separator())
        item(sequence, "Edit Title", #selector(MainWindowController.editSequenceTitle(_:)), "\r", [])
        item(sequence, "Edit Gap", #selector(MainWindowController.editSequenceGap(_:)), "g", [])
        item(sequence, "Zoom to Track Start", #selector(MainWindowController.zoomSequenceStart(_:)), "s", [])
        item(sequence, "Zoom to Track End", #selector(MainWindowController.zoomSequenceEnd(_:)), "e", [])
        sequence.addItem(.separator())
        item(sequence, "Insert Side Break", #selector(MainWindowController.toggleSideBreak(_:)), "")
        item(sequence, "Match Loudness", #selector(MainWindowController.toggleMatchLoudness(_:)), "m", [])
        sequence.addItem(.separator())
        for (index, version) in SequenceVersion.allCases.enumerated() {
            item(sequence, "Play \(version.title)", #selector(MainWindowController.playSequenceVersion(_:)), "\(index + 1)", []).tag = index
        }
        item(sequence, "Switch Back", #selector(MainWindowController.toggleSequenceVersion(_:)), "v", [])
        sequence.addItem(.separator())
        item(sequence, "Replace File…", #selector(MainWindowController.replaceSequenceFile(_:)), "i", [.command, .shift])
        item(sequence, "Use File Name as Title", #selector(MainWindowController.useFileNameAsTitle(_:)), "")
        item(sequence, "Set Pre-master…", #selector(MainWindowController.setSequencePremaster(_:)), "")
        item(sequence, "Remove Pre-master", #selector(MainWindowController.removeSequencePremaster(_:)), "")
        item(sequence, "Set Clean…", #selector(MainWindowController.setSequenceClean(_:)), "")
        item(sequence, "Remove Clean", #selector(MainWindowController.removeSequenceClean(_:)), "")
        item(sequence, "Add Versions…", #selector(MainWindowController.addSequencePremasters(_:)), "")
        item(sequence, "Align Pre-master…", #selector(MainWindowController.alignSequencePremaster(_:)), "")
        item(sequence, "Align Clean…", #selector(MainWindowController.alignSequenceClean(_:)), "")
        item(sequence, "Confirm Alignment", #selector(MainWindowController.confirmSequenceAlignment(_:)), "")
        item(sequence, "Show in Finder", #selector(MainWindowController.showSequenceFileInFinder(_:)), "")

        let play = submenu(main, "Playback")
        item(play, "Play", #selector(MainWindowController.togglePlay(_:)), " ", [])
        item(play, "Play Reverse", #selector(MainWindowController.shuttleBackward(_:)), "j", [])
        item(play, "Stop", #selector(MainWindowController.stopTransport(_:)), "k", [])
        item(play, "Play Forward", #selector(MainWindowController.shuttleForward(_:)), "l", [])
        play.addItem(.separator())
        item(play, "Set Range Start", #selector(MainWindowController.setRangeIn(_:)), "i", [])
        item(play, "Set Range End", #selector(MainWindowController.setRangeOut(_:)), "o", [])
        item(play, "Clear Range", #selector(MainWindowController.clearRange(_:)), "x", [.option])
        play.addItem(.separator())
        item(play, "Record", #selector(MainWindowController.toggleRecord(_:)), "r", [])
        play.addItem(.separator())
        item(play, "Loop Playback", #selector(MainWindowController.toggleLoop(_:)), "l")
        item(play, "Click Moves Playhead", #selector(MainWindowController.toggleClickLocates(_:)), "p", [])
        play.addItem(.separator())
        item(play, "Go to Beginning", #selector(MainWindowController.goToStart(_:)), key(NSHomeFunctionKey), [])
        item(play, "Go to End", #selector(MainWindowController.goToEnd(_:)), key(NSEndFunctionKey), [])

        let window = submenu(main, "Window")
        item(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window

        let help = submenu(main, "Help")
        item(help, "Tape Help", #selector(AppDelegate.showHelp(_:)), "?")
        NSApp.helpMenu = help

        return main
    }

    /// The commands that make, rename and delete sequences, in the Sequence menu and the header pop-up.
    static let sequenceCommands: [(String, Selector)] = [
        ("New Sequence", #selector(MainWindowController.newSequence(_:))),
        ("Duplicate Sequence", #selector(MainWindowController.duplicateSequence(_:))),
        ("Rename Sequence…", #selector(MainWindowController.renameSequence(_:))),
        ("Delete Sequence…", #selector(MainWindowController.deleteSequence(_:))),
    ]

    private static let sequenceList = SequenceListMenu()

    private static func submenu(_ main: NSMenu, _ title: String) -> NSMenu {
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        holder.submenu = menu
        main.addItem(holder)
        return menu
    }

    @discardableResult
    private static func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                             _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = modifiers
        menu.addItem(i)
        return i
    }

    private static func key(_ functionKey: Int) -> String {
        String(Character(UnicodeScalar(UInt16(functionKey))!))
    }
}

/// One item per sequence after the commands, the shown one checked, while the project has two or more.
@MainActor
final class SequenceListMenu: NSObject, NSMenuDelegate {
    static let itemTag = 7700

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.tag == Self.itemTag { menu.removeItem(item) }
        let controller = NSApp.mainWindow?.windowController as? MainWindowController
            ?? NSApp.orderedWindows.lazy.compactMap { $0.windowController as? MainWindowController }.first
        guard let p = controller?.editor.document.project,
              p.sequences.count > 1 else { return }
        var at = MainMenu.sequenceCommands.count + 1
        for s in p.sequences {
            let item = NSMenuItem(title: s.name.isEmpty ? "Untitled" : s.name, action: #selector(MainWindowController.showSequenceItem(_:)),
                                  keyEquivalent: "")
            item.representedObject = s.id
            item.state = s.id == p.activeSequenceID ? .on : .off
            item.tag = Self.itemTag
            menu.insertItem(item, at: at)
            at += 1
        }
        let line = NSMenuItem.separator()
        line.tag = Self.itemTag
        menu.insertItem(line, at: at)
    }
}
