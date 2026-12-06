import AppKit

/// A clipped, single-line view that scrolls its text left like a news ticker
/// once it is wider than the available space.
final class TickerView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var textWidth: CGFloat = 0
    private var labelHeight: CGFloat = 0
    private var offset: CGFloat = 0
    private var timer: Timer?
    private var lastText = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.isBordered = false
        label.drawsBackground = false
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setText(_ text: String) {
        let continuation = !lastText.isEmpty && text.hasPrefix(lastText)
        if !continuation { offset = 0 }
        lastText = text
        label.stringValue = text
        let size = label.intrinsicContentSize
        textWidth = max(0, size.width)
        labelHeight = max(0, size.height)
        if text.isEmpty {
            stop()
            offset = 0
        }
        updateFrame()
        if bounds.width > 1, textWidth > bounds.width {
            start()
        } else {
            stop()
            offset = 0
            updateFrame()
        }
    }

    func clear() {
        lastText = ""
        label.stringValue = ""
        textWidth = 0
        offset = 0
        stop()
    }

    override func layout() {
        super.layout()
        updateFrame()
        if textWidth <= bounds.width {
            offset = 0
            stop()
            updateFrame()
        } else if bounds.width > 1 {
            start()
        }
    }

    private func updateFrame() {
        let height = labelHeight > 0 ? labelHeight : bounds.height
        let width = max(textWidth, bounds.width)
        label.frame = NSRect(x: -offset, y: (bounds.height - height) / 2,
                             width: width, height: height)
    }

    private func start() {
        guard timer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
            [weak self] _ in self?.step()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func step() {
        let limit = max(0, textWidth - bounds.width)
        if offset >= limit {
            stop()
            return
        }
        offset = min(limit, offset + 1.2)  // about 72 points/second
        updateFrame()
    }
}

/// A short, click-through caption strip centred horizontally just below the
/// menu bar. `NSScreen.visibleFrame` already ends below the menu bar/notch, so
/// positioning against it keeps the strip clear of both.
final class SubtitlePanel: NSPanel {
    private let stationLabel = NSTextField(labelWithString: "")
    private let ticker = TickerView()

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

        stationLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        stationLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        stationLabel.lineBreakMode = .byTruncatingTail
        stationLabel.maximumNumberOfLines = 1
        stationLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stationLabel)

        ticker.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(ticker)

        NSLayoutConstraint.activate([
            stationLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stationLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            stationLabel.widthAnchor.constraint(equalToConstant: 78),

            ticker.leadingAnchor.constraint(equalTo: stationLabel.trailingAnchor, constant: 8),
            ticker.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            ticker.topAnchor.constraint(equalTo: content.topAnchor),
            ticker.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(station: String, text: String, on screen: NSScreen?) {
        stationLabel.stringValue = station
        position(on: screen)
        contentView?.layoutSubtreeIfNeeded()
        ticker.setText(text)
        orderFrontRegardless()
    }

    /// Keep the station pinned but remove the current text, e.g. when another
    /// station starts talking.
    func clear(station: String) {
        stationLabel.stringValue = station
        ticker.clear()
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
        let width = visible.width * 0.5
        let frame = NSRect(x: visible.midX - width / 2,
                           y: visible.maxY - height - 1,
                           width: width,
                           height: height)
        setFrame(frame, display: false)
    }
}
