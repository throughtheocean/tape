import AppKit

/// Set from the main thread, read from the worker: whether the user pressed Cancel.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// A sheet for work that runs off the main thread: what it does, how far it is (a bar, or a spinning one when the
/// end is not known), and Cancel (Escape).
@MainActor
final class ProgressSheet: NSObject {
    let panel: NSPanel
    let flag = CancelFlag()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    init(title text: String) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 130), styleMask: [.titled, .docModalWindow],
                        backing: .buffered, defer: false)
        super.init()
        title.stringValue = text
        title.font = .boldSystemFont(ofSize: 13)
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        bar.style = .bar
        bar.isIndeterminate = true
        bar.minValue = 0
        bar.maxValue = 1
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // Cancel at the right edge, as in an alert.
        let buttons = NSStackView(views: [spacer, cancelButton])
        let stack = NSStackView(views: [title, bar, detail, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            title.widthAnchor.constraint(equalToConstant: 380),
            bar.widthAnchor.constraint(equalToConstant: 380),
            detail.widthAnchor.constraint(equalToConstant: 380),
            buttons.widthAnchor.constraint(equalToConstant: 380),
        ])
        stack.setCustomSpacing(16, after: detail)
        panel.contentView = content
    }

    var detailText: String { detail.stringValue }
    var fraction: Double? { bar.isIndeterminate ? nil : bar.doubleValue }

    /// `fraction` nil keeps the bar spinning.
    func update(_ text: String, fraction: Double? = nil) {
        detail.stringValue = text
        if let fraction {
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
            bar.doubleValue = fraction
        }
    }

    func begin(on window: NSWindow) {
        bar.startAnimation(nil)
        window.beginSheet(panel)
    }

    func end() {
        bar.stopAnimation(nil)
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
    }

    @objc func cancel(_ sender: Any?) {
        flag.cancel()
        cancelButton.isEnabled = false
        detail.stringValue = "Cancelling…"
    }
}
