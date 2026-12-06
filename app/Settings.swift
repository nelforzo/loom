import Foundation

/// Local preferences. Callsign and Peanut access code never leave the machine;
/// the defaults domain is the app's own.
final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    private init() {}

    var callsign: String {
        get { (defaults.string(forKey: "callsign") ?? "").uppercased() }
        set { defaults.set(newValue.uppercased(), forKey: "callsign") }
    }

    /// Peanut access code. Weak shared secret sent in cleartext by the
    /// protocol; stored locally only, never logged.
    var accessCode: String {
        get { defaults.string(forKey: "peanut.accessCode") ?? "" }
        set { defaults.set(newValue, forKey: "peanut.accessCode") }
    }

    /// Random token required by the local remote-access server.
    var remoteToken: String {
        if let token = defaults.string(forKey: "remote.token"), !token.isEmpty {
            return token
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(token, forKey: "remote.token")
        return token
    }

    var gain: Double {
        get {
            let value = defaults.double(forKey: "gain")
            return value > 0 ? value : 12.0
        }
        set { defaults.set(newValue, forKey: "gain") }
    }

    /// Last/current service. Defaults to the historical YSF target.
    var target: NetworkTarget {
        get {
            if defaults.string(forKey: "target.kind") == NetworkKind.peanut.rawValue {
                let host = defaults.string(forKey: "target.host") ?? "peanut.pa7lim.nl"
                let stored = defaults.integer(forKey: "target.port")
                return .peanut(master: host, port: stored == 0 ? 6667 : stored)
            }
            let host = defaults.string(forKey: "host") ?? "153.127.50.48"
            let port = Int(defaults.string(forKey: "port") ?? "") ?? 42000
            return .ysf(host: host, port: port)
        }
        set {
            defaults.set(newValue.kind.rawValue, forKey: "target.kind")
            defaults.set(newValue.host, forKey: "target.host")
            defaults.set(newValue.port, forKey: "target.port")
            // Keep the legacy keys in sync so older builds keep working.
            if case .ysf(let host, let port) = newValue {
                defaults.set(host, forKey: "host")
                defaults.set(String(port), forKey: "port")
            }
        }
    }

    private func roomKey(for target: NetworkTarget) -> String {
        switch target {
        case .ysf(let host, let port):
            // Historical key; keeps previously chosen DG-ID rooms.
            return "room.\(host):\(port)"
        case .peanut:
            return "room.\(target.key)"
        }
    }

    func roomID(for target: NetworkTarget) -> RoomID? {
        switch target {
        case .ysf:
            if let value = defaults.object(forKey: roomKey(for: target)) as? Int {
                return .dgid(value)
            }
        case .peanut:
            if let value = defaults.string(forKey: roomKey(for: target)) {
                return .name(value)
            }
        }
        return nil
    }

    func setRoomID(_ id: RoomID, for target: NetworkTarget) {
        switch id {
        case .dgid(let value): defaults.set(value, forKey: roomKey(for: target))
        case .name(let value): defaults.set(value, forKey: roomKey(for: target))
        case .defaultRoom: defaults.removeObject(forKey: roomKey(for: target))
        }
    }
}
