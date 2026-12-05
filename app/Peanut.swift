import Foundation

// Peanut directory services. Separate from the YSF host-file DirectoryStore:
// Peanut publishes its own master list and per-master room catalogue. No UDP
// session is opened here; see PEANUT.md for the protocol plan.

struct PeanutServer: Equatable {
    let name: String
    let master: String
    let port: Int

    var key: String { "\(master):\(port)" }
    var target: NetworkTarget { .peanut(master: master, port: port) }
    var label: String { "\(name) (\(master):\(port))" }
}

final class PeanutDirectory {
    static let shared = PeanutDirectory()

    private(set) var servers: [PeanutServer] = []
    private var roomsCache: [String: [RoomRef]] = [:]

    private let mastersURL = URL(string: "https://www.pa7lim.nl/masters.json")!

    /// Offline fallback, mirroring the live masters.json at the time of writing.
    private let builtin: [PeanutServer] = [
        PeanutServer(name: "Global", master: "peanut.pa7lim.nl", port: 6667),
        PeanutServer(name: "Japan", master: "peanut.xreflector-jp.org", port: 6667),
        PeanutServer(name: "Test", master: "peanut-usa.pa7lim.nl", port: 6667),
    ]

    /// Loads the master list (cached in memory for the session).
    func loadServers(completion: @escaping ([PeanutServer]) -> Void) {
        if !servers.isEmpty {
            completion(servers)
            return
        }
        get(mastersURL) { [weak self] data in
            guard let self else { return }
            var list: [PeanutServer] = []
            if let data,
               let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for item in raw {
                    guard let name = item["name"] as? String,
                          let master = item["master"] as? String, !master.isEmpty else { continue }
                    let port: Int
                    if let value = item["port"] as? Int { port = value }
                    else if let value = item["port"] as? String, let parsed = Int(value) { port = parsed }
                    else { port = 6667 }
                    list.append(PeanutServer(name: name, master: master, port: port))
                }
            }
            let result = list.isEmpty ? self.builtin : list
            DispatchQueue.main.async {
                self.servers = result
                completion(result)
            }
        }
    }

    /// Rooms for one master. Tries rooms4.json, then rooms2.json, then rooms.json.
    func loadRooms(server: PeanutServer, completion: @escaping ([RoomRef]) -> Void) {
        if let cached = roomsCache[server.key] {
            completion(cached)
            return
        }
        let paths = ["/api/rooms4.json", "/api/rooms2.json", "/api/rooms.json"]
        let candidates = ["https://\(server.master)", "http://\(server.master)"]

        func attempt(_ pathIndex: Int, _ hostIndex: Int) {
            guard pathIndex < paths.count, hostIndex < candidates.count else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            guard let url = URL(string: candidates[hostIndex] + paths[pathIndex]) else {
                attempt(pathIndex + 1, hostIndex)
                return
            }
            get(url) { [weak self] data in
                guard let self else { return }
                if let data,
                   let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    let rooms: [RoomRef] = raw.compactMap { item in
                        guard let name = (item["room"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                              !name.isEmpty else { return nil }
                        let upper = name.uppercased()
                        let desc = (item["description"] as? String) ?? ""
                        let type = (item["type"] as? String) ?? ""
                        let detail = type.isEmpty || type.lowercased() == "local"
                            ? desc : "\(desc) · \(type)"
                        return RoomRef(id: .name(upper), name: upper, description: detail)
                    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    if rooms.isEmpty {
                        attempt(pathIndex + 1, hostIndex)
                        return
                    }
                    DispatchQueue.main.async {
                        self.roomsCache[server.key] = rooms
                        completion(rooms)
                    }
                } else {
                    attempt(pathIndex + 1, hostIndex)
                }
            }
        }
        attempt(0, 0)
    }

    private func get(_ url: URL, completion: @escaping (Data?) -> Void) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("StringsX-peanut", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            completion(data)
        }.resume()
    }
}
