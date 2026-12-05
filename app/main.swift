import AppKit

// Menu-bar app built on AppKit: the Command Line Tools install here has no
// SwiftUIMacros plugin, so SwiftUI's @State/@Published are unavailable.

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var core: OpaquePointer?
    private var muted = false
    private var iconTimer: Timer?
    private var directory: DirectoryWindowController?
    private var dataWindow: DataWindowController?
    private var notedKey: String?
    private var lastLogged = ""
    private var lastPackets = 0
    private var lastPacketAt = Date.distantPast
    private var pulse = false
    private var receiving = false
    private var menuOpen = false
    private weak var menuSourceItem: NSMenuItem?
    private weak var menuCountsItem: NSMenuItem?
    private var rooms: [Room] = []
    private var roomsFor: String?
    private var roomsLoading = false
    private var gain: Double {
        get {
            let v = defaults.double(forKey: "gain")
            return v > 0 ? v : 12.0
        }
        set { defaults.set(newValue, forKey: "gain") }
    }

    private var defaults: UserDefaults { .standard }

    private var callsign: String {
        get { (defaults.string(forKey: "callsign") ?? "").uppercased() }
        set { defaults.set(newValue.uppercased(), forKey: "callsign") }
    }
    private var host: String {
        get { defaults.string(forKey: "host") ?? "153.127.50.48" }
        set { defaults.set(newValue, forKey: "host") }
    }
    private var port: Int {
        get { Int(defaults.string(forKey: "port") ?? "") ?? 42000 }
        set { defaults.set(String(newValue), forKey: "port") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        core = ysf_create("")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = icon("antenna.radiowaves.left.and.right.slash")
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self

        // The menu is a snapshot while open; these let the 0.5 s icon timer
        // refresh the live entries in place instead of waiting for a reopen.
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidBeginTracking),
            name: NSMenu.didBeginTrackingNotification, object: statusItem.menu)
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidEndTracking),
            name: NSMenu.didEndTrackingNotification, object: statusItem.menu)

        iconTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshIcon()
        }
        RunLoop.main.add(iconTimer!, forMode: .common)

        // Load the host list early so the menu can show reflector names rather
        // than bare addresses (and the directory is ready when opened).
        DirectoryStore.shared.load {}
    }

    /// Reflector name for the current address, when the directory knows it.
    private var reflectorLabel: String? {
        DirectoryStore.shared.reflector(forKey: "\(host):\(port)")?.label
    }

    /// A menu item title with a dim, monospaced second line (address).
    private func twoLineTitle(_ top: String, _ bottom: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: top + "\n", attributes: [
            .font: NSFont.menuFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
        ]))
        out.append(NSAttributedString(string: bottom, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return out
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let core { ysf_destroy(core) }
    }

    private func icon(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "StringsX")
        image?.isTemplate = true
        return image
    }

    /// Connected icon at a fixed canvas size. The "inverted" variant draws an
    /// adaptive pill behind the symbol and knocks the glyph out of it, so it
    /// reads as a reverse-video flash (white pill in dark mode, dark in light).
    private func connectedIcon(inverted: Bool) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                                   accessibilityDescription: "StringsX")?
                .withSymbolConfiguration(config) else { return nil }
        let pad: CGFloat = 2
        let size = NSSize(width: ceil(symbol.size.width) + pad * 2,
                          height: ceil(symbol.size.height) + pad * 2)
        let image = NSImage(size: size, flipped: false) { rect in
            let glyph = rect.insetBy(dx: pad, dy: pad)
            if inverted {
                NSColor.labelColor.setFill()
                let r = min(4.0, rect.height / 2)
                NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
                symbol.draw(in: glyph, from: .zero, operation: .destinationOut,
                            fraction: 1.0)
            } else {
                symbol.draw(in: glyph, from: .zero, operation: .sourceOver,
                            fraction: 1.0)
            }
            return true
        }
        image.isTemplate = !inverted
        return image
    }

    private func text(_ fn: (OpaquePointer?, UnsafeMutablePointer<CChar>?, Int32) -> Void) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        fn(core, &buf, 256)
        return String(cString: buf)
    }

    private var running: Bool { core != nil && ysf_is_running(core) != 0 }

    @objc private func menuDidBeginTracking() { menuOpen = true }
    @objc private func menuDidEndTracking() { menuOpen = false }

    /// A compact activity line with a fixed width, so the menu does not
    /// resize as counters change.
    private func activityTitle(_ receiving: Bool) -> NSAttributedString {
        let base = receiving ? "● receiving" : "○ idle"
        let padded = base + String(repeating: "\u{2007}",
                                   count: max(0, 12 - base.count))
        return NSAttributedString(string: padded, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: receiving ? NSColor.systemGreen : NSColor.secondaryLabelColor,
        ])
    }

    /// Last-heard line padded to a fixed width, so callsign length does not
    /// change the menu width.
    private func lastHeardTitle(_ source: String) -> NSAttributedString {
        let base = source.isEmpty ? "Last heard: no station yet" : "Last heard: \(source)"
        let padded = base + String(repeating: "\u{2007}",
                                   count: max(0, 28 - base.count))
        return NSAttributedString(string: padded, attributes: [
            .font: NSFont.menuFont(ofSize: 13),
        ])
    }

    /// Update the visible menu's dynamic rows while it is open.
    private func updateLiveMenu() {
        guard running else { return }
        if let item = menuSourceItem {
            let title = lastHeardTitle(text(ysf_get_source))
            if item.attributedTitle?.string != title.string { item.attributedTitle = title }
        }
        if let item = menuCountsItem {
            let title = activityTitle(receiving)
            if item.attributedTitle?.string != title.string { item.attributedTitle = title }
        }
    }

    private func refreshIcon() {
        let packets = running ? Int(ysf_get_packets(core)) : 0
        let frames = running ? Int(ysf_get_frames(core)) : 0

        // Activity is "receiving" for a short while after the last datagram, so
        // the icon pulses instead of showing a number that jumps around.
        if packets > lastPackets { lastPacketAt = Date() }
        lastPackets = packets
        receiving = running && Date().timeIntervalSince(lastPacketAt) < 1.5

        // Remember reflectors we actually hear, for the directory's "Heard" column.
        if running, packets > 0 {
            let key = "\(host):\(port)"
            if notedKey != key {
                notedKey = key
                HeardStore.shared.note(key)
            }
            // Log each new source callsign once, in the Last Heard tab.
            let src = text(ysf_get_source)
            if !src.isEmpty && src != lastLogged {
                lastLogged = src
                LastHeardStore.shared.append(key: key, call: src,
                                             dgid: Int(ysf_get_dgid(core)))
                if let w = dataWindow, w.isShowing { w.reloadLastHeard() }
            }
        }

        let image: NSImage?
        if !running {
            image = icon("antenna.radiowaves.left.and.right.slash")
        } else if receiving {
            pulse.toggle()
            image = connectedIcon(inverted: pulse)
        } else {
            image = connectedIcon(inverted: false)
        }
        statusItem.button?.image = image
        statusItem.button?.toolTip = running
            ? "\(packets) datagrams · \(frames) frames" : nil
        if menuOpen { updateLiveMenu() }
    }

    private func start(host h: String, port p: Int) {
        let call = callsign
        guard !call.isEmpty else {
            prompt(title: "Callsign required", message: "Enter your amateur callsign first.",
                   current: callsign) { self.callsign = $0 }
            return
        }
        if running { ysf_stop(core) }
        if let old = core { ysf_destroy(old) }
        core = ysf_create(call)
        ysf_set_delay(core, 3)
        ysf_set_gain(core, Float(gain))
        notedKey = nil
        lastLogged = ""
        lastPackets = 0
        lastPacketAt = .distantPast
        pulse = false
        // Default room unless this reflector has a previously chosen one.
        if let saved = defaults.object(forKey: "room.\(h):\(p)") as? Int {
            ysf_set_room(core, Int32(saved))
        }
        rooms = []
        roomsFor = nil
        if ysf_start(core, h, Int32(p)) != 0 {
            let alert = NSAlert()
            alert.messageText = "Cannot connect"
            alert.informativeText = "Check the host and port."
            alert.runModal()
        } else {
            ensureRooms()
        }
        refreshIcon()
    }

    @objc private func toggleConnection() {
        if running {
            ysf_stop(core)
            notedKey = nil
            statusItem.menu?.update()
            refreshIcon()
            return
        }
        start(host: host, port: port)
    }

    // Start this as soon as we connect, not when the menu is first opened, so
    // the room list is ready by the time it is looked at.
    private func ensureRooms() {
        if roomsLoading || roomsFor == host { return }
        roomsLoading = true
        rooms = []
        let wanted = host
        DirectoryStore.shared.loadRooms(host: wanted) { [weak self] list in
            guard let self else { return }
            self.roomsLoading = false
            guard self.host == wanted else { return }
            self.rooms = list
            // A stale menu would keep saying "no room list"; refresh it in place.
            self.statusItem.menu?.update()
            // Empty usually means a transient failure: allow a retry next time.
            self.roomsFor = list.isEmpty ? nil : wanted
        }
    }

    @objc private func selectGain(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        gain = value
        if let core { ysf_set_gain(core, Float(value)) }
        statusItem.menu?.update()
    }

    @objc private func selectRoom(_ sender: NSMenuItem) {
        guard let dgid = sender.representedObject as? Int, let core else { return }
        defaults.set(dgid, forKey: "room.\(host):\(port)")
        ysf_set_room(core, Int32(dgid))
        statusItem.menu?.update()
    }

    @objc private func openDirectory() {
        if directory == nil { directory = DirectoryWindowController() }
        directory?.show(preselect: "\(host):\(port)") { [weak self] reflector in
            guard let self else { return }
            // Pressing Connect for the reflector we are already on would open a
            // second session on the server while the first one times out.
            if self.running && self.host == reflector.host && self.port == reflector.port {
                return
            }
            self.host = reflector.host
            self.port = reflector.port
            self.start(host: reflector.host, port: reflector.port)
        }
    }

    @objc private func openData() {
        if dataWindow == nil { dataWindow = DataWindowController() }
        dataWindow?.show(host: host)
    }

    @objc private func toggleMute() {
        muted.toggle()
        if let core { ysf_set_muted(core, muted ? 1 : 0) }
    }

    @objc private func editCallsign() {
        prompt(title: "Callsign", message: "Your station callsign (kept in local preferences).",
               current: callsign) { self.callsign = $0 }
    }

    @objc private func editHost() {
        prompt(title: "Reflector", message: "host and port, e.g. 153.127.50.48 42000",
               current: "\(host) \(port)") { value in
            let parts = value.split(separator: " ").map(String.init)
            if let h = parts.first, !h.isEmpty { self.host = h }
            if parts.count > 1, let p = Int(parts[1]) { self.port = p }
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func prompt(title: String, message: String, current: String,
                        apply: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let value = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { apply(value) }
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = running ? text(ysf_get_status) : "idle"
        let source = running ? text(ysf_get_source) : ""
        let packets = running ? Int(ysf_get_packets(core)) : 0
        let frames = running ? Int(ysf_get_frames(core)) : 0

        let head = NSMenuItem(title: "StringsX — \(status)", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)

        if running {
            // Active reflector indicator: read-only, name above and address
            // below. Changing it is done from the "Set Reflector" entry.
            let ref = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            ref.attributedTitle = twoLineTitle(reflectorLabel ?? host,
                                               "\(host):\(port)")
            ref.isEnabled = false
            ref.toolTip = "Active reflector"
            menu.addItem(ref)

            let src = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            src.attributedTitle = lastHeardTitle(source)
            src.isEnabled = false
            menuSourceItem = src
            menu.addItem(src)
            let counts = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            counts.attributedTitle = activityTitle(receiving)
            counts.isEnabled = false
            counts.toolTip = "\(packets) datagrams · \(frames) frames"
            menuCountsItem = counts
            menu.addItem(counts)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: running ? "Disconnect" : "Connect",
                                action: #selector(toggleConnection), keyEquivalent: ""))
        let mute = NSMenuItem(title: muted ? "Unmute" : "Mute",
                              action: #selector(toggleMute), keyEquivalent: "")
        mute.isEnabled = running
        menu.addItem(mute)

        if running {
            let volumeMenu = NSMenu()
            for level in [1.0, 2.0, 4.0, 8.0, 12.0, 16.0, 24.0, 32.0] {
                let item = NSMenuItem(title: "\(Int(level))×", action: #selector(selectGain(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = level
                item.state = abs(gain - level) < 0.01 ? .on : .off
                volumeMenu.addItem(item)
            }
            let volumeItem = NSMenuItem(title: "Volume: \(Int(gain))×", action: nil,
                                        keyEquivalent: "")
            volumeItem.submenu = volumeMenu
            menu.addItem(volumeItem)
        }

        menu.addItem(.separator())

        // "Set Reflector" is an action; the current (or last, when idle)
        // reflector is shown read-only inside it.
        let reflectorItem = NSMenuItem(title: "Set Reflector", action: nil,
                                       keyEquivalent: "")
        let reflectorMenu = NSMenu()
        let currentItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        currentItem.attributedTitle = twoLineTitle(reflectorLabel ?? host,
                                                   "\(host):\(port)")
        currentItem.isEnabled = false
        reflectorMenu.addItem(currentItem)
        reflectorMenu.addItem(.separator())
        let choose = NSMenuItem(title: "Choose Reflector…",
                                action: #selector(openDirectory), keyEquivalent: "r")
        choose.target = self
        reflectorMenu.addItem(choose)
        let manual = NSMenuItem(title: "Enter Address…",
                                action: #selector(editHost), keyEquivalent: "")
        manual.target = self
        reflectorMenu.addItem(manual)
        reflectorItem.submenu = reflectorMenu
        menu.addItem(reflectorItem)

        // Room sits directly below the reflector: same server -> room hierarchy.
        let roomItem = NSMenuItem(title: "Set Room", action: nil, keyEquivalent: "")
        let roomMenu = NSMenu()
        if !running {
            let placeholder = NSMenuItem(title: "Not connected", action: nil,
                                         keyEquivalent: "")
            placeholder.isEnabled = false
            roomMenu.addItem(placeholder)
            roomItem.isEnabled = false
        } else {
            ensureRooms()
            let current = Int(ysf_get_room(core))
            if rooms.isEmpty {
                let msg = roomsLoading ? "Loading rooms…" : "No room list for this reflector"
                let placeholder = NSMenuItem(title: msg, action: nil, keyEquivalent: "")
                placeholder.isEnabled = false
                roomMenu.addItem(placeholder)
            }
            for r in rooms {
                let item = NSMenuItem(title: "\(r.dgid)  \(r.name)",
                                      action: #selector(selectRoom(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.dgid
                item.state = r.dgid == current ? .on : .off
                item.toolTip = r.description
                roomMenu.addItem(item)
            }
            roomItem.title = rooms.first(where: { $0.dgid == current })
                .map { "Set Room: \($0.name)" }
                ?? (current >= 0 ? "Set Room: DG-ID \(current)" : "Set Room: default")
        }
        roomItem.submenu = roomMenu
        menu.addItem(roomItem)

        menu.addItem(NSMenuItem(title: "Data & Log", action: #selector(openData),
                                keyEquivalent: ""))
        let callItem = NSMenuItem(title: "Callsign: \(callsign.isEmpty ? "—" : callsign)",
                                  action: #selector(editCallsign), keyEquivalent: "")
        menu.addItem(callItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
