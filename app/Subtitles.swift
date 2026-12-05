import AppKit

/// A short, click-through caption strip centred horizontally just below the
/// menu bar. `NSScreen.visibleFrame` already ends below the menu bar/notch, so
/// positioning against it keeps the strip clear of both.
final class SubtitlePanel: NSPanel {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 600, height: 26),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary,
                              .ignoresCycle]
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isMovable = false
        becomesKeyOnlyIfNeeded = false

        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        content.layer?.cornerRadius = 7
        content.layer?.masksToBounds = true
        contentView = content

        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(text: String, on screen: NSScreen?) {
        label.stringValue = text
        position(on: screen)
        orderFrontRegardless()
    }

    func hidePanel() {
        orderOut(nil)
    }

    private func position(on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        // Menu-bar height (24-ish points); visibleFrame is already below the
        // notch on machines that have one.
        let height = max(24, min(32, screen.frame.maxY - visible.maxY))
        let width = min(max(480, visible.width * 0.5), 900)
        let frame = NSRect(x: visible.midX - width / 2,
                           y: visible.maxY - height - 1,
                           width: width,
                           height: height)
        setFrame(frame, display: false)
    }
}
