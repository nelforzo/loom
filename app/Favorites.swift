import Foundation

/// A saved room: the actionable unit, not just the reflector. Identified by
/// NetworkTarget + RoomID so a renamed room still resolves to the same place.
struct Favorite: Codable, Equatable {
    let targetKind: String
    let host: String
    let port: Int
    let roomKind: String
    let roomValue: String
    let roomName: String
    let description: String
    let added: Double

    init(target: NetworkTarget, room: RoomRef) {
        targetKind = target.kind.rawValue
        host = target.host
        port = target.port
        switch room.id {
        case .dgid(let value):
            roomKind = "dgid"
            roomValue = String(value)
        case .name(let value):
            roomKind = "name"
            roomValue = value
        case .defaultRoom:
            roomKind = "default"
            roomValue = ""
        }
        roomName = room.name
        description = room.description
        added = Date().timeIntervalSince1970
    }

    var target: NetworkTarget {
        targetKind == NetworkKind.peanut.rawValue
            ? .peanut(master: host, port: port)
            : .ysf(host: host, port: port)
    }

    var roomID: RoomID {
        switch roomKind {
        case "dgid": return .dgid(Int(roomValue) ?? 0)
        case "default": return .defaultRoom
        default: return .name(roomValue)
        }
    }

    var room: RoomRef {
        RoomRef(id: roomID, name: roomName, description: description)
    }

    var key: String { "\(targetKind)|\(host)|\(port)|\(roomKind)|\(roomValue)" }

    var isDefaultRoom: Bool {
        if case .defaultRoom = roomID { return true }
        return false
    }

    /// With no room/DG-ID, the favorite is simply the reflector.
    var displayText: String {
        isDefaultRoom ? reflectorText : "\(reflectorText) — \(room.name)"
    }

    var reflectorText: String {
        DirectoryStore.shared.reflector(forKey: "\(host):\(port)")?.label
            ?? "\(host):\(port)"
    }
}

final class FavoritesStore {
    static let shared = FavoritesStore()
    private(set) var items: [Favorite] = []
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("StringsX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("favorites.json")
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([Favorite].self, from: data) {
            items = saved
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func matches(_ favorite: Favorite, target: NetworkTarget, room: RoomRef) -> Bool {
        favorite.target == target && favorite.roomID == room.id
    }

    func isFavorite(target: NetworkTarget, room: RoomRef) -> Bool {
        items.contains { matches($0, target: target, room: room) }
    }

    /// Returns the new state: true when added, false when removed.
    @discardableResult
    func toggle(target: NetworkTarget, room: RoomRef) -> Bool {
        if let index = items.firstIndex(where: { matches($0, target: target, room: room) }) {
            items.remove(at: index)
            save()
            return false
        }
        items.insert(Favorite(target: target, room: room), at: 0)
        save()
        return true
    }

    func remove(_ favorite: Favorite) {
        items.removeAll { $0.key == favorite.key }
        save()
    }
}
