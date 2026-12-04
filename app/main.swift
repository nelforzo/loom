import AppKit

// Menu-bar app built on AppKit: the Command Line Tools install here has no
// SwiftUIMacros plugin, so SwiftUI's @State/@Published are unavailable.

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var core: OpaquePointer?
    private var muted = false
    private var iconTimer: Timer?
    private var directory: DirectoryWindowController?
    private var notedKey: String?
    private var rooms: [Room] = []
    private var roomsFor: String?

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

        iconTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshIcon()
        }
        RunLoop.main.add(iconTimer!, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let core { ysf_destroy(core) }
    }

    private func icon(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "StringsX")
        image?.isTemplate = true
        return image
    }

    private func text(_ fn: (OpaquePointer?, UnsafeMutablePointer<CChar>?, Int32) -> Void) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        fn(core, &buf, 256)
        return String(cString: buf)
    }

    private var running: Bool { core != nil && ysf_is_running(core) != 0 }

    private func refreshIcon() {
        // Remember reflectors we actually hear, for the directory's "Heard" column.
        if running, ysf_get_packets(core) > 0 {
            let key = "\(host):\(port)"
            if notedKey != key {
                notedKey = key
                HeardStore.shared.note(key)
            }
        }
        let name: String
        if running && text(ysf_get_status) == "listening" {
            name = "antenna.radiowaves.left.and.right"
        } else if running {
            name = "antenna.radiowaves.left.and.right.circle"
        } else {
            name = "antenna.radiowaves.left.and.right.slash"
        }
        statusItem.button?.image = icon(name)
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
        notedKey = nil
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

    private func ensureRooms() {
        if roomsFor == host { return }
        roomsFor = host
        rooms = []
        DirectoryStore.shared.loadRooms(host: host) { [weak self] list in
            guard let self, self.roomsFor == self.host else { return }
            self.rooms = list
        }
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
            self.host = reflector.host
            self.port = reflector.port
            self.start(host: reflector.host, port: reflector.port)
        }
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
            let src = NSMenuItem(title: source.isEmpty ? "no station yet" : source,
                                 action: nil, keyEquivalent: "")
            src.isEnabled = false
            menu.addItem(src)
            let dgid = Int(ysf_get_dgid(core))
            var line = "\(packets) datagrams · \(frames) frames"
            if dgid >= 0 { line += " · DG-ID \(dgid)" }
            let counts = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            counts.isEnabled = false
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
            ensureRooms()
            let current = Int(ysf_get_room(core))
            let roomMenu = NSMenu()
            if rooms.isEmpty {
                let loading = NSMenuItem(title: "No room list for this reflector",
                                         action: nil, keyEquivalent: "")
                loading.isEnabled = false
                roomMenu.addItem(loading)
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
            let title = rooms.first(where: { $0.dgid == current }).map { "Room: \($0.name)" }
                ?? (current >= 0 ? "Room: DG-ID \(current)" : "Room: default")
            let roomItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            roomItem.submenu = roomMenu
            menu.addItem(roomItem)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Reflectors…", action: #selector(openDirectory),
                                keyEquivalent: "r"))
        let callItem = NSMenuItem(title: "Callsign: \(callsign.isEmpty ? "—" : callsign)",
                                  action: #selector(editCallsign), keyEquivalent: "")
        menu.addItem(callItem)
        menu.addItem(NSMenuItem(title: "Reflector: \(host):\(port)",
                                action: #selector(editHost), keyEquivalent: ""))

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
