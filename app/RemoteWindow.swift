import AppKit
import CoreImage
import Darwin

/// Small window showing the local remote URL and QR code.
final class RemoteWindowController: NSWindowController {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let urlField = NSTextField()
    private let ipField = NSTextField()
    private let qrView = NSImageView()
    private let toggle = NSButton(title: "Start", target: nil, action: nil)

    var onStart: (() -> String?)?
    var onStop: (() -> Void)?
    var isRunning: () -> Bool = { false }
    var url: () -> String = { "" }
    var ipURL: () -> String = { "" }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 500),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "Remote Access"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let content = NSView()
        window.contentView = content

        let heading = NSTextField(labelWithString: "Open this address on your phone")
        heading.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.stringValue = "Remote access is stopped."

        urlField.isEditable = false
        urlField.isSelectable = true
        urlField.isBordered = false
        urlField.drawsBackground = false
        urlField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        urlField.lineBreakMode = .byCharWrapping
        urlField.maximumNumberOfLines = 2

        ipField.isEditable = false
        ipField.isSelectable = true
        ipField.isBordered = false
        ipField.drawsBackground = false
        ipField.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        ipField.textColor = .secondaryLabelColor
        ipField.lineBreakMode = .byCharWrapping
        ipField.maximumNumberOfLines = 2
        ipField.stringValue = ""

        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.wantsLayer = true
        qrView.layer?.backgroundColor = NSColor.white.cgColor
        qrView.layer?.cornerRadius = 6

        toggle.target = self
        toggle.action = #selector(toggleServer)
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))

        for view in [heading, status, urlField, ipField, qrView, toggle, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }

        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            status.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            urlField.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            urlField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            urlField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            ipField.topAnchor.constraint(equalTo: urlField.bottomAnchor, constant: 4),
            ipField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            ipField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            qrView.topAnchor.constraint(equalTo: ipField.bottomAnchor, constant: 12),
            qrView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            qrView.widthAnchor.constraint(equalToConstant: 260),
            qrView.heightAnchor.constraint(equalToConstant: 260),

            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            toggle.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            toggle.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        if !isRunning() {
            _ = start()
        } else {
            refresh()
        }
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func start() -> String? {
        let error = onStart?()
        refresh(error: error)
        return error
    }

    @objc private func toggleServer() {
        if isRunning() {
            onStop?()
            refresh()
        } else {
            _ = start()
        }
    }

    @objc private func closeWindow() {
        window?.orderOut(nil)
    }

    private func refresh(error: String? = nil) {
        let running = isRunning()
        toggle.title = running ? "Stop" : "Start"
        if let error {
            status.stringValue = error
        } else {
            status.stringValue = running
                ? "Remote access is running. Local Mac audio is muted."
                : "Remote access is stopped."
        }
        let address = running ? url() : ""
        urlField.stringValue = address
        ipField.stringValue = running ? ipURL() : ""
        qrView.image = address.isEmpty ? nil : qrCode(address)
    }

    private func qrCode(_ string: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
