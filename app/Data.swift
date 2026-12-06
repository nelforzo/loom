import AppKit

// Read-only view of the "data" rooms (text messages and pictures) that
// Pa7lim-style reflectors publish from their dashboards. Nothing here joins a
// session or transmits: it only performs HTTPS GETs for `/api/messages.json`
// and `/pictures.php`. See DATA-ROOMS.md.

struct DataMessage {
    let call: String
    let datetime: String
    let destination: String
    let message: String
}

struct DataPicture {
    let name: String
    let url: URL
}

/// A callsign cell that behaves like a link to the operator's QRZ page.
final class CallLinkButton: NSButton {
    var call = ""
}

final class SubtitleOpenButton: NSButton {
    var entry: GlobalHeardEntry?
}

final class DataFeed {
    static let shared = DataFeed()

    private func get(_ url: URL, completion: @escaping (Data?) -> Void) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("StringsX-data", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            completion(data)
        }.resume()
    }

    /// Tries https first, then http. Pa7lim dashboards answer both.
    private func fetch(host: String, path: String, completion: @escaping (Data?) -> Void) {
        let candidates = ["https://\(host)\(path)", "http://\(host)\(path)"]
            .compactMap(URL.init(string:))
        func attempt(_ i: Int) {
            guard i < candidates.count else { completion(nil); return }
            get(candidates[i]) { data in
                if let data, !data.isEmpty { completion(data) }
                else { attempt(i + 1) }
            }
        }
        attempt(0)
    }

    func loadMessages(host: String, completion: @escaping ([DataMessage]) -> Void) {
        let target = DirectoryStore.shared.dashboardHost(for: host)
        fetch(host: target, path: "/api/messages.json") { data in
            guard let data,
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let list: [DataMessage] = raw.compactMap { item in
                guard let call = item["call"] as? String,
                      let message = item["message"] as? String else { return nil }
                return DataMessage(call: call,
                                   datetime: (item["datetime"] as? String) ?? "",
                                   destination: (item["destination"] as? String) ?? "",
                                   message: message)
            }
            // The feed is oldest-first; present newest-first.
            DispatchQueue.main.async { completion(list.reversed()) }
        }
    }

    func loadPictures(host: String, completion: @escaping ([DataPicture]) -> Void) {
        let target = DirectoryStore.shared.dashboardHost(for: host)
        fetch(host: target, path: "/pictures.php") { data in
            guard let data, let html = String(data: data, encoding: .utf8) else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let pattern = #"/pictures/images/[^"'\s>]+"#
            let regex = try? NSRegularExpression(pattern: pattern)
            let ns = html as NSString
            var seen = Set<String>()
            var out: [DataPicture] = []
            regex?.enumerateMatches(in: html, range: NSRange(location: 0, length: ns.length)) {
                match, _, _ in
                guard let match else { return }
                let path = ns.substring(with: match.range)
                guard seen.insert(path).inserted,
                      let url = URL(string: "https://\(target)\(path)") else { return }
                out.append(DataPicture(name: (path as NSString).lastPathComponent, url: url))
            }
            DispatchQueue.main.async { completion(out) }
        }
    }

    func loadImage(_ url: URL, completion: @escaping (NSImage?) -> Void) {
        get(url) { data in
            let image = data.flatMap(NSImage.init(data:))
            DispatchQueue.main.async { completion(image) }
        }
    }
}

final class DataWindowController: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                                  NSTabViewDelegate {
    private let window: NSWindow
    private let tabView = NSTabView()
    private let messagesTable = NSTableView()
    private let picturesTable = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private var messages: [DataMessage] = []
    private var pictures: [DataPicture] = []
    private var imageCache: [URL: NSImage] = [:]
    private let heardTable = NSTableView()
    private var heard: [GlobalHeardEntry] = []
    private var subtitleWindow: SubtitleWindowController?
    private var host = ""
    private var loadedHost = ""
    private var timer: Timer?
    private var messagesBar: NSStackView!
    private var picturesBar: NSStackView!
    private var heardBar: NSStackView!
    private let heardTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                          styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Data & Log"
        window.isReleasedWhenClosed = false
        super.init()

        let content = NSView()
        window.contentView = content

        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.tabViewType = .topTabsBezelBorder
        tabView.delegate = self

        // Last Heard tab first: it is a global log across every reflector.
        let heardView = NSView()
        let hs = NSScrollView()
        hs.translatesAutoresizingMaskIntoConstraints = false
        hs.hasVerticalScroller = true
        hs.documentView = heardTable
        for (title, width) in [("Reflector", 155.0), ("Call", 85.0),
                               ("DG-ID", 45.0), ("Heard", 125.0),
                               ("Subtitle", 280.0), ("View", 42.0)] {
            let col = NSTableColumn(identifier: .init(title))
            col.title = title
            col.width = width
            heardTable.addTableColumn(col)
        }
        heardTable.dataSource = self
        heardTable.delegate = self
        heardTable.usesAlternatingRowBackgroundColors = true
        heardView.addSubview(hs)
        NSLayoutConstraint.activate([
            hs.topAnchor.constraint(equalTo: heardView.topAnchor, constant: 6),
            hs.leadingAnchor.constraint(equalTo: heardView.leadingAnchor, constant: 6),
            hs.trailingAnchor.constraint(equalTo: heardView.trailingAnchor, constant: -6),
            hs.bottomAnchor.constraint(equalTo: heardView.bottomAnchor, constant: -6),
        ])
        let hi = NSTabViewItem(identifier: "heard")
        hi.label = "Last Heard (all)"
        hi.view = heardView
        tabView.addTabViewItem(hi)

        // Messages tab
        let messagesView = NSView()
        let ms = NSScrollView()
        ms.translatesAutoresizingMaskIntoConstraints = false
        ms.hasVerticalScroller = true
        ms.documentView = messagesTable
        for (title, width) in [("Call", 90.0), ("Time", 150.0),
                               ("To", 70.0), ("Message", 380.0)] {
            let col = NSTableColumn(identifier: .init(title))
            col.title = title
            col.width = width
            messagesTable.addTableColumn(col)
        }
        messagesTable.dataSource = self
        messagesTable.delegate = self
        messagesTable.usesAlternatingRowBackgroundColors = true
        messagesView.addSubview(ms)
        NSLayoutConstraint.activate([
            ms.topAnchor.constraint(equalTo: messagesView.topAnchor, constant: 6),
            ms.leadingAnchor.constraint(equalTo: messagesView.leadingAnchor, constant: 6),
            ms.trailingAnchor.constraint(equalTo: messagesView.trailingAnchor, constant: -6),
            ms.bottomAnchor.constraint(equalTo: messagesView.bottomAnchor, constant: -6),
        ])
        let mi = NSTabViewItem(identifier: "messages")
        mi.label = "Messages"
        mi.view = messagesView
        tabView.addTabViewItem(mi)

        // Pictures tab
        let picturesView = NSView()
        let ps = NSScrollView()
        ps.translatesAutoresizingMaskIntoConstraints = false
        ps.hasVerticalScroller = true
        ps.documentView = picturesTable
        let picCol = NSTableColumn(identifier: .init("Picture"))
        picCol.title = "Pictures"
        picCol.width = 700
        picturesTable.addTableColumn(picCol)
        picturesTable.rowHeight = 128
        picturesTable.dataSource = self
        picturesTable.delegate = self
        picturesTable.target = self
        picturesTable.doubleAction = #selector(openSelectedPicture)
        picturesTable.usesAlternatingRowBackgroundColors = true
        picturesView.addSubview(ps)
        NSLayoutConstraint.activate([
            ps.topAnchor.constraint(equalTo: picturesView.topAnchor, constant: 6),
            ps.leadingAnchor.constraint(equalTo: picturesView.leadingAnchor, constant: 6),
            ps.trailingAnchor.constraint(equalTo: picturesView.trailingAnchor, constant: -6),
            ps.bottomAnchor.constraint(equalTo: picturesView.bottomAnchor, constant: -6),
        ])
        let pi = NSTabViewItem(identifier: "pictures")
        pi.label = "Pictures"
        pi.view = picturesView
        tabView.addTabViewItem(pi)

        // Per-tab controls: only the selected tab's buttons are visible.
        func makeButton(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }
        func makeBar(_ views: [NSView]) -> NSStackView {
            let bar = NSStackView(views: views)
            bar.orientation = .horizontal
            bar.spacing = 8
            bar.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
                bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            ])
            return bar
        }
        heardBar = makeBar([makeButton("Clear Log", #selector(clearLog)), NSView(),
                            makeButton("Close", #selector(closeWindow))])
        messagesBar = makeBar([makeButton("Refresh", #selector(refresh)),
                               makeButton("Open Dashboard", #selector(openDashboard)),
                               NSView(), makeButton("Close", #selector(closeWindow))])
        picturesBar = makeBar([makeButton("Refresh", #selector(refresh)),
                               makeButton("Open Dashboard", #selector(openDashboard)),
                               NSView(), makeButton("Close", #selector(closeWindow))])

        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(status)

        content.addSubview(tabView)
        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            tabView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            tabView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            tabView.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),

            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            status.bottomAnchor.constraint(equalTo: heardBar.topAnchor, constant: -6),
        ])
        updateBars()

        timer = Timer.scheduledTimer(timeInterval: 15, target: self,
                                     selector: #selector(autoRefresh), userInfo: nil,
                                     repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
    }

    deinit { timer?.invalidate() }

    func show(host: String) {
        self.host = host
        window.title = "Data & Log — \(host)"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if host != loadedHost {
            loadedHost = host
            messages = []
            pictures = []
            imageCache = [:]
            messagesTable.reloadData()
            picturesTable.reloadData()
        }
        reloadLastHeard()
        refresh()
    }

    var isShowing: Bool { window.isVisible }

    /// Reload the global last-heard log. Safe to call from the menu timer,
    /// which runs on the main thread.
    func reloadLastHeard() {
        heard = LastHeardStore.shared.allEntries()
        heardTable.reloadData()
        updateStatus()
    }

    private var selectedTab: String {
        tabView.selectedTabViewItem?.identifier as? String ?? ""
    }

    private func updateBars() {
        let tab = selectedTab
        heardBar?.isHidden = tab != "heard"
        messagesBar?.isHidden = tab != "messages"
        picturesBar?.isHidden = tab != "pictures"
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        updateBars()
        updateStatus()
    }

    @objc private func openQRZ(_ sender: CallLinkButton) {
        let call = sender.call.trimmingCharacters(in: .whitespaces).uppercased()
        guard !call.isEmpty, call != "—" else { return }
        let escaped = call.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? call
        if let url = URL(string: "https://www.qrz.com/db/\(escaped)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func callLink(_ call: String) -> NSView {
        let b = CallLinkButton()
        b.call = call
        b.isBordered = false
        b.target = self
        b.action = #selector(openQRZ(_:))
        b.alignment = .left
        b.toolTip = "Open QRZ profile for \(call)"
        b.attributedTitle = NSAttributedString(string: call, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        return b
    }

    @objc private func clearLog() {
        let alert = NSAlert()
        alert.messageText = "Clear last-heard log?"
        alert.informativeText = "This removes the heard-station history for all reflectors."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        LastHeardStore.shared.clearAll()
        heard = []
        heardTable.reloadData()
        updateStatus()
    }

    @objc private func refresh() {
        guard !host.isEmpty else { return }
        let target = DirectoryStore.shared.dashboardHost(for: host)
        if selectedTab != "heard" {
            status.stringValue = "Loading read-only feed from \(target)…"
        }
        let wanted = host
        reloadLastHeard()

        DataFeed.shared.loadMessages(host: wanted) { [weak self] list in
            guard let self, self.host == wanted else { return }
            self.messages = list
            self.messagesTable.reloadData()
            self.updateStatus()
        }
        DataFeed.shared.loadPictures(host: wanted) { [weak self] list in
            guard let self, self.host == wanted else { return }
            self.pictures = list
            self.picturesTable.reloadData()
            self.updateStatus()
        }
    }

    @objc private func autoRefresh() {
        guard window.isVisible else { return }
        // Only the message tail is polled automatically; pictures are static
        // gallery entries and are refreshed by the button.
        guard !host.isEmpty else { return }
        let wanted = host
        DataFeed.shared.loadMessages(host: wanted) { [weak self] list in
            guard let self, self.host == wanted, self.window.isVisible else { return }
            self.messages = list
            self.messagesTable.reloadData()
            self.reloadLastHeard()
            self.updateStatus()
        }
    }

    private func updateStatus() {
        if selectedTab == "heard" {
            let n = heard.count
            status.stringValue =
                "\(n) station\(n == 1 ? "" : "s") logged across all reflectors"
                + " · local only"
            return
        }
        if messages.isEmpty && pictures.isEmpty {
            status.stringValue =
                "No message/picture feed published for \(host). Data rooms may "
                + "be absent or this is not a Pa7lim-style dashboard."
            return
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        status.stringValue =
            "Read-only · \(messages.count) messages · \(pictures.count) pictures"
            + " · updated \(f.string(from: Date()))"
    }

    @objc private func openDashboard() {
        guard !host.isEmpty else { return }
        let target = DirectoryStore.shared.dashboardHost(for: host)
        if let url = URL(string: "https://\(target)/") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSubtitle(_ sender: SubtitleOpenButton) {
        guard let entry = sender.entry else { return }
        if subtitleWindow == nil { subtitleWindow = SubtitleWindowController() }
        subtitleWindow?.show(entry: entry)
    }

    @objc private func openSelectedPicture() {
        let row = picturesTable.selectedRow
        guard row >= 0, row < pictures.count else { return }
        NSWorkspace.shared.open(pictures[row].url)
    }

    @objc private func closeWindow() { window.orderOut(nil) }

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView == messagesTable { return messages.count }
        if tableView == picturesTable { return pictures.count }
        return heard.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        if tableView == heardTable {
            guard row < heard.count else { return nil }
            let e = heard[row]
            if tableColumn?.identifier.rawValue == "Call" { return callLink(e.call) }
            if tableColumn?.identifier.rawValue == "View" {
                let button = SubtitleOpenButton()
                button.entry = e
                button.isBordered = false
                button.font = NSFont.systemFont(ofSize: 11)
                button.target = self
                button.action = #selector(openSubtitle(_:))
                let hasText = !(e.subtitle ?? "").isEmpty
                button.isEnabled = hasText
                button.toolTip = hasText ? "Open full subtitle" : "No subtitle for this entry"
                button.attributedTitle = NSAttributedString(
                    string: "View",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11),
                        .foregroundColor: hasText ? NSColor.linkColor : NSColor.tertiaryLabelColor,
                        .underlineStyle: hasText ? NSUnderlineStyle.single.rawValue : 0,
                    ])
                return button
            }
            let text: String
            switch tableColumn?.identifier.rawValue {
            case "Reflector": text = e.reflector
            case "DG-ID": text = e.dgid >= 0 ? "\(e.dgid)" : "—"
            case "Subtitle": text = e.subtitle ?? ""
            default: text = heardTime.string(from: Date(timeIntervalSince1970: e.date))
            }
            let cell = NSTextField(labelWithString: text)
            cell.lineBreakMode = .byTruncatingTail
            cell.toolTip = text.isEmpty ? nil : text
            let col = tableColumn?.identifier.rawValue
            if col == "Heard" || col == "Reflector" {
                cell.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                cell.textColor = .secondaryLabelColor
            }
            return cell
        }

        if tableView == messagesTable {
            guard row < messages.count else { return nil }
            let m = messages[row]
            if tableColumn?.identifier.rawValue == "Call", !m.call.isEmpty {
                return callLink(m.call)
            }
            let text: String
            switch tableColumn?.identifier.rawValue {
            case "Call": text = m.call
            case "Time": text = m.datetime
            case "To": text = m.destination
            default: text = m.message
            }
            let cell = NSTextField(labelWithString: text)
            cell.lineBreakMode = .byTruncatingTail
            cell.toolTip = text
            if tableColumn?.identifier.rawValue == "Time" {
                cell.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            }
            return cell
        }

        guard row < pictures.count else { return nil }
        let p = pictures[row]
        let cell = NSTableCellView()
        let iv = NSImageView(frame: NSRect(x: 4, y: 4, width: 160, height: 120))
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.imageAlignment = .alignCenter
        iv.image = imageCache[p.url]
            ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "Picture")
        iv.image?.isTemplate = (imageCache[p.url] == nil)
        iv.toolTip = p.name
        cell.addSubview(iv)

        let label = NSTextField(labelWithString: p.name)
        label.frame = NSRect(x: 176, y: 54, width: 520, height: 20)
        label.autoresizingMask = [.width]
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = "Double-click to open"
        if #available(macOS 10.14, *) {
            label.textColor = .secondaryLabelColor
            label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        cell.addSubview(label)

        if imageCache[p.url] == nil {
            DataFeed.shared.loadImage(p.url) { [weak self, weak iv] image in
                guard let self, let iv, let image else { return }
                self.imageCache[p.url] = image
                iv.image = image
                iv.image?.isTemplate = false
            }
        }
        return cell
    }
}

final class SubtitleWindowController: NSWindowController {
    private let meta = NSTextField(labelWithString: "")
    private let textView = NSTextView()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Subtitle"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let content = NSView()
        window.contentView = content

        meta.font = NSFont.systemFont(ofSize: 11)
        meta.textColor = .secondaryLabelColor
        meta.lineBreakMode = .byTruncatingTail
        meta.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(meta)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 15)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: 520, height: 280)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)

        let copy = NSButton(title: "Copy", target: self, action: #selector(copyText))
        copy.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(copy)

        NSLayoutConstraint.activate([
            meta.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            meta.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            meta.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: meta.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: copy.topAnchor, constant: -8),

            copy.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            copy.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(entry: GlobalHeardEntry) {
        let reflector = DirectoryStore.shared.reflector(forKey: entry.reflector)?.label
            ?? entry.reflector
        var parts = [reflector, entry.call]
        if entry.dgid >= 0 { parts.append("DG-ID \(entry.dgid)") }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        parts.append(formatter.string(from: Date(timeIntervalSince1970: entry.date)))
        meta.stringValue = parts.joined(separator: " · ")
        textView.string = entry.subtitle ?? ""
        window?.title = "Subtitle — \(entry.call)"
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(textView.string, forType: .string)
    }
}
