import SwiftUI
import TapeCore

/// Play, loop, timecode, session rate and zoom.
struct TransportPanel: View {
    @ObservedObject var editor: EditorController
    @ObservedObject var document: TapeDocument
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        HStack(spacing: 14) {
            Button(action: editor.togglePlay) {
                Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .help("Play / Pause (Space)")

            Toggle(isOn: Binding(get: { editor.loopEnabled }, set: { _ in editor.toggleLoop() })) {
                Image(systemName: "repeat")
                    .foregroundStyle(editor.loopEnabled ? Color.white : Color.primary)
            }
            .toggleStyle(.button)
            .help("Loop the range, else the selected regions, else everything (Command L)")

            Toggle(isOn: Binding(get: { editor.clickLocates }, set: { editor.clickLocates = $0 })) {
                Image(systemName: "cursorarrow.click")
                    .foregroundStyle(editor.clickLocates ? Color.white : Color.primary)
            }
            .toggleStyle(.button)
            .disabled(editor.sequenceMode)
            .help(editor.compare
                  ? (editor.clickLocates
                     ? "Clicks in a waveform switch to that version and move the playhead; the header only switches (P)."
                     : "Clicks only switch versions; the bar or Option-click moves the playhead (P).")
                  : (editor.clickLocates
                     ? "Clicks in the timeline move the playhead (P). Remembered for each view."
                     : "Clicks only select; the ruler or Option-click moves the playhead (P). Remembered for each view."))

            if editor.sequenceMode {
                Button { editor.matchLoudness.toggle() } label: {
                    Text(editor.matchLoudness ? "Match Loudness On" : "Match Loudness")
                        .font(.system(size: 11, weight: editor.matchLoudness ? .semibold : .regular))
                        .foregroundStyle(editor.matchLoudness ? Color.black : Color.tapeSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(editor.matchLoudness ? Color(nsColor: Theme.accent) : Color.tapeControl))
                }
                .buttonStyle(.plain)
                .disabled(document.sequence.entries.isEmpty)
                .help("Hear every track at the loudness of the quietest (M). Listening only: the export is not changed.")
            } else {
                Button("Split") { editor.blade() }
                    .font(.system(size: 11))
                    .disabled(editor.project.regions.isEmpty || editor.compare)
                    .help("Split the regions at the playhead, or at both edges of the marked range (Command B)")

                Button("Cut Out") { editor.removeRange(ripple: true) }
                    .font(.system(size: 11))
                    .disabled(!editor.canRemoveRange || editor.compare)
                    .help("Cut the marked audio out and close the gap (Delete). Drag inside a waveform to mark.")
            }

            TimecodeReadout(clock: editor.clock, editor: editor)

            if editor.isPlaying, editor.speed != 1 {
                Text(editor.speed > 0 ? "\(editor.speed)x" : "-\(abs(editor.speed))x")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color(nsColor: Theme.accent))
            }

            Spacer(minLength: 8)

            Picker("", selection: Binding(get: { editor.viewMode }, set: { editor.viewMode = $0 })) {
                Text("Single").tag(EditorController.ViewMode.single)
                Text("Multi").tag(EditorController.ViewMode.multi)
                Text("Compare").tag(EditorController.ViewMode.compare)
                Text("Sequence").tag(EditorController.ViewMode.sequence)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Single, multitrack, version compare or sequence view (Shift Command M, Shift Command C, Shift Command R)")

            if editor.sequenceMode {
                Picker("", selection: $editor.sequenceVersion) {
                    ForEach(SequenceVersion.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("What the whole sequence plays and shows (1, 2, 3; V switches back). Switching while playing stays on "
                      + "the beat. A row without a clean plays its pre-master on Clean, or its master if it has neither.")
            }

            if editor.sequenceMode {
                Button("Export Pre-master…") { NSApp.sendAction(#selector(MainWindowController.showExport(_:)), to: nil, from: nil) }
                    .font(.system(size: 11))
                    .disabled(document.sequence.entries.isEmpty)
                    .help("Export the pre-masters, the clean versions and the tracklist (Command E)")
            } else {
                Picker("", selection: Binding(get: { editor.selectedTrackID },
                                              set: { editor.selectTrack($0, header: false); editor.revealSelectedLane() })) {
                    ForEach(document.project.tracks) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 120)
                .disabled(document.project.tracks.count < 2 || editor.compare)
                .help("Track shown in the single view")

                Toggle(isOn: $editor.onlyTrack) {
                    Text("Only")
                        .font(.system(size: 11, weight: editor.onlyTrack ? .semibold : .regular))
                        .foregroundStyle(editor.onlyTrack ? Color.black : Color.tapeSecondary)
                        .padding(.horizontal, 4)
                }
                .toggleStyle(.button)
                .tint(Color(nsColor: Theme.accent))
                .disabled(editor.multitrack || editor.compare)
                .help("Hear only the shown track (Option S). Playback only: mute, solo and export are not changed.")
            }

            Toggle(isOn: Binding(get: { editor.selectedTrack.magnetic },
                                 set: { _ in editor.toggleMagnetic(editor.selectedTrackID) })) {
                Image(nsImage: MagnetIcon.image(size: 12, on: editor.selectedTrack.magnetic))
                    .padding(.horizontal, 1)
            }
            .toggleStyle(.button)
            .tint(Color(nsColor: Theme.accent))
            .disabled(editor.multitrack || editor.compare || editor.sequenceMode)
            .help("Magnetic track (Shift Command G): no gaps, dragging reorders, trims ripple")

            Spacer(minLength: 8)

            Text(rateText)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(Color.tapeSecondary)
                .help(editor.sequenceMode ? "Playback rate of the sequence: the rate most tracks have. Others are converted for listening only."
                      : "Session rate")

            ZoomSlider(zoom: editor.zoom, editor: editor)
                .frame(width: 140)
                .disabled(editor.sequenceMode)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.tapeChrome)
    }

    private var rateText: String {
        if editor.sequenceMode {
            guard let rate = document.sequence.playbackRate else { return "No audio" }
            let khz = rate / 1000
            return (khz == khz.rounded() ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)) + "  Sequence"
        }
        guard let rate = document.project.sessionRate else { return "No audio" }
        let khz = rate / 1000
        let rateString = khz == khz.rounded() ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)
        let ch = document.project.mixChannelCount
        return "\(rateString)  \(ch == 1 ? "Mono" : ch == 2 ? "Stereo" : "\(ch) ch")"
    }
}

private struct TimecodeReadout: View {
    @ObservedObject var clock: PlayheadClock
    let editor: EditorController
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        Menu {
            Picker("Display", selection: $settings.timeDisplay) {
                ForEach(TimeDisplay.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Frame Rate", selection: $settings.frameRate) {
                ForEach(AppSettings.frameRates, id: \.self) { r in
                    Text(r == r.rounded() ? String(format: "%.0f fps", r) : String(format: "%.3g fps", r)).tag(r)
                }
            }
        } label: {
            Text(TimeFormat(display: settings.timeDisplay, frameRate: settings.frameRate, sampleRate: editor.transportRate)
                .string(clock.position))
                .font(.system(size: 22, weight: .light).monospacedDigit())
                .foregroundStyle(.white)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Click to change the time display")
    }
}

private struct ZoomSlider: View {
    @ObservedObject var zoom: ZoomState
    let editor: EditorController

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "minus.magnifyingglass").foregroundStyle(Color.tapeSecondary)
            Slider(value: Binding(get: { zoom.normalized }, set: { editor.setZoomNormalized($0) }), in: 0...1)
                .controlSize(.small)
            Image(systemName: "plus.magnifyingglass").foregroundStyle(Color.tapeSecondary)
        }
        .help("Zoom (Command scroll, pinch, Shift Z to fit)")
    }
}
