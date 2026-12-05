import AppKit

// Reflector directory: fetches the public Pi-Star/DVRef YSF host list, caches it
// locally, and remembers which reflectors this app has actually heard voice
// from. Nothing here is uploaded; the cache lives in Application Support.

struct Reflector {
    let id: String
    let name: String
    let note: String
    let host: String
    let port: Int

    var key: String { "\(host):\(port)" }
    var label: String { "\(name) (\(id))" }
}

final class HeardStore {
    static let shared = HeardStore()
    private var map: [String: Date] = [:]
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("StringsX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("heard.json")
        if let data = try? Data(contentsOf: url),
           let raw = try? JSONDecoder().decode([String: Double].self, from: data) {
            for (k, v) in raw { map[k] = Date(timeIntervalSince1970: v) }
        }
    }

    func note(_ key: String) {
        map[key] = Date()
        let raw = map.mapValues { $0.timeIntervalSince1970 }
        if let data = try? JSONEncoder().encode(raw) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func last(_ key: String) -> Date? { map[key] }

    func relative(_ key: String) -> String {
        guard let d = map[key] else { return "—" }
        let s = Int(Date().timeIntervalSince(d))
        if s < 90 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86400 { return "\(s / 3600) h ago" }
        return "\(s / 86400) d ago"
    }
}

/// A station heard on a reflector. Persisted so the log survives restarts.
struct HeardEntry: Codable {
    let call: String
    let dgid: Int
    let date: Double
}

/// A heard entry paired with the reflector it came from (global log view).
struct GlobalHeardEntry {
    let reflector: String
    let call: String
    let dgid: Int
    let date: Double
}

final class LastHeardStore {
    static let shared = LastHeardStore()
    private var map: [String: [HeardEntry]] = [:]
    private let url: URL
    private let limit = 250
    private let globalLimit = 1000

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("StringsX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("lastheard.json")
        if let data = try? Data(contentsOf: url),
           let raw = try? JSONDecoder().decode([String: [HeardEntry]].self, from: data) {
            map = raw
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func append(key: String, call: String, dgid: Int) {
        var list = map[key] ?? []
        list.append(HeardEntry(call: call, dgid: dgid,
                               date: Date().timeIntervalSince1970))
        if list.count > limit { list.removeFirst(list.count - limit) }
        map[key] = list
        trimGlobal()
        save()
    }

    /// The tab shows every reflector, so bound the total as well as each list.
    private func trimGlobal() {
        var total = map.values.reduce(0) { $0 + $1.count }
        while total > globalLimit {
            var oldestKey: String?
            var oldestDate = Double.greatestFiniteMagnitude
            for (key, list) in map {
                if let first = list.first, first.date < oldestDate {
                    oldestDate = first.date
                    oldestKey = key
                }
            }
            guard let key = oldestKey, var list = map[key], !list.isEmpty else { break }
            list.removeFirst()
            map[key] = list
            total -= 1
        }
    }

    /// Every reflector's entries, newest first (the log is global).
    func allEntries() -> [GlobalHeardEntry] {
        var out: [GlobalHeardEntry] = []
        for (key, list) in map {
            for e in list {
                out.append(GlobalHeardEntry(reflector: key, call: e.call,
                                            dgid: e.dgid, date: e.date))
            }
        }
        out.sort { $0.date > $1.date }
        return out
    }

    func clearAll() {
        map.removeAll()
        save()
    }
}

final class DirectoryStore {
    static let shared = DirectoryStore()
    private(set) var items: [Reflector] = []
    private let cache: URL
    private let source = URL(string: "https://www.pistar.uk/downloads/YSF_Hosts.txt")!

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("StringsX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cache = dir.appendingPathComponent("ysf-hosts.txt")
    }

    // A few always-available entries so the app is usable offline.
    private var builtin: [Reflector] {
        [
            Reflector(id: "429", name: "JP-URF098", note: "JF1KQI — Tokyo", host: "133.125.58.227", port: 42000),
            Reflector(id: "296", name: "JP-XLX296", note: "Japan XLX296-F", host: "153.127.50.48", port: 42000),
            Reflector(id: "245", name: "JP-XLX245", note: "Japan XLX245", host: "xlx245.sub.h-sol.jp", port: 42000),
            Reflector(id: "172", name: "JP-YSF172", note: "Setagaya", host: "27.91.233.142", port: 42000),
            Reflector(id: "96621", name: "JP-C4FM", note: "C4FM Japan", host: "153.227.62.147", port: 42000),
        ]
    }

    private func parse(_ text: String) -> [Reflector] {
        var out: [Reflector] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let s = String(line)
            if s.hasPrefix("#") || s.isEmpty { continue }
            let f = s.components(separatedBy: ";")
            guard f.count >= 5, let port = Int(f[4]), port > 0, port < 65536,
                  !f[3].isEmpty else { continue }
            out.append(Reflector(id: f[0], name: f[1], note: f[2], host: f[3], port: port))
        }
        return out
    }

    private func sort(_ list: [Reflector]) -> [Reflector] {
        list.sorted { a, b in
            let la = HeardStore.shared.last(a.key) ?? .distantPast
            let lb = HeardStore.shared.last(b.key) ?? .distantPast
            if la != lb { return la > lb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private var roomsCache: [String: [RoomRef]] = [:]

    // The public host file often lists an IP, while pa7lim-style dashboards are
    // served by hostname (the IP vhost answers something else entirely, e.g.
    // ["UPGRADE","UPGRADE"]). Map the networks we know to their dashboard host.
    private let dashboardHosts: [String: String] = [
        "194.233.84.116": "japanlink.xreflector-jp.org",
        "94.72.113.36": "worldlink.pa7lim.nl",
        "161.97.73.43": "europelink.pa7lim.nl",
    ]

    /// The host that serves the reflector's public dashboard (rooms, messages,
    /// pictures). Usually the same host; a few known networks are listed by IP
    /// in the host file but serve their dashboard by name.
    func dashboardHost(for host: String) -> String { dashboardHosts[host] ?? host }

    /// Directory entry for an address, if the host list has loaded (or it is
    /// one of the built-in reflectors). Used to show a name instead of an IP.
    func reflector(forKey key: String) -> Reflector? {
        items.first { $0.key == key } ?? builtin.first { $0.key == key }
    }

    /// Pa7lim-style reflectors publish their rooms (DG-ID + name) at
    /// /api/rooms.json. Read-only; cached per host for the session.
    func loadRooms(host: String, completion: @escaping ([RoomRef]) -> Void) {
        if let cached = roomsCache[host] {
            completion(cached)
            return
        }
        let target = dashboardHosts[host] ?? host
        let tryURLs = target == host
            ? ["https://\(host)/api/rooms.json", "http://\(host)/api/rooms.json"]
            : ["https://\(target)/api/rooms.json"]
        func attempt(_ i: Int) {
            guard i < tryURLs.count, let url = URL(string: tryURLs[i]) else {
                completion([])
                return
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.setValue("StringsX-menu", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
                guard let self, let data,
                      let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
                else {
                    attempt(i + 1)
                    return
                }
                let rooms: [RoomRef] = raw.compactMap { item in
                    guard let name = item["room"] as? String else { return nil }
                    let dgid = Int((item["dgid"] as? String) ?? "") ?? (item["dgid"] as? Int) ?? -1
                    guard dgid >= 0 else { return nil }  // not a room record
                    let desc = (item["description"] as? String) ?? ""
                    return RoomRef(id: .dgid(dgid), name: name, description: desc)
                }.sorted { ($0.dgid ?? 0) < ($1.dgid ?? 0) }
                DispatchQueue.main.async {
                    self.roomsCache[host] = rooms
                    completion(rooms)
                }
            }.resume()
        }
        attempt(0)
    }

    /// Loads the cache immediately, then refreshes over the network if it is
    /// older than a week (or missing). `changed` runs on the main thread.
    func load(changed: @escaping () -> Void, force: Bool = false) {
        if let data = try? Data(contentsOf: cache),
           let text = String(data: data, encoding: .utf8) {
            items = sort(parse(text))
        }
        if items.isEmpty { items = sort(builtin) }
        changed()

        let attrs = try? FileManager.default.attributesOfItem(atPath: cache.path)
        let modified = attrs?[.modificationDate] as? Date
        let stale = modified == nil || Date().timeIntervalSince(modified!) > 7 * 86400
        guard force || stale else { return }

        var request = URLRequest(url: source)
        request.timeoutInterval = 20
        request.setValue("StringsX-menu", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self, let data,
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return }
            let parsed = self.parse(text)
            guard parsed.count > 100 else { return }
            try? data.write(to: self.cache, options: .atomic)
            DispatchQueue.main.async {
                self.items = self.sort(parsed)
                changed()
            }
        }.resume()
    }
}

final class DirectoryWindowController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let window: NSWindow
    private let table = NSTableView()
    private let search = NSSearchField()
    private let roomsLabel = NSTextField(wrappingLabelWithString: "")
    private var shown: [Reflector] = []
    private var onConnect: ((Reflector) -> Void)?
    private var preselect: String?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
                          styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "YSF Reflectors"
        window.isReleasedWhenClosed = false
        super.init()

        let content = NSView()
        window.contentView = content

        search.placeholderString = "Search name, host or id"
        search.target = self
        search.action = #selector(filterChanged)
        search.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(search)

        for (title, width) in [("Reflector", 230.0), ("Host", 200.0), ("Heard", 90.0)] {
            let col = NSTableColumn(identifier: .init(title))
            col.title = title
            col.width = width
            table.addTableColumn(col)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(connectSelected)
        table.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)

        let connect = NSButton(title: "Connect", target: self, action: #selector(connectSelected))
        connect.keyEquivalent = "\r"
        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refresh))
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        for b in [connect, refresh, close] { b.translatesAutoresizingMaskIntoConstraints = false }

        roomsLabel.font = NSFont.systemFont(ofSize: 11)
        roomsLabel.textColor = .secondaryLabelColor
        roomsLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(roomsLabel)

        let buttons = NSStackView(views: [refresh, NSView(), close, connect])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(buttons)

        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: roomsLabel.topAnchor, constant: -6),

            roomsLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            roomsLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            roomsLabel.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -6),

            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])

        load()
    }

    func show(preselect key: String?, onConnect: @escaping (Reflector) -> Void) {
        self.onConnect = onConnect
        self.preselect = key
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        load()
    }

    private func load() {
        DirectoryStore.shared.load { [weak self] in
            self?.filterChanged()
        }
    }

    @objc private func refresh() {
        DirectoryStore.shared.load(changed: { [weak self] in self?.filterChanged() }, force: true)
    }

    @objc private func filterChanged() {
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = DirectoryStore.shared.items.filter { r in
            q.isEmpty || r.name.lowercased().contains(q) || r.host.lowercased().contains(q)
                || r.id.contains(q) || r.note.lowercased().contains(q)
        }
        table.reloadData()
        if let key = preselect, let idx = shown.firstIndex(where: { $0.key == key }) {
            preselect = nil
            table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
    }

    @objc private func closeWindow() { window.orderOut(nil) }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else {
            roomsLabel.stringValue = ""
            return
        }
        let reflector = shown[row]
        roomsLabel.stringValue = "Rooms: …"
        DirectoryStore.shared.loadRooms(host: reflector.host) { [weak self] rooms in
            guard let self else { return }
            guard !rooms.isEmpty else {
                self.roomsLabel.stringValue =
                    "Rooms: none published at \(reflector.host)"
                return
            }
            let list = rooms.map { $0.label }.joined(separator: " · ")
            self.roomsLabel.stringValue = "Rooms (\(rooms.count)): " + list
            self.roomsLabel.toolTip = rooms.map { "\($0.label)\t\($0.description)" }
                .joined(separator: "\n")
        }
    }

    @objc private func connectSelected() {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else { return }
        window.orderOut(nil)
        onConnect?(shown[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row < shown.count, let column = tableColumn else { return nil }
        let r = shown[row]
        let text: String
        switch column.identifier.rawValue {
        case "Host": text = "\(r.host):\(r.port)"
        case "Heard": text = HeardStore.shared.relative(r.key)
        default: text = r.label
        }
        let cell = NSTextField(labelWithString: text)
        cell.lineBreakMode = .byTruncatingTail
        if column.identifier.rawValue == "Host" {
            cell.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        return cell
    }
}
