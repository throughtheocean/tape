import AppKit

/// Where this build came from, as `scripts/stamp-build.sh` wrote it into the Info.plist.
enum BuildInfo {
    private static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    static var version: String { info["CFBundleShortVersionString"] as? String ?? "?" }
    /// The number of commits on the branch.
    static var build: String { info["CFBundleVersion"] as? String ?? "?" }
    static var commit: String? { info["TapeCommit"] as? String }
    static var date: String? { info["TapeBuildDate"] as? String }
    /// Tracked files had uncommitted changes when it was built.
    static var modified: Bool { info["TapeModified"] as? Bool ?? false }

    /// "Commit 1a2b3c4, modified" and "Built 2026-11-26 21:58", one per line.
    static var details: String {
        var lines: [String] = []
        if let commit { lines.append("Commit \(commit)" + (modified ? ", modified" : "")) }
        if let date { lines.append("Built \(date)") }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func showAboutPanel() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let credits = NSAttributedString(string: details, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ])
        NSApp.orderFrontStandardAboutPanel(options: [
            // "Version <applicationVersion> (<version>)".
            .applicationVersion: version,
            .version: build,
            .credits: credits,
        ])
    }
}
