import AppKit
import Combine
import TapeCore

enum TimeDisplay: String, CaseIterable, Identifiable {
    case timecode, milliseconds, samples
    var id: String { rawValue }

    var label: String {
        switch self {
        case .timecode: return "Timecode"
        case .milliseconds: return "Milliseconds"
        case .samples: return "Samples"
        }
    }
}

/// Which reading the loudness meter shows.
/// What the input plays on the output while monitoring.
enum InputMonitoring: String, CaseIterable {
    case off, through

    var title: String { self == .off ? "Monitor Off" : "Monitor Through" }
}

enum LoudnessMode: String, CaseIterable {
    case momentary, shortTerm, integrated

    var title: String {
        switch self {
        case .momentary: return "Momentary"
        case .shortTerm: return "Short Term"
        case .integrated: return "Integrated"
        }
    }

    var next: LoudnessMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// User settings persisted in `UserDefaults`.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard

    static let frameRates: [Double] = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60]

    @Published var timeDisplay: TimeDisplay {
        didSet { defaults.set(timeDisplay.rawValue, forKey: "timeDisplay") }
    }

    @Published var frameRate: Double {
        didSet { defaults.set(frameRate, forKey: "frameRate") }
    }

    @Published var accentHex: UInt32 {
        didSet { defaults.set(Int(accentHex), forKey: "accentColor") }
    }

    @Published var inspectorVisible: Bool {
        didSet { defaults.set(inspectorVisible, forKey: "inspectorVisible") }
    }

    /// Range edges (and in M3 trims and marks) snap to the nearest zero crossing.
    @Published var snapToZeroCrossing: Bool {
        didSet { defaults.set(snapToZeroCrossing, forKey: "snapToZeroCrossing") }
    }

    @Published var loudnessMode: LoudnessMode {
        didSet { defaults.set(loudnessMode.rawValue, forKey: "loudnessMode") }
    }

    /// Target line on the loudness meter in LUFS; 0 means no target.
    @Published var loudnessTarget: Double {
        didSet { defaults.set(loudnessTarget, forKey: "loudnessTarget") }
    }

    static let loudnessTargets: [Double] = [0, -14, -16, -23]

    // MARK: Record settings

    /// UID of the chosen input device; empty means no input.
    @Published var recordDeviceUID: String? {
        didSet { defaults.set(recordDeviceUID, forKey: "recordDeviceUID") }
    }

    /// Zero based device channels, one or two.
    @Published var recordChannels: [Int] {
        didSet { defaults.set(recordChannels, forKey: "recordChannels") }
    }

    @Published var recordContainer: AudioContainer {
        didSet { defaults.set(recordContainer.rawValue, forKey: "recordContainer") }
    }

    @Published var recordSampleFormat: SampleFormat {
        didSet { defaults.set(recordSampleFormat.rawValue, forKey: "recordSampleFormat") }
    }

    /// 0 to 60 seconds.
    @Published var preRollSeconds: Double {
        didSet { defaults.set(preRollSeconds, forKey: "preRollSeconds") }
    }

    /// Off, or the selected input channels routed to the output through the engine.
    @Published var inputMonitoring: InputMonitoring {
        didSet { defaults.set(inputMonitoring.rawValue, forKey: "inputMonitoring") }
    }

    /// When the playhead is inside a region at R: place the recording right after that region
    /// instead of at the end of the document.
    @Published var recordSnapAfterRegion: Bool {
        didSet { defaults.set(recordSnapAfterRegion, forKey: "recordSnapAfterRegion") }
    }

    // MARK: Edit settings

    static let defaultFadeChoices: [Double] = [2, 5, 10, 20, 50, 100, 250, 500]
    static let nudgeChoices: [Double] = [1, 10, 100]
    static let crossfadeChoices: [Double] = [5, 10, 20, 50]

    /// Whether a click in the timeline moves the playhead, per view. Off: only the ruler or Option-click does.
    @Published var clickLocatesSingle: Bool {
        didSet { defaults.set(clickLocatesSingle, forKey: "clickLocatesSingle") }
    }

    @Published var clickLocatesMulti: Bool {
        didSet { defaults.set(clickLocatesMulti, forKey: "clickLocatesMulti") }
    }

    /// Compare view: a click in a square's waveform also moves the playhead; the header only switches.
    @Published var clickLocatesCompare: Bool {
        didSet { defaults.set(clickLocatesCompare, forKey: "clickLocatesCompare") }
    }

    /// Cut Out crossfades the join (and fades the edges when the gap stays).
    @Published var crossfadeCuts: Bool {
        didSet { defaults.set(crossfadeCuts, forKey: "crossfadeCuts") }
    }

    /// Length of that crossfade, in ms.
    @Published var crossfadeMs: Double {
        didSet { defaults.set(crossfadeMs, forKey: "crossfadeMs") }
    }

    /// Length the F key gives both ends of the selected regions, in ms.
    @Published var defaultFadeMs: Double {
        didSet { defaults.set(defaultFadeMs, forKey: "defaultFadeMs") }
    }

    /// Step of the , and . keys, in ms.
    @Published var nudgeMs: Double {
        didSet { defaults.set(nudgeMs, forKey: "nudgeMs") }
    }

    /// Next and Previous Transition start this many seconds before the end of a track.
    @Published var transitionPreRoll: Double {
        didSet { defaults.set(transitionPreRoll, forKey: "transitionPreRoll") }
    }

    static let transitionPreRollChoices: [Double] = [3, 5, 10, 15, 20, 30]

    // MARK: Export settings

    var exportSettings: ExportSettings {
        get {
            defaults.data(forKey: "exportSettings").flatMap { try? JSONDecoder().decode(ExportSettings.self, from: $0) }
                ?? ExportSettings()
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "exportSettings") }
    }

    var exportPattern: String {
        get { defaults.string(forKey: "exportPattern") ?? Exporter.defaultPattern }
        set { defaults.set(newValue, forKey: "exportPattern") }
    }

    var stemPattern: String {
        get { defaults.string(forKey: "stemPattern") ?? Exporter.defaultStemPattern }
        set { defaults.set(newValue, forKey: "stemPattern") }
    }

    /// Id of the last chosen hardware preset; nil for none.
    var exportPresetID: String? {
        get { defaults.string(forKey: "exportPresetID") }
        set { defaults.set(newValue, forKey: "exportPresetID") }
    }

    var inspectorWidth: Double {
        get { (defaults.object(forKey: "inspectorWidth") as? Double) ?? 280 }
        set { defaults.set(newValue, forKey: "inspectorWidth") }
    }

    var accentColor: NSColor { NSColor(hex: accentHex) }

    /// Paths of documents open at quit or crash, reopened on launch.
    var openDocuments: [String] {
        get { defaults.stringArray(forKey: "openDocuments") ?? [] }
        set { defaults.set(newValue, forKey: "openDocuments") }
    }

    private init() {
        timeDisplay = TimeDisplay(rawValue: defaults.string(forKey: "timeDisplay") ?? "") ?? .timecode
        let rate = defaults.double(forKey: "frameRate")
        frameRate = rate > 0 ? rate : 25
        let hex = defaults.object(forKey: "accentColor") as? Int
        accentHex = UInt32(hex ?? 0x3B82F6)
        inspectorVisible = defaults.object(forKey: "inspectorVisible") as? Bool ?? false
        snapToZeroCrossing = defaults.object(forKey: "snapToZeroCrossing") as? Bool ?? true
        loudnessMode = LoudnessMode(rawValue: defaults.string(forKey: "loudnessMode") ?? "") ?? .shortTerm
        loudnessTarget = defaults.object(forKey: "loudnessTarget") as? Double ?? -14
        recordDeviceUID = defaults.string(forKey: "recordDeviceUID")
        recordChannels = (defaults.array(forKey: "recordChannels") as? [Int]) ?? [0, 1]
        recordContainer = AudioContainer(rawValue: defaults.string(forKey: "recordContainer") ?? "") ?? .wav
        recordSampleFormat = SampleFormat(rawValue: defaults.string(forKey: "recordSampleFormat") ?? "") ?? .int24
        preRollSeconds = defaults.object(forKey: "preRollSeconds") as? Double ?? 10
        recordSnapAfterRegion = defaults.object(forKey: "recordSnapAfterRegion") as? Bool ?? false
        inputMonitoring = InputMonitoring(rawValue: defaults.string(forKey: "inputMonitoring") ?? "") ?? .off
        defaultFadeMs = defaults.object(forKey: "defaultFadeMs") as? Double ?? 10
        nudgeMs = defaults.object(forKey: "nudgeMs") as? Double ?? 10
        transitionPreRoll = defaults.object(forKey: "transitionPreRoll") as? Double ?? 10
        crossfadeCuts = defaults.object(forKey: "crossfadeCuts") as? Bool ?? true
        clickLocatesSingle = defaults.object(forKey: "clickLocatesSingle") as? Bool ?? true
        clickLocatesMulti = defaults.object(forKey: "clickLocatesMulti") as? Bool ?? false
        clickLocatesCompare = defaults.object(forKey: "clickLocatesCompare") as? Bool ?? true
        crossfadeMs = defaults.object(forKey: "crossfadeMs") as? Double ?? 10
    }
}
