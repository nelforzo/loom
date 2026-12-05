import Foundation

// Network/session abstraction. Today only YSF is implemented, but the app
// speaks in terms of a NetworkTarget and a RoomRef so a Peanut session can sit
// beside it without another set of menu/preference branches.

enum NetworkKind: String {
    case ysf
    case peanut
}

enum NetworkTarget: Equatable {
    case ysf(host: String, port: Int)
    case peanut(master: String, port: Int)

    var kind: NetworkKind {
        switch self {
        case .ysf: return .ysf
        case .peanut: return .peanut
        }
    }

    var host: String {
        switch self {
        case .ysf(let host, _): return host
        case .peanut(let master, _): return master
        }
    }

    var port: Int {
        switch self {
        case .ysf(_, let port): return port
        case .peanut(_, let port): return port
        }
    }

    var address: String { "\(host):\(port)" }

    /// Stable key for preferences and the last-heard log.
    var key: String { "\(kind.rawValue):\(address)" }
}

enum RoomID: Equatable {
    case dgid(Int)
    case name(String)
    /// The reflector's own default room, before/without a room announcement.
    case defaultRoom

    var key: String {
        switch self {
        case .dgid(let value): return "dgid:\(value)"
        case .name(let value): return "name:\(value)"
        case .defaultRoom: return "default"
        }
    }
}

/// A room as shown in the UI: a DG-ID room (YSF) or a named room (Peanut).
struct RoomRef: Equatable {
    let id: RoomID
    let name: String
    let description: String

    var dgid: Int? {
        if case .dgid(let value) = id { return value }
        return nil
    }

    var label: String {
        switch id {
        case .dgid(let value): return "\(value)  \(name)"
        case .name: return name
        case .defaultRoom: return "Default room"
        }
    }
}

protocol Session: AnyObject {
    var target: NetworkTarget { get }
    var isRunning: Bool { get }
    var status: String { get }
    var source: String { get }
    var packets: Int { get }
    var frames: Int { get }
    /// Monotonic count of detected transmissions (overs).
    var overCount: Int { get }
    var currentRoomID: RoomID? { get }

    func start() -> Bool
    func stop()
    func setMuted(_ muted: Bool)
    func setGain(_ gain: Double)
    func setRoom(_ room: RoomRef)
}

/// YSF receive session backed by the C core.
final class YsfSession: Session {
    let target: NetworkTarget
    private let callsign: String
    private var core: OpaquePointer?
    private var initialRoom: RoomID?
    private var muted = false
    private var gain: Double

    init(target: NetworkTarget, callsign: String, room: RoomID?, gain: Double) {
        self.target = target
        self.callsign = callsign
        self.initialRoom = room
        self.gain = gain
    }

    var isRunning: Bool {
        guard let core else { return false }
        return ysf_is_running(core) != 0
    }

    func start() -> Bool {
        if let old = core {
            ysf_stop(old)
            ysf_destroy(old)
            core = nil
        }
        let created = ysf_create(callsign)
        guard let created else { return false }
        ysf_set_delay(created, 3)
        ysf_set_gain(created, Float(gain))
        ysf_set_muted(created, muted ? 1 : 0)
        if case .dgid(let dgid)? = initialRoom {
            ysf_set_room(created, Int32(dgid))
        }
        if ysf_start(created, target.host, Int32(target.port)) != 0 {
            ysf_destroy(created)
            return false
        }
        core = created
        return true
    }

    func stop() {
        guard let core else { return }
        ysf_stop(core)
        ysf_destroy(core)
        self.core = nil
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        if let core { ysf_set_muted(core, muted ? 1 : 0) }
    }

    func setGain(_ gain: Double) {
        self.gain = gain
        if let core { ysf_set_gain(core, Float(gain)) }
    }

    func setRoom(_ room: RoomRef) {
        guard let core, case .dgid(let dgid) = room.id else { return }
        ysf_set_room(core, Int32(dgid))
    }

    var status: String {
        guard let core else { return "idle" }
        var buf = [CChar](repeating: 0, count: 256)
        ysf_get_status(core, &buf, 256)
        return String(cString: buf)
    }

    var source: String {
        guard let core else { return "" }
        var buf = [CChar](repeating: 0, count: 256)
        ysf_get_source(core, &buf, 256)
        return String(cString: buf)
    }

    var packets: Int { core.map { Int(ysf_get_packets($0)) } ?? 0 }
    var frames: Int { core.map { Int(ysf_get_frames($0)) } ?? 0 }
    var overCount: Int { core.map { Int(ysf_get_overs($0)) } ?? 0 }

    var currentRoomID: RoomID? {
        guard let core else { return nil }
        let announced = Int(ysf_get_room(core))
        if announced >= 0 { return .dgid(announced) }
        // Before a room is announced, the last heard DG-ID still identifies
        // the room the reflector is relaying to this session.
        let heard = Int(ysf_get_dgid(core))
        if heard >= 0 { return .dgid(heard) }
        // Nothing heard yet: the session is in the reflector's default room,
        // which is still meaningful (and favoritable).
        return .defaultRoom
    }
}
