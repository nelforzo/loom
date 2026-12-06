import AppKit
import Darwin

// Menu-bar app built on AppKit: the Command Line Tools install here has no
// SwiftUIMacros plugin, so SwiftUI's @State/@Published are unavailable.

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var session: Session?
    private var muted = false
    private var mutedBeforeRemote: Bool?
    private var iconTimer: Timer?
    private var directory: DirectoryWindowController?
    private var dataWindow: DataWindowController?
    private var remoteServer: RemoteServer?
    private var remoteWindow: RemoteWindowController?
    private var remotePumpTimer: Timer?
    private var notedKey: String?
    private var lastLoggedSource = ""
    private var lastLoggedOver = 0
    private var lastPackets = 0
    private var lastPacketAt = Date.distantPast
    private var pulse = false
    private var receiving = false
    private var menuOpen = false
    private weak var menuSourceItem: NSMenuItem?
    private weak var menuCountsItem: NSMenuItem?
    private var rooms: [RoomRef] = []
    private var roomsFor: String?
    private var roomsLoading = false

    private var settings: Settings { .shared }
    private var gain: Double {
        get { settings.gain }
        set { settings.gain = newValue }
    }
    private var callsign: String {
        get { settings.callsign }
        set { settings.callsign = newValue }
    }
    private var target: NetworkTarget {
        get { settings.target }
        set { settings.target = newValue }
    }
    private var host: String { target.host }
    private var port: Int { target.port }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Alerts otherwise use whatever icon LaunchServices has cached; load
        // the current bundle icon explicitly.
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let appIcon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = appIcon
        }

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
        stopRemote()
        session?.stop()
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

    private var running: Bool { session?.isRunning ?? false }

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
            let title = lastHeardTitle(session?.source ?? "")
            if item.attributedTitle?.string != title.string { item.attributedTitle = title }
        }
        if let item = menuCountsItem {
            let title = activityTitle(receiving)
            if item.attributedTitle?.string != title.string { item.attributedTitle = title }
        }
    }

    /// Append a Last Heard row when a new over starts.
    @discardableResult
    private func logCurrentOverIfNeeded() -> String? {
        guard running, (session?.packets ?? 0) > 0 else { return nil }
        let key = target.address
        if notedKey != key {
            notedKey = key
            HeardStore.shared.note(key)
        }
        let src = session?.source ?? ""
        guard !src.isEmpty else { return nil }
        // A new over is a callsign change or a >2 s payload gap.
        let over = session?.overCount ?? 0
        if over > lastLoggedOver || src != lastLoggedSource {
            lastLoggedSource = src
            lastLoggedOver = over
            var dgid = -1
            if case .dgid(let value)? = session?.currentRoomID { dgid = value }
            LastHeardStore.shared.append(key: key, call: src, dgid: dgid)
            if let w = dataWindow, w.isShowing { w.reloadLastHeard() }
        }
        return key
    }

    private func refreshIcon() {
        let packets = session?.packets ?? 0
        let frames = session?.frames ?? 0

        // Activity is "receiving" for a short while after the last datagram, so
        // the icon pulses instead of showing a number that jumps around.
        if packets > lastPackets { lastPacketAt = Date() }
        lastPackets = packets
        receiving = running && Date().timeIntervalSince(lastPacketAt) < 1.5

        _ = logCurrentOverIfNeeded()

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

    private func start(target newTarget: NetworkTarget) {
        let call = callsign
        guard !call.isEmpty else {
            prompt(title: "Callsign required", message: "Enter your amateur callsign first.",
                   current: callsign) { self.callsign = $0 }
            return
        }
        session?.stop()
        session = nil
        notedKey = nil
        lastLoggedSource = ""
        lastLoggedOver = 0
        lastPackets = 0
        lastPacketAt = .distantPast
        pulse = false
        rooms = []
        roomsFor = nil
        target = newTarget

        let savedRoom = settings.roomID(for: newTarget)
        let newSession: Session
        switch newTarget {
        case .ysf:
            newSession = YsfSession(target: newTarget, callsign: call,
                                    room: savedRoom, gain: gain)
        case .peanut:
            let alert = NSAlert()
            alert.messageText = "Peanut not implemented"
            alert.informativeText = "The Peanut protocol is researched in PEANUT.md."
            alert.runModal()
            refreshIcon()
            return
        }

        newSession.setMuted(muted)
        newSession.setGain(gain)
        if newSession.start() {
            session = newSession
            if remoteServer?.running == true {
                newSession.setStreamCapture(true)
            }
            ensureRooms()
        } else {
            let alert = NSAlert()
            alert.messageText = "Cannot connect"
            alert.informativeText = "Check the address and port."
            alert.runModal()
        }
        refreshIcon()
    }

    @objc private func toggleConnection() {
        if running {
            session?.stop()
            session = nil
            notedKey = nil
            statusItem.menu?.update()
            refreshIcon()
            return
        }
        start(target: target)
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
        session?.setGain(value)
        statusItem.menu?.update()
    }

    @objc private func selectRoom(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? RoomID,
              let room = rooms.first(where: { $0.id == id }) else { return }
        settings.setRoomID(id, for: target)
        session?.setRoom(room)
        statusItem.menu?.update()
    }

    @objc private func openDirectory() {
        if directory == nil { directory = DirectoryWindowController() }
        directory?.show(
            preselect: "\(host):\(port)",
            onConnect: { [weak self] reflector in
                guard let self else { return }
                // Pressing Connect for the reflector we are already on would open
                // a second session on the server while the first one times out.
                if case .ysf(let h, let p) = self.target, self.running,
                   h == reflector.host, p == reflector.port {
                    return
                }
                self.target = .ysf(host: reflector.host, port: reflector.port)
                self.start(target: self.target)
            },
            onConnectFavorite: { [weak self] target, room in
                self?.connectFavorite(target, room)
            })
    }

    /// The room the session is currently in, using the room list for its name
    /// when available and a DG-ID/name fallback otherwise.
    private func currentRoomRef() -> RoomRef? {
        guard let current = session?.currentRoomID else { return nil }
        if let room = rooms.first(where: { $0.id == current }) { return room }
        switch current {
        case .dgid(let value):
            return RoomRef(id: current, name: "DG-ID \(value)", description: "")
        case .name(let value):
            return RoomRef(id: current, name: value, description: "")
        case .defaultRoom:
            return RoomRef(id: current, name: "Default room",
                           description: "The reflector's default room")
        }
    }

    private func reflectorDisplayName(for target: NetworkTarget) -> String {
        DirectoryStore.shared.reflector(forKey: "\(target.host):\(target.port)")?.label
            ?? target.address
    }

    @objc private func openFavorites() {
        openDirectory()
        directory?.selectFavoritesTab()
    }

    @objc private func connectSavedFavorite(_ sender: NSMenuItem) {
        guard let favorite = sender.representedObject as? Favorite else { return }
        connectFavorite(favorite.target, favorite.room)
    }

    private func connectFavorite(_ newTarget: NetworkTarget, _ room: RoomRef) {
        if running, self.target == newTarget {
            if case .defaultRoom = room.id {
                // Returning to the default room means reconnecting without a
                // DG-ID announcement.
                settings.setRoomID(room.id, for: newTarget)
                start(target: newTarget)
                return
            }
            settings.setRoomID(room.id, for: newTarget)
            session?.setRoom(room)
            statusItem.menu?.update()
            return
        }
        settings.setRoomID(room.id, for: newTarget)
        start(target: newTarget)
    }

    @objc private func enterDGID() {
        let alert = NSAlert()
        alert.messageText = "Set DG-ID"
        alert.informativeText = "Enter the reflector room's DG-ID "
            + "(Yaesu DG-IDs are 00–99). Use 0 only if you really mean DG-ID 0."
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        if case .dgid(let value)? = session?.currentRoomID {
            field.stringValue = String(value)
        }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let value = Int(text), (0...126).contains(value) else {
            let error = NSAlert()
            error.messageText = "Invalid DG-ID"
            error.informativeText = "Enter a number from 0 to 126."
            error.runModal()
            return
        }
        if !rooms.isEmpty, !rooms.contains(where: { $0.dgid == value }) {
            let confirm = NSAlert()
            confirm.messageText = "DG-ID \(value) is not in this reflector's room list"
            confirm.informativeText = "The reflector may not have this room. Set it anyway?"
            confirm.addButton(withTitle: "Set")
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
        }
        let room = rooms.first(where: { $0.dgid == value })
            ?? RoomRef(id: .dgid(value), name: "DG-ID \(value)",
                       description: "Manually set DG-ID")
        settings.setRoomID(.dgid(value), for: target)
        session?.setRoom(room)
        statusItem.menu?.update()
    }

    @objc private func useDefaultRoom() {
        if session?.currentRoomID == .defaultRoom { return }
        settings.setRoomID(.defaultRoom, for: target)
        if running {
            start(target: target)
        } else {
            statusItem.menu?.update()
        }
    }

    @objc private func toggleFavoriteRoom(_ sender: NSMenuItem) {
        guard let room = sender.representedObject as? RoomRef else { return }
        FavoritesStore.shared.toggle(target: target, room: room)
        directory?.reloadFavorites()
        statusItem.menu?.update()
    }

    @objc private func openData() {
        if dataWindow == nil { dataWindow = DataWindowController() }
        dataWindow?.show(host: host)
    }

    @objc private func openRemote() {
        if remoteWindow == nil {
            let window = RemoteWindowController()
            window.onStart = { [weak self] in self?.startRemote() ?? "Remote unavailable" }
            window.onStop = { [weak self] in self?.stopRemote() }
            window.isRunning = { [weak self] in self?.remoteServer?.running ?? false }
            window.url = { [weak self] in self?.remoteURL() ?? "" }
            window.ipURL = { [weak self] in self?.remoteIPURL() ?? "" }
            remoteWindow = window
        }
        remoteWindow?.show()
    }

    private func ensureRemoteServer() -> RemoteServer {
        if let remoteServer { return remoteServer }
        let root = Bundle.main.resourceURL?.appendingPathComponent("remote")
            ?? URL(fileURLWithPath: "app/web")
        let server = RemoteServer(token: settings.remoteToken, port: 8765, webRoot: root)
        server.statusProvider = { [weak self] in self?.remoteStatus() ?? [:] }
        server.reflectorProvider = { [weak self] in self?.remoteReflectors() ?? [] }
        server.roomsProvider = { host, done in
            DirectoryStore.shared.loadRooms(host: host) { rooms in
                done(rooms.map { room in
                    ["dgid": room.dgid ?? -1, "name": room.name,
                     "description": room.description]
                })
            }
        }
        server.commandHandler = { [weak self] command in
            self?.handleRemoteCommand(command) ?? ["error": "unavailable"]
        }
        remoteServer = server
        return server
    }

    private func startRemote() -> String? {
        let server = ensureRemoteServer()
        let wasRunning = server.running
        do {
            try server.start()
        } catch {
            return "Cannot start remote access: \(error.localizedDescription)"
        }
        if !wasRunning {
            mutedBeforeRemote = muted
            muted = true
            session?.setMuted(true)
            statusItem.menu?.update()
        }
        session?.setStreamCapture(true)
        startRemotePump()
        return nil
    }

    private func stopRemote() {
        remotePumpTimer?.invalidate()
        remotePumpTimer = nil
        session?.setStreamCapture(false)
        if let previous = mutedBeforeRemote {
            muted = previous
            mutedBeforeRemote = nil
        }
        session?.setMuted(muted)
        remoteServer?.stop()
        statusItem.menu?.update()
    }

    private func startRemotePump() {
        guard remotePumpTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) {
            [weak self] _ in self?.pumpRemote()
        }
        RunLoop.main.add(timer, forMode: .common)
        remotePumpTimer = timer
    }

    private func pumpRemote() {
        guard let server = remoteServer, let session else { return }
        var pcm = [Int16](repeating: 0, count: 800)
        let n = pcm.withUnsafeMutableBufferPointer { buffer in
            session.readStreamPCM(into: buffer.baseAddress!, max: buffer.count)
        }
        if n > 0 { server.broadcast(Array(pcm[0..<n])) }
    }

    private func remoteURL() -> String {
        let name = ProcessInfo.processInfo.hostName
        return "http://\(name):8765/?token=\(settings.remoteToken)"
    }

    private func remoteIPURL() -> String {
        guard let ip = lanAddress() else {
            return "If the .local name does not resolve, use the Mac's LAN IP."
        }
        return "LAN: http://\(ip):8765/?token=\(settings.remoteToken)"
    }

    private func lanAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            if flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
               let address = current.pointee.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0,
                               NI_NUMERICHOST) == 0 {
                    let value = String(cString: host)
                    if !value.hasPrefix("169.254.") { return value }
                }
            }
            pointer = current.pointee.ifa_next
        }
        return nil
    }

    private func remoteStatus() -> [String: Any] {
        let room = currentRoomRef()
        return [
            "running": running,
            "status": running ? (session?.status ?? "idle") : "idle",
            "source": session?.source ?? "",
            "host": host,
            "port": port,
            "callsign": callsign,
            "roomName": room?.name ?? "Default room",
            "dgid": room?.dgid ?? -1,
            "muted": muted,
            "gain": gain,
            "activity": receiving ? "receiving" : "idle",
        ]
    }

    private func remoteReflectors() -> [[String: Any]] {
        DirectoryStore.shared.items.map {
            ["id": $0.id, "name": $0.name, "note": $0.note,
             "host": $0.host, "port": $0.port]
        }
    }

    private func remoteRoom(_ value: Any?) -> RoomRef? {
        if let dgid = value as? Int { return roomRef(dgid: dgid) }
        if let text = value as? String {
            if text == "default" {
                return RoomRef(id: .defaultRoom, name: "Default room", description: "")
            }
            if let dgid = Int(text) { return roomRef(dgid: dgid) }
        }
        return nil
    }

    private func roomRef(dgid: Int) -> RoomRef {
        rooms.first(where: { $0.dgid == dgid })
            ?? RoomRef(id: .dgid(dgid), name: "DG-ID \(dgid)", description: "")
    }

    private func handleRemoteCommand(_ command: [String: Any]) -> [String: Any] {
        guard let name = command["cmd"] as? String else {
            return ["error": "missing cmd"]
        }
        switch name {
        case "connect":
            guard !callsign.isEmpty else {
                return ["error": "Set a callsign on the Mac first."]
            }
            guard let h = command["host"] as? String, !h.isEmpty,
                  let p = command["port"] as? Int else {
                return ["error": "missing host/port"]
            }
            let newTarget = NetworkTarget.ysf(host: h, port: p)
            if let room = remoteRoom(command["room"]) {
                settings.setRoomID(room.id, for: newTarget)
            }
            if running, target == newTarget {
                if let room = remoteRoom(command["room"]),
                   room.id != session?.currentRoomID {
                    if case .defaultRoom = room.id {
                        start(target: newTarget)
                    } else {
                        session?.setRoom(room)
                    }
                }
                return ["ok": true]
            }
            start(target: newTarget)
            return ["ok": true]
        case "disconnect":
            session?.stop()
            session = nil
            notedKey = nil
            statusItem.menu?.update()
            refreshIcon()
            return ["ok": true]
        case "room":
            guard let room = remoteRoom(command["room"]) else {
                return ["error": "invalid room"]
            }
            settings.setRoomID(room.id, for: target)
            if room.id != session?.currentRoomID {
                if case .defaultRoom = room.id {
                    if running { start(target: target) }
                } else {
                    session?.setRoom(room)
                }
            }
            return ["ok": true]
        case "mute":
            if let value = command["value"] as? Bool {
                muted = value
                session?.setMuted(value)
                return ["ok": true]
            }
            return ["error": "invalid mute"]
        case "volume":
            if let value = command["value"] as? Double {
                gain = value
                session?.setGain(value)
                return ["ok": true]
            }
            return ["error": "invalid volume"]
        default:
            return ["error": "unknown cmd"]
        }
    }

    @objc private func toggleMute() {
        guard remoteServer?.running != true else { return }
        muted.toggle()
        session?.setMuted(muted)
    }

    @objc private func editCallsign() {
        prompt(title: "Callsign",
               message: "Stored only in local preferences on this Mac; never uploaded.",
               current: callsign) { self.callsign = $0 }
    }

    @objc private func editHost() {
        prompt(title: "Reflector", message: "host and port, e.g. 153.127.50.48 42000",
               current: "\(host) \(port)") { value in
            let parts = value.split(separator: " ").map(String.init)
            guard let h = parts.first, !h.isEmpty else { return }
            let p = parts.count > 1 ? (Int(parts[1]) ?? self.port) : self.port
            self.target = .ysf(host: h, port: p)
        }
    }

    @objc private func editAccessCode() {
        prompt(title: "Peanut Access Code",
               message: "Stored only in local preferences on this Mac; never uploaded. "
                      + "The Peanut protocol sends it in cleartext, so treat it as a "
                      + "weak identifier, not a password.",
               current: settings.accessCode) { self.settings.accessCode = $0 }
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

        let status = running ? (session?.status ?? "idle") : "idle"
        let source = running ? (session?.source ?? "") : ""
        let packets = session?.packets ?? 0
        let frames = session?.frames ?? 0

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
        let remoteActive = remoteServer?.running == true
        let mute = NSMenuItem(title: remoteActive ? "Mute (remote active)"
                                                   : (muted ? "Unmute" : "Mute"),
                              action: #selector(toggleMute), keyEquivalent: "")
        mute.isEnabled = running && !remoteActive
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
            let current = session?.currentRoomID
            let currentRoom = currentRoomRef()
            let defaultItem = NSMenuItem(title: "Default room (no DG-ID)",
                                         action: #selector(useDefaultRoom), keyEquivalent: "")
            defaultItem.target = self
            defaultItem.state = current == .defaultRoom ? .on : .off
            roomMenu.addItem(defaultItem)
            let manual = NSMenuItem(title: "Enter DG-ID…",
                                    action: #selector(enterDGID), keyEquivalent: "")
            manual.target = self
            roomMenu.addItem(manual)
            roomMenu.addItem(.separator())
            if rooms.isEmpty {
                let msg = roomsLoading ? "Loading room list…" : "No room list published"
                let placeholder = NSMenuItem(title: msg, action: nil, keyEquivalent: "")
                placeholder.isEnabled = false
                roomMenu.addItem(placeholder)
            }
            // Favorites first, then the rest, with a star on saved rooms.
            let favorites = rooms.filter {
                FavoritesStore.shared.isFavorite(target: target, room: $0)
            }
            let others = rooms.filter {
                !FavoritesStore.shared.isFavorite(target: target, room: $0)
            }
            for r in favorites + others {
                let fav = favorites.contains(where: { $0.id == r.id })
                let item = NSMenuItem(title: (fav ? "★ " : "") + r.label,
                                      action: #selector(selectRoom(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.id
                item.state = r.id == current ? .on : .off
                item.toolTip = r.description
                roomMenu.addItem(item)
            }
            if let room = currentRoom {
                roomItem.title = "Set Room: \(room.name)"
            } else {
                roomItem.title = "Set Room: default"
            }
        }
        roomItem.submenu = roomMenu
        menu.addItem(roomItem)

        let favoritesItem = NSMenuItem(title: "Favorites", action: nil, keyEquivalent: "")
        let favoritesMenu = NSMenu()
        if running, let room = currentRoomRef() {
            let saved = FavoritesStore.shared.isFavorite(target: target, room: room)
            let label = room.id == .defaultRoom ? reflectorDisplayName(for: target) : room.name
            let toggle = NSMenuItem(
                title: saved ? "★ Remove \(label) from Favorites"
                             : "☆ Add \(label) to Favorites",
                action: #selector(toggleFavoriteRoom(_:)), keyEquivalent: "")
            toggle.target = self
            toggle.representedObject = room
            favoritesMenu.addItem(toggle)
        } else {
            let hint = NSMenuItem(title: running ? "☆ Add current room (choose a room first)"
                                                 : "Not connected",
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            favoritesMenu.addItem(hint)
        }
        favoritesMenu.addItem(.separator())
        let savedFavorites = FavoritesStore.shared.items
        if savedFavorites.isEmpty {
            let none = NSMenuItem(title: "No favorites yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            favoritesMenu.addItem(none)
        } else {
            for favorite in savedFavorites {
                let item = NSMenuItem(title: favorite.displayText,
                                      action: #selector(connectSavedFavorite(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = favorite
                favoritesMenu.addItem(item)
            }
        }
        favoritesMenu.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Favorites…",
                                action: #selector(openFavorites), keyEquivalent: "")
        manage.target = self
        favoritesMenu.addItem(manage)
        favoritesItem.submenu = favoritesMenu
        menu.addItem(favoritesItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Data & Log", action: #selector(openData),
                                keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Remote", action: #selector(openRemote),
                                keyEquivalent: ""))
        let callItem = NSMenuItem(title: "Callsign: \(callsign.isEmpty ? "—" : callsign)",
                                  action: #selector(editCallsign), keyEquivalent: "")
        menu.addItem(callItem)
        let codeItem = NSMenuItem(
            title: "Peanut Access Code: \(settings.accessCode.isEmpty ? "—" : "set")",
            action: #selector(editAccessCode), keyEquivalent: "")
        menu.addItem(codeItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
